package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func TestFreshSelectionContract(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	t.Setenv("AGENT_STATE_DIR", filepath.Join(home, "separate"))
	for _, variable := range []string{"CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "AGENT_CALLER"} {
		t.Setenv(variable, "")
	}
	call := func(args ...string) (string, error) {
		var answer, diagnostics bytes.Buffer
		err := command(t.Context(), args, &answer, &diagnostics)
		if diagnostics.Len() != 0 {
			t.Fatalf("%v unexpectedly wrote diagnostics: %s", args, &diagnostics)
		}
		return answer.String(), err
	}
	explain := func(args ...string) explanation {
		t.Helper()
		answer, err := call(append([]string{"--explain"}, args...)...)
		var got explanation
		if err != nil || json.Unmarshal([]byte(answer), &got) != nil {
			t.Fatalf("explain %v: %q, %v", args, answer, err)
		}
		return got
	}
	if _, err := call("prompt"); err == nil || !strings.Contains(err.Error(), "agent --create-config") || !strings.Contains(err.Error(), "--model") {
		t.Fatalf("bare prompt before setup: %v", err)
	}
	short := explain("--model", "sonnet")
	qualified := explain("--model", "claude-sonnet")
	if short != qualified || short.Provider != "claude" || !strings.HasPrefix(short.Model, "claude-sonnet-") {
		t.Fatalf("sonnet: %+v, %+v", short, qualified)
	}
	if _, err := call("--explain", "--model", "unknown"); err == nil || !strings.Contains(err.Error(), "choose --provider") {
		t.Fatalf("ambiguous selection: %v", err)
	}
	if _, err := call("--explain", "--provider", "agy", "--model", "sonnet"); err == nil || !strings.Contains(err.Error(), "conflicting") {
		t.Fatalf("conflicting alias: %v", err)
	}

	var writers sync.WaitGroup
	for range 4 {
		writers.Go(func() {
			var answer bytes.Buffer
			if err := createConfig(&answer); err != nil || !strings.Contains(answer.String(), filepath.Join(home, ".agent", "config.json")) {
				t.Errorf("concurrent create: %s, %v", &answer, err)
			}
		})
	}
	writers.Wait()
	if got := explain(); got.Provider != "codex" || got.Transport != "codex-exec" || got.Source != "default" {
		t.Fatalf("shell default: %+v", got)
	}
	t.Setenv("CODEX_THREAD_ID", "codex")
	if got := explain(); got.Provider != "claude" || got.Caller != "codex" {
		t.Fatalf("Codex caller: %+v", got)
	}
	t.Setenv("CLAUDECODE", "1")
	if got := explain(); got.Provider != "codex" || got.Source != "default" || got.Caller != "conflicting-markers" {
		t.Fatalf("conflicting markers: %+v", got)
	}
	t.Setenv("AGENT_CALLER", "codex")
	if got := explain(); got.Provider != "claude" || got.Caller != "codex" {
		t.Fatalf("nested caller: %+v", got)
	}
	if got := explain("--provider", "codex-app-server"); got.Transport != "codex-app-server" || got.Source != `providers["codex-app-server"]` {
		t.Fatalf("provider selection: %+v", got)
	}
	if got := explain("--provider", "codex", "--codex-sandbox", "read-only"); got.Transport != "codex-app-server" || got.Mode != "" {
		t.Fatalf("legacy transport: %+v", got)
	}
	path := filepath.Join(home, ".agent", "config.json")
	edit := []byte(`{"aliases":{"sonnet":"claude-sonnet-4-5"},"roles":{"fixture/claude":{"model":"sonnet","effort":"low"}}}`)
	if err := os.WriteFile(path, edit, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := call("--create-config"); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(raw, edit) {
		t.Fatalf("setup overwrote edit: %v", err)
	}
	if got := explain("--role", "fixture/claude"); got.Model != "claude-sonnet-4-5" || got.Effort != "low" || got.Source != `roles["fixture/claude"].model` {
		t.Fatalf("role selection: %+v", got)
	}
	if got := explain("--role", "fixture/claude", "--model", "claude-sonnet-5", "--effort", "high"); got.Model != "claude-sonnet-5" || got.Effort != "high" || got.EffortSource != "--effort" {
		t.Fatalf("explicit selection: %+v", got)
	}
	if _, err := os.Stat(filepath.Join(home, "separate")); !os.IsNotExist(err) {
		t.Fatalf("offline operations touched the state root: %v", err)
	}
	for _, invalid := range []struct{ json, field string }{
		{`{"default":"sol","default":"sonnet"}`, "default"},
		{`{"roles":{"x":{"model":"sonnet","effrot":"low"}}}`, "effrot"},
		{`{"aliases":{"sonnet":"gpt-6-sol"}}`, "sonnet"},
		{`{"default":"fixture"}`, "default"},
	} {
		if err := os.WriteFile(path, []byte(invalid.json), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := call("--explain"); err == nil || !strings.Contains(err.Error(), path) || !strings.Contains(err.Error(), invalid.field) {
			t.Fatalf("invalid config %s: %v", invalid.json, err)
		}
	}
}
