# Dependency review

The only build input beyond this tree is the [pinned Zig toolchain](../.zigversion). The Polytype JSON files are test data under their [original license](../testdata/polytype/LICENSE).

Before adding a dependency, document the missing capability, the standard library alternative, and who will maintain the integration. Pin an immutable version and content hash. Verify origin and integrity independently. Review license and redistribution obligations for source, generated data and transitive components. Inspect build scripts, code generators, network access and filesystem effects before running them. Check the complete dependency graph and repeat the review on upgrades.

Name a maintainer to monitor upstream releases and advisories, assess exposure, and test and ship fixes. Keep offline checks reproducible. Test malformed inputs and allocation failures. Diagnostics should carry the failing operation and error category. Keep credentials, prompts, raw answers and identifying context out of logs and fixtures.
