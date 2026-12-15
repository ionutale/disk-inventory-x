# 01: Model test seam and CI test gate

**What to build:** A permanent XCTest target for the model layer using temporary directory fixtures, covering the existing scan, kind-statistics, delete/trash model update, and search/index behavior. The CI workflow runs the tests headlessly before building/packaging.

**Blocked by:** None (can start immediately).

**Status:** ready-for-agent

- [ ] `xcodebuild test` runs the new model tests headlessly on a macOS runner and passes.
- [ ] Tests create isolated temporary trees and assert scan metadata parity (names, paths, kinds, logical and physical sizes, folder/package/symlink flags, root behavior).
- [ ] Tests cover kind statistic counts/sizes, delete/trash model updates, and basic search/index results.
- [ ] Tests never touch the user's Trash or files outside their temporary directories.
- [ ] The build workflow runs the test step before packaging/build and fails the job on test failure.
- [ ] The universal Release build and existing artifact packaging still succeed in CI.
