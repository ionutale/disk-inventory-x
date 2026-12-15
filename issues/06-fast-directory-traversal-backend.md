# 06: Fast directory traversal backend

**What to build:** Replace per-URL resource-value traversal with a batched low-level directory scanner behind the scan-engine contract, preserving metadata parity and progress/cancel/error behavior while making large scans faster.

**Blocked by:** 04 — Background initial scan with progress and cancel.

**Status:** ready-for-agent

- [ ] The scanner uses batched directory-entry traversal for names, directory/package flags, logical and physical sizes, UTIs/kind names, symlinks/aliases, firmlinks, and volume roots, preserving current metadata semantics.
- [ ] Metadata parity tests pass for fixtures covering unicode names, hidden files, packages, symlinks, extensionless files, and root paths.
- [ ] Progress reporting, cancellation, and error handling remain intact through the new backend.
- [ ] A benchmark fixture demonstrates the new traversal is equal to or faster than the previous resource-value walk, and results are recorded in the ticket/notes.
- [ ] Existing model tests remain green.
