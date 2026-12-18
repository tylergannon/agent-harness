package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Set AGENT_TEST_BINARY, AGENT_TEST_PROVIDER and AGENT_TEST_MODEL to run
// separate CLI processes against a real provider. AGENT_TEST_ARTIFACTS keeps
// the native checkpoint, run records and command transcripts for inspection.
func TestLiveContinuation(t *testing.T) {
	bin := os.Getenv("AGENT_TEST_BINARY")
	if bin == "" {
		t.Skip("set AGENT_TEST_BINARY for a live run")
	}
	provider, model := os.Getenv("AGENT_TEST_PROVIDER"), os.Getenv("AGENT_TEST_MODEL")
	base := t.TempDir()
	if path := os.Getenv("AGENT_TEST_ARTIFACTS"); path != "" {
		var err error
		base, err = os.MkdirTemp(path, provider+"-")
		if err != nil {
			t.Fatal(err)
		}
	}
	work, other, root := filepath.Join(base, "workspace"), filepath.Join(base, "other"), filepath.Join(base, "retained 'state")
	for _, dir := range []string{work, other} {
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Minute)
	defer cancel()
	call := func(label, cwd, program string, args ...string) (string, string, error) {
		t.Helper()
		cmd := exec.CommandContext(ctx, program, args...)
		cmd.Dir = cwd
		cmd.Env = append(os.Environ(), "PATH="+filepath.Dir(bin)+string(os.PathListSeparator)+os.Getenv("PATH"), "AGENT_STATE_DIR="+filepath.Join(base, "other-state"))
		var out, diag bytes.Buffer
		cmd.Stdout = &out
		cmd.Stderr = &diag
		err := cmd.Run()
		for ext, data := range map[string][]byte{".stdout": out.Bytes(), ".stderr": diag.Bytes()} {
			if e := os.WriteFile(filepath.Join(base, label+ext), data, 0600); e != nil {
				t.Fatal(e)
			}
		}
		return out.String(), diag.String(), err
	}
	fact := newID("fact_")
	out, diag, err := call("first", other, bin, "--provider", provider, "--model", model, "--workdir", work, "--state-dir", root, "Remember this random fact for our conversation: "+fact+". Do not use tools or write files. Reply exactly READY.")
	if err != nil || strings.TrimSpace(out) != "READY" {
		t.Fatalf("initial: %q, %v\n%s", out, err, diag)
	}
	lines := strings.Split(strings.TrimSpace(diag), "\n")
	id := strings.TrimPrefix(lines[0], "Session: ")
	if !sessionID.MatchString(id) {
		t.Fatal(diag)
	}
	closed := false
	t.Cleanup(func() {
		if !closed {
			cmd := exec.Command(bin, "--state-dir", root, "--close", id)
			_ = cmd.Run()
		}
	})
	readNative := func() string {
		var s struct{ ID, NativeID, ConversationID string }
		data, e := os.ReadFile(filepath.Join(root, "sessions", id, "native.json"))
		if e != nil {
			t.Fatal(e)
		}
		if e = json.Unmarshal(data, &s); e != nil {
			t.Fatal(e)
		}
		if provider == "agy" {
			return s.ConversationID
		}
		if s.NativeID != "" {
			return s.NativeID
		}
		return s.ID
	}
	firstID := readNative()
	hint := strings.TrimPrefix(lines[len(lines)-1], "To continue this session, run: ")
	prefix, ok := strings.CutSuffix(hint, `"Your next prompt"`)
	if !ok {
		t.Fatal(hint)
	}
	schema := `{"type":"object","properties":{"fact":{"type":"string"}},"required":["fact"],"additionalProperties":false}`
	out, diag, err = call("resume", base, "sh", "-c", prefix+`--output-schema "$1" "$2"`, "sh", schema, "Return the random fact I asked you to remember in the fact field. Do not use tools or read any files.")
	var recalled struct{ Fact string }
	if err != nil || json.Unmarshal([]byte(out), &recalled) != nil || recalled.Fact != fact || firstID == "" || readNative() != firstID {
		t.Fatalf("resume: %q %v\n%s", out, err, diag)
	}
	out, diag, err = call("close", other, bin, "--state-dir", root, "--close", id)
	if err != nil || out != "" {
		t.Fatalf("close: %q %v %s", out, err, diag)
	}
	closed = true
	if provider == "pi" {
		var cp struct{ History string }
		data, e := os.ReadFile(filepath.Join(root, "sessions", id, "native.json"))
		if e != nil {
			t.Fatal(e)
		}
		if e = json.Unmarshal(data, &cp); e != nil {
			t.Fatal(e)
		}
		history, e := os.ReadFile(cp.History)
		if e != nil || !bytes.Contains(history, []byte(fact)) {
			t.Fatalf("native history after close: %v", e)
		}
	}
	out, diag, err = call("closed", other, bin, "--state-dir", root, "--resume", id, "another turn")
	if err == nil || out != "" || !strings.Contains(diag, "closed") {
		t.Fatalf("closed accepted: %s %s", out, diag)
	}
	files, e := os.ReadDir(work)
	if e != nil || len(files) != 0 {
		t.Fatalf("workspace: %v, %v", files, e)
	}
	runs, e := os.ReadDir(filepath.Join(root, "runs"))
	if e != nil || len(runs) != 2 {
		t.Fatalf("runs: %v, %v", runs, e)
	}
	t.Logf("%s %s: session %s native %s, recalled %s; evidence %s", provider, model, id, firstID, fact, base)
}
