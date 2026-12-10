# Sprint 0011 merge notes

## Planning lanes

All three authors used `agent` v0.5.0 from the proposal checkout, first for a live preflight, then for an independent draft and a fresh critique of the other two full drafts. The user requested Fable 5.2, Astra 6.2 and Gemini. Astra superseded the configured Sol default. Gemini used the proposal's explicit Carbon High route because this installation has no default AGY model. The originating chat synthesized the plan.

| Lane | Draft | Peer critique |
| --- | --- | --- |
| Claude Fable 5.2 | [Draft](SPRINT-0011-CLAUDE-DRAFT.md) · `run_0b4c43346f24e00cd995e9b91a752628` | [Codex and Gemini](SPRINT-0011-CLAUDE-CRITIQUE.md) · `run_025b39faac4f1b73f476b10b4c494c15` |
| Codex Astra 6.2 | [Draft](SPRINT-0011-CODEX-DRAFT.md) · `run_68f7d6e885b3bae525033b8321f3f41a` | [Claude and Gemini](SPRINT-0011-CODEX-CRITIQUE.md) · `run_89714c547d3ef26159c046c85c747bf3` |
| Gemini 4 Carbon High | [Draft](SPRINT-0011-GEMINI-DRAFT.md) · `run_a38b36f484089f3145194be91838e991` | [Claude and Codex](SPRINT-0011-GEMINI-CRITIQUE.md) · `run_6903e93d618fad9d0c20568c44bc19e4` |

## Synthesis

- Fable put a typed schema through the real turn path early, gave the caller a file it can inspect, and proposed comparing actual plans under opposing answers. Its heading requirements would reject legitimate historical Markdown. Preserve original draft bodies and check authorship and nonblank content at intake.
- Astra gave the shortest flow from saved inputs to an approved file and tied acceptance to an observable stakeholder decision. Adopt its child-scope ordering, explicit destination and same-filesystem staging. The plan adds a named offline fixture and specifies how a turn releases its session.
- Gemini found that the existing CLI worker consumes stdin to observe cancellation. The new planner must own its caller stream. Gemini also identified where to inspect submitted prompts and how to exercise the real session pipeline locally. A copy directly to the destination would expose a partial file on error, so publication uses a no-overwrite operation on complete bytes.
- The reviewers independently distinguished prompt isolation from filesystem access. Scope controls what text goes into a prompt. The replay can supply a scratch copy of the relevant project sources while leaving the historical plan, fixture archive and run store elsewhere. Recorded prompts and observed reads support the proof without making a provider sandbox claim.
- Keep the first critic turn useful. The planning skill preflighted its three requested routes. In the future prototype the first structured review doubles as its live route check. Fresh original drafting, exact-heading validation, a generic parallel executor and dedicated workflow state events do not buy anything for this demonstration.

## Stakeholder direction

Scope is part of the implementation target. Its peer-critique use is sufficient reason to build it. The current task is planning only. The source proposal and existing harness provide the evidence for this sprint without additional cache research. Sprint 0010 already exists on another checkout, so the new plan takes 0011.

The planning interview asked which entry point should ship first and which critic routes must qualify live. The written plan proposes a Cargo example and Claude/Codex live qualification, with optional Gemini. These are review defaults pending the stakeholder’s reply. For proof of answer steering, repeat just synthesis with an alternate answer and the same review evidence. This avoids paying for a second round of critique and makes the comparison more informative.
