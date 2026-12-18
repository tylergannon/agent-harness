package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	harness "github.com/tylergannon/agent-harness-go"
	"github.com/tylergannon/agent-harness-go/internal/checkpoint"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

// A controlled agy subprocess exercises the CLI with its real adapter and
// native wire protocol, without requiring network access or credentials.
func TestRetainedTurnLifecycle(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX fixture executable")
	}
	bin := t.TempDir()
	fixture := `#!/bin/sh
set -eu
conversation=
prompt=
while [ "$#" -gt 0 ]; do
 case "$1" in
 --conversation) conversation=$2; shift;;
 -p) prompt=$2; shift;;
 esac
 shift
done
if [ "$prompt" = first ]; then test -z "$conversation"; else test "$conversation" = native-42; fi
printf '%s\n' '{"event":"init","conversation_id":"native-42"}'
if [ "$prompt" = wait ]; then
 touch "$READY_FILE"
 exec sleep 60
fi
printf '%s\n' '{"event":"result","result":{"conversation_id":"native-42","status":"SUCCESS","response":"hello","structured_output":{"fact":"hello"}}}'
`
	if err := os.WriteFile(filepath.Join(bin, "agy"), []byte(fixture), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	root := t.TempDir()
	work := t.TempDir()
	t.Setenv("AGENT_STATE_DIR", root)
	ready := filepath.Join(t.TempDir(), "ready")
	t.Setenv("READY_FILE", ready)
	call := func(ctx context.Context, args ...string) (string, string, error) {
		var out, diag bytes.Buffer
		err := command(ctx, args, &out, &diag)
		return out.String(), diag.String(), err
	}
	ctx := t.Context()
	first, diag, err := call(ctx, "--provider", "agy", "--model", "gemini-4-carbon-low", "--workdir", work, "--agy-sandbox", "first")
	if err != nil || first != "hello\n" {
		t.Fatalf("first %q: %v %s", first, err, diag)
	}
	id := strings.TrimPrefix(strings.Split(diag, "\n")[0], "Session: ")
	if !sessionID.MatchString(id) || !strings.Contains(diag, "--state-dir "+quoteArg(root)) {
		t.Fatal(diag)
	}
	sessionFile := filepath.Join(root, "sessions", id, "session.json")
	var saved session
	raw, err := os.ReadFile(sessionFile)
	if err != nil {
		t.Fatal(err)
	}
	if err = json.Unmarshal(raw, &saved); err != nil {
		t.Fatal(err)
	}
	if saved.Model != "gemini-4-carbon-low" || saved.Provider != "agy" || !saved.Policy.AgySandbox || saved.PendingRun != "" {
		t.Fatalf("%+v", saved)
	}
	t.Setenv("AGENT_STATE_DIR", t.TempDir())
	for _, flags := range [][]string{{"--model", "other"}, {"--workdir", bin}, {"--effort", "high"}, {"--agy-sandbox=false"}, {"--provider", "pi"}} {
		args := append([]string{"--state-dir", root, "--resume", id}, flags...)
		if _, _, err = call(ctx, append(args, "second")...); err == nil {
			t.Fatal(flags)
		}
	}
	schema := `{"type":"object","properties":{"fact":{"const":"hello"}},"required":["fact"]}`
	out, _, err := call(ctx, "--state-dir", root, "--resume", id, "--output-schema", schema, "second")
	if err != nil || strings.TrimSpace(out) != `{"fact":"hello"}` {
		t.Fatalf("structured %q: %v", out, err)
	}
	out, _, err = call(ctx, "--state-dir", root, "--resume", id, "--output-schema", `{"type":"integer"}`, "bad")
	if err == nil || out != "" {
		t.Fatalf("invalid answer %q: %v", out, err)
	}
	active, cancel := context.WithCancel(ctx)
	defer cancel()
	done := make(chan error, 1)
	go func() { _, _, e := call(active, "--state-dir", root, "--resume", id, "wait"); done <- e }()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, e := os.Stat(ready); e == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("fixture did not start")
		}
		time.Sleep(10 * time.Millisecond)
	}
	for _, args := range [][]string{{"--close", id}, {"--resume", id, "busy"}} {
		_, _, e := call(ctx, append([]string{"--state-dir", root}, args...)...)
		if e == nil || !strings.Contains(e.Error(), "active operation") {
			t.Fatalf("busy: %v", e)
		}
	}
	cancel()
	select {
	case err = <-done:
		if err == nil {
			t.Fatal("cancel succeeded")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("cancel did not stop turn")
	}
	for range 2 {
		out, _, err = call(ctx, "--state-dir", root, "--close", id)
		if err != nil || out != "" {
			t.Fatalf("close: %v", err)
		}
	}
	out, _, err = call(ctx, "--state-dir", root, "--resume", id, "again")
	if err == nil || !strings.Contains(err.Error(), "closed") || out != "" {
		t.Fatal(err)
	}
}

func TestStateRootAndInvalidFlags(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	t.Setenv("AGENT_STATE_DIR", "")
	id := newID("session_")
	var diag, out bytes.Buffer
	err := command(t.Context(), []string{"--close", id}, &out, &diag)
	if err == nil || !strings.Contains(err.Error(), filepath.Join(home, ".agent", "sessions", id)) {
		t.Fatalf("default root: %v", err)
	}
	for _, args := range [][]string{{"--resume", "../escape", "x"}, {"--close", id, "oops"}, {"--resume", "", "x"}, {"--provider", "pi", "--model", "x", "--effort", "low", "x"}, {"--provider", "codex", "--model", "x", "--pi-tools", "none", "x"}, {"--provider", "codex", "--model", "x", "--output-schema", "[]", "x"}, {"--provider", "agy", "--model", "gemini-4-neon-xhigh", "--effort", "low", "x"}} {
		if err := command(t.Context(), args, &out, &diag); err == nil {
			t.Fatalf("accepted %v", args)
		}
	}
	if _, err := os.Stat(filepath.Join(home, ".agent")); !os.IsNotExist(err) {
		t.Fatalf("invalid flags created state: %v", err)
	}
}

// A successful native result is independent of releasing this process's handle.
type detachFailure struct{ retainedAdapter }

func (detachFailure) LoadSession(context.Context, string, bool) (string, error) { return "native", nil }
func (detachFailure) SaveSession(context.Context, string, string) error         { return nil }
func (detachFailure) RunTurn(context.Context, string, string, json.RawMessage, func(harness.Event) error) (harness.TurnResult, error) {
	return harness.TurnResult{Output: json.RawMessage(`"accepted"`)}, nil
}
func (detachFailure) DetachSession(context.Context, string) error {
	return errors.New("detach unconfirmed")
}

func TestValidatedAnswerSurvivesDetachFailure(t *testing.T) {
	root := t.TempDir()
	var diag bytes.Buffer
	s := session{ID: newID("session_")}
	meta := filepath.Join(root, "session.json")
	result, err := runTurn(t.Context(), detachFailure{}, &s, false, root, meta, "native.json", "answer", nil, &diag)
	if err != nil || string(result.Output) != `"accepted"` || s.PendingRun != "" || !strings.Contains(diag.String(), "detach unconfirmed") {
		t.Fatalf("%s %v %s", result.Output, err, &diag)
	}
	paths, err := filepath.Glob(filepath.Join(root, "runs", "*", "run.json"))
	if err != nil || len(paths) != 1 {
		t.Fatal(paths, err)
	}
	var record runRecord
	if err = checkpoint.Read(paths[0], &record); err != nil || record.Error != "" || record.DetachError == "" || record.Result == nil {
		t.Fatal(record, err)
	}
}

func TestCloseWithLostCheckpointReportsUnconfirmedRelease(t *testing.T) {
	root := t.TempDir()
	id := newID("session_")
	dir := filepath.Join(root, "sessions", id)
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	s := session{ID: id, Provider: "agy", Model: "fixture", PendingRun: "interrupted"}
	meta := filepath.Join(dir, "session.json")
	if err := checkpoint.Write(meta, s); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		var out, diag bytes.Buffer
		err := command(t.Context(), []string{"--state-dir", root, "--close", id}, &out, &diag)
		if err != nil || out.Len() != 0 || !strings.Contains(diag.String(), "release unconfirmed") {
			t.Fatal(err, diag.String())
		}
	}
	if err := checkpoint.Read(meta, &s); err != nil || !s.Closed || s.Closing || !s.ReleaseUnconfirmed {
		t.Fatal(s, err)
	}
}
