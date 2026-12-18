package codex

import (
	"context"
	"encoding/json"
	"fmt"

	harness "github.com/tylergannon/agent-harness-go"
)

// NewForMode selects the CLI coding policy and keeps the native tool inventory
// stable when a retained thread switches between run and plan.
func NewForMode(mode string) (harness.Adapter, error) {
	switch mode {
	case "run", "plan":
		sandbox := FullAccess
		if mode == "plan" {
			sandbox = ReadOnly
		}
		a := New(sandbox).(*adapter)
		a.mode = mode
		return a, nil
	default:
		return nil, fmt.Errorf("codex: invalid execution mode %q", mode)
	}
}

// Keep the native tool inventory stable across run/plan transitions. The
// daemon can keep the thread loaded between clients, so applying a new config
// only when resuming would leave the old tools usable in plan mode.
func (a *adapter) setCodingConfig(ctx context.Context, conn *connection, params map[string]any) error {
	if a.mode == "" {
		return nil
	}
	config := map[string]any{
		"agents.enabled":                        false,
		"features.hooks":                        false,
		"features.apps":                         false,
		"features.plugins":                      false,
		"features.browser_use":                  false,
		"features.browser_use_external":         false,
		"features.in_app_browser":               false,
		"features.image_generation":             false,
		"features.multi_agent":                  false,
		"features.multi_agent_v2":               false,
		"features.shell_tool":                   true,
		"features.skill_mcp_dependency_install": false,
		"web_search":                            "disabled",
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	data, err := conn.call(ctx, "config/read", map[string]any{"cwd": params["cwd"]})
	if err != nil {
		return fmt.Errorf("codex: read coding configuration: %w", err)
	}
	var effective struct {
		Config struct {
			MCPServers map[string]json.RawMessage `json:"mcp_servers"`
			Plugins    map[string]json.RawMessage `json:"plugins"`
		} `json:"config"`
	}
	if err := json.Unmarshal(data, &effective); err != nil {
		return fmt.Errorf("codex: decode coding configuration: %w", err)
	}
	servers := make(map[string]any, len(effective.Config.MCPServers))
	for server := range effective.Config.MCPServers {
		// Configuration validation requires a transport even when disabled.
		// The placeholder avoids copying configured commands or credentials.
		servers[server] = map[string]any{"command": "false", "enabled": false}
	}
	config["mcp_servers"] = servers
	plugins := make(map[string]any, len(effective.Config.Plugins))
	for plugin := range effective.Config.Plugins {
		plugins[plugin] = map[string]any{"enabled": false}
	}
	config["plugins"] = plugins
	params["config"] = config
	return nil
}
