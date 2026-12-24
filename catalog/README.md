# Model catalog

[models.json](models.json) is the shared offline snapshot. It records model
families and versions, provider-native IDs, historical members, and available
token limits, capabilities and base USD prices per million tokens. An omitted
price is unknown. Zero is a quoted price. The snapshot's SHA-256 covers
the compact JSON representation with the digest field omitted.

Run `just catalog-generate` after editing curated data, including verified
Antigravity models and historical entries. Use `just catalog-check` to verify
that the snapshot and the Go and Rust artifacts reproduce offline.
The [archived Zig table](../inspiration/zig/src/catalog_gen.zig) stays frozen with its source.
Applications build from the checked-in artifacts without the Go generator.

Run `just catalog-refresh` with `DIFFUSION_API_KEY` to retrieve models.dev and
Diffusion metadata and regenerate all consumers together. Review the snapshot
diff before submitting to `dev`. The refresh retains previously published
IDs and validates both responses before writing. Go and Rust still prefer a
matching live router entry, including when it reports zero limits.

The initial snapshot preserves the 16 families, their 38 members, and the Pi
fallback limits from [go/v0.6.0](https://github.com/tylergannon/agent-harness/tree/go/v0.6.0).
Use that tag as the history anchor for the standalone Go commits after squash
promotions. Existing Go release tags remain valid.
