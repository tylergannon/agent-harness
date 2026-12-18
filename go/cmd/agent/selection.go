package main

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/tylergannon/agent-harness-go/modelcatalog"
	"github.com/tylergannon/agent-harness-go/pi"
)

type explanation struct {
	Provider     string     `json:"provider"`
	Transport    string     `json:"transport"`
	Model        string     `json:"model"`
	Effort       string     `json:"effort"`
	Source       string     `json:"source"`
	EffortSource string     `json:"effortSource,omitempty"`
	Role         string     `json:"role,omitempty"`
	Caller       string     `json:"caller,omitempty"`
	Mode         string     `json:"mode,omitempty"`
	Router       *pi.Router `json:"router,omitempty"`
}

func detectCaller(getenv func(string) string) string {
	switch caller := getenv("AGENT_CALLER"); caller {
	case "claude", "codex", "agy", "pi", "shell":
		return caller
	}
	claude := getenv("CLAUDECODE") != "" || getenv("CLAUDE_CODE_SESSION_ID") != ""
	codex := getenv("CODEX_THREAD_ID") != ""
	switch {
	case claude && codex:
		return "conflicting-markers"
	case claude:
		return "claude"
	case codex:
		return "codex"
	default:
		return "shell"
	}
}

func freshSelection(o options) (session, explanation, error) {
	cfg, err := readUserConfig()
	if err != nil {
		return session{}, explanation{}, err
	}
	return resolveSelection(o, cfg, detectCaller(os.Getenv))
}

func resolveSelection(o options, cfg userConfig, caller string) (session, explanation, error) {
	var s session
	e := explanation{Role: o.role, Caller: caller}
	provider, name := o.provider, o.model
	if o.provider != "" && !validProvider(provider) {
		return s, e, fmt.Errorf("choose --provider codex, codex-app-server, claude, pi or agy (got %q)", provider)
	}
	if o.router != "" {
		if provider != "" && provider != "pi" {
			return s, e, fmt.Errorf("--router selects pi, conflicting with --provider %s", provider)
		}
		provider = "pi"
	}
	var role roleConfig
	if o.role != "" {
		var ok bool
		role, ok = cfg.Roles[o.role]
		if !ok {
			return s, e, configSettingError("roles", o.role)
		}
	}
	switch {
	case name != "":
		e.Source = "--model"
	case role.Model != "":
		name, e.Source = role.Model, fmt.Sprintf("roles[%q].model", o.role)
	case provider != "":
		name, e.Source = cfg.Providers[provider], fmt.Sprintf("providers[%q]", provider)
		if name == "" {
			return s, e, configSettingError("providers", provider)
		}
	case cfg.Callers[caller] != "":
		name, e.Source = cfg.Callers[caller], fmt.Sprintf("callers[%q]", caller)
	case cfg.Default != "":
		name, e.Source = cfg.Default, "default"
	default:
		return s, e, errors.New("no configured default model; run agent --create-config and set default, or pass --model")
	}

	var router *pi.Router
	if provider == "pi" {
		selected, err := cfg.selectRouter(o)
		if err != nil {
			return s, e, err
		}
		router = &selected
	}
	m := modelcatalog.Model{Provider: provider, ID: name}
	if router != nil && !router.IsDiffusion() {
		if err := validateName(e.Source, name); err != nil {
			return s, e, selectionError(e.Source, err)
		}
	} else {
		var err error
		m, err = modelcatalog.Resolve(name, provider, cfg.Aliases)
		if err != nil {
			return s, e, selectionError(e.Source, err)
		}
	}
	if router == nil && m.Provider == "pi" {
		selected, err := cfg.selectRouter(o)
		if err != nil {
			return s, e, err
		}
		router = &selected
		// A configured custom Pi router takes exact IDs, even when a
		// shorthand supplied the route.
		if !router.IsDiffusion() {
			m.ID = name
		}
	}
	if router == nil && o.keyEnv != "" {
		return s, e, errors.New("--api-key-env requires a Pi router")
	}
	e.Effort = o.effort
	if o.set["effort"] {
		e.EffortSource = "--effort"
	} else if role.Effort != "" {
		e.Effort, e.EffortSource = role.Effort, fmt.Sprintf("roles[%q].effort", o.role)
	}
	s = session{Provider: m.Provider, Model: m.ID, Effort: e.Effort, Policy: o.policy, Router: router}
	if err := s.configureFresh(o); err != nil {
		return s, e, err
	}
	if err := s.validateEffort(); err != nil {
		return s, e, selectionError(e.EffortSource, err)
	}
	e.Provider, e.Transport, e.Model, e.Mode, e.Router = s.Provider, s.Transport, s.Model, s.Mode, s.Router
	return s, e, nil
}

func selectionError(field string, err error) error {
	if field == "" || strings.HasPrefix(field, "--") {
		return err
	}
	path, _ := configPath()
	return fmt.Errorf("%s: %s: %w", path, field, err)
}

func configSettingError(field, key string) error {
	path, _ := configPath()
	return fmt.Errorf("%s: missing %s[%q]; run agent --create-config if the file is missing, or set the entry", path, field, key)
}

func (c userConfig) selectRouter(o options) (pi.Router, error) {
	name := o.router
	if name == "" {
		name = c.Router
	}
	if name == "" {
		name = "diffusion"
	}
	var selected pi.Router
	if strings.Contains(name, "://") {
		if o.keyEnv == "" {
			return selected, errors.New("--router URL requires --api-key-env")
		}
		selected.BaseURL = name
	} else if configured, ok := c.Routers[name]; ok {
		selected = configured
	} else if name == "diffusion" {
		selected = builtInRouter
	} else {
		return selected, configSettingError("routers", name)
	}
	if o.keyEnv != "" {
		selected.APIKeyEnv = o.keyEnv
	}
	selected.BaseURL = strings.TrimRight(selected.BaseURL, "/")
	if err := selected.Validate(); err != nil {
		return pi.Router{}, fmt.Errorf("router selection: %w", err)
	}
	return selected, nil
}
