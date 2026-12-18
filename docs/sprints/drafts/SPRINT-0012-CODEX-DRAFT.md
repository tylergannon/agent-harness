# Sprint 0012 · Native permissions for `agent`

## Outcome

From reverted `dev` (`97a4822`), make a plain prompt start unattended coding with the selected harness’s configured tools. Preserve Sprint 0010 as history. Filesystem access and tool availability follow the selected route’s native controls.

## Implementation plan

1. In CLI flags, config, and `selection.rs`, replace public mode and provider permission switches with `--access full|workspace|read-only`. Resolve flag → role → global config → `full`. Permit roles without a model and with one optional literal `tools.allow` or `tools.deny` list. Reuse model, effort, and workdir selection. Show resolved access, its source, and the requested filter in `--explain`.
2. Map all three levels to Codex exec’s `--sandbox` and app-server’s existing `Sandbox` policies with unattended approvals. Use existing full-access paths for Claude, AGY, and Pi. Filter Pi’s registered tools before exposing them to the model. Support Claude filters where native controls enforce them across the configured inventory. Reject other restricted-access or filter requests before dispatch, naming the setting and route.
3. Keep one quoted `--harness-args` string on fresh full-access Codex exec, Claude, and AGY sessions. Reuse literal argv parsing and reject conflicts with permissions, filters, or session-owned arguments. Persist resolved settings for continuation and fork. Read legacy records with their saved policy and retain existing pending-turn and confirmation behavior.

## Definition of done

Focused tests cover access precedence with a model-less role, exact native Codex argv and RPC policies, Pi empty allow and deny lists, and rejection before provider startup. Verify that plain prompts retain configured tools and continuation retains saved settings after a config edit. Run workspace formatting, strict Clippy, and locked tests. Keep Git tooling and new sandbox infrastructure outside scope.

## Owner decision

Should Claude’s existing plan preset qualify as `read-only`? It restricts tools to Read, Glob, and Grep and drops configured integrations. Recommend returning unsupported unless the owner accepts that narrower behavior.
