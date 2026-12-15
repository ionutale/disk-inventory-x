# 08: Scan presets and exclusions

**What to build:** Add scan presets for Home, root disk, and mounted volumes, plus user-editable exclusion patterns with safe defaults. The scanner skips excluded subtrees, reports skipped items, and persists presets/exclusions in defaults.

**Blocked by:** 07 — Scan error reporting and inaccessible-folders summary.

**Status:** ready-for-agent

- [ ] Presets open scans of Home, root disk, and currently mounted volumes through the same background scan flow; volume presets reflect mount changes.
- [ ] Exclusion patterns are stored in user defaults and can be viewed, added, and removed through the UI.
- [ ] The scanner skips matching directories/subtrees and reports skipped counts/paths in the scan summary alongside error/skipped reporting.
- [ ] Default exclusions cover safe noisy locations (for example Time Machine snapshots or virtual-machine stores) without hiding ordinary user folders.
- [ ] Matching handles unicode paths, trailing slashes, and nested paths correctly.
- [ ] Model tests cover exclusion matching, skip counts, and persistence; UI smoke verifies presets and skipped reporting.
