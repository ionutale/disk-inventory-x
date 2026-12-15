# TreeMapView.framework (Apple Silicon Fork)

A macOS framework for rendering interactive treemap visualizations. This fork adds Apple Silicon (arm64) and macOS Tahoe (26) support.

Original project by Tjark Derlien: https://gitlab.com/tderlien/treemapview-framework

![License](https://img.shields.io/badge/license-GPL--3.0-blue)

## Changes from upstream

- Removed PowerPC-specific code
- Replaced deprecated `NSCalibratedRGBColorSpace` with `sRGBColorSpace`
- Replaced deprecated `NSCompositeCopy` with `NSCompositingOperationCopy`
- Removed OmniAppKit dependency
- Updated deployment target to macOS 11.0
- Builds as Universal Binary (arm64 + x86_64) with zero warnings

## Building

```bash
xcodebuild -project TreeMapView.xcodeproj \
  -configuration Release \
  -arch arm64 -arch x86_64 \
  MACOSX_DEPLOYMENT_TARGET=11.0 \
  ONLY_ACTIVE_ARCH=NO
```

The built framework will be at `build/Release/TreeMapView.framework`.

## Usage

This framework is used by [Disk Inventory X](https://github.com/KeitaIkeda/disk-inventory-x).

## License

GPL-3.0

## Original Author

Tjark Derlien
