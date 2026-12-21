# Sprint 0022 merge notes

## Planning lanes

I used the Zig build on Bob at dev `2ac2d81` (SHA-256 `15c4d018f555636b73b13dc01f92ff8ac9d7883c07a70f5f5c90db793fc084eb`) for the successful planning runs. Gemini was disabled.

| Model | Preflight | Draft | Review of the other draft |
| --- | --- | --- | --- |
| Claude Fable 5.2 | `644884a8` | [035b57f4](SPRINT-0022-CLAUDE-DRAFT.md) | [642dcf2b](SPRINT-0022-CLAUDE-CRITIQUE.md) |
| Codex Astra 6.3 | `947cfc6a` | [6bcf24fe](SPRINT-0022-CODEX-DRAFT.md) | [8fc77512](SPRINT-0022-CODEX-CRITIQUE.md) |

Direct provider preflights preceded the user's routing clarification. Automatic review refused to share repository material with the planning models. I restarted through the Zig CLI, using separate empty working directories. Each model answered a hypothetical design question about convenient model selection, configuration and offline explanation in a new Zig CLI. Each then received only the other generic proposal for review. They returned text and I saved the Markdown locally. I inspected the sources and ran the [comparisons](SPRINT-0022-INTENT.md#observations-on-bob) myself. Neither draft represents a review of this repository.

All six Zig turns finished. Both harness sessions closed. The Codex close reported unconfirmed archival. The three Codex results were already recorded with no pending work.

## Claude draft strengths

Fable proposed making the resolver take explicit inputs and rendering its decision without contacting a provider. Its strongest demonstration changes configuration between turns and checks whether the old conversation stays put.

## Codex draft strengths

Astra separated local selection from remote availability and saved the canonical ID rather than an alias. It called for checking the local prediction against a live provider.

## Consensus themes

Both drafts use a single resolver for preview and execution. Both reviews questioned silent changes to a continued conversation. They favored early trials across two providers and independent evidence of which model answered.

## Valid critiques accepted

- Fable identified the gap in a one-provider demonstration. Use real Claude Code and Codex exec early.
- Astra identified the risk of inherited settings changing a saved conversation. Preserve the accepted [session contract](../../zig-resume.md) even when caller markers, pins and defaults change.
- Compare provider metadata and actual work with the preview. A model's self-description cannot prove its identity.

## Critiques rejected

- Project files, TOML, ZON, model environment overrides, config editing commands, new defaults flags and model listing would compete with the existing shared JSON contract. The user needs the same home file to work.
- Do not switch a saved conversation temporarily, repin it or fork it across providers. A different identity requires a new session. Claude fork keeps its existing meaning.
- A list of every losing candidate and file position would expand the public contract beyond the observed need. Report the winning settings and any applied pin.
- The hypothetical timelines, alternate executable names and example models do not define this sprint. Retain the current CLI and use the requested models.

## Interview refinements applied

The user explicitly requires the Zig build for every agent communication, including when skill commands differ. The project instructions now say so. The conversation also asked what `--explain` does. The plan starts with a concrete preview and the matching task.

The user approved the plan and both [compatibility decisions](../SPRINT-0022.md#compatibility-with-go-and-rust). Match Go and Rust when fresh selection has no model and restrict aliases to built-in family pins. The manual demonstration covers both refusals and the move from a custom alias to a role.

## Final decisions

Use the [observed selection order](SPRINT-0022-INTENT.md#observations-on-bob), [chapter access policy](../../chapters/CHAPTER-0002-headless-zig-harness.md#configuration-and-cli) and existing Zig session boundaries. Keep all extra providers, live steering, native argument forwarding and tool filter implementation separate. Reject an active filter the CLI cannot honor.
