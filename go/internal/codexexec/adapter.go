// Package codexexec implements the retained CLI transport over codex exec.
package codexexec

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"

	harness "github.com/tylergannon/agent-harness-go"
	"github.com/tylergannon/agent-harness-go/internal/checkpoint"
)

const localID = "codex-exec"

var nativeID = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

type Adapter struct {
	plan    bool
	args    []string
	path    string
	session *session
}

type session struct {
	NativeID               string
	Model, Effort, Workdir string
	Home                   string
}

func New(plan bool, args []string) (*Adapter, error) {
	for _, arg := range args {
		switch arg {
		case "--", "resume", "fork", "review":
			return nil, fmt.Errorf("Codex exec argument %q conflicts with Agent Harness session routing; use --flag=value when passing it as an option value", arg)
		}
	}
	return &Adapter{plan: plan, args: args}, nil
}

func (a *Adapter) CreateSession(ctx context.Context, model, effort, workdir string) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	home := os.Getenv("CODEX_HOME")
	if home == "" {
		userHome, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		home = filepath.Join(userHome, ".codex")
	}
	if !filepath.IsAbs(home) {
		home = filepath.Join(workdir, home)
	}
	a.session = &session{Model: model, Effort: effort, Workdir: workdir, Home: home}
	return localID, nil
}

func (a *Adapter) SaveSession(_ context.Context, id, path string) error {
	if err := a.check(id); err != nil {
		return err
	}
	a.path = path
	if a.session.NativeID == "" {
		return nil // Native allocation happens inside the first turn.
	}
	return checkpoint.Write(path, a.session)
}

func (a *Adapter) LoadSession(ctx context.Context, path string, _ bool) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	var saved session
	if err := checkpoint.Read(path, &saved); err != nil {
		return "", err
	}
	if !nativeID.MatchString(saved.NativeID) || saved.Workdir == "" || saved.Model == "" || !filepath.IsAbs(saved.Home) {
		return "", errors.New("invalid Codex exec checkpoint")
	}
	a.session, a.path = &saved, path
	return localID, nil
}

func (a *Adapter) check(id string) error {
	if id != localID || a.session == nil {
		return errors.New("unknown Codex exec session")
	}
	return nil
}

func (a *Adapter) DetachSession(_ context.Context, id string) error {
	if err := a.check(id); err != nil {
		return err
	}
	a.session, a.path = nil, ""
	return nil
}

func (*Adapter) Steer(context.Context, string, string) (bool, error) { return false, nil }

func (*Adapter) Fork(context.Context, string) (string, error) {
	return "", errors.New("Codex exec adapter does not support fork")
}

func (a *Adapter) Close(ctx context.Context, id string) error {
	if err := a.check(id); err != nil {
		return err
	}
	if a.session.NativeID == "" {
		return nil
	}
	if a.session.rollout(true) != nil {
		return nil
	}
	cmd := a.command(ctx, "archive", a.session.NativeID)
	if fi, err := os.Stat(cmd.Dir); err != nil || !fi.IsDir() {
		cmd.Dir = "" // The exact ID can still be archived after the worktree has gone.
	}
	output, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("archive Codex session %s: %w: %s", a.session.NativeID, err, output)
	}
	return nil
}

func (a *Adapter) RunTurn(ctx context.Context, id, prompt string, schema json.RawMessage, emit func(harness.Event) error) (harness.TurnResult, error) {
	if err := a.check(id); err != nil {
		return harness.TurnResult{}, err
	}
	return a.run(ctx, prompt, schema, emit)
}

func (a *Adapter) command(ctx context.Context, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, "codex", args...)
	cmd.Dir = a.session.Workdir
	cmd.Env = append(cmd.Environ(), "CODEX_HOME="+a.session.Home)
	return cmd
}

// Codex CLI 0.174 stores local sessions in date directories and moves the
// same exact-ID rollout to archived_sessions. No history content is needed.
func (s session) rollout(archived bool) os.FileInfo {
	directory := "sessions"
	if archived {
		directory = "archived_sessions"
	}
	pattern := "rollout-*-" + s.NativeID + ".jsonl"
	found := errors.New("rollout found")
	var info os.FileInfo
	_ = filepath.WalkDir(filepath.Join(s.Home, directory), func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if ok, _ := filepath.Match(pattern, entry.Name()); ok && entry.Type().IsRegular() {
			info, err = entry.Info()
			if err != nil {
				return err
			}
			return found
		}
		return nil
	})
	return info
}
