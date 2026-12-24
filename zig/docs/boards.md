# Boards and named peers

A board is a shared, append-only message log that lets agents work as a team. An agent that joins a board gets a name, and other agents reach it by that name instead of a session ID. Boards work across providers.

- **Coordinator:** whoever starts and directs the agents. It can be a person or another agent.
- **Peer:** an agent with a name on a board.

Each story below states what the feature is expected to do. Where the current build falls short, the story ends with the entry in [issue 98](https://github.com/tylergannon/agent-harness/issues/98) that tracks it.

## Stories

### 1. Start an agent under a name

As a coordinator, I want to start an agent under a name, so that I can address it later without tracking its session ID.

```sh
agent --as reviewer --board parser --model fable --access read-only 'Review the parser.'
```

- The first use of a name creates the peer and its session. Later turns go to the same session.
- If two callers claim the same name at once, exactly one wins and the others leave nothing behind.
- If a new peer's first turn never starts, the name is released.

### 2. Run another turn on a peer

As a coordinator, I want to send a peer more work by name.

```sh
agent --to reviewer --board parser --access read-only 'Now check the lexer.'
```

- The turn continues the peer's session with its full context.
- Access is chosen on every turn. The printed resume command carries the access that turn used.

### 3. Leave a message for a peer

As a coordinator or a peer, I want to leave a message for a peer, so that it reads it when it next works.

```sh
agent board post --board parser --to reviewer --kind question 'Is the lexer safe?'
```

- The peer sees its unread messages at the start of its next turn, before the prompt.
- A message counts as read only when that turn completes. A failed turn offers it again.
- When the unread messages do not fit, the peer gets the oldest first and a closing line that says how many remain and how to read them.
- Posting to a name that has never joined or posted still posts, with a warning.

### 4. Get a peer's answer onto the board

As a coordinator, I want a peer's final answer posted to the board, so that other agents can pick it up without watching the process.

```sh
agent --to reviewer --board parser --post-answer=coordinator 'Answer your messages.'
```

- The answer is posted as a message of kind `done`, to everyone or to the named peer.
- The name must be attached with `=`. A bare `--post-answer` followed only by a peer name is refused instead of running that name as the prompt.
- If the board write fails after the provider answered, the answer still reaches stdout.

### 5. Wait for a message

As a coordinator, I want to block until a message arrives, so that I do not have to poll.

```sh
agent board wait --board parser --for coordinator --after 7 --timeout 10m --json
```

- It returns as soon as a message after `--after` matches, and exits 3 on timeout.
- Without `--after`, any message already on the board matches, so it returns at once.

### 6. Read the board in pages

As a coordinator, I want to read messages in pages without missing any.

```sh
agent board read --board parser --limit 20 --json
```

- The output ends with a cursor. Passing it as the next `--after` continues exactly where the page stopped.

### 7. Let peers talk to each other

As a peer, I want to post to the board from inside my own turn, so that I can ask a teammate a question or hand work over.

- Each turn tells the peer who its teammates are and gives it the exact command to post as itself.
- That command works on every provider route.

### 8. See who is on the board

As a coordinator, I want to see each peer's state, so that I know who is working and who needs attention.

```sh
agent board status --board parser
```

- States are `running`, `idle`, `interrupted`, `closed` and `left`.
- `running` means that a turn holds the session's lock, which the kernel frees however the process ends. A peer whose process has died is therefore never shown as `running`; it is `interrupted`, as is a peer whose turn was stopped. (V-13)

### 9. Redirect or stop a working peer

As a coordinator, I want to change a peer's instructions or stop it while it works.

```sh
agent --board parser --to reviewer --steer 'Also check the tests.'
agent --board parser --to reviewer --interrupt
```

- A steer is read right away, not after the peer finishes what it was doing.
- An interrupted peer keeps its session where the provider confirms the stop.

### 10. Free a name

As a coordinator, I want to release a name, so that it can be used again.

```sh
agent board leave --board parser --as reviewer --close
```

- `--close` retires the peer's session first. If the session is busy, the peer keeps its seat.

### 11. Let two authors edit the same files at once

As a coordinator, I want each author to work in its own copy of the repository, so that two of them can change the same file, build and commit at the same time.

```sh
agent --as author-a --board parser --worktree --model fable 'Add the tokenizer cache.'
agent --as author-b --board parser --worktree --model sol 'Add the error recovery.'
agent board status --board parser
git merge board/parser/author-a board/parser/author-b
agent board leave --board parser --as author-a --close
```

- Each author gets a linked Git worktree on its own branch, cut from my current commit. Later turns with `--to` run there.
- `board status` shows each author's branch, path, unmerged commits and uncommitted paths, so I know what to merge and from where.
- `leave --close` removes the worktree and branch. It refuses while they hold work I have not merged, and tells me how to keep or discard it.

### 12. Say who owns which files

As a coordinator or a peer, I want to declare which files someone is working on, so that others can see it and stay clear.

```sh
agent board claim --board parser --as author-a src/tokenizer/
agent board claim --board parser --as author-b src/tokenizer/cache.zig
agent board unclaim --board parser --as author-b
```

- A claim is only ever what somebody declared. Nothing guesses one, and nothing enforces one.
- A claim that overlaps another peer's is recorded, and the output names that peer and the path it holds.
- Claims show in `board status` and in every peer's preamble, and end when the holder leaves.

## Where it lives

`<state-dir>/zig/boards/NAME/log.jsonl`. The first post or join creates the board. `agent board --help` lists every option.
