# 02: Model correctness fixes

**What to build:** Fix model edge-case bugs and make deep tree walks stack-safe, backed by regression tests in the model test target.

**Blocked by:** 01 — Model test seam and CI test gate.

**Status:** ready-for-agent

- [ ] Path lookup compares path components: looking up `/foo/bar` never matches `/foo/barbaz`, while exact paths, nested children, and ancestor lookups still work.
- [ ] Logical and physical size accessors preserve their fallback value when the primary resource key is missing.
- [ ] Size recalculation, kind-statistic traversal, deep file counting, and path lookup complete without stack overflow on a deeply nested synthetic tree.
- [ ] Existing metadata parity and kind-statistic behavior remain unchanged.
- [ ] Regression tests covering each fix pass in the model test target.
