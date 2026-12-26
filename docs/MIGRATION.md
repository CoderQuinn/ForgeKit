# Migration Guide

This document records the consolidation of five standalone public networking packages into the `ForgeKit` SwiftPM monorepo (`CoderQuinn/ForgeKit#3`).

## Provenance & Rollback Mapping

| Batch | Products / Modules | Upstream Repository | Source SHA (`main`) | Historical Tags | Upstream Issues |
|---|---|---|---|---|---|
| 1 | `ForgeBase`, `ForgeBaseC` | `https://github.com/CoderQuinn/ForgeBase` | `9c4a6cf944740039d5c465494a64fc07bd02c251` | `v0.3.0`, `v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1` | [ForgeBase#13](https://github.com/CoderQuinn/ForgeBase/issues/13), [ForgeBase#17](https://github.com/CoderQuinn/ForgeBase/issues/17) |
| 2 | `ForgeLogKit`, `ForgeLogKitC`, `ForgeLogKitOC` (Apple) | `https://github.com/CoderQuinn/ForgeLogKit` | `d06cb6c6eaae9b1101e63056de1831eaae74348a` | `0.2.0`, `0.1.0` | [ForgeLogKit#18](https://github.com/CoderQuinn/ForgeLogKit/issues/18) |
| 3 | `TunForge`, `TunForgeCore`, `Lwip` (Apple) | `https://github.com/CoderQuinn/TunForge` | `f6c3fdc5aba3f4ffbfc7ed8d311c2376b9ff7994` | `v0.5.1`, `v0.5.0`, `v0.4.0`, `v0.3.1`, `v0.3.0`, `0.0.4`, `0.0.3`, `0.0.1` | [TunForge#88](https://github.com/CoderQuinn/TunForge/issues/88) |
| 4 | `EchoForge` | `https://github.com/CoderQuinn/EchoForge` | `ba418ae2c9aff5971f6ad399415af57f45e3b9c3` | `v0.4.0`, `v0.3.0`, `0.2.0`, `0.1.0` | [EchoForge#50](https://github.com/CoderQuinn/EchoForge/issues/50) |
| 5 | `ForgeRuleCore` (`GeoMMDBBridge`, `libmaxminddb`) | `https://github.com/CoderQuinn/ForgeRuleCore` | `d4222f61b9d2cc0121c6a33eabe1dfef4637d4f5` | *(none)* | [ForgeRuleCore#16](https://github.com/CoderQuinn/ForgeRuleCore/issues/16) |

### Product & Import Compatibility

Consumers keep original module `import` statements unchanged while switching package dependencies from the five standalone repository URLs to `https://github.com/CoderQuinn/ForgeKit.git`:

- **Aggregate product**: Depending on `.product(name: "ForgeKit", package: "ForgeKit")` exposes `ForgeKit` and every platform-available Swift module (`ForgeBase`, `ForgeLogKit`, `EchoForge`, `ForgeRuleCore`, plus `TunForge` on Apple) for direct `import` without re-export symbol pollution.
- **Standalone compatibility products**: `ForgeBase`, `ForgeBaseC`, `ForgeLogKit`, `ForgeLogKitC`, `EchoForge`, `ForgeRuleCore`, and (on Apple) `ForgeLogKitOC`, `TunForge`, `TunForgeCore` preserve original standalone product names.
- **No nested manifests or legacy dependencies**: `ForgeRuleCore` inner `Sources/` and `Tests/` map directly into the root `ForgeKit` manifest with zero nested `Package.swift` files and zero remote or local dependencies on legacy standalone `Forge*` packages. `Lwip` exists as a single vendored C target on Apple.

### Platform Support Scope

- **Apple (macOS 13+, iOS 15+)**: Full feature set across all five modules:
  - `ForgeBase` / `ForgeBaseC`: Full APIs using Apple `Network.IPv4Address`.
  - `ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC`: Full Unified Logging (`os.log`), redaction, structured field formatting, concurrent C/ObjC handle lifecycle, and Objective-C wrapper. No persistent log export is invented beyond upstream scope.
  - `TunForge` / `TunForgeCore` / `Lwip`: Full vendored lwIP (`src` + `custom`), `LWIP_IOS`/`LWIP_MACOS` and `TUNFORGE_DEBUG`/`TUNFORGE_RELEASE` macros, Objective-C runtime/stack/TCP connection core, and Swift surface.
  - `EchoForge`: Full DNS sniffer, parser, message builder, fake-IP pool, cache, circuit breaker, UDP relay, and `DNSService` using public `apple/swift-nio` (`NIO`, `NIOCore`, `NIOPosix`) without unused `swift-nio-transport-services` and without default runtime interception.
  - `ForgeRuleCore` / `GeoMMDBBridge` / `libmaxminddb`: Full rule engine, matchers, field routing compiler, App Group bundle loader, and MMDB reader (`maxminddb.c`, `data-pool.c`).
- **Linux (Swift 6.4.4 CI)**: Genuinely usable portable subset:
  - `ForgeBase` / `ForgeBaseC`: Full portable APIs using a tested non-Apple `ForgeBase.IPv4Address` compatibility type.
  - `ForgeLogKit` / `ForgeLogKitC`: Portable non-`os.log` backend preserving secret redaction, structured formatting, subsystem configuration, and thread-safe C handle lifecycle.
  - `EchoForge`: Full DNS stack using `apple/swift-nio` and `ForgeBase.IPv4Address`.
  - `ForgeRuleCore` / `GeoMMDBBridge` / `libmaxminddb`: Full rule engine, matchers, field routing compiler, resource-directory bundle assembly, and MMDB reader. Apple App Group container lookup (`containerURL(forSecurityApplicationGroupIdentifier:)`) is isolated to Apple platforms and returns `.invalidAppGroupIdentifier` on non-Apple platforms unless a custom `containerURLResolver` is injected.
  - `ForgeLogKitOC`, `Lwip`, `TunForgeCore`, `TunForge`: Apple-only (require Objective-C/Foundation, `mach_absolute_time`, and Apple libdispatch) and isolated by platform conditions in `Package.swift`.

### Third-Party Notices

See [`NOTICE`](../NOTICE) for complete attribution and third-party license terms, including:
- Vendored lwIP BSD-3-Clause and per-file PPP notices, including the NetBSD 4-clause BSD advertising acknowledgment requirement (`Sources/Lwip/src/netif/ppp/pppoe.c` and `Sources/Lwip/src/include/netif/ppp/pppoe.h`) and UC Berkeley notice (`vj.c`/`vj.h`).
- External public dependency `apple/swift-nio` (Apache-2.0).
- Vendored `libmaxminddb` (Apache-2.0, plus BSD-3-Clause compatibility helpers in `maxminddb-compat-util.h`).
- MaxMind-DB test fixtures (MIT, `Tests/ForgeRuleCoreTests/Fixtures/LICENSE-MaxMind-DB.txt`).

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

// ForgeRuleCore rollback (no prior release tag)
.package(url: "https://github.com/CoderQuinn/ForgeRuleCore.git", revision: "d4222f61b9d2cc0121c6a33eabe1dfef4637d4f5")
```

## External Consumer Verification

After pushing a candidate commit to `https://github.com/CoderQuinn/ForgeKit.git`, verify external SwiftPM consumption in an isolated temporary directory with empty caches against the exact 40-character GitHub SHA (no local substitution):

```bash
python3 Scripts/verify-external-consumer.py --revision <40-char-github-sha>
```

This builds and executes both `AggregateProbe` (depending solely on the `ForgeKit` product) and `CompatCProbe` (depending on standalone compatibility products including C/ObjC targets) in both Debug and Release configurations with `-Xswiftc -warnings-as-errors`, invoking all five modules and auditing `Package.resolved` and the checked-out manifest.

## Acceptance Verification Record

The table below distinguishes the pinned standalone upstream repository state from verification performed in the destination `ForgeKit` monorepo:

| Module | Original Upstream Repo Record | Destination `ForgeKit` Monorepo Record |
|---|---|---|
| `ForgeBase` / `ForgeBaseC` | Pinned `main` at `9c4a6cf944740039d5c465494a64fc07bd02c251`; historical tags `v0.3.0`, `v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1`; tracked in `CoderQuinn/ForgeBase#13` and `#17`. | Imported in Batch 1; full upstream tests plus non-zero-offset `[1, 2, 3, 4]` `payloadBuffer` and portable `IPv4Address` checks verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. Linux CI and remote GitHub consumer run after push. |
| `ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC` | Pinned `main` at `d06cb6c6eaae9b1101e63056de1831eaae74348a`; historical tags `0.2.0`, `0.1.0`; tracked in `CoderQuinn/ForgeLogKit#18`. | Imported in Batch 2 with `ForgeLogKitCTestSupport`, `ObjCRedactionHarness/canaries.json`, redaction, structured fields, C/ObjC concurrency teardown tests, and portable Linux C/Swift isolation; verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. Linux CI and remote GitHub consumer run after push. |
| `TunForge` / `TunForgeCore` / `Lwip` | Pinned `main` at `f6c3fdc5aba3f4ffbfc7ed8d311c2376b9ff7994`; historical tags `v0.5.1`, `v0.5.0`, `v0.4.0`, `v0.3.1`, `v0.3.0`, `0.0.4`, `0.0.3`, `0.0.1`; tracked in `CoderQuinn/TunForge#88`. | Single copy imported in Batch 3 with vendored lwIP `src` + `custom`, macros, header search paths, excludes, all `TunForgeCoreTests` (ObjC repeatable start/stop & TCP) and `TunForgeTests` (Swift), and lwIP/NetBSD `NOTICE` clauses; verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. iOS CI build and remote GitHub consumer run after push. |
| `EchoForge` | Pinned `main` at `ba418ae2c9aff5971f6ad399415af57f45e3b9c3`; historical tags `v0.4.0`, `v0.3.0`, `0.2.0`, `0.1.0`; tracked in `CoderQuinn/EchoForge#50`. | Imported in Batch 4 with Swift 6 strict concurrency fixes, `FORGELOG_DISABLED` Release macro, public `apple/swift-nio` dependency only, bounded failure/shutdown, and full `EchoForgeTests`; verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. Linux CI and remote GitHub consumer run after push. |
| `ForgeRuleCore` (`GeoMMDBBridge`, `libmaxminddb`) | Pinned `main` at `d4222f61b9d2cc0121c6a33eabe1dfef4637d4f5`; no prior release tags; tracked in `CoderQuinn/ForgeRuleCore#16`. | Inner `Sources/` and `Tests/` imported in Batch 5 with `GeoMMDBBridge`, `libmaxminddb` (`maxminddb.c`, `data-pool.c`, macros, Apache-2.0), `Fixtures` (MIT), MMDB `214.78.120.1 -> US`, bad rule diagnostics, missing data errors, and zero nested manifests or legacy dependencies; verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. Linux CI and remote GitHub consumer run after push. |
