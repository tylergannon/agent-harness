# Codex reviews both peers

## Claude Fable 5.2

**Keep the interview briefing.** `Interview { briefing, questions }` gives the caller the competing proposals and the reason for asking. My draft sent back isolated questions. I would put the briefing in the first actual question, allow zero questions if the seed settles the choices, and keep stdout exclusively for requests to the caller. Claude also shows the prompt text, role resolution and fresh-turn boundary clearly.

**Change the approval path.** In the final loop `jev::choice` can classify arbitrary prose as “approves as written” and trigger publication. “Approve only if the migration step is removed” is a decisive counterexample. Accept an explicit affirmative token from the caller. Show the candidate from a temporary directory and publish that candidate after approval. Writing to the final path and then deleting it on rejection would also leave an apparent sprint if the process died while waiting for a reply.

**Own the filesystem conventions in the command.** The proposed `ledger()` shells out to the skill the subcommand is replacing. Put the small ledger operation beside the sprint renderer or call an independently shipped ledger tool. `ensure!(m.sprint_md.contains(s))` can pass on a heading mentioned in prose. A conventional Rust renderer can supply the fixed headings once. For first-use planning, ask for the local index path before concluding the project has none.

## Gemini 4 Carbon High

**Keep the return value and the chapter candidate set.** `PlanResult` tells a Rust caller which plan was produced. The CLI can announce its path on stderr. `select_chapter` uses ordinary lookup for an explicit chapter and gives Jev a closed set including NONE. That is a better use of Jev than guessing what a human approved. I would pass candidate IDs and summaries to the editor during orientation when Jev abstains, and verify any selected ID against the active ledger.

**Keep writes out of the review loop.** `publish_gated` copies text the program already has through temp files into the checkout. The replies can stay in a map by lane until final publication. In `write_merged`, the final sprint becomes visible before the caller approves. A declined sprint can subsequently be found by a normal ledger scan. Show the exact candidate at a temporary path and only install it under the sprint name after an explicit yes.

**Use data for the checks Rust can really perform.** The critique gate permits one mention of each peer and one shared pair of headings. It also zips independent lane and output lists, so a missing final result could disappear. Have each fresh critic return a record per target and check exact target coverage including duplicates. Preserve substantive judgment in the actual text. In `ask`, check the byte count and end the run on EOF; otherwise an unknown index can get recorded as absent when the caller disconnects.

## Changes to my draft

I would show a usable interview briefing, return the path to the accepted sprint, probe the editor too when it resolves to a distinct route, and show more of the command-local publishing and research behavior. I would keep Jev confined to selecting evidence and keep the model's suggested chapter separate from the authoritative set of chapter IDs.
