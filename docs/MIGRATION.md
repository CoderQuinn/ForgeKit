# Migration Guide

This document records the consolidation of standalone public networking packages into the `ForgeKit` SwiftPM monorepo (`CoderQuinn/ForgeKit#3`).

## Provenance & Rollback Mapping

| Batch | Products / Modules | Upstream Repository | Source SHA (`main`) | Historical Tags | Upstream Issues |
|---|---|---|---|---|---|
| 1 | `ForgeBase`, `ForgeBaseC` | `https://github.com/CoderQuinn/ForgeBase` | `9c4a6cf944740039d5c465494a64fc07bd02c251` | `v0.3.0`, `v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1` | [ForgeBase#13](https://github.com/CoderQuinn/ForgeBase/issues/13), [ForgeBase#17](https://github.com/CoderQuinn/ForgeBase/issues/17) |
| 2 | `ForgeLogKit`, `ForgeLogKitC`, `ForgeLogKitOC` (Apple) | `https://github.com/CoderQuinn/ForgeLogKit` | `d06cb6c6eaae9b1101e63056de1831eaae74348a` | `0.2.0`, `0.1.0` | [ForgeLogKit#18](https://github.com/CoderQuinn/ForgeLogKit/issues/18) |
| 3 | `TunForge`, `TunForgeCore`, `Lwip` (Apple) | `https://github.com/CoderQuinn/TunForge` | `f6c3fdc5aba3f4ffbfc7ed8d311c2376b9ff7994` | `v0.5.1`, `v0.5.0`, `v0.4.0`, `v0.3.1`, `v0.3.0`, `0.0.4`, `0.0.3`, `0.0.1` | [TunForge#88](https://github.com/CoderQuinn/TunForge/issues/88) |
| 4 | `EchoForge` | `https://github.com/CoderQuinn/EchoForge` | `ba418ae2c9aff5971f6ad399415af57f45e3b9c3` | `v0.4.0`, `v0.3.0`, `0.2.0`, `0.1.0` | [EchoForge#50](https://github.com/CoderQuinn/EchoForge/issues/50) |

### Product & Import Compatibility

Consumers can keep original module `import` statements unchanged while switching package dependencies from the standalone repository URLs to `https://github.com/CoderQuinn/ForgeKit.git`:

- **Aggregate product**: Depending on `.product(name: "ForgeKit", package: "ForgeKit")` exposes `ForgeKit` and every platform-available Swift module (`ForgeBase`, `ForgeLogKit`, `EchoForge`, plus `TunForge` on Apple through Batch 4) for direct `import` without re-export symbol pollution.
- **Standalone compatibility products**: `ForgeBase`, `ForgeBaseC`, `ForgeLogKit`, `ForgeLogKitC`, `EchoForge`, and (on Apple) `ForgeLogKitOC`, `TunForge`, `TunForgeCore` preserve original standalone product names. `Lwip` exists as a single vendored C target inside `ForgeKit` with no duplicate copy.

### Platform Support Scope

- **Apple (macOS 13+, iOS 15+)**:
  - `ForgeBase` / `ForgeBaseC`: Full APIs using Apple `Network.IPv4Address`.
  - `ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC`: Full Unified Logging (`os.log`), redaction, structured field formatting, concurrent C/ObjC handle lifecycle, and Objective-C wrapper. No persistent log export is added beyond upstream scope.
  - `TunForge` / `TunForgeCore` / `Lwip`: Full vendored lwIP (`src` + `custom`), `LWIP_IOS`/`LWIP_MACOS` and `TUNFORGE_DEBUG`/`TUNFORGE_RELEASE` macros, Objective-C runtime/stack/TCP connection core, and Swift surface.
  - `EchoForge`: Full DNS sniffer, parser, message builder, fake-IP pool, cache, circuit breaker, UDP relay, and `DNSService` using public `apple/swift-nio` (`NIO`, `NIOCore`, `NIOPosix`) without unused `swift-nio-transport-services` dependency and without default runtime interception.
- **Linux**:
  - `ForgeBase` / `ForgeBaseC`: Full portable APIs using a tested non-Apple `ForgeBase.IPv4Address` compatibility type.
  - `ForgeLogKit` / `ForgeLogKitC`: Portable non-`os.log` backend preserving full secret redaction, structured formatting, subsystem configuration, and thread-safe C handle lifecycle.
  - `EchoForge`: Full DNS stack using `apple/swift-nio` and `ForgeBase.IPv4Address`.
  - `ForgeLogKitOC`, `Lwip`, `TunForgeCore`, `TunForge`: Apple-only (require Objective-C/Foundation, `mach_absolute_time`, and Apple libdispatch) and isolated by platform conditions in `Package.swift`.

### Third-Party Notices

See [`NOTICE`](../NOTICE) for full third-party attribution, including vendored lwIP BSD-3-Clause notices, the NetBSD 4-clause BSD advertising acknowledgment requirement in `Sources/Lwip/src/netif/ppp/pppoe.c` and `Sources/Lwip/src/include/netif/ppp/pppoe.h`, and external public dependency `apple/swift-nio`.

### Rollback

Consumers can revert to any standalone repository pinned at its exact imported commit or prior release tag:

```swift
// ForgeBase rollback
.package(url: "https://github.com/CoderQuinn/ForgeBase.git", revision: "9c4a6cf944740039d5c465494a64fc07bd02c251") // or tag v0.3.0

// ForgeLogKit rollback
.package(url: "https://github.com/CoderQuinn/ForgeLogKit.git", revision: "d06cb6c6eaae9b1101e63056de1831eaae74348a") // or tag 0.2.0

// TunForge rollback
.package(url: "https://github.com/CoderQuinn/TunForge.git", revision: "f6c3fdc5aba3f4ffbfc7ed8d311c2376b9ff7994") // or tag v0.5.1

// EchoForge rollback
.package(url: "https://github.com/CoderQuinn/EchoForge.git", revision: "ba418ae2c9aff5971f6ad399415af57f45e3b9c3") // or tag v0.4.0
```

## Acceptance Verification Record

| Module | Original Upstream Repo Status | Destination `ForgeKit` Monorepo Status |
|---|---|---|
| `ForgeBase` / `ForgeBaseC` | Pinned at `9c4a6cf944740039d5c465494a64fc07bd02c251`; historical standalone releases `v0.3.0` (`v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1`). | Imported into `ForgeKit`; full upstream tests plus non-zero-offset `[1, 2, 3, 4]` `payloadBuffer` and portable `IPv4Address` coverage passing under Swift 6 (`-warnings-as-errors`). |
| `ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC` | Pinned at `d06cb6c6eaae9b1101e63056de1831eaae74348a`; historical standalone releases `0.2.0`, `0.1.0`. | Imported into `ForgeKit` with `ForgeLogKitCTestSupport`, shared byte canaries, redaction, structured formatting, C/ObjC concurrency teardown tests, and portable Linux C/Swift isolation under Swift 6 (`-warnings-as-errors`). |
| `TunForge` / `TunForgeCore` / `Lwip` | Pinned at `f6c3fdc5aba3f4ffbfc7ed8d311c2376b9ff7994`; historical standalone releases `v0.5.1` (`v0.5.0`, `v0.4.0`, `v0.3.1`, `v0.3.0`, `0.0.4`, `0.0.3`, `0.0.1`). | Single copy imported into `ForgeKit` with full vendored lwIP, custom headers, macros, excludes, `TunForgeCoreTests` (ObjC repeatable start/stop lifecycle and TCP suites), `TunForgeTests` (Swift), and lwIP/NetBSD `NOTICE` entries under Swift 6 (`-warnings-as-errors`). |
| `EchoForge` | Pinned at `ba418ae2c9aff5971f6ad399415af57f45e3b9c3`; historical standalone releases `v0.4.0` (`v0.3.0`, `0.2.0`, `0.1.0`). | Imported into `ForgeKit` with Swift 6 strict concurrency fixes, `FORGELOG_DISABLED` Release macro, public `apple/swift-nio` dependency only, bounded failure/shutdown, and full `EchoForgeTests` passing under Swift 6 (`-warnings-as-errors`). |
