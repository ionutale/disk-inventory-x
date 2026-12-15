# 06: Fast directory traversal backend

**What to build:** Replace per-URL resource-value traversal with a batched low-level directory scanner behind the scan-engine contract, preserving metadata parity and progress/cancel/error behavior while making large scans faster.

**Blocked by:** 04 — Background initial scan with progress and cancel.

**Status:** done

- [x] The scanner uses batched directory-entry traversal for names, directory/package flags, logical and physical sizes, UTIs/kind names, symlinks/aliases, firmlinks, and volume roots, preserving current metadata semantics.
- [x] Metadata parity tests pass for fixtures covering unicode names, hidden files, packages, symlinks, extensionless files, and root paths.
- [x] Progress reporting, cancellation, and error handling remain intact through the new backend.
- [x] A benchmark fixture demonstrates the new traversal is equal to or faster than the previous resource-value walk, and results are recorded in the ticket/notes.
- [x] Existing model tests remain green.

## Verification

- `DirectoryScanner` uses batched FTS traversal with extension-UTI caching, package/symlink/firmlink/volume-root handling, mount-point skipping, and progress/cancel/error/exclusion support.
- `testDirectoryScannerMetadataParity` and `testDirectoryScannerPhysicalSizeParity` compare the FTS scanner against the legacy NSDirectoryEnumerator/resource-value FSItem walk on a fixture covering Unicode names, hidden files, packages, symlinks, extensionless files, and root paths; results match for names, paths, folder/package/alias flags, kinds, and logical and physical sizes.
- Gated benchmark `testScannerBenchmarkAgainstReferenceWalk` (set `DIX_RUN_BENCHMARK=1`; optional `DIX_BENCHMARK_FILES`) compares the new traversal against the reference resource-value walk on a generated tree. Local APFS results (2026-12-16):
  - 10,000 files across 100 directories: reference 0.093 s, FTS scanner 0.054 s (1.74x faster).
  - 50,000 files across 100 directories: reference 0.470 s, FTS scanner 0.182 s (2.58x faster).
- Full model suite remains green (32 tests).
