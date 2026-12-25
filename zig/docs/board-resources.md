# Board resources: scratch, processes and GUI tests

What a seated peer may leave on the host, and who removes it.

## Scratch

A full-access peer with its own provider process gets a session directory in `AGENT_SCRATCH`. The shared Codex app server does not receive per-seat environment variables. Check that the variable is set before using it.

- It is `STATE/zig/sessions/SESSION_ID/scratch`, so it belongs to the harness session and a reused peer name never inherits another session's files.
- It is created when a turn starts. The same directory is there on every later turn of that session.
- `board leave` without `--close`, stopping the runner and draining all keep it.
- Closing the session removes it: `board leave --close`, a bulk close, or `agent --close SESSION`. Nothing else is removed.
- Read-only and workspace turns get no `AGENT_SCRATCH`, because they cannot write outside the working directory.
- `TMPDIR` is left alone. Providers keep their own temporary files and sockets there.

Put large or numerous files (screenshots, build output, archives) in `AGENT_SCRATCH` and not in `/tmp`. Scratch cleanup does not cover other directories. Worktree removal has separate checks.

## Processes a turn starts

The harness does not track processes. What happens to one at the end of a turn depends on the provider.

| Provider | At the end of a normal turn | Source |
| --- | --- | --- |
| Claude | The harness sends no signal. Background processes kept running, including one started with a plain `&`. | Observed on Linux, 2026-12-25: three probes (`&`, `setsid`, `setsid nohup`) outlived the turn and the provider process with no signal logged. |
| Codex (exec), agy | The harness sends SIGTERM to the provider's process group, then SIGKILL 400 ms later. A process moved to its own session with `setsid` is not in that group. | Read from `src/process.zig`. Not yet observed on a live turn. |

A stopped or timed-out turn of any provider gets the same SIGTERM then SIGKILL on the provider's process group. Claude runs each shell command in its own session, so that signal reaches Claude and Claude stops its commands.

So neither "my process dies with my turn" nor "my process survives my turn" is safe to assume. For peers:

- Stop what you start before the turn ends. Nothing else will reliably do it.
- For a process that must outlive the turn, start it with `setsid`, redirect its input and output, and post its PID so that someone can stop it.
- Closing a seat or a board does not stop processes. On Linux every process a seat started carries the seat in its environment, so leftovers can be listed:

  ```sh
  grep -l -z -x 'AGENT_BOARD=BOARD' /proc/[0-9]*/environ 2>/dev/null
  ```

## GUI tests on a shared desktop

A seat inherits the user's desktop session: `WAYLAND_DISPLAY`, `DISPLAY`, `DBUS_SESSION_BUS_ADDRESS`, `XDG_RUNTIME_DIR` and the `XDG_*_HOME` directories. A GUI program started without care opens on the live desktop and writes to the user's files. The harness sets none of this for a seat, since the provider itself needs the real session for its keyring and state. Isolate the test command instead.

- **Session bus.** Wrap the test in `dbus-run-session -- COMMAND`. It gets a private bus with no desktop portal on it, and the bus exits with the command. Checked here: no portal names on the private bus, and no daemon left afterwards.
- Do not unset `DBUS_SESSION_BUS_ADDRESS` to isolate. Clients fall back to `$XDG_RUNTIME_DIR/bus`, which is the live bus. Checked here: the live portals were still reachable.
- Do not start `dbus-daemon` by hand. Fourteen of them were still running 15 hours after the board that started them had closed.
- **Display.** Run the program against a headless compositor you started, and unset `DISPLAY` and the inherited `WAYLAND_DISPLAY` for it. Stop the compositor before the turn ends.
- **User files.** Point `XDG_DATA_HOME`, `XDG_CONFIG_HOME` and `XDG_CACHE_HOME` at directories under `AGENT_SCRATCH` for the test command, so recent-file lists and settings stay out of the user's home.
- GTK programs: `GDK_DEBUG=no-portals` and `GIO_USE_VFS=local` were reported to keep file choosers off the portal on an earlier board. Not rechecked here.

Example:

```sh
env -u DISPLAY WAYLAND_DISPLAY=my-headless-socket \
  XDG_CACHE_HOME="$AGENT_SCRATCH/cache" \
  XDG_DATA_HOME="$AGENT_SCRATCH/data" XDG_CONFIG_HOME="$AGENT_SCRATCH/config" \
  dbus-run-session -- ./my-gui-test
```
