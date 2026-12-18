# Sprint 0010 peer critique (Claude lane)

I worked only from the four supplied documents and did not inspect code, so feasibility claims about adapters are untested.

## Codex draft

**Strongest choices**
- It proves a vertical slice early: Codex exec through the built binary before the other adapters.
- Its failure handling is the most precise. It journals the attempted pair before native execution, promotes only on confirmed continuation, and blocks new prompts while policy is uncertain.
- A harness-captured Git snapshot gives Claude, AGY and Pi review without a shell, which makes five-route review reachable.
- App-server search stays off until attach and recovery are qualified.

**Holes**
- A snapshot is static prompt context. The design says the agent "can obtain" diff, status and log; the draft never specifies refresh on resume or truncation behaviour (it lists truncation as an open question).
- No single policy module is named. "Share route validation" in `selection.rs` invites the duplication the intent warns against.
- The "unsupported or awaiting proof" column cannot drive `--explain`, which needs a static answer per combination.
- Step 2 bundles session persistence with the first slice, and there is no ownership table.
- AGY edit denial and Claude's restricted search are assumed, not sequenced as go/no-go gates.
- Keeping old checkpoints readable is unneeded work given zero callers.

## Gemini draft

**Strongest choices**
- One `policy.rs` with `qualify` shared by explain, sessions and adapters.
- An explicit capability matrix, named record fields, `Option<bool>` decoding and exact lint/test gates.
- A hardened, shell-free Git invocation for Pi.

**Holes**
- Claude and AGY are unsupported for read-only, which contradicts the design-circle decision and leaves the reviewer role on three routes.
- Claude search is allowed only under `full`, so the design's flagship reviewer-with-search example runs nowhere except Codex.
- Effect proof comes last, after sessions and all adapters, so native surprises arrive late.
- `git_read` takes model-supplied options behind a deny-list; textconv and config-driven helpers remain exposed.
- It treats blocked `git add` as a requirement; the design says to disclose it.
- The file begins with a stray `{}`.

## Recommended merge

**Structure and order.** Take Gemini's `policy.rs`, matrix and record fields, sequenced Codex's way: policy and config, then the exec vertical slice, sessions, remaining adapters, and argv last.

**Git review on five routes.** Build one harness-owned reader with fixed argv and no model-chosen flags, using Gemini's hardening plus `--no-ext-diff --no-textconv`.
- **Codex exec and app-server:** native read-only sandbox.
- **Pi:** the reader exposed as an in-process tool with enumerated operations.
- **Claude and AGY:** the reader's bounded snapshot, regenerated on every turn including resume and fork, with truncation stated.
- **Explain:** reports `gitReview: live | snapshot`.
- **Fallback:** a route ships read-only only after a denied-write canary passes; otherwise it fails pre-dispatch.

**Live search.** Make Codex exec with `read-only` plus `webSearch: true` the release gate. Proof is an observed native search event plus source URLs, fresh and after a `--web-search=false` resume. Claude restricted `WebSearch` is a stretch goal, enabled only on the same evidence. App-server, AGY and Pi reject with identical explain and dispatch errors.
