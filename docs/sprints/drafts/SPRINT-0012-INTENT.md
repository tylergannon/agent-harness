# Sprint 0012 intent · Native permissions for agent

The owner requested a new sprint for the CLI described in [issue 6](https://github.com/tylergannon/agent-harness/issues/6) and corrected the boundary in [Execute Sprint 10](codex://threads/01a26156-e00c-7a72-8ab9-ef593b0fcd2c). Choosing permissions and using the provider's available tools was the request. Git access without a shell was a planner invention. Preserve Sprint 10 as a historical lesson.

## Pyramid index

- L0 · Translate common CLI choices into existing harness controls.
- L1 · Plain prompts start ordinary unattended coding. Config and roles choose filesystem access and may narrow tools. Unsupported requests get an error before dispatch.
- L2 · The scope below and the existing Rust selection and adapter code define the work.

## Scope and orientation

- Implementation starts from reset dev (308021f at publication). Sprint 9 completed Pi workspace prompts. Sprint 10's implementation and 1,333-line Git module were reverted. The reset also restored Sprint 11 to planned. Sprint 12 has no dependency on it. Chapter 1 is done.
- A plain prompt uses the selected harness's configured tools. Replace public mode and provider-specific permission flags with full (default), workspace and read-only access. Resolve explicit flag, role, global config, then default. A role may omit model and optionally allow or deny native tool names. Keep the existing model, effort and directory choices. Use the reviewed single native argument string. Continue using existing session behavior. The historical design describes these choices in ephemeral/issue-6-cli-design.md. Its Git guarantee is superseded.
- Work in existing CLI, config/selection, adapters and retained session fields as needed. Use a native control or existing embedded Pi registry directly. When an explicitly requested setting cannot be honored, identify that setting and route before dispatch. Preserve useful configured tools permitted by the provider. Access does not promise any particular command or research tool.
- Acceptance should use a few short tests of the CLI settings and existing checks. An example task does not create an obligation to supply a missing tool. No gateway Git, substitute shell, sandbox project, new workflow, provider capability framework or proof infrastructure.

## Planning inputs

Claude Fable 5.2 and GPT-6.2 Sol via agent. Use docs/SEMANTIC-INDEX.md. Cache root /Users/tyler/Projects/agent-harness-token-cache, index semantic-index/README.md. Follow routes/compare/topics.md to sources/agent-harness/cli-config-model-routing.md. The pinned Go selection.go (ba037125, lines 53–84) looks up the role then selects explicit model, role model or provider default. Reuse existing Rust selection. Decide which concrete native mappings are small enough to require and which requests should return unsupported.
