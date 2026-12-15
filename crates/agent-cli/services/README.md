# Codex supervisor for Rust

Install once per user on Linux or macOS. The service runs the standalone `codex-supervisor` executable in the foreground. The default Rust Store and `agent --provider codex-app-server` opt in when `~/.agent/supervisor/codex` is a symlink. Direct `codex exec`, explicit `Store::with_app_server` configurations and nondefault `CODEX_HOME` values keep their existing behavior.

## Setup

Start with the current Rust `agent` and `codex-supervisor` from `just install-dev` and a logged-in default Codex home. Finish any existing app-server turns before switching. The service launches its own private Unix socket and uses the same native session files. Avoid concurrent writers to a single native thread.

From this directory, point the link at the **native executable** your package manager updates. Use the stable package path, including any package-managed symlink. Avoid shell launchers and the separate `app-server daemon start` package. The example path is for Arch Linux. Use a build with Unix socket and graceful SIGHUP support, tested on 0.177.3 and 0.177.4.

```sh
install -d -m 700 "$HOME/.agent/supervisor"
ln -s /usr/lib/openai-codex/bin/codex "$HOME/.agent/supervisor/codex"
```

The supervisor checks the link and file identity before granting each operation, including on pooled connections. On change, new callers wait up to their connection budget (normally 30 seconds). A caller can cancel while waiting. After active operations finish the supervisor drains the old child and starts the selected executable. It compares the version from initialization with that executable's `--version`. A missing service, broken link or failed start produces an error before dispatch. Recovery from uncertain delivery still uses native history without replaying the prompt.

### Linux

```sh
install -Dm644 agent-supervisor.service "$HOME/.config/systemd/user/agent-supervisor.service"
systemctl --user daemon-reload
systemctl --user enable --now agent-supervisor.service
systemctl --user status agent-supervisor.service
journalctl --user -u agent-supervisor.service -n 20
```

After replacing the unit or installing a new `codex-supervisor` build, finish pending turns and run `systemctl --user restart agent-supervisor.service`.

### macOS

Set up the `codex` link above using the stable path to your macOS native Codex executable. Run the installer as the logged-in user from the service directory with `python3` available. It copies `~/.local/bin/codex-supervisor` to `~/.local/libexec/Agent Harness Codex Supervisor` so macOS displays that name in Background App Activity. It registers the LaunchAgent at login and starts the supervisor now. Use `--supervisor /absolute/path/to/codex-supervisor` for a different installation. The LaunchAgent's PATH includes `~/.local/bin`, Homebrew and macOS system directories.

```sh
./install-launchagent
launchctl print "gui/$(id -u)/com.tylergannon.agent-supervisor"
```

Running the installer again with the same configuration and executable keeps the running job. To migrate from the original LaunchAgent or load a new supervisor build, first finish pending turns, then run `launchctl bootout "gui/$(id -u)/com.tylergannon.agent-supervisor"` and rerun the installer. The supervisor picks up updates to the native Codex binary through its link during normal operation.

## Verify over 24 hours

On either platform, inspect the private UTC log with `tail -F ~/.agent/supervisor/lifecycle.log`. The supervisor keeps one previous file (`lifecycle.log.1`) and rotates at 1 MiB. Write failures go to stderr and do not stop the service. The file records process events without prompts, session IDs or tool output.

1. Note the start time and the supervisor PID from `event=ready`. Run the check below once. Then leave normal traffic alone. Polling by starting new operations would reset the idle timer.
2. After 24 hours, follow each child PID from `started` through `busy` and `idle`. A new `busy` cancels the idle interval. After an uninterrupted minute, expect one `drain` with `reason=idle` and `idle_ms` of at least 60000. This confirms delivery of SIGHUP. A matching `reaped` with `success=true` confirms a clean exit. Binary changes and service stops have separate reasons.
3. Check service status and investigate failures, unexpected exits or restarts, overdue idle children and drains with no matching exit. Check for ongoing work before intervening. A busy child can legitimately span the end of the window. A quiet day with no additional starts gives no further evidence of reuse.

On macOS, signaling a group whose only remaining member is the exited, unreaped leader can return `EPERM`. If `event=cleanup_failed` accompanies `event=reaped success=true`, check the recorded PID as a process group ID with `ps -axo pid,pgid,state,comm` to verify whether any members remain. [macOS kernel group signal handling](https://github.com/apple-oss-distributions/xnu/blob/xnu-12377.121.6/bsd/kern/kern_sig.c#L1670-L1719)

## Smoke test and removal

Run two app-server calls within a minute, check for one child PID, wait 61 seconds and verify only the supervisor remains. Resume the first session and check that a new PID serves the retained thread. Close while the server is warm. Close alone never starts an absent server.

Each operation holds a control connection through dispatch, tool calls, input waits, recovery and detach. Idle session handles hold no permit. After 60 seconds without permits, the supervisor sends one SIGHUP. Codex finishes any native turn left behind by a lost caller. Only after the child exits does the supervisor clean up remaining members of its dedicated process group and reap the leader. It leaves detached helpers and unrelated servers alone. A stalled drain blocks new starts. Inspect the service before intervening. Administrative stops have a five-minute service manager deadline and can interrupt long turns.

To disable, finish pending turns, then run `systemctl --user disable --now agent-supervisor.service` on Linux or `launchctl bootout "gui/$(id -u)/com.tylergannon.agent-supervisor"` on macOS. Remove the installed unit or plist and unlink `~/.agent/supervisor/codex` to restore native daemon discovery for new Stores. Keep session data and the owner lock file.
