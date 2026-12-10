# Sprint 0009 · Workspace prompting for headless Pi

Chapter: CHAPTER-0001

## Pyramid Index

- L0 · Make project prompt files and local skills usable in a normal Pi turn.
- L1 · Load bounded workspace resources, list skill metadata on demand, and preserve captured instructions on resume.
- L2 · Prove the result on the public Rust session API and actual provider wire.

## Implementation

1. Reuse the existing Pi prompt assembly. A valid workspace `.pi/SYSTEM.md` supplies the base preamble. Keep the generated tool list and operating rules. Append `.pi/APPEND_SYSTEM.md`, existing ancestor instructions, the skill catalog, and the working directory in that order. Remove references to UI and package manuals that the headless program does not supply. Keep the existing prompt redaction and capture path.
2. Load only the two prompt files and `.pi/skills/<directory>/SKILL.md` in the selected workdir. Use the existing Unix crate’s directory-relative file APIs to open real directories and verify regular, single-link leaves. Use 32 KiB per prompt, 8 KiB for a complete YAML header, 128 directory entries, and 16 KiB for the rendered catalog. Skip an invalid optional resource and omit the catalog on directory overflow. Order by directory name and show the first valid occurrence of each skill name. Only list skills when the `read` tool is offered.
3. Parse typed skill metadata with the YAML organization’s `yaml_serde` crate. The pinned Rust Pi frontmatter and prompt blocks supply the delimiter handling and XML escaping patterns. Support CRLF, UTF-8 BOM, multiline description, an optional name defaulting to the directory, and `disable-model-invocation`. Include the escaped name, description, and location. The skill body stays out of the system prompt and can be requested with the existing read tool. Keep the selected tool authority.
4. Exercise an ordinary public-library plan turn with a loopback provider. Observe the custom preamble, append text, project instruction, escaped metadata, and correct tool declarations. Request a skill read and an unadvertised write. Confirm that only the read succeeds. Edit the resources, resume the same session, and confirm it sends the captured system message. Use a few focused requirements for the byte limits and skipped files.
5. Run pinned formatting, strict workspace Clippy, locked workspace tests, and the Linux compile checks. Requalify the release with the core Rust workflow and resource checks from Sprint 0008.

## Scope

Local workspace prompts and skill discovery are headless features. The sprint adds no package installation, prompt templates, skill execution, UI dependency, or new public configuration format. Existing exact file editing remains in use. The cached fuzzy helper rewrites unaffected punctuation and spacing on touched lines, so fuzzy edits are deferred.

## Source anchors

Peer semantic index `routes/{state,extend,compare}/topics.md`; Go `ba037125f8fc0b9edf81c5d40245c9078fce58b8` at `internal/pi/resources/{resourceloader,systemprompt,skills}.go`; Rust Pi `d6976c336945d3a60498be5d1d319ea51ea6b31c` at `crates/pi-coding-agent/src/resources/{frontmatter,skills}.rs`. The typed parser probe compiled with Rust 1.99.0. [YAML Serde](https://github.com/yaml/yaml-serde)

## Release verification

The macOS arm64 executable built with Rust 1.99.0 has SHA-256 `a94ba40e4516cf8fc9ec8eba4acb6b26c125963e0e705f1ec0c71fea63f40112`. The authenticated route checks used this executable.

| Route | Runtime | Verified |
| --- | --- | --- |
| Antigravity | 1.5.27 | Read, retained recall on the same native session, close |
| Claude Code | 2.1.340 | Read, retained recall on the same native session, close |
| Codex CLI | 0.175.0 | Read, retained recall on the same native session, close |
| Codex app-server | 0.175.0 | Read, retained recall on the same native session, owned close |
| Pi | Embedded Pi with the Diffusion route | Read, retained recall on the same native session, credential-free close |

The public-library fixture exercised a workspace prompt and skill catalog, read the actual skill through its tool, refused a write under plan mode, and replayed the originally captured system message after the files changed. The CLI loopback verified the workspace resources and the steering receipt separately. The interrupted Pi recovery, stale Claude rejection, ownership exclusion, blocked observer, and app-server reconciliation fixtures passed in the locked 197-test workspace suite.

The pinned formatting and all-target, all-feature Clippy checks passed. Linux x86_64 and arm64 passed cross-target Clippy. The native execution and allocator checks used macOS 27.2.1 arm64. The runtime dependency graph contains the headless Pi crates and the YAML parser.

### Memory and lifetime

The comparison used the final Rust release and Go `ba037125f8fc0b9edf81c5d40245c9078fce58b8` on the same host. Startup reports the median OS-recorded peak across three `--explain` invocations. The two scripted Pi workloads report sampled RSS for the CLI and its turn worker combined, using one sample run of each workload per implementation.

| Workload | Rust RSS | Go RSS |
| --- | ---: | ---: |
| Startup median peak | 3.64 MiB | 16.95 MiB |
| Pi streaming 128 KiB | 13.59 MiB | 38.61 MiB |
| Pi read-tool burst, 16 small files | 14.63 MiB | 39.59 MiB |
| Pi library process after the third close | 9.67 MiB | 20.33 MiB |

The live direct Codex turn sampled 2.63 MiB peak for the Rust foreground process and 163.52 MiB for its owned descendants. The Go baseline measured 16.17 MiB for the foreground process and 176.86 MiB for owned descendants on the same workload. These are individual live samples. Borrowed daemon RSS is outside them.

The public-library measurement started and closed three Pi sessions in one process. Each session loaded workspace prompts and skill metadata, then completed a two-request read-tool turn. Rust returned to one thread and five descriptors after every close. `leaks --noContent --atExit` reported zero leaks and zero leaked bytes in the same synthetic workload.
