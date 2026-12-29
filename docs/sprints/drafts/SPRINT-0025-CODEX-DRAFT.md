# Sprint 0025 Codex draft

Build `agent orchestrate PLAYBOOK.json` in Zig. Run one team in the caller’s worktree with Claude and Codex exec seats. A two-step run should produce the command’s own quickstart, with one worker carrying its session into the second step.

## Playbook

Use JSON and the existing Zig codec. The planning exercise used YAML. JSON lets this slice use the parser the CLI already has. Resolve role names and model selectors before starting any turns. Give each step one named gate, one or more workers and optional watchers.

```json
{
  "goal": "Write the orchestration quickstart for zig/README.md.",
  "roles": [
    {"name": "writer", "model": "fable-5.2", "charter": "Write the runnable example and usage."},
    {"name": "reader", "model": "sol-6.2", "charter": "Check what a seat can do and what each provider supports."},
    {"name": "watcher", "model": "fable-5.2", "charter": "Watch the drafts come together and send useful source references."},
    {"name": "editor", "model": "fable-5.2", "charter": "Accept only instructions that agree with the actual CLI."}
  ],
  "steps": [
    {
      "name": "draft",
      "workers": [
        {"role": "writer", "task": "Draft a runnable example and the launch instructions in quickstart-draft.md."},
        {"role": "reader", "task": "Write the seat commands and provider limits in quickstart-notes.md."}
      ],
      "watchers": ["watcher"],
      "gate": {"role": "editor", "charter": "Both drafts exist and explain how to launch and participate with the supported providers."}
    },
    {
      "name": "assemble",
      "workers": [{"role": "writer", "task": "Combine the drafts into a short quickstart in zig/README.md."}],
      "gate": {"role": "editor", "charter": "The README has one runnable example and accurately describes seat commands and message delivery."}
    }
  ]
}
```

## Host and seats

- The host starts workers and watchers together and invokes the gate when all workers finish. The model gate returns `done` or `not_yet` with a reason as its final structured answer. `not_yet` gives every worker that reason in a resumed turn and the gate reviews again. `done` advances the playbook. A role keeps its session ID throughout. A failed worker turn or invalid gate answer stops the run with a diagnostic.
- Bare `agent` inside a seat shows its charter, the gate’s charter, the roster and status, activity since its previous look, and its available commands. `agent watch` waits for worker activity in the seat’s current round and prints it. The worker phase ending releases pending watches. Watchers have no vote or completion barrier. Their final answers stay in the operator’s stream. The host retires remaining watcher activity at the step boundary and reaps a role’s prior turn before resuming it.
- `agent tell 'text'` posts to the team. `agent tell NAME 'text'` also asks the host to steer a running Claude turn. For an idle target or Codex exec, the host includes it in the target’s next scheduled prompt. A tell never schedules its own turn. The host keeps one ordered team stream in memory and prints it as the run proceeds. A seat’s last-view position is local to that run and has no command-line interface. Only the existing provider sessions need to persist.

## Zig wiring

Spawn normal foreground turns with `std.process`, consume `--events` for activity and session IDs, and use `--resume` and the existing `--output-schema` path. A private Unix socket using `std.Io.net.UnixAddress` connects seat commands to the host. Pass seat context through the existing provider child environment and strip it from unrelated nested turns. Ensure seat shells resolve bare `agent` to the same Zig executable as the host. The host owns scheduling and stream data, including any event bytes retained after a child’s read buffer is reused. Cancel and join host-owned work before freeing it.

Use the existing session control path from the host for steering. Preserve the restriction on hosted agents controlling other sessions directly. The host owns its children, so `--detach` needs no change. The shared Codex app-server’s tools do not inherit the seat environment. Leave that transport, other provider routes, human gates, and host restart recovery for later. [Turn setup](../../../zig/src/cli/turn.zig) · [Event and provider contracts](../../../zig/README.md#following-a-turn)

## Live acceptance and board removal

On Bob, build the Zig binary and run this playbook in a disposable worktree with authenticated Claude and Codex exec. Directly observe the seat view and a watch returning on worker activity. Follow a named source correction into the running Claude turn and one into a later Codex exec prompt. Observe the gate waiting for both workers, a real correction going back to the same sessions on `not_yet`, and the writer resuming to produce the quickstart after `done`. If the first drafts pass immediately, use a real incomplete draft to exercise revision. Read the resulting README and confirm the quickstart matches the CLI.

Keep the existing board available during the demonstration. Update the README feature grid with the verified slice and its provider limits. Remove the board, its CLI integration and the three board-dependent skills in the next sprint after the live replacement meets Tyler’s acceptance bar.
