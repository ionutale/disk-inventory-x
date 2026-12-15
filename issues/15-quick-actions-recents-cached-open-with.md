# 15: Quick actions, recent locations, and cached Open With

**What to build:** Add high-value browsing actions: Quick Look preview, Copy Path/Copy File Info, Reveal in Finder, recent scan locations, and a cached off-main Open With application lookup so context menus and validation never block on LaunchServices.

**Blocked by:** 12 — Incremental UI updates for delete and refresh.

**Status:** ready-for-agent

- [ ] Pressing Space or choosing Quick Look opens the system preview for the selected item and closes cleanly; files and packages are handled appropriately.
- [ ] Copy Path and Copy File Info put the correct text on the general pasteboard; items are disabled for invalid/missing selections or special items.
- [ ] Reveal in Finder selects the item in Finder from menu/context action.
- [ ] Recent scan locations are persisted on successful scans, capped, pruned when missing, listed in the menu, and reopen through the normal document flow.
- [ ] Open With applications are looked up and cached by item kind/UTI/extension off the main thread; menu validation reads cached state and never calls LaunchServices synchronously; cache invalidation is bounded.
- [ ] Model tests cover recent-location storage/pruning and app-lookup caching; manual smoke verifies Quick Look, copy actions, Reveal in Finder, recents, and Open With.
