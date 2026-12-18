package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"encoding/json/jsontext"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"

	harness "github.com/tylergannon/agent-harness-go"
	"github.com/tylergannon/agent-harness-go/internal/checkpoint"
	"github.com/tylergannon/agent-harness-go/internal/sessionlock"
	"github.com/tylergannon/agent-harness-go/pi"
)

type session struct {
	ID, Provider, Model, Effort, Workdir string
	Policy                               permissions
	Transport, Mode, PendingMode         string     `json:",omitempty"`
	Router                               *pi.Router `json:",omitempty"`
	HarnessArgs                          []string   `json:",omitempty"`
	PendingRun                           string
	Closing, Closed                      bool
	ReleaseUnconfirmed                   bool `json:",omitempty"`
}

type runRecord struct {
	Session, Prompt string
	Mode            string          `json:",omitempty"`
	Schema          json.RawMessage `json:",omitempty"`
	Started         time.Time
	Finished        *time.Time          `json:",omitempty"`
	Result          *harness.TurnResult `json:",omitempty"`
	InvalidOutput   string              `json:",omitempty"`
	Error           string              `json:",omitempty"`
	Uncertain       bool                `json:",omitempty"`
	DetachError     string              `json:",omitempty"`
}

func newID(prefix string) string {
	var b [16]byte
	rand.Read(b[:])
	return prefix + hex.EncodeToString(b[:])
}

var sessionID = regexp.MustCompile("^session_[a-f0-9]{32}$")

func workspace(path string) (string, error) {
	p, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	info, err := os.Stat(p)
	if err != nil {
		return "", err
	}
	if !info.IsDir() {
		return "", fmt.Errorf("workspace %s is not a directory", p)
	}
	return filepath.EvalSymlinks(p)
}

func operate(ctx context.Context, o options, prompt string, out, diag io.Writer) error {
	id := o.resume
	if o.closeID != "" {
		id = o.closeID
	}
	fresh := id == ""
	var s session
	var selected explanation
	if fresh {
		var err error
		s, selected, err = freshSelection(o)
		if err != nil {
			return err
		}
		dir, err := workspace(o.workdir)
		if err != nil {
			return err
		}
		id = newID("session_")
		s.ID, s.Workdir = id, dir
	} else if !sessionID.MatchString(id) {
		return fmt.Errorf("invalid session ID %q", id)
	}
	dir := filepath.Join(o.root, "sessions", id)
	meta := filepath.Join(dir, "session.json")
	var a retainedAdapter
	var err error
	if fresh {
		a, err = s.adapter(dir, s.Mode)
		if err != nil {
			return err
		}
	}
	for name := range o.set {
		prefix, _, hasPrefix := strings.Cut(name, "-")
		if hasPrefix && (prefix == "codex" || prefix == "claude" || prefix == "pi" || prefix == "agy") {
			if !fresh {
				return fmt.Errorf("--%s applies to new sessions; resume retains the saved permissions", name)
			}
		}
	}
	if !fresh && o.set["harness-args"] {
		return errors.New("--harness-args applies to new sessions; resume retains the saved arguments")
	}
	if fresh {
		if err := os.MkdirAll(filepath.Dir(dir), 0700); err != nil {
			return err
		}
		if err := os.Mkdir(dir, 0700); err != nil {
			return err
		}
	}
	lock, err := sessionlock.Acquire(filepath.Join(dir, "owner.lock"))
	if err != nil {
		return fmt.Errorf("open session lock %s: %w", filepath.Join(dir, "owner.lock"), err)
	}
	defer sessionlock.Release(lock)

	initialMode := s.Mode
	if fresh {
		s.Mode = ""
		if err = checkpoint.Write(meta, s); err != nil {
			return err
		}
	} else {
		if err = checkpoint.Read(meta, &s); err != nil {
			return err
		}
		if s.ID != id {
			return errors.New("session identity mismatch")
		}
	}
	native := filepath.Join(dir, "native.json")
	if o.closeID != "" {
		a, err = s.adapter(dir, s.Mode)
		if err != nil {
			return err
		}
		if err = s.close(ctx, a, o.root, meta, native); err != nil {
			return err
		}
		if s.ReleaseUnconfirmed {
			fmt.Fprintln(diag, "Native release unconfirmed: the prior process did not record a complete native lifecycle.")
		}
		_, err = fmt.Fprintf(diag, "Closed session %s\n", id)
		return err
	}
	if s.Closed || s.Closing {
		return fmt.Errorf("session %s is closed or closing", id)
	}
	if s.PendingRun != "" {
		return fmt.Errorf("session has no confirmed continuation after run %s; close this session and start a new one", s.PendingRun)
	}
	if !fresh {
		if (o.set["provider"] && o.provider != s.Provider) || (o.set["model"] && o.model != s.Model) || (o.set["effort"] && o.effort != s.Effort) {
			return errors.New("selection conflicts with the saved provider, model or effort")
		}
		if o.set["workdir"] {
			p, e := workspace(o.workdir)
			if e != nil {
				return e
			}
			if p != s.Workdir {
				return fmt.Errorf("--workdir conflicts with saved workspace %s", s.Workdir)
			}
		}
		if _, err = workspace(s.Workdir); err != nil {
			return err
		}
	}
	if !fresh {
		s.PendingMode, err = s.modeForTurn(o)
		if err != nil {
			return err
		}
		a, err = s.adapter(dir, s.PendingMode)
		if err != nil {
			return err
		}
	} else {
		s.PendingMode = initialMode
	}
	// These providers execute in this dedicated turn process or its children.
	// The shared Codex daemon owns many other sessions and must never inherit a lease.
	turnCompleted := false
	if s.Transport != "codex-app-server" && (s.Transport != "" || s.Provider != "codex") {
		done, err := sessionlock.ProtectChildren(lock)
		if err != nil {
			return err
		}
		defer func() { done(turnCompleted) }()
	}
	if _, err = fmt.Fprintf(diag, "Session: %s\nState: %s\n", s.ID, dir); err != nil {
		return err
	}
	if fresh {
		raw, err := json.Marshal(selected)
		if err != nil {
			return err
		}
		if _, err := fmt.Fprintf(diag, "Selection: %s\n", raw); err != nil {
			return err
		}
	}
	var schema json.RawMessage
	if o.schema != "" {
		schema = json.RawMessage(o.schema)
	}
	// The CLI runs each turn in a dedicated process. Carry its actual
	// provider to nested invocations, regardless of inherited native markers.
	if len(os.Args) > 1 && os.Args[1] == "_turn" {
		caller := s.Provider
		if caller == "codex-app-server" {
			caller = "codex"
		}
		if err := os.Setenv("AGENT_CALLER", caller); err != nil {
			return err
		}
		if caller == "claude" {
			// Claude Code refuses a nested launch when this marker is
			// inherited. Its SDK session is already independently owned.
			if err := os.Unsetenv("CLAUDECODE"); err != nil {
				return err
			}
		}
	}
	result, err := runTurn(ctx, a, &s, fresh, o.root, meta, native, prompt, schema, diag)
	turnCompleted = err == nil || errors.Is(err, harness.ErrInvalidOutput)
	if s.PendingRun == "" && !s.Closed {
		defer func() { fmt.Fprintln(diag, continuationCommand(o, id)) }()
	}
	if err != nil {
		transport := s.Transport
		if transport == "" {
			transport = s.Provider
		}
		err = fmt.Errorf("%s model %q: %w", transport, s.Model, err)
		if s.PendingRun != "" {
			return fmt.Errorf("%w; no confirmed continuation after %s; use --close %s and start a new session", err, s.PendingRun, s.ID)
		}
		return err
	}
	answer := string(result.Output)
	if schema == nil {
		if err = json.Unmarshal(result.Output, &answer); err != nil {
			return err
		}
	}
	if !strings.HasSuffix(answer, "\n") {
		answer += "\n"
	}
	if _, err = io.WriteString(out, answer); err != nil {
		return err
	}
	return nil
}

func continuationCommand(o options, id string) string {
	name := "agent"
	if exe, err := os.Executable(); err == nil {
		installed, _ := exec.LookPath("agent")
		actual, ea := os.Stat(exe)
		onPath, ep := os.Stat(installed)
		if ea == nil && (ep != nil || !os.SameFile(actual, onPath)) {
			name = quoteArg(exe)
			if runtime.GOOS == "windows" {
				name = "& " + name
			}
		}
	}
	rootFlag := ""
	if o.customRoot {
		rootFlag = " --state-dir " + quoteArg(o.root)
	}
	return fmt.Sprintf("To continue this session, run: %s%s --resume %s \"Your next prompt\"", name, rootFlag, id)
}

func runTurn(ctx context.Context, a retainedAdapter, s *session, fresh bool, root, meta, native, prompt string, schema json.RawMessage, diag io.Writer) (harness.TurnResult, error) {
	var err error
	runID := newID("run_")
	runDir := filepath.Join(root, "runs", runID)
	if err = os.MkdirAll(runDir, 0700); err != nil {
		return harness.TurnResult{}, err
	}
	record := runRecord{Session: s.ID, Prompt: prompt, Mode: s.PendingMode, Started: time.Now().UTC()}
	record.Schema = schema
	runPath := filepath.Join(runDir, "run.json")
	if err = checkpoint.Write(runPath, record); err != nil {
		return harness.TurnResult{}, err
	}
	if _, err = fmt.Fprintf(diag, "Run: %s\n", runDir); err != nil {
		return harness.TurnResult{}, err
	}
	s.PendingRun = runID
	if err = checkpoint.Write(meta, s); err != nil {
		return harness.TurnResult{}, err
	}
	result, usable, turnErr := execute(ctx, a, s, fresh, native, runDir, &record)
	end := time.Now().UTC()
	record.Finished = &end
	recordedResult := result
	if errors.Is(turnErr, harness.ErrInvalidOutput) && !jsontext.Value(result.Output).IsValid() {
		// The native answer can be malformed JSON. Preserve it in the
		// run record without placing invalid bytes in a RawMessage.
		record.InvalidOutput = string(result.Output)
		recordedResult.Output = nil
	}
	record.Result = &recordedResult
	if record.DetachError != "" {
		fmt.Fprintf(diag, "Native detach: %s\n", record.DetachError)
	}
	if turnErr != nil {
		record.Error = turnErr.Error()
		var uncertain *harness.DeliveryUncertain
		record.Uncertain = errors.As(turnErr, &uncertain)
	}
	if err = checkpoint.Write(runPath, record); err != nil {
		return result, errors.Join(turnErr, err)
	}
	if usable {
		if turnErr == nil || errors.Is(turnErr, harness.ErrInvalidOutput) {
			s.Mode = s.PendingMode
		}
		s.PendingRun, s.PendingMode = "", ""
		if err = checkpoint.Write(meta, s); err != nil {
			s.PendingRun = runID
			return result, errors.Join(turnErr, err)
		}
	}
	return result, turnErr
}

func (s *session) close(ctx context.Context, a retainedAdapter, root, meta, native string) error {
	if s.Closed {
		return nil
	}
	s.Closing = true
	if err := checkpoint.Write(meta, s); err != nil {
		return err
	}
	if _, err := os.Stat(native); errors.Is(err, os.ErrNotExist) {
		// A process can die between native allocation and the first checkpoint.
		// Close the CLI record without claiming confirmed native release.
		s.ReleaseUnconfirmed = true
	} else {
		if err != nil {
			return err
		}
		nid, err := a.LoadSession(ctx, native, true)
		if err != nil {
			return err
		}
		if err = a.Close(ctx, nid); err != nil {
			return err
		}
	}
	// If the turn owner itself was forcibly killed, a checkpoint alone does
	// not establish that its native work stopped.
	if s.PendingRun != "" {
		var last runRecord
		err := checkpoint.Read(filepath.Join(root, "runs", s.PendingRun, "run.json"), &last)
		s.ReleaseUnconfirmed = s.ReleaseUnconfirmed || err != nil || last.Finished == nil || last.Uncertain
	}
	s.Closed, s.Closing = true, false
	return checkpoint.Write(meta, s)
}

func execute(ctx context.Context, a retainedAdapter, s *session, fresh bool, native, runDir string, record *runRecord) (result harness.TurnResult, usable bool, err error) {
	var nid string
	if fresh {
		nid, err = a.CreateSession(ctx, s.Model, s.Effort, s.Workdir)
	} else {
		nid, err = a.LoadSession(ctx, native, false)
	}
	if err != nil {
		var uncertain *harness.DeliveryUncertain
		if fresh && !errors.As(err, &uncertain) {
			s.Closed = true
		}
		return result, !errors.As(err, &uncertain), err
	}
	defer func() {
		cleanup, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		if e := a.DetachSession(cleanup, nid); e != nil {
			record.DetachError = e.Error()
		}
	}()
	if fresh {
		if err = a.SaveSession(ctx, nid, native); err != nil {
			cleanup, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			defer cancel()
			return result, false, errors.Join(err, a.Close(cleanup, nid))
		}
	}
	f, err := os.OpenFile(filepath.Join(runDir, "events.jsonl"), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return result, !fresh, err
	}
	var mu sync.Mutex
	enc := json.NewEncoder(f)
	prompt := record.Prompt
	if record.Mode == modePlan {
		prompt = "Plan mode: inspect the project if needed and return a plan. Leave implementation for a later turn.\n\n" + prompt
	}
	result, err = a.RunTurn(ctx, nid, prompt, record.Schema, func(e harness.Event) error { mu.Lock(); defer mu.Unlock(); return enc.Encode(e) })
	saveErr := a.SaveSession(context.WithoutCancel(ctx), nid, native)
	var uncertain *harness.DeliveryUncertain
	// A failed first turn may precede native conversation creation (agy and
	// Claude start lazily). Never turn --resume into a fresh assignment.
	confirmed := !fresh || err == nil || errors.Is(err, harness.ErrInvalidOutput)
	usable = confirmed && saveErr == nil && !errors.As(err, &uncertain)
	return result, usable, errors.Join(err, saveErr, f.Close())
}

func quoteArg(s string) string {
	if runtime.GOOS == "windows" {
		return "'" + strings.ReplaceAll(s, "'", "''") + "'"
	}
	return "'" + strings.ReplaceAll(s, "'", "'\"'\"'") + "'"
}
