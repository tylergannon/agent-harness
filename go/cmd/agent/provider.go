package main

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	harness "github.com/tylergannon/agent-harness-go"
	"github.com/tylergannon/agent-harness-go/agy"
	"github.com/tylergannon/agent-harness-go/claude"
	"github.com/tylergannon/agent-harness-go/codex"
	"github.com/tylergannon/agent-harness-go/internal/codexexec"
	pitools "github.com/tylergannon/agent-harness-go/internal/pi/session"
	"github.com/tylergannon/agent-harness-go/pi"
	claudeagent "github.com/tylergannon/claude-agent-sdk-go"
)

type retainedAdapter interface {
	harness.Adapter
	SaveSession(context.Context, string, string) error
	LoadSession(context.Context, string, bool) (string, error)
	DetachSession(context.Context, string) error
}

type permissions struct {
	CodexSandbox, ClaudeMode, PiTools, AgyMode string
	ClaudeTextOnly, AgySandbox, AgySkip        bool
}

func (s session) adapter(dir, mode string) (retainedAdapter, error) {
	if err := s.validateEffort(); err != nil {
		return nil, err
	}
	p := s.Policy
	var a harness.Adapter
	var err error
	transport := s.Transport
	if transport == "" {
		transport = s.Provider
	}
	switch transport {
	case "codex-exec":
		return codexexec.New(mode == modePlan, s.HarnessArgs)
	case "codex", "codex-app-server":
		if mode != "" {
			a, err = codex.NewForMode(mode)
			break
		}
		modes := map[string]codex.Sandbox{"read-only": codex.ReadOnly, "workspace-write": codex.WorkspaceWrite, "danger-full-access": codex.FullAccess}
		mode, ok := modes[p.CodexSandbox]
		if !ok {
			return nil, fmt.Errorf("unknown Codex sandbox %q", p.CodexSandbox)
		}
		a = codex.New(mode)
	case "claude":
		if mode != "" {
			a, err = claude.NewForMode(mode)
			break
		}
		if !slices.Contains([]string{"default", "acceptEdits", "plan", "bypassPermissions", "dontAsk", "auto"}, p.ClaudeMode) {
			return nil, fmt.Errorf("unknown Claude permission mode %q", p.ClaudeMode)
		}
		var opts []claude.Option
		if p.ClaudeTextOnly {
			opts = append(opts, claude.TextOnly())
		}
		a = claude.New(claudeagent.PermissionMode(p.ClaudeMode), opts...)
	case "pi":
		if mode != "" {
			a, err = pi.NewForMode(mode, pi.Config{SessionDir: dir, Router: s.Router})
			break
		}
		var names []string
		switch p.PiTools {
		case "default":
		case "none":
			names = []string{}
		default:
			names = strings.Split(p.PiTools, ",")
			for _, name := range names {
				if !pitools.AllToolNames[pitools.ToolName(name)] {
					return nil, fmt.Errorf("unknown Pi tool %q", name)
				}
			}
		}
		a = pi.New(pi.Config{Tools: names, SessionDir: dir, Router: s.Router})
	case "agy":
		if mode != "" {
			a, err = agy.NewForMode(mode, s.HarnessArgs)
			break
		}
		if !slices.Contains([]string{"", "plan", "auto", "accept-edits"}, p.AgyMode) {
			return nil, fmt.Errorf("unknown Antigravity mode %q", p.AgyMode)
		}
		a = agy.New(agy.Permissions{Mode: p.AgyMode, Sandbox: p.AgySandbox, SkipToolApproval: p.AgySkip})
	default:
		return nil, fmt.Errorf("unknown retained provider transport %q", transport)
	}
	if err != nil {
		return nil, err
	}
	return a.(retainedAdapter), nil
}

func (s session) validateEffort() error {
	if s.Effort == "" {
		return nil
	}
	switch s.Provider {
	case "pi":
		return errors.New("Pi does not support --effort")
	case "codex", "codex-app-server":
		if !slices.Contains([]string{"none", "minimal", "low", "medium", "high", "xhigh", "max"}, s.Effort) {
			return fmt.Errorf("unsupported Codex effort %q", s.Effort)
		}
	case "claude":
		if !slices.Contains([]string{"low", "medium", "high", "xhigh", "max"}, s.Effort) {
			return fmt.Errorf("unsupported Claude effort %q", s.Effort)
		}
	case "agy":
		if !slices.Contains([]string{"low", "medium", "high", "xhigh", "max"}, s.Effort) {
			return fmt.Errorf("unsupported Antigravity effort %q", s.Effort)
		}
		// Fully qualified Antigravity IDs select their own effort.
		if i := strings.LastIndex(s.Model, "-"); s.Effort != "" && i >= 0 {
			suffix := s.Model[i+1:]
			if slices.Contains([]string{"low", "medium", "high", "xhigh", "max"}, suffix) && suffix != s.Effort {
				return fmt.Errorf("--effort %s conflicts with model %s", s.Effort, s.Model)
			}
		}
	}
	return nil
}
