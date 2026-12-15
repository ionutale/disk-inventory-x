# 16: Preferences window restoration

**What to build:** Replace the no-op Preferences controller with a functional AppKit preferences window for the existing preference defaults (view options, font sizes, split layout, animated zooming, shared kind colors, logging) and scan exclusions. Changes apply immediately and persist across launches.

**Blocked by:** 08 — Scan presets and exclusions.

**Status:** ready-for-agent

- [ ] The Preferences menu opens a working window with controls for every existing preference key and the scan-exclusion list.
- [ ] Changing a control updates user defaults and live UI behavior where applicable; reopening the window reflects stored values and persists after relaunch.
- [ ] Reset/defaults behavior is functional and clear (no dead buttons), respecting Info.plist registration defaults and version-dependent keys.
- [ ] Exclusions can be added/removed from Preferences and immediately affect subsequent scans.
- [ ] Any preference model helpers are covered by tests; controls have accessibility labels.
- [ ] Manual smoke verifies each control changes behavior and persists.
