# 03: Release packaging enhancements

**What to build:** Extend the release workflow to run tests, build the universal app, produce ZIP and DMG artifacts with SHA-256 checksums, and optionally sign/notarize when CI secrets are configured. Tag builds attach all artifacts to the GitHub Release.

**Blocked by:** 01 — Model test seam and CI test gate.

**Status:** ready-for-agent

- [ ] The tag workflow runs the model tests before building and fails before packaging if tests fail.
- [ ] The release build verifies `arm64` + `x86_64`, code signature validity, and produces `DiskInventoryX-<version>.zip` and `DiskInventoryX-<version>.dmg` plus SHA-256 checksums.
- [ ] Without signing secrets, the build completes with ad-hoc signing and publishes artifacts.
- [ ] When Developer ID/notarization secrets are configured, the app and DMG are signed, notarized, and stapled; required secret names are documented.
- [ ] Tag builds (`v*`) create/update the GitHub Release with all artifacts; non-tag pushes upload workflow artifacts only.
- [ ] The README documents release artifacts and optional signing/notarization setup.
