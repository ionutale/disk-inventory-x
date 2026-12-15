# 21: Localization and VoiceOver accessibility

**What to build:** Complete localization of all new user-facing strings across English, German, Spanish, and French, and add VoiceOver accessibility labels/roles/help plus sensible keyboard focus order for the outline, treemap overlay/cells, progress/confirmation sheets, preferences, toolbar, menus, and legend.

**Blocked by:** 07 — Scan error reporting and inaccessible-folder summary; 08 — Scan presets and exclusions; 11 — Async debounced search; 12 — Incremental UI updates for delete and refresh; 13 — Multi-select bulk Move to Trash and completion UX; 14 — Cancellable network-delete progress; 15 — Quick actions, recent locations, and cached Open With; 16 — Preferences window restoration; 17 — Treemap usability: zoom, keyboard, tooltip, legend; 18 — Treemap labels and contrast via vendored framework source; 19 — View-based outline and tables; 20 — Modern sidebars, SF Symbols, dark mode, and Retina assets.

**Status:** ready-for-agent

- [ ] No new user-facing string is hardcoded; every new key exists in `en`, `de`, `es`, and `fr` localizations with no missing-key fallbacks in supported languages.
- [ ] VoiceOver labels, roles, and help text describe selections, progress, controls, legend entries, treemap items/cells, sheets, and preferences; keyboard focus order is logical and cancel/escape remains accessible.
- [ ] Existing translations are preserved and new labels avoid obvious truncation/layout breakage in supported languages.
- [ ] Manual VoiceOver smoke passes for scanning/progress/cancel, outline, treemap, bulk delete confirmation, Quick Look/quick actions, and Preferences.
- [ ] Build and model tests pass; accessibility attributes do not block keyboard navigation.
