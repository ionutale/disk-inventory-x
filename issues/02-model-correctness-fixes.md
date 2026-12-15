# 02: Model correctness fixes

**What to build:** Fix model edge-case bugs and make deep tree walks stack-safe, backed by regression tests in the model test target.

**Blocked by:** 01 — Model test seam and CI test gate.

**Status:** done

- [x] Path lookup compares path components: looking up `/foo/bar` never matches `/foo/barbaz`, while exact paths, nested children, and ancestor lookups still work.
- [x] Logical and physical size accessors preserve their fallback value when the primary resource key is missing.
- [x] Size recalculation, kind-statistic traversal, deep file counting, and path lookup complete without stack overflow on a deeply nested synthetic tree.
- [x] Existing metadata parity and kind-statistic behavior remain unchanged.
- [x] Regression tests covering each fix pass in the model test target.

## Verification

- Component-wise path lookup is covered by `testPathLookupPrefixBoundary` (prefix boundary, exact root, descendant and ancestor/nearest-existing-ancestor cases).
- Logical/physical size fallback is covered by `testSizeFallbackSelection` and `DIXSelectNumberValue`.
- Stack-safe traversal is covered by `testDeepTreeTraversalIsStackSafe`, which builds a 3,000-level synthetic tree and exercises `recalculateSize:`, `deepFileCountIncludingPackages:`, file-kind statistics, and deep `findItemByAbsolutePath:` without recursion.
- Existing metadata and kind-statistic tests remain green.
