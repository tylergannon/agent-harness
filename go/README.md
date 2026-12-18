# Agent Harness

Agent Harness runs Codex, Claude Code, Pi, and Google Antigravity from your
shell or a Go program. Start a session in a project directory, resume its
native conversation from another process, and get text or a schema-validated
JSON answer. The Go API also streams provider events as they arrive.

## Install

On Apple silicon, install the signed and notarized binary with Homebrew.

```sh
brew install --cask tylergannon/agent-harness/agent-harness
```

The [GitHub releases](https://github.com/tylergannon/agent-harness-go/releases)
provide `agent` for Linux (amd64 and arm64) and macOS (arm64), with SHA-256
checksums. Extract the archive for your platform and put `agent` on your
`PATH`.

With Go 1.27.2 or newer, install from the module or from a local checkout.

```sh
go install github.com/tylergannon/agent-harness-go/cmd/agent@latest
# In this checkout
go install ./cmd/agent
```

Go installs to `GOBIN`, or to `$(go env GOPATH)/bin` when `GOBIN` is unset.
Run `agent --version` and `agent --help` to check the installation.

## Run a prompt

Install and authenticate the native CLI for Codex, Claude Code, or Antigravity.
Pi runs in process and reads `DIFFUSION_API_KEY` for the built-in Diffusion
router. The working directory defaults to the directory where you start the
session.

```sh
agent --model sonnet 'Review this diff.'
agent --create-config
agent 'Summarize this project.'
agent --provider claude 'Review this diff.'
agent --explain --role df-sprint-plan/claude
```

Setup creates `~/.agent/config.json` with editable defaults, independent of
the session state directory. Rerunning setup leaves the file intact. Model
shorthands like `sonnet`, `claude-sonnet`, and `sol` use the offline catalog.
Use a versioned shorthand like `sonnet-5.5` or an exact native ID to pin a
version. The `aliases` object can pin an unversioned family to a native ID.

Fresh model precedence is the explicit model, role, provider default,
caller default, then shell default. `--provider` selects the route.
`--effort` overrides the selected role's effort. Harness-started turns
carry their own caller identity into nested invocations. External calls
with both Codex and Claude markers use the shell default.
`--explain` reports the selection and its sources as JSON without
authenticating or opening a session. Provider access is checked on the
first real turn. A fresh dispatch prints the same JSON on stderr after
`Selection: `. It describes the Harness selection before any native arguments
from `--harness-args` are applied.

```sh
agent --provider codex --model luna --workdir ./project \
  --state-dir "$HOME/agent-state" --mode plan 'Plan a change to the entry point.'
agent --state-dir "$HOME/agent-state" --resume SESSION_ID --mode run \
  --output-schema '{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"],"additionalProperties":false}' \
  'Implement the plan and summarize the result.'
agent --state-dir "$HOME/agent-state" --close SESSION_ID
```

Put flags before the quoted prompt. Use `--` before a prompt that starts with a dash.
The final text or validated JSON goes to stdout. Stderr includes the session
ID, the session and run paths, and a continuation command for POSIX shells or
PowerShell. Paste that command with your next prompt to resume.
Each invocation restores the native conversation, workspace, model and effort.
A common-mode session keeps the last confirmed mode. Pass `--mode` on resume
to change modes in the same conversation. Set `--timeout` to bound the operation (default 20
minutes). Interrupting the process requests cancellation of the native turn. The turn
owner holds the session lock through cleanup and also cancels work if the
foreground CLI disappears.

State directory precedence is **`--state-dir`, then `AGENT_STATE_DIR`, then
`~/.agent`**. A custom root is expanded to an absolute path in the printed
continuation command. The CLI keeps checkpoints and settings under
`sessions/<id>/`, and prompts, outcomes and streamed events under
`runs/<id>/`. These records can contain private workspace data. Native
providers can also keep their own history. Closing releases the native session
and retains the CLI records, including the native Pi history under its session directory. Concurrent turns and closes on a busy session
are rejected. The CLI protects local native processes through owner exit and checks Codex’s
native thread status before archiving a retained session. On Unix, after an
unconfirmed turn, a surviving native child holding the printed lock file
keeps the session busy until it exits. A successfully completed turn may
intentionally leave a background service running.
After an abrupt exit, inspect the run records before closing the session. If
the turn owner died before checkpointing its outcome or native handle, close
seals the local record and reports that native release is unconfirmed.

New sessions default to run mode with coding tools, no Agent Harness sandbox
and no interactive tool approvals. Managed provider and OS rules still apply.
Use `--mode plan` for project inspection and a plan with writes prevented.
Common `codex-app-server` and `agy` sessions keep hooks, MCP, and delegation
disabled throughout the conversation so the same session can switch to plan.

| Provider | Model selection |
| --- | --- |
| `codex` | Codex model ID. Uses direct native JSONL execution. |
| `codex-app-server` | Codex model ID. Uses the shared app-server. |
| `claude` | Claude Code model ID. |
| `pi` | Diffusion Router model ID such as `diffusion/deepseek-4.1-flash`. Set `DIFFUSION_API_KEY`. |
| `agy` | Exact model ID from `agy models`. |

Sessions created before this change retain their transport and permissions.
Previously saved `codex` sessions continue through app-server. Start a new
session to use the common modes with a legacy session's provider. The deprecated
provider-specific flags still select legacy settings on new sessions and cannot
be combined with common controls.

For a new run, `--harness-args '…'` forwards literal quoted arguments to
`codex` or `agy`. The arguments are saved for subsequent runs. Agent Harness
selects the native conversation and checks the native answer protocol. Start a
separate session without overrides for planning.

Set `--effort` when the provider accepts a separate reasoning level. When an
Antigravity model ID already includes the level, pass that exact ID by itself.

## Use a Chat Completions gateway

Choose a configured Pi router name or pass a one-off API base URL and its
credential variable. Custom gateways use an exact model ID and need only
streaming bearer-authenticated Chat Completions with standard function tools.

```sh
agent --router https://gateway.example/v1 --api-key-env TEAM_LLM_KEY \
  --model team/coder --workdir ./project 'Summarize this tree.'
```

In `~/.agent/config.json`, add a profile under `routers` with `baseURL` and
`apiKeyEnv`. Set the top-level `router` to use that profile for Pi by default.
Custom profiles can also set `contextWindow` and `maxTokens`. The defaults are
8,192 context tokens and up to 1,024 output tokens. Use HTTPS for remote
endpoints. Loopback fixtures can use HTTP. New sessions retain the selected
endpoint, model and credential variable. Resume reads the current value at
that variable. Close requires no key and makes no router request.

## Use the Go library

```sh
go get github.com/tylergannon/agent-harness-go
```

Each provider implements `harness.Adapter` and owns its native session,
cancellation, events, and result validation. Go callers choose their session
checkpoint locations. The module works independently of Gimbal.

```go
import (
    "context"
    "encoding/json"
    "errors"
    "fmt"
    "time"

    "github.com/tylergannon/agent-harness-go"
    "github.com/tylergannon/agent-harness-go/codex"
)

func ask(ctx context.Context, model, directory, prompt string) (text string, err error) {
    agent := codex.New(codex.ReadOnly)
    session, err := agent.CreateSession(ctx, model, "", directory)
    if err != nil { return "", err }
    defer func() {
        cleanup, cancel := context.WithTimeout(context.Background(), 15*time.Second)
        defer cancel()
        err = errors.Join(err, agent.Close(cleanup, session))
    }()
    result, err := agent.RunTurn(ctx, session, prompt, nil, func(e harness.Event) error {
        fmt.Println(e.Type)
        return nil
    })
    if err != nil { return "", err }
    err = json.Unmarshal(result.Output, &text)
    return text, err
}
```

Pass a JSON Schema in place of `nil` to get a validated JSON value. Use
`errors.Is(err, harness.ErrInvalidOutput)` to distinguish an invalid answer.
Cancel the turn context to interrupt work. A successful steer reports whether
it reached the active turn. Fork creates an independent conversation on providers
that support it.

| Provider | Execution permissions and lifecycle |
| --- | --- |
| `codex` | Choose `ReadOnly`, `WorkspaceWrite`, or `FullAccess`. Starts or reuses the shared daemon and reconciles interrupted connections with native history. Closing a session archives its thread. |
| `claude` | Pass a native Claude permission mode, such as `"default"` or `"acceptEdits"`. The optional `TextOnly()` disables tools. Continues a native conversation across turns and supports forking. |
| `pi` | Set `pi.Config.Tools` to a tool allowlist. An empty slice disables tools and nil selects Pi's defaults. The shell tool runs with the process's filesystem access. Forks and restores retain tool restrictions. Configure `DIFFUSION_API_KEY` or provide `Config.APIKey`. |
| `agy` | Set `agy.Permissions.Mode`, `Sandbox`, and `SkipToolApproval` independently. Resumes the native conversation and steers by interrupting and continuing. The headless CLI does not support forking. |

The [Pi provenance note](third_party/pi/README.md) records the upstream commits used for the original Go port.

## Contribute

See [AGENTS.md](AGENTS.md) for the repository map, verification commands, and
release process. The [Agent Harness skill](.agents/skills/agent-harness/SKILL.md)
shows coding agents how to run and continue sessions.
