# Architecture decisions and Rex research

These historical notes mix recorded behavior, design proposals and version-specific observations. Check the workstream lists before inferring support.

- Start with the documented offline workflow example and role bindings. The component map separates raw execution, inline events, CLI persistence and typed orchestration. `README.md:L34-L38` `docs/architecture-and-libraries.md:L50-L74`
- For Zig 0.17.1 development context, see the Bob checks and three promises about storage lifetimes, copying retained bytes and joining workers. Parallel reviews are a hypothetical example. `README.md:L46-L65` `README.md:L78-L90`
- For typed JSON, trace `Codec(T)` schema, decode and encode. Nullable keys default to required. Only wire errors populate diagnostics. Resource errors bypass model repair. `README.md:L5-L30` `docs/workflow-and-rex.md:L49-L56`
- For dependency choices, compare json.zig, zig-clap 0.13.0 and rejected libraries. The notes record `std.Io` alternatives, Unix socket limitations and reasons for platform-specific process supervision. `docs/architecture-and-libraries.md:L21-L38` `docs/architecture-and-libraries.md:L40-L48`
- For Codex CLI 0.177.3, compare per-turn access precedence and sandbox placement before resume with probes of interruption, five usage fields and schema flags. `README.md:L40-L44` `docs/workflow-and-rex.md:L94-L101`
- Trace Gimbal influences and exclusions. Bounded `fanOut` with `Select.cancelDiscard`, command evidence and context spillover were proposals. The embedded Pi tools, SSE and history sections are plans. `docs/workflow-and-rex.md:L19-L27` `docs/workflow-and-rex.md:L58-L61` `docs/architecture-and-libraries.md:L76-L86` `docs/architecture-and-libraries.md:L97-L99`
- The proposed Rex adapter requires explicit host selection, compatible capabilities, an existing workspace, resolved role settings and private file exchange with atomic result publication. OSC 7501 status is independent. `docs/workflow-and-rex.md:L71-L83`
- Rex 1.0.2-preview.3 API rev 41 observations cover headless sessions for `rex cp`, block quotas and strict `session.new_block` options. Missing working directories silently fell back to home. Recheck newer versions. `docs/rex-api-rev41-notes.md:L3-L25`
- For disconnects, inspect PTY limits, deterministic label reconciliation and bounded cancellation. A missing block leaves execution uncertain. The notes also describe plaintext metadata snapshots. `docs/rex-api-rev41-notes.md:L27-L39` `docs/workflow-and-rex.md:L80-L83`
