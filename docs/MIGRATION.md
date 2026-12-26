# Migration Guide

This document records the consolidation of standalone public networking packages into the `ForgeKit` SwiftPM monorepo (`CoderQuinn/ForgeKit#3`).

## Provenance & Rollback Mapping

| Batch | Products / Modules | Upstream Repository | Source SHA (`main`) | Historical Tags | Upstream Issues |
|---|---|---|---|---|---|
| 1 | `ForgeBase`, `ForgeBaseC` | `https://github.com/CoderQuinn/ForgeBase` | `9c4a6cf944740039d5c465494a64fc07bd02c251` | `v0.3.0`, `v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1` | [ForgeBase#13](https://github.com/CoderQuinn/ForgeBase/issues/13), [ForgeBase#17](https://github.com/CoderQuinn/ForgeBase/issues/17) |
| 2 | `ForgeLogKit`, `ForgeLogKitC`, `ForgeLogKitOC` (Apple) | `https://github.com/CoderQuinn/ForgeLogKit` | `d06cb6c6eaae9b1101e63056de1831eaae74348a` | `0.2.0`, `0.1.0` | [ForgeLogKit#18](https://github.com/CoderQuinn/ForgeLogKit/issues/18) |

### Product & Import Compatibility

Consumers can keep original module `import` statements unchanged while switching package dependencies from the standalone repository URLs to `https://github.com/CoderQuinn/ForgeKit.git`:

- **Aggregate product**: Depending on `.product(name: "ForgeKit", package: "ForgeKit")` exposes `ForgeKit` and every platform-available Swift module (`ForgeBase`, `ForgeLogKit` through Batch 2) for direct `import` without re-export symbol pollution.
- **Standalone compatibility products**: `ForgeBase`, `ForgeBaseC`, `ForgeLogKit`, `ForgeLogKitC`, and (on Apple) `ForgeLogKitOC` preserve original standalone product names.

### Platform Support Scope

- **Apple (macOS 13+, iOS 15+)**:
  - `ForgeBase` / `ForgeBaseC`: Full APIs using Apple `Network.IPv4Address`.
  - `ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC`: Full Unified Logging (`os.log`), redaction, structured field formatting, concurrent C/ObjC handle lifecycle, and Objective-C wrapper. No persistent log export is added beyond upstream scope.
- **Linux**:
  - `ForgeBase` / `ForgeBaseC`: Full portable APIs using a tested non-Apple `ForgeBase.IPv4Address` compatibility type.
  - `ForgeLogKit` / `ForgeLogKitC`: Portable non-`os.log` backend preserving full secret redaction, structured formatting, subsystem configuration, and thread-safe C handle lifecycle. `ForgeLogKitOC` is Apple-only because it requires Objective-C and Apple Foundation.

### Rollback

Consumers can revert to any standalone repository pinned at its exact imported commit or prior release tag:

```swift
// ForgeBase rollback
.package(url: "https://github.com/CoderQuinn/ForgeBase.git", revision: "9c4a6cf944740039d5c465494a64fc07bd02c251") // or tag v0.3.0

// ForgeLogKit rollback
.package(url: "https://github.com/CoderQuinn/ForgeLogKit.git", revision: "d06cb6c6eaae9b1101e63056de1831eaae74348a") // or tag 0.2.0
```

## Acceptance Verification Record

| Module | Original Upstream Repo Status | Destination `ForgeKit` Monorepo Status |
|---|---|---|
| `ForgeBase` / `ForgeBaseC` | Pinned at `9c4a6cf944740039d5c465494a64fc07bd02c251`; historical standalone releases `v0.3.0` (`v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1`). | Imported into `ForgeKit`; full upstream tests plus non-zero-offset `[1, 2, 3, 4]` `payloadBuffer` and portable `IPv4Address` coverage passing under Swift 6 (`-warnings-as-errors`). |
| `ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC` | Pinned at `d06cb6c6eaae9b1101e63056de1831eaae74348a`; historical standalone releases `0.2.0`, `0.1.0`. | Imported into `ForgeKit` with `ForgeLogKitCTestSupport`, shared byte canaries, redaction, structured formatting, C/ObjC concurrency teardown tests, and portable Linux C/Swift isolation under Swift 6 (`-warnings-as-errors`). |
