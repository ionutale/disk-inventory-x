# Vendored TreeMapView framework

This directory contains the source of `TreeMapView.framework`, vendored so the
application can be built reproducibly from source instead of linking an
untraceable prebuilt binary.

- Upstream fork: https://github.com/KeitaIkeda/treemapview-framework
- Upstream commit: 098d90965df5dd77982b0f109dad9b68fa8a5f9e
- Original project: https://gitlab.com/tderlien/treemapview-framework (Tjark Derlien)
- License: GNU General Public License v3.0 (see `LICENSE`)

## Local changes

- Fixed the vertical light direction in `TMVCushionRenderer` (`Ly` was using `lx`).
- Added `-[TMVItem cushionColor]` and the optional delegate method
  `treeMapView:labelForItem:`.
- `TreeMapView` now draws truncated, contrast-aware labels on leaf blocks that
  are large enough to fit them, and invalidates its cached bitmap when the
  effective appearance changes.
- Added `build.sh`, which rebuilds a universal (arm64 + x86_64) framework into
  `Frameworks/TreeMapView.framework`.
