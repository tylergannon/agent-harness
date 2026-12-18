package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime/debug"
	"strings"
	"syscall"
	"time"

	jsonschema "github.com/santhosh-tekuri/jsonschema/v6"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	context.AfterFunc(ctx, stop) // Restore default handling so a second signal can force exit.
	if err := runProcess(ctx); err != nil {
		reportError(err)
		os.Exit(1)
	}
}

func command(ctx context.Context, args []string, out, diag io.Writer) error {
	var opt options
	cmd := &cobra.Command{
		Use:   "agent [flags] PROMPT",
		Short: "Run Codex, Claude Code, Pi, or Google Antigravity from your shell",
		Long: `Run a prompt in a project directory and keep the native conversation for
the next invocation. Pass one quoted prompt when starting or resuming.

  agent --create-config
  agent --explain [--provider PROVIDER | --model MODEL | --role ROLE]
  agent [--provider PROVIDER] [--model MODEL | --role ROLE] [flags] PROMPT
  agent --resume SESSION [flags] PROMPT
  agent --close SESSION [--state-dir DIR] [--timeout DURATION]

Set up defaults once with --create-config, or start with --model sonnet.
Use --explain to print the selection as JSON without starting a session.
Fresh selections read ~/.agent/config.json independently of the state root.
New sessions default to run mode for
unattended coding. Use --mode plan for inspection with writes prevented.
Select codex for direct execution or codex-app-server for the shared daemon.
Resume with --resume SESSION and a new prompt. The recorded provider, model,
working directory, and effort carry over. Common-mode sessions also keep the
last confirmed mode unless you pass --mode again. Legacy sessions keep their
saved permissions.
Close with --close SESSION and no prompt. Run records remain on disk.

Put flags before the prompt. Use -- before a prompt that begins with a dash.
Set --output-schema to return schema-validated JSON instead of text.
Answers go to stdout. Session details and diagnostics go to stderr.
The state root is --state-dir, then AGENT_STATE_DIR, then ~/.agent.
Paste the continuation command from stderr to start the next turn.

Codex, Claude Code, and Antigravity need their installed, authenticated CLIs.
Pi runs in this process. Use --router and --api-key-env for other gateways.`,
		Example: `  agent --model sonnet 'Review this diff.'
  agent --explain --role df-sprint-plan/claude
  agent --provider codex --model luna --workdir ./project --mode plan 'Find the entry point.'
  agent --resume SESSION_ID --mode run 'Apply the plan.'
  agent --resume SESSION_ID --output-schema '{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"],"additionalProperties":false}' 'Summarize the result.'
  agent --close SESSION_ID`,
		Version:       version,
		SilenceUsage:  true,
		SilenceErrors: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			if len(args) == 0 && cmd.Flags().NFlag() == 0 {
				return cmd.Help()
			}
			return executeRunPrompt(cmd.Context(), cmd.Flags(), opt, args, cmd.OutOrStdout(), cmd.ErrOrStderr())
		},
	}
	f := cmd.Flags()
	f.SetInterspersed(false)
	f.StringVar(&opt.root, "state-dir", "", "State root (default AGENT_STATE_DIR, then ~/.agent)")
	f.StringVar(&opt.resume, "resume", "", "Continue an existing session by ID")
	f.StringVar(&opt.closeID, "close", "", "Release an idle session by ID and retain its history")
	f.StringVar(&opt.workdir, "workdir", ".", "Working directory for a new session")
	f.StringVar(&opt.provider, "provider", "", "Provider for a new session (codex, codex-app-server, claude, pi, or agy)")
	f.StringVar(&opt.model, "model", "", "Model alias or native ID for a new session")
	f.StringVar(&opt.router, "router", "", "Pi router profile or one-off base URL")
	f.StringVar(&opt.keyEnv, "api-key-env", "", "Environment variable for a Pi router credential")
	f.StringVar(&opt.role, "role", "", "Role in ~/.agent/config.json")
	f.BoolVar(&opt.createConfig, "create-config", false, "Create ~/.agent/config.json with editable defaults")
	f.BoolVar(&opt.explain, "explain", false, "Print the fresh model selection as JSON without dispatch")
	f.StringVar(&opt.mode, "mode", "", "Execution mode (run or plan, kept on resume)")
	f.StringVar(&opt.harnessArgs, "harness-args", "", "Quoted native arguments for a new Codex exec or Antigravity run")
	f.StringVar(&opt.effort, "effort", "", "Native reasoning effort where supported")
	f.DurationVar(&opt.timeout, "timeout", 20*time.Minute, "Time limit for the operation")
	f.StringVar(&opt.schema, "output-schema", "", "Inline JSON Schema for the answer")
	f.StringVar(&opt.policy.CodexSandbox, "codex-sandbox", "read-only", "Codex sandbox: read-only, workspace-write, or danger-full-access")
	f.StringVar(&opt.policy.ClaudeMode, "claude-permission", "default", "Claude mode: default, acceptEdits, plan, bypassPermissions, dontAsk, or auto")
	f.BoolVar(&opt.policy.ClaudeTextOnly, "claude-text-only", false, "Disable Claude tools")
	f.StringVar(&opt.policy.PiTools, "pi-tools", "none", "Pi tools: none, default, or a comma-separated allowlist")
	f.StringVar(&opt.policy.AgyMode, "agy-mode", "", "Antigravity mode: plan, auto, or accept-edits (default uses provider settings)")
	f.BoolVar(&opt.policy.AgySandbox, "agy-sandbox", false, "Enable the Antigravity sandbox")
	f.BoolVar(&opt.policy.AgySkip, "agy-skip-tool-approval", false, "Skip Antigravity tool approval")
	for _, name := range []string{"codex-sandbox", "claude-permission", "claude-text-only", "pi-tools", "agy-mode", "agy-sandbox", "agy-skip-tool-approval"} {
		_ = f.MarkHidden(name)
	}
	if cmd.Version == "" {
		cmd.Version = "(devel)"
		if info, ok := debug.ReadBuildInfo(); ok && info.Main.Version != "" {
			cmd.Version = info.Main.Version
		}
	}
	cmd.SetVersionTemplate("{{.Name}} {{.Version}}\n")
	cmd.SetOut(out)
	cmd.SetErr(diag)
	cmd.SetArgs(append([]string{}, args...))
	return cmd.ExecuteContext(ctx)
}

// Set by release builds. Go installs use the module version from build info.
var version string

func executeRunPrompt(ctx context.Context, f *pflag.FlagSet, opt options, args []string, out, diag io.Writer) error {
	opt.set = map[string]bool{}
	f.Visit(func(v *pflag.Flag) { opt.set[v.Name] = true })
	for _, n := range []string{"state-dir", "resume", "close", "provider", "model", "workdir", "role", "router", "api-key-env"} {
		if opt.set[n] && strings.TrimSpace(f.Lookup(n).Value.String()) == "" {
			return fmt.Errorf("--%s requires a value", n)
		}
	}
	if opt.createConfig {
		if len(opt.set) != 1 || len(args) != 0 {
			return errors.New("--create-config takes no other options or prompt")
		}
		return createConfig(out)
	}
	if opt.explain {
		if opt.resume != "" || opt.closeID != "" || len(args) != 0 || opt.set["output-schema"] {
			return errors.New("--explain applies to fresh selections and takes no prompt or --output-schema")
		}
		s, explanation, err := freshSelection(opt)
		if err != nil {
			return err
		}
		if _, err = s.adapter("", s.Mode); err != nil {
			return err
		}
		return json.NewEncoder(out).Encode(explanation)
	}
	if opt.resume != "" {
		for _, flag := range []string{"role", "router", "api-key-env"} {
			if opt.set[flag] {
				return fmt.Errorf("--%s applies to new sessions; resume retains the saved selection", flag)
			}
		}
	}
	if opt.closeID != "" {
		for n := range opt.set {
			if n != "close" && n != "state-dir" && n != "timeout" {
				return fmt.Errorf("--close cannot be combined with --%s", n)
			}
		}
		if len(args) != 0 {
			return errors.New("--close takes no prompt")
		}
	} else {
		if len(args) != 1 || strings.TrimSpace(args[0]) == "" {
			return errors.New("expected one nonblank PROMPT argument")
		}
		if opt.set["output-schema"] {
			document, err := jsonschema.UnmarshalJSON(strings.NewReader(opt.schema))
			if err != nil {
				return fmt.Errorf("--output-schema: %w", err)
			}
			c := jsonschema.NewCompiler()
			const url = "urn:agent:output-schema"
			if err = c.AddResource(url, document); err == nil {
				_, err = c.Compile(url)
			}
			if err != nil {
				return fmt.Errorf("--output-schema: %w", err)
			}
		}
	}
	if opt.timeout <= 0 {
		return errors.New("--timeout must be positive")
	}
	root := opt.root
	if root == "" {
		root = os.Getenv("AGENT_STATE_DIR")
	}
	opt.customRoot = root != ""
	if root == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return err
		}
		root = filepath.Join(home, ".agent")
	}
	var err error
	opt.root, err = filepath.Abs(root)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, opt.timeout)
	defer cancel()
	var prompt string
	if len(args) != 0 {
		prompt = args[0]
	}
	return operate(ctx, opt, prompt, out, diag)
}

type options struct {
	root, resume, closeID, workdir, provider, model, effort, schema string
	mode, harnessArgs, role, router, keyEnv                         string
	createConfig, explain                                           bool
	timeout                                                         time.Duration
	policy                                                          permissions
	set                                                             map[string]bool
	customRoot                                                      bool
}
