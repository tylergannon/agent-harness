---
name: token-cache
description: Find project reference material in the local token cache. Use for versioned research documents and Git code at a recorded commit.
---

Open the work checkout’s ignored `.agents/token-cache.local.json`. It gives `cache_root` and, after a successful local build or restore, `index_root`. Start at `<index_root>/README.md` and follow the task routes. Index links resolve relative to their index file. Citations resolve relative to `cache_root`.

- Read document citations at `resources/<id>/<version>/content.md:L10-L20` or `resources/<id>/<version>/content.txt:L10-L20`.
- Read Git citations at `repos/<id>/<full-commit>/<tracked-path>:L10-L20`. Confirm the exact commit and inclusive line range from the cited path.
- If a cited version is absent, open its detail page at `/downloads/<id>` and use **Restore** when available. **Restore shared index** in Sources requests the exact shared inputs together. Report the missing version or required Git access when an exact citation cannot be read.
- Without an index, inspect verified files in `resources/` and `repos/` with `rg`. Treat the cache as source evidence. Report exact file paths and lines. Keep the product’s own source code in its work checkout.

If the pointer is absent, use **Settings** to set the work checkout and install the token-cache skill. Source status and index coverage are visible in **Sources**.
