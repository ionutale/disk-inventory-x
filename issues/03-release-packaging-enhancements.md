# 03: Release packaging enhancements

**What to build:** Extend the release workflow to run tests, build the universal app, produce ZIP and DMG artifacts with SHA-256 checksums, and optionally sign/notarize when CI secrets are configured. Tag builds attach all artifacts to the GitHub Release.

**Blocked by:** 01 — Model test seam and CI test gate.

**Status:** done

- [x] The tag workflow runs the model tests before building and fails before packaging if tests fail.
- [x] The release build verifies `arm64` + `x86_64`, code signature validity, and produces `DiskInventoryX-<version>.zip` and `DiskInventoryX-<version>.dmg` plus SHA-256 checksums.
- [x] Without signing secrets, the build completes with ad-hoc signing and publishes artifacts.
- [x] When Developer ID/notarization secrets are configured, the app and DMG are signed, notarized, and stapled; required secret names are documented.
- [x] Tag builds (`v*`) create/update the GitHub Release with all artifacts; non-tag pushes upload workflow artifacts only.
- [x] The README documents release artifacts and optional signing/notarization setup.

## Verification

- `.github/workflows/build.yml` runs model tests before building, verifies both `arm64` and `x86_64` slices in the app executable and vendored TreeMapView framework, verifies the code signature, and packages `DiskInventoryX-<version>.zip` and `.dmg` with `SHA256SUMS.txt` generated after any signing/stapling.
- Without signing secrets, CI keeps the ad-hoc signed build and still uploads artifacts; on tag builds, the write-scoped `release` job creates or updates the GitHub Release with all artifacts.
- Optional Developer ID signing and notarization/stapling for both app and DMG are gated off on pull requests; all required secret names are documented in `README.md`.
