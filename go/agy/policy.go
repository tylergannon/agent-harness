package agy

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/tylergannon/agent-harness-go"
)

// NewForMode applies the common run or plan policy to each native turn.
// Native arguments are supported on run sessions with a fixed policy.
func NewForMode(mode string, args []string) (harness.Adapter, error) {
	switch mode {
	case "run":
	case "plan":
		if len(args) > 0 {
			return nil, fmt.Errorf("agy: plan mode cannot use native arguments")
		}
	default:
		return nil, fmt.Errorf("agy: unsupported mode %q", mode)
	}
	for _, arg := range args {
		name, _, _ := strings.Cut(arg, "=")
		// The native flag parser accepts both one and two leading dashes.
		// Its conversation selectors can override --new-project or resume
		// a different ID before any stream event arrives.
		if rest, ok := strings.CutPrefix(name, "-"); ok {
			switch strings.TrimPrefix(rest, "-") {
			case "conversation", "resume", "r", "continue", "c":
				return nil, fmt.Errorf("agy: native argument %s overrides the retained conversation identity; use agent --resume", name)
			}
		}
	}
	return newAdapter(config{binary: "agy", mode: mode, extraArgs: slices.Clone(args)}), nil
}

func (a *adapter) policyArgs() ([]string, func(), error) {
	if a.config.mode == "" {
		return nil, func() {}, nil
	}
	settings := map[string]any{
		"agentMode":               "",
		"enableTerminalSandbox":   false,
		"allowNonWorkspaceAccess": true,
		"disableSlashCommands":    true,
	}
	if a.config.mode == "plan" {
		settings["toolPermission"] = "request-review"
		settings["permissions"] = map[string][]string{
			"allow": {"read_file(*)"},
			"deny":  {"write_file(*)", "command(*)", "unsandboxed(*)", "mcp(*)", "execute_url(*)", "read_url(*)"},
		}
	}
	data, err := json.Marshal(settings)
	if err != nil {
		return nil, nil, err
	}
	args := []string{"--settings", string(data)}
	if a.config.mode == "run" {
		args = append(args, "--dangerously-skip-permissions")
	}
	if len(a.config.extraArgs) > 0 {
		return args, func() {}, nil
	}

	// Antigravity persists the main agent's tool inventory at conversation
	// creation. Use the same coding inventory for both modes, and deny its
	// mutation paths through session settings each time plan runs. The finish
	// tool is required for --json-schema results on fresh and resumed turns.
	root, err := os.MkdirTemp("", "agent-harness-agy-")
	if err != nil {
		return nil, nil, err
	}
	cleanup := func() { _ = os.RemoveAll(root) }
	name := filepath.Base(root)
	dir := filepath.Join(root, ".agents", "agents")
	if err = os.MkdirAll(dir, 0700); err == nil {
		err = os.WriteFile(filepath.Join(dir, name+".md"), []byte(fmt.Sprintf(`---
name: %s
description: Work on the project and report the outcome
mainAgent: true
subagent: false
tools: [read_file, list_dir, find_by_name, grep_search, run_command, write_file, edit_file, finish]
inheritMcp: false
inheritCustomizations: false
---
Work on the user's request and report your answer in the final response.
`, name)), 0600)
	}
	if err != nil {
		cleanup()
		return nil, nil, err
	}
	return append(args, "--add-dir", root, "--agent", name), cleanup, nil
}
