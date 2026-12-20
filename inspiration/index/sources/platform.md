# Supervise POSIX children and sync files

- Follow `ChildGroup.spawn` with explicit environment, parent search path and working directory. The small example writes and closes stdin, reads blocking pipes and checks repeated waits. `src/os.zig:L424-L442` `tests/os_test.zig:L124-L159`
- Locate platform choices at compile time. Linux uses raw syscalls and atomic close-on-exec pipes. macOS uses libc and serializes pipe setup with fork. Other targets fail compilation. `src/os.zig:L19-L33` `src/os.zig:L41-L58`
- Trace the child setup from process group creation and Linux parent-death signal to signal reset and collision-safe descriptor relocation before `dup2`. `src/os.zig:L735-L770` `src/os.zig:L778-L795`
- Separate fork from exec failure via the close-on-exec error pipe. A failure payload carries stage and errno, clears dispatch and leads to a reap. `src/os.zig:L584-L599` `src/os.zig:L619-L636` `tests/os_test.zig:162`
- For surviving grandchildren, `waitExit` uses `WNOWAIT` to reserve the group ID through escalation. `wait` consumes the status and `deinit` handles unreaped children. `src/os.zig:L648-L669` `src/os.zig:L688-L696` `tests/os_test.zig:271`
- Inspect the signal self-pipe, inherited ignored INT/HUP handlers, first-signal capture and reset to defaults. The concurrent wakeup test runs only on Linux. `src/os.zig:L986-L997` `src/os.zig:L1114-L1136` `src/os.zig:L1143-L1168` `tests/os_test.zig:L463-L465`
- For inherited nonblocking stdin, `waitReadable` polls in 50 ms slices with cancellation checks and leaves shared flags unchanged. `src/os.zig:L1174-L1202` `tests/os_test.zig:522`
- For atomic writes, flush and sync the file, replace a checkpoint or link a new config, then sync the directory. Linux requires an iterable directory. macOS tries `F_FULLFSYNC` first. `src/fs.zig:L1-L16` `src/fs.zig:L39-L80` `src/os.zig:L218-L261` `tests/os_test.zig:L63-L72`
- Compare no-follow path metadata against open file identity for confinement. The tests cover a symlink and a rejected parent path. `src/os.zig:L264-L317` `tests/os_test.zig:L74-L108`
