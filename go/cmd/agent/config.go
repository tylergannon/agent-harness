package main

import (
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"

	"github.com/tylergannon/agent-harness-go/pi"
	"strings"

	"github.com/tylergannon/agent-harness-go/internal/checkpoint"
	"github.com/tylergannon/agent-harness-go/modelcatalog"
)

type userConfig struct {
	Default   string                `json:"default"`
	Providers map[string]string     `json:"providers"`
	Callers   map[string]string     `json:"callers"`
	Roles     map[string]roleConfig `json:"roles"`
	Aliases   map[string]string     `json:"aliases"`
	Router    string                `json:"router"`
	Routers   map[string]pi.Router  `json:"routers"`
}

type roleConfig struct {
	Model  string `json:"model"`
	Effort string `json:"effort,omitempty"`
}

var builtInRouter = pi.Router{BaseURL: pi.DiffusionURL, APIKeyEnv: "DIFFUSION_API_KEY"}

func starterConfig() userConfig {
	return userConfig{
		Default: "sol",
		Providers: map[string]string{
			"codex": "sol", "codex-app-server": "sol", "claude": "sonnet",
			"agy": "gemini-4-neon-low", "pi": "deepseek-flash",
		},
		Callers: map[string]string{"claude": "sol", "codex": "opus"},
		Roles: map[string]roleConfig{
			"df-sprint-plan/claude": {Model: "fable"},
			"df-sprint-plan/codex":  {Model: "sol"},
		},
		Aliases: map[string]string{},
		Router:  "diffusion",
		Routers: map[string]pi.Router{"diffusion": builtInRouter},
	}
}

func configPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".agent", "config.json"), nil
}

func createConfig(out io.Writer) error {
	path, err := configPath()
	if err != nil {
		return err
	}
	if _, err = os.Lstat(path); err == nil {
		_, err = fmt.Fprintf(out, "Config already exists at %s\n", path)
		return err
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err = os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	cfg := starterConfig()
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".config-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(append(data, '\n'))
	if err == nil {
		err = f.Sync()
	}
	if err = errors.Join(err, f.Close()); err != nil {
		return err
	}
	// Publish a complete file in one operation. Link cannot replace a file
	// published by another initializer or a user editing this directory.
	if err = os.Link(f.Name(), path); errors.Is(err, os.ErrExist) {
		_, err = fmt.Fprintf(out, "Config already exists at %s\n", path)
		return err
	} else if err != nil {
		return err
	}
	if err = checkpoint.SyncDir(filepath.Dir(path)); err != nil {
		return err
	}
	_, err = fmt.Fprintf(out, "Created %s\nShell default: sol. Configured defaults for Codex, Claude, Antigravity, and Pi. Planner roles: fable and sol. Pi router: diffusion.\n", path)
	return err
}

func readUserConfig() (userConfig, error) {
	var cfg userConfig
	path, err := configPath()
	if err != nil {
		return cfg, err
	}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return cfg, nil
	}
	if err != nil {
		return cfg, err
	}
	if err = jsonv2.Unmarshal(data, &cfg, jsonv2.RejectUnknownMembers(true)); err == nil {
		if strings.TrimSpace(string(data)) == "null" {
			err = errors.New("expected a configuration object")
		} else {
			err = cfg.validate()
		}
	}
	if err != nil {
		return cfg, fmt.Errorf("%s: %w", path, err)
	}
	return cfg, nil
}

func validProvider(provider string) bool {
	return slices.Contains([]string{"codex", "codex-app-server", "claude", "agy", "pi"}, provider)
}

func (c userConfig) validate() error {
	for name, target := range c.Aliases {
		field := fmt.Sprintf("aliases[%q]", name)
		m, ok := modelcatalog.Family(name, "")
		if !ok {
			return fmt.Errorf("%s must name an unversioned built-in family", field)
		}
		if _, isAlias := modelcatalog.Alias(target); isAlias || modelcatalog.NativeProvider(target) != m.Provider {
			return fmt.Errorf("%s must pin a native %s model ID", field, m.Provider)
		}
		if err := validateName(field, target); err != nil {
			return err
		}
	}
	for provider, name := range c.Providers {
		if !validProvider(provider) {
			return fmt.Errorf("providers[%q] is not a supported provider", provider)
		}
		if err := validateName(fmt.Sprintf("providers[%q]", provider), name); err != nil {
			return err
		}
	}
	for caller, name := range c.Callers {
		if caller != "claude" && caller != "codex" {
			return fmt.Errorf("callers[%q] is not a supported caller", caller)
		}
		if err := validateName(fmt.Sprintf("callers[%q]", caller), name); err != nil {
			return err
		}
	}
	for name, role := range c.Roles {
		if err := validateName("role name", name); err != nil {
			return err
		}
		if err := validateName(fmt.Sprintf("roles[%q].model", name), role.Model); err != nil {
			return err
		}
		if err := validateName(fmt.Sprintf("roles[%q].effort", name), role.Effort); role.Effort != "" && err != nil {
			return err
		}
	}
	if c.Default != "" {
		if err := validateName("default", c.Default); err != nil {
			return err
		}
	}
	for name, router := range c.Routers {
		field := fmt.Sprintf("routers[%q]", name)
		if err := validateName("router name", name); err != nil {
			return err
		}
		if err := router.Validate(); err != nil {
			return fmt.Errorf("%s.%w", field, err)
		}
	}
	if c.Router != "" && c.Router != "diffusion" {
		if _, ok := c.Routers[c.Router]; !ok {
			return fmt.Errorf("router %q has no entry in routers", c.Router)
		}
	}
	return nil
}

func validateName(field, name string) error {
	if name == "" || strings.ContainsAny(name, " \t\r\n\x00") {
		return fmt.Errorf("%s must be nonblank and contain no whitespace", field)
	}
	return nil
}
