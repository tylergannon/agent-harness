package agy

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestCommonPolicyOnRetainedConversation(t *testing.T) {
	adapter, record := testAdapter(t)
	adapter.config.mode = "run"
	ctx := t.Context()
	id, err := adapter.CreateSession(ctx, "gemini-test-low", "", t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "native.json")
	var firstDefinition string
	for turn, mode := range []string{"run", "plan", "run"} {
		if turn > 0 {
			cfg := adapter.config
			cfg.mode = mode
			adapter = newAdapter(cfg)
			if _, err := adapter.LoadSession(ctx, path, false); err != nil {
				t.Fatal(err)
			}
		}
		policy, cleanup, err := adapter.policyArgs()
		if err != nil {
			t.Fatal(err)
		}
		root, name := flagValue(policy, "--add-dir"), flagValue(policy, "--agent")
		definition, err := os.ReadFile(filepath.Join(root, ".agents", "agents", name+".md"))
		cleanup()
		if err != nil {
			t.Fatal(err)
		}
		stableDefinition := strings.ReplaceAll(string(definition), name, "<agent>")
		if turn == 0 {
			firstDefinition = stableDefinition
		} else if stableDefinition != firstDefinition {
			t.Fatalf("%s changed the agent definition: %s", mode, definition)
		}
		for _, rule := range []string{"inheritMcp: false", "inheritCustomizations: false", "subagent: false", "run_command, write_file, edit_file, finish"} {
			if !strings.Contains(stableDefinition, rule) {
				t.Fatalf("agent definition omitted %q", rule)
			}
		}
		if _, err := adapter.RunTurn(ctx, id, "TEXT", nil, nil); err != nil {
			t.Fatal(err)
		}
		if err := adapter.SaveSession(ctx, id, path); err != nil {
			t.Fatal(err)
		}
		args := readInvocations(t, record)[turn]
		if turn > 0 {
			assertFlag(t, args, "--conversation", "conversation-test")
		}
		if flagValue(args, "--agent") == "" {
			t.Fatal("turn omitted isolated agent")
		}
		var settings struct {
			DisableSlashCommands  bool                `json:"disableSlashCommands"`
			EnableTerminalSandbox bool                `json:"enableTerminalSandbox"`
			Permissions           map[string][]string `json:"permissions"`
		}
		if err := json.Unmarshal([]byte(flagValue(args, "--settings")), &settings); err != nil {
			t.Fatal(err)
		}
		if !settings.DisableSlashCommands || settings.EnableTerminalSandbox {
			t.Fatalf("%s settings = %+v", mode, settings)
		}
		skipApprovals := slices.Contains(args, "--dangerously-skip-permissions")
		switch mode {
		case "plan":
			if skipApprovals || !slices.Equal(settings.Permissions["allow"], []string{"read_file(*)"}) ||
				!slices.Equal(settings.Permissions["deny"], []string{"write_file(*)", "command(*)", "unsandboxed(*)", "mcp(*)", "execute_url(*)", "read_url(*)"}) {
				t.Fatalf("plan settings = %+v, skip approvals = %v", settings, skipApprovals)
			}
		case "run":
			if !skipApprovals || settings.Permissions != nil {
				t.Fatalf("run settings = %+v, skip approvals = %v", settings, skipApprovals)
			}
		}
	}
}

func TestRawArgumentsRetainOrderAndPreventPlan(t *testing.T) {
	fake, record := testAdapter(t)
	args := []string{"--log-file", "path with spaces", "--add-dir", "literal;$HOME", "--agent", ""}
	raw, err := NewForMode("run", args)
	if err != nil {
		t.Fatal(err)
	}
	fake.config.mode = "run"
	fake.config.extraArgs = raw.(*adapter).config.extraArgs
	args[1] = "changed by caller"
	ctx := t.Context()
	id, err := fake.CreateSession(ctx, "gemini-test-low", "", t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "native.json")
	for turn := range 2 {
		if turn > 0 {
			fake = newAdapter(fake.config)
			if _, err := fake.LoadSession(ctx, path, false); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := fake.RunTurn(ctx, id, "TEXT", nil, nil); err != nil {
			t.Fatal(err)
		}
		if err := fake.SaveSession(ctx, id, path); err != nil {
			t.Fatal(err)
		}
		invocation := readInvocations(t, record)[turn]
		want := []string{"--log-file", "path with spaces", "--add-dir", "literal;$HOME", "--agent", ""}
		if !slices.Equal(invocation[len(invocation)-len(want):], want) {
			t.Fatalf("native args = %#v", invocation)
		}
	}
	if _, err := NewForMode("plan", args); err == nil {
		t.Fatal("plan accepted raw arguments")
	}
	plan := fake.config
	plan.mode, plan.extraArgs = "plan", nil
	if _, err := newAdapter(plan).LoadSession(ctx, path, false); err == nil {
		t.Fatal("plan loaded checkpoint from raw run")
	}
}

func TestNativeConversationSelectorsCannotOverrideRouting(t *testing.T) {
	for _, flag := range []string{"--conversation", "--resume=someone", "-r", "--r=someone", "-conversation=someone", "--continue", "-c=true", "-continue=true"} {
		if _, err := NewForMode("run", []string{flag}); err == nil || !strings.Contains(err.Error(), "retained conversation identity") {
			t.Errorf("selector %q error = %v", flag, err)
		}
	}
	if _, err := NewForMode("run", []string{"--log-file=--continue"}); err != nil {
		t.Fatal(err)
	}
}
