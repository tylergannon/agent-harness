# Archived Zig build and test targets

- Trace a normal `zig build run -- …` from the target and optimization options through the installed `agent` and argument forwarding. The native install step also depends on the full test suite. `build.zig:L136-L148` `build.zig:L158-L172`
- Check the compiler pin against the package minimum. Both specify Zig 0.17.1. The manifest records the development version, packaged paths and exact zig-clap and json.zig archives and hashes. `.zigversion:1` `build.zig.zon:L2-L16`
- Follow `buildModeArtifacts` for module ownership. The primary build exports `agent` with the JSON codec. Each CLI module imports agent, codec and clap. `build.zig:L28-L71`
- Reconstruct offline subprocess fixtures from the emitted `agent_bin` and `fake_codex_bin` paths in `build_options`. Only the argument parser suite imports clap directly. `build.zig:L73-L85` `build.zig:L120-L133`
- Find an individual test target by matching its name to the source table. The same table drives the aggregate `test` step. Cross-target installs skip the automatic test dependency. `build.zig:L3-L17` `build.zig:L158-L172`
- Locate the standalone workflow demo and its argument forwarding. Tape is the offline default and `--mode live` selects real Codex. `build.zig:L97-L111` `build.zig:L150-L156`
- Trace `zig build check` separately. It builds fresh artifacts and runs every harness suite plus the tape demo in both Debug and ReleaseSafe. `build.zig:L174-L189`
