# 01: Model test seam and CI test gate

**What to build:** A permanent XCTest target for the model layer using temporary directory fixtures, covering the existing scan, kind-statistics, delete/trash model update, and search/index behavior. The CI workflow runs the tests headlessly before building/packaging.

**Blocked by:** None (can start immediately).

**Status:** done

- [x] `xcodebuild test` runs the new model tests headlessly on a macOS runner and passes.
- [x] Tests create isolated temporary trees and assert scan metadata parity (names, paths, kinds, logical and physical sizes, folder/package/symlink flags, root behavior).
- [x] Tests cover kind statistic counts/sizes, delete/trash model updates, and basic search/index results.
- [x] Tests never touch the user's Trash or files outside their temporary directories.
- [x] The build workflow runs the test step before packaging/build and fails the job on test failure.
- [x] The universal Release build and existing artifact packaging still succeed in CI.

## Verification

- Model XCTest target (`DiskInventoryXTests`) builds from temporary fixtures under `NSTemporaryDirectory()` and never touches the user's Trash or files outside the fixture.
- `xcodebuild ... test` passes 32 tests covering scan metadata parity (names, paths, kinds, logical/physical sizes, folder/package/symlink/alias flags, unicode, hidden and extensionless files, root behavior), kind statistics, delete/trash model updates, search/index behavior, refresh, errors, exclusions, icons and preferences.
- `.github/workflows/build.yml` runs the TreeMapView build and the model test step before the Release packaging build; failures fail the job before packaging.
- Universal Release build verified locally and by the workflow for `arm64` + `x86_64` with ad-hoc signing.
