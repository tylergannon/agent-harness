package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/tylergannon/agent-harness-go/internal/checkpoint"
)

func TestCodexExecRetainedTurn(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX fixture executable")
	}
	bin, home, root := t.TempDir(), t.TempDir(), t.TempDir()
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("CODEX_HOME", home)
	const native = "19f70931-b98b-7c13-9c8d-d89844b96680"
	const script = `#!/bin/sh
set -eu
id=19f70931-b98b-7c13-9c8d-d89844b96680
mkdir -p "$CODEX_HOME/sessions/2026/12/08" "$CODEX_HOME/archived_sessions"
rollout="$CODEX_HOME/sessions/2026/12/08/rollout-test-$id.jsonl"
if [ "$1" = archive ]; then
 test "$2" = "$id"
 mv "$rollout" "$CODEX_HOME/archived_sessions/"
 exit
fi
test "$1" = exec
printf '%s\n' "$@" >> "$CODEX_HOME/argv"
prompt=$(cat | tail -1)
case "$prompt" in
 protocol) printf 'Codex help text\n'; exit;;
 identity) id=19f70931-b98b-7c13-9c8d-d89844b96681;;
esac
printf '%s\n' "$prompt" >> "$rollout"
case "$prompt" in
 first|custom|identity) ;;
 *) case "$*" in *"resume -- $id -") ;; *) exit 1;; esac;;
esac
printf '{"type":"thread.started","thread_id":"%s"}\n' "$id"
printf '%s\n' '{"type":"turn.started"}'
case "$prompt" in
 lost|identity) exit 1;;
 wait)
  trap 'touch "$CODEX_HOME/interrupted"; exit 130' INT
  echo $$ > "$CODEX_HOME/pid"
  sleep 60
  ;;
esac
text=answer
[ "$prompt" != valid ] || text='{"value":"answer"}'
printf '{"type":"item.completed","item":{"type":"agent_message","text":"%s"}}\n' "$(printf '%s' "$text" | sed 's/"/\\"/g')"
printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":3,"output_tokens":4,"reasoning_output_tokens":2}}'
`
	if err := os.WriteFile(filepath.Join(bin, "codex"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	call := func(ctx context.Context, args ...string) (string, string, error) {
		var answer, diagnostic bytes.Buffer
		err := command(ctx, append([]string{"--state-dir", root}, args...), &answer, &diagnostic)
		return answer.String(), diagnostic.String(), err
	}
	start := []string{"--provider", "codex", "--model", "test-model", "--workdir", t.TempDir()}
	fresh := func(extra ...string) (string, string, error) {
		answer, diagnostic, err := call(t.Context(), append(slices.Clone(start), extra...)...)
		id := strings.TrimPrefix(strings.SplitN(diagnostic, "\n", 2)[0], "Session: ")
		return id, answer, err
	}
	read := func(id string) session {
		t.Helper()
		var saved session
		if err := checkpoint.Read(filepath.Join(root, "sessions", id, "session.json"), &saved); err != nil {
			t.Fatal(err)
		}
		return saved
	}
	id, answer, err := fresh("first")
	if err != nil || answer != "answer\n" || read(id).Mode != modeRun {
		t.Fatalf("start %s %q %v", id, answer, err)
	}
	_, _, err = call(t.Context(), "--resume", id, "--mode", "plan", "--output-schema", `{"type":"object"}`, "invalid")
	if err == nil || read(id).Mode != modePlan {
		t.Fatalf("completed invalid plan should commit policy: %v", err)
	}
	answer, _, err = call(t.Context(), "--resume", id, "--output-schema", `{"type":"object"}`, "valid")
	if err != nil || answer != "{\"value\":\"answer\"}\n" {
		t.Fatalf("structured: %q %v", answer, err)
	}
	argv, _ := os.ReadFile(filepath.Join(home, "argv"))
	if strings.Count(string(argv), "--sandbox\nread-only\n") != 2 {
		t.Fatalf("explicit and retained plan policy: %s", argv)
	}
	_, _, err = call(t.Context(), "--resume", id, "--mode", "run", "lost")
	saved := read(id)
	if err == nil || saved.Mode != modePlan || saved.PendingMode != modeRun || saved.PendingRun == "" {
		t.Fatalf("lost response: %+v, %v", saved, err)
	}
	_, _, err = call(t.Context(), "--resume", id, "retry")
	if err == nil || !strings.Contains(err.Error(), "no confirmed continuation") {
		t.Fatalf("retry after lost response: %v", err)
	}
	rollout := filepath.Join(home, "sessions", "2026", "12", "08", "rollout-test-"+native+".jsonl")
	dispatches, _ := os.ReadFile(rollout)
	if strings.Contains(string(dispatches), "retry") || strings.Count(string(dispatches), "lost") != 1 {
		t.Fatalf("unexpected dispatches: %s", dispatches)
	}
	for range 2 {
		if answer, _, err = call(t.Context(), "--close", id); err != nil || answer != "" {
			t.Fatalf("close: %q %v", answer, err)
		}
	}
	if _, err = os.Stat(filepath.Join(home, "archived_sessions", filepath.Base(rollout))); err != nil {
		t.Fatal(err)
	}

	// Use a separate fixture home to avoid substituting the same synthetic
	// native identity for multiple real sessions.
	home = t.TempDir()
	t.Setenv("CODEX_HOME", home)
	id, _, err = fresh("--harness-args", `-c 'setting=value with spaces' --profile ""`, "custom")
	if err != nil || !slices.Equal(read(id).HarnessArgs, []string{"-c", "setting=value with spaces", "--profile", ""}) {
		t.Fatalf("literal args: %v", err)
	}
	if _, _, err = call(t.Context(), "--resume", id, "--mode", "plan", "reject"); err == nil {
		t.Fatal("accepted plan with custom native args")
	}
	argv, _ = os.ReadFile(filepath.Join(home, "argv"))
	if strings.Contains(string(argv), "resume") {
		t.Fatalf("rejected plan reached the native process: %s", argv)
	}
	_, _, err = call(t.Context(), "--resume", id, "valid")
	argv, _ = os.ReadFile(filepath.Join(home, "argv"))
	if err != nil || strings.Count(string(argv), "-c\nsetting=value with spaces\n--profile\n\n") != 2 {
		t.Fatalf("custom args did not retain literal order: %v\n%s", err, argv)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, _, err := call(ctx, "--resume", id, "wait")
		done <- err
	}()
	for {
		if _, err := os.Stat(filepath.Join(home, "pid")); err == nil {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("native child did not start")
		case <-time.After(10 * time.Millisecond):
		}
	}
	cancel()
	if err := <-done; err == nil || read(id).PendingRun == "" {
		t.Fatalf("cancelled turn was treated as completed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(home, "interrupted")); err != nil {
		t.Fatalf("Codex exec did not handle the native interrupt: %v", err)
	}
	home = t.TempDir()
	t.Setenv("CODEX_HOME", home)
	_, _, err = fresh("--harness-args", "resume "+native, "protocol")
	if err == nil || !strings.Contains(err.Error(), "conflicts with Agent Harness session routing") {
		t.Fatalf("native selection override: %v", err)
	}
	_, _, err = fresh("--harness-args", "--help", "protocol")
	if err == nil || !strings.Contains(err.Error(), "stdout contained a non-protocol line") {
		t.Fatalf("invalid native answer protocol: %v", err)
	}
}

func TestFreshDefaultAndLegacyRouting(t *testing.T) {
	for provider, transport := range map[string]string{
		"codex": "codex-exec", "codex-app-server": "codex-app-server",
		"claude": "claude", "pi": "pi", "agy": "agy",
	} {
		s := session{Provider: provider}
		if err := s.configureFresh(options{}); err != nil || s.Transport != transport || s.Mode != modeRun {
			t.Errorf("%s routing %+v, %v", provider, s, err)
		}
	}
	legacy := session{Provider: "codex", Policy: permissions{CodexSandbox: "read-only"}}
	if err := legacy.configureFresh(options{set: map[string]bool{"codex-sandbox": true}}); err != nil ||
		legacy.Transport != "codex-app-server" || legacy.Mode != "" {
		t.Fatalf("legacy Codex routing %+v, %v", legacy, err)
	}
	if _, err := legacy.modeForTurn(options{mode: modeRun, set: map[string]bool{"mode": true}}); err == nil {
		t.Fatal("accepted a mode switch on the legacy path")
	}
}

func TestCommonControlsRejectIncompatibleArgumentsBeforeDispatch(t *testing.T) {
	root := filepath.Join(t.TempDir(), "state")
	for _, tc := range []struct {
		provider string
		flags    []string
		want     string
	}{
		{"codex-app-server", []string{"--harness-args", "--help"}, "use --provider codex"},
		{"claude", []string{"--harness-args", "--help"}, "not supported"},
		{"pi", []string{"--harness-args", "--help"}, "not supported"},
		{"agy", []string{"--mode", "plan", "--harness-args", "--help"}, "only in run mode"},
		{"codex", []string{"--mode", "plan", "--codex-sandbox", "read-only"}, "cannot be combined"},
		{"codex", []string{"--harness-args", `-c 'open`}, "unclosed quote"},
		{"pi", []string{"--mode", "invalid"}, "choose run or plan"},
	} {
		args := []string{"--state-dir", root, "--provider", tc.provider, "--model", "test"}
		args = append(args, tc.flags...)
		var answer, diagnostic bytes.Buffer
		err := command(t.Context(), append(args, "test prompt"), &answer, &diagnostic)
		if err == nil || !strings.Contains(err.Error(), tc.want) || answer.Len() != 0 || diagnostic.Len() != 0 {
			t.Errorf("%s %v returned %v, stdout %q, stderr %q", tc.provider, tc.flags, err, &answer, &diagnostic)
		}
	}
	if _, err := os.Stat(root); !os.IsNotExist(err) {
		t.Fatalf("rejected control created retained state: %v", err)
	}
}

func TestSplitHarnessArgs(t *testing.T) {
	args, err := splitHarnessArgs(`--name 'two words' --pattern="literal *" --value="\q" escaped\ space "" a'b' '$USER'`)
	expected := []string{"--name", "two words", "--pattern=literal *", "--value=\\q", "escaped space", "", "ab", "$USER"}
	if err != nil || !slices.Equal(args, expected) {
		t.Fatalf("%q %v", args, err)
	}
	for _, malformed := range []string{"", " ", `'open`, `"open`, `trailing\`, "\x00"} {
		if _, err := splitHarnessArgs(malformed); err == nil {
			t.Fatalf("accepted %q", malformed)
		}
	}
}
