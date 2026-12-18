# Agent CLI sprint planning

- correction: The user specified ChatGPT subagents and `agent` as the launcher for Claude and Gemini. Resolve the same sprint model roles before preflight.
- friction: The Go-installed `agent` earlier on `PATH` lacks `--version`. The released Homebrew binary at `/opt/homebrew/bin/agent` identifies as v0.2.1. The expired interactive Claude login was recovered with the existing unattended credential used during release checks.
- skill_issue: df-sprint-plan source=installed severity=design. The Gemini default omits the model flag with direct `agy` invocation, whereas the requested `agent` CLI requires an explicit native model ID. This run pins the Antigravity catalog's Gemini 4 Neon High.
- decision: Agent Harness's Mission Control Sources endpoint and the primary checkout's local pointer identify the same token-cache directory. The available index is upstream Pi prior art and should guide retrieval without substituting for the current Go implementation.
- friction: Gemini's exploratory tool-enabled draft hit the turn deadline. For the retry, supply a compact source packet and request Markdown on stdout. This preserves the planning lane and avoids repeating source exploration.
- decision: Keep provider parity in this sprint and prove direct Codex first. Native arguments pass through in run subject to wrapper-owned controls. Plan uses enforced inspection and declines sessions carrying custom native arguments.
- correction: The user wants the normal Agent Harness workflow to stay small. Limit advanced arguments to direct subprocess argv. For custom Codex arguments use the exec route. Omit Pi option translation, app-server config forwarding, and native flag registries.
