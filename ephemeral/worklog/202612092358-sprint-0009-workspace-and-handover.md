# Sprint 0009 workspace and handover

- decision: Keep local Pi prompt resources within the selected workspace. Put only name, description, and location in the catalog. Load a skill body through the existing read tool, with the advertised tool policy enforced independently.
- decision: Use the YAML organization’s typed Serde crate for ordinary multiline skill frontmatter. The pinned Rust Pi supplies delimiter and rendering examples. The solver scope removes irrelevant bundled UI and package-documentation prompts.
- decision: Keep exact edits until a fuzzy matcher can preserve adjacent characters and whitespace. The pinned fuzzy helper rewrites unaffected text on touched lines.
- decision: Exercise workspace YAML parsing in the repeated Pi allocation check. An idle or startup sample alone misses parser and catalog allocation. Separate startup, CLI and worker RSS, and the owned live provider processes.
