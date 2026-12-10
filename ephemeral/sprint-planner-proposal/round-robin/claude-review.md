## Codex

**Adopt:** the typed critique gate, `notes.require_exact_authors(drafts.authors_except(critic))`. It proves each critic covered exactly its peers, where my `nonblank` only proves the reply had bytes. I would also take `--intent-file` as an alternative to an argv seed, and the idea that approval precedes publication.

**Most material flaw:** the deterministic boundary is asserted rather than shown. `project.preview(&seed, &intent, &drafts, &reviews, &answers, &merge)` and `project.publish(preview)` hide numbering, templates, section checks, artifact writes and the ledger, which is most of what a compiled skill fixes in place. The comment calls them "ordinary command-local Rust", but a reader deciding what the library should enable cannot see where a file lands or what stdout ends with.

Smaller issues:
- `on_each_lane` hand-rolls scoped threads in the command, though every fan-out workflow will need the same thing. It belongs in the harness.
- The worker closures call `ctx.run_prompt` on a `mut ctx` that is later mutated with `ctx.set(...)?`, so isolation rests on unstated borrow semantics.
- The approval path is brittle: `other => bail!` kills a whole multi-model run on "sure", and "no" exits 0 with no revision route.
- The interview has no 2–4 bound.

**Edit:** inline `preview` as about ten visible lines (compute `NNN`, render, check headings, write the candidate), make declining exit non-zero, and re-ask once on an unrecognised reply.

**Test:** have the Codex lane omit one peer in a three-lane run and confirm nothing is published.

## Gemini

**Adopt:** the heading predicate passed to `publish_gated` for drafts, which is a real proof-of-substance check before files are written. Also the deterministic-first ladder in `select_chapter`: explicit flag, then literal ID in the seed, then `jev::choice` over a closed list with "NONE". That is a better-bounded Jev use than my approval classifier, though I would keep mine as well.

**Most material flaw:** `publish_gated` stages strings that are already in memory into a `tempfile::tempdir()` and then copies them. The skill staged files because shell redirection needed them. Here the gate is the `ensure!` and the tempdir adds nothing, so those lines should go.

Other issues:
- `eprintln!("{}", prep.briefing)` sends the content the caller needs to answer the questions to the progress channel. It should go to stdout.
- `write_merged` runs before approval, and rejection leaves `SPRINT-NNN.md` on disk, so the next run takes `NNN+1`. "Ledgers untouched" is not enough.
- `harness.preflight(&lanes)` hides the one prompt that matters, and the `Lane` enum hard-codes providers into the library.
- `PlanResult` is returned but never printed, so the caller gets no final line.
- `.take(4)` silently truncates the question list.
- The critique gate `md.contains(p.name())` is satisfied by any passing mention of the peer.

**Edit:** drop the tempdir, print the briefing and a final `approved <path>` line to stdout, and remove the sprint doc on rejection.

**Test:** reject at the prompt, rerun, and assert the sprint number is unchanged.

## Changes to my own program

- Replace free-Markdown critiques with a typed `Vec<PeerReview { author, keep, fix }>`, checked for the exact peer set and non-empty `fix`, then rendered to Markdown by the command.
- Apply my `SECTIONS`-style heading check to drafts, not only to the merged document.
- Add the deterministic chapter ladder ahead of orientation, and validate any model-returned chapter ID against the ledger instead of trusting `Orientation.chapter`.
- Write the candidate as `drafts/SPRINT-NNN-CANDIDATE.md` and move it to `SPRINT-NNN.md` only on approval. This removes both of my `remove_file` cleanups and the risk of burning a sprint number.
- Accept `--seed-file`.
- Restore a single semantic-index question on the first sprint. Writing "Not configured" silently dropped something the skill does.

I would keep three things neither peer has: the bounded revise loop, harness-owned `all`, and the visible preflight prompt.
