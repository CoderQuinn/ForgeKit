# Migration Guide

This document records the consolidation of standalone public networking packages into the `ForgeKit` SwiftPM monorepo (`CoderQuinn/ForgeKit#3`).

## Provenance & Rollback Mapping

| Batch | Products / Modules | Upstream Repository | Source SHA (`main`) | Historical Tags | Upstream Issues |
|---|---|---|---|---|---|
| 1 | `ForgeBase`, `ForgeBaseC` | `https://github.com/CoderQuinn/ForgeBase` | `9c4a6cf944740039d5c465494a64fc07bd02c251` | `v0.3.0`, `v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1` | [ForgeBase#13](https://github.com/CoderQuinn/ForgeBase/issues/13), [ForgeBase#17](https://github.com/CoderQuinn/ForgeBase/issues/17) |

### Product & Import Compatibility

Consumers can keep original module `import` statements unchanged (`import ForgeBase`, `import ForgeBaseC`) while switching package dependencies from the standalone repository URL to `https://github.com/CoderQuinn/ForgeKit.git`:

- **Aggregate product**: Depending on `.product(name: "ForgeKit", package: "ForgeKit")` exposes `ForgeKit` and every platform-available Swift module (`ForgeBase` in Batch 1) for direct `import` without re-export symbol pollution.
- **Standalone compatibility products**: `.product(name: "ForgeBase", package: "ForgeKit")` and `.product(name: "ForgeBaseC", package: "ForgeKit")` preserve original standalone product names.

### Platform Support Scope

- **Apple (macOS 13+, iOS 15+)**: Full `ForgeBase` and `ForgeBaseC` APIs using Apple `Network.IPv4Address`.
- **Linux**: Portable `ForgeBase` and `ForgeBaseC` APIs using a tested non-Apple `ForgeBase.IPv4Address` compatibility type when `Network.framework` is unavailable.

### Rollback

If a consumer needs to revert from `ForgeKit` back to the standalone `ForgeBase` package, pin the standalone repository at the exact imported commit or prior tag:

```swift
.package(
    url: "https://github.com/CoderQuinn/ForgeBase.git",
    revision: "9c4a6cf944740039d5c465494a64fc07bd02c251"
)
// Or historical release tag: from: "0.3.0" (tag v0.3.0)
```

## Acceptance Verification Record

| Module | Original Upstream Repo Status | Destination `ForgeKit` Monorepo Status |
|---|---|---|
| `ForgeBase` / `ForgeBaseC` | Pinned at `9c4a6cf944740039d5c465494a64fc07bd02c251`; historical standalone releases `v0.3.0` (`v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1`). | Imported into `ForgeKit` with `ForgeBase`, `ForgeBaseC`, and `ForgeKit` aggregate product visibility, full upstream tests plus non-zero-offset `[1, 2, 3, 4]` `payloadBuffer` and portable `IPv4Address` coverage under Swift 6 (`-warnings-as-errors`). |
