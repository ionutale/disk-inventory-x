# 18: Treemap labels and contrast via vendored framework source

**What to build:** Vendor the GPL-3.0 TreeMapView framework source into the repo and build pipeline, then add readable labels on large treemap blocks and improve color contrast/accessibility while preserving existing treemap interactions.

**Blocked by:** 17 — Treemap usability: zoom, keyboard, tooltip, legend.

**Status:** ready-for-agent

- [ ] TreeMapView builds reproducibly from vendored source in CI for `arm64` and `x86_64`; the app bundles the rebuilt framework instead of an untraceable binary.
- [ ] Large treemap blocks display readable, truncated labels when space permits; small blocks stay unlabeled without clipping/overlap artifacts.
- [ ] Color/contrast improvements are applied consistently with the kind legend and palette in light and dark appearances.
- [ ] Existing treemap selection, zoom animations, tooltip, legend highlight, and context menu behavior still work.
- [ ] Build/CI verification passes; manual visual smoke checks labels and contrast.
