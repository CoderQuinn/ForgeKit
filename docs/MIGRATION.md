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
  - `ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC`: Unified Logging (`os.log`), redaction, structured fields and a shared C/Objective-C handle lifecycle.
  - `TunForge` / `TunForgeCore` / `Lwip`: Full vendored lwIP (`src` + `custom`), `LWIP_IOS`/`LWIP_MACOS` and `TUNFORGE_DEBUG`/`TUNFORGE_RELEASE` macros, Objective-C runtime/stack/TCP connection core, and Swift surface.
  - `EchoForge`: Full DNS sniffer, parser, message builder, fake-IP pool, cache, circuit breaker, UDP relay, and `DNSService` using public `apple/swift-nio` (`NIO`, `NIOCore`, `NIOPosix`) without unused `swift-nio-transport-services` and without default runtime interception.
  - `ForgeRuleCore` / `GeoMMDBBridge` / `libmaxminddb`: Full rule engine, matchers, field routing compiler, App Group bundle loader, and MMDB reader (`maxminddb.c`, `data-pool.c`).
- **Linux (Swift 6.4.4 CI)**
  - `ForgeBase` / `ForgeBaseC`: Full portable APIs using a tested non-Apple `ForgeBase.IPv4Address` compatibility type.
  - `ForgeLogKit` / `ForgeLogKitC`: Swift and C write bounded, single-line records to local stderr. Public messages redact recognized secrets. Private records contain only the level and `<private>`. The category, structured fields and message stay hidden.
  - `EchoForge`: Full DNS stack using `apple/swift-nio` and `ForgeBase.IPv4Address`.
  - `ForgeRuleCore` / `GeoMMDBBridge` / `libmaxminddb`: Use `GeoSiteDB(jsonURL:)` and `MMDBCountryLookup(url:)` with local files to build the rule engine. The public App Group loader throws `.invalidAppGroupIdentifier` on Linux.
  - `ForgeLogKitOC`, `Lwip`, `TunForgeCore`, `TunForge`: Apple-only (require Objective-C/Foundation, `mach_absolute_time`, and Apple libdispatch) and isolated by platform conditions in `Package.swift`.

### TunForge startup

On Apple platforms, add the `TunForgeCore` product for `TFGlobalScheduler`. Configure it once with two active serial queues **before** accessing the shared runtime or stack. The packet queue owns lwIP state. The connections queue delivers stack-level accept callbacks.

```swift
import Dispatch
import TunForgeCore

let scheduler = TFGlobalScheduler.shared()
scheduler.configure(
    withPacketsQueue: DispatchQueue(label: "example.packets"),
    connectionsQueue: DispatchQueue(label: "example.connections")
)
scheduler.packetsPerformSync { TFIPStack.default().start() }
// At shutdown, use the same lifecycle owner on the packet queue.
scheduler.packetsPerformSync { TFIPStack.default().stop() }
```

If you use the neutral runtime directly, call its lifecycle methods inside `performSync`. While `TFIPStack` owns the runtime, start and stop only through the stack.

### Third-Party Notices

See [`NOTICE`](../NOTICE) for complete attribution and third-party license terms, including:
- Vendored lwIP BSD-3-Clause and per-file PPP notices, including the NetBSD 4-clause BSD advertising acknowledgment requirement (`Sources/Lwip/src/netif/ppp/pppoe.c` and `Sources/Lwip/src/include/netif/ppp/pppoe.h`) and UC Berkeley notice (`vj.c`/`vj.h`).
- External public dependency `apple/swift-nio` (Apache-2.0).
- Vendored `libmaxminddb` (Apache-2.0, plus BSD-3-Clause compatibility helpers in `maxminddb-compat-util.h`).
- MaxMind-DB test fixtures (MIT, `Tests/ForgeRuleCoreTests/Fixtures/LICENSE-MaxMind-DB.txt`).

### Rollback

For a consumer that still uses the imported APIs, pin the standalone source revisions below. For `FBUDPIPPacketBuilder.buildUDPIPv4` with `payloadBuffer:` and `FBPacketBuffer.withUnsafeReadableBytes`, use ForgeBase `9c4a6cf944740039d5c465494a64fc07bd02c251`. Both APIs are absent from ForgeBase `v0.3.0`. The historical tags in the provenance table are only for restoring consumers that worked with those releases.

1. Restore the consumer's pre-migration `Package.swift` (or Xcode package references), product links, and matching `Package.resolved` together from the same known-good revision. Restore the original lockfile at its original location, including for an Xcode workspace. Remove ForgeKit product references so the same modules cannot be linked twice.
2. Check the restored pins against the APIs the consumer still calls. For an exact historical rollback, restore the corresponding consumer code as well. For a consumer keeping newer APIs, use the applicable source pins below. If the old lockfile pins an incompatible tag, deliberately resolve the changed revisions, review the lockfile diff and keep the updated lockfile with the manifest. A missing or regenerated lockfile cannot establish an exact historical rollback.
3. Verify the resolved revisions and run the consumer's Debug and Release checks on each supported platform. The standalone snapshots predate ForgeKit's portability changes. Verify platform support and transitive version constraints before deploying.

```swift
// ForgeBase with payloadBuffer: and withUnsafeReadableBytes
.package(url: "https://github.com/CoderQuinn/ForgeBase.git", revision: "9c4a6cf944740039d5c465494a64fc07bd02c251")

// ForgeLogKit rollback
.package(url: "https://github.com/CoderQuinn/ForgeLogKit.git", revision: "d06cb6c6eaae9b1101e63056de1831eaae74348a")

// TunForge rollback
.package(url: "https://github.com/CoderQuinn/TunForge.git", revision: "f6c3fdc5aba3f4ffbfc7ed8d311c2376b9ff7994")

// EchoForge rollback
.package(url: "https://github.com/CoderQuinn/EchoForge.git", revision: "ba418ae2c9aff5971f6ad399415af57f45e3b9c3")

// ForgeRuleCore rollback (no prior release tag)
.package(url: "https://github.com/CoderQuinn/ForgeRuleCore.git", revision: "d4222f61b9d2cc0121c6a33eabe1dfef4637d4f5")
```

## External Consumer Verification

From the repository root, run the local checks with Python 3.9+, SwiftPM and Clang. The tests cover dependency substitution, duplicate targets, missing native inputs and a duplicate-symbol link failure.

[`Scripts/native-files.txt`](../Scripts/native-files.txt) lists the production native sources, headers and module maps under `Sources/`, one case-sensitive path per line. Both hosts check the full inventory, including Apple files on Linux and vendored lwIP files intentionally excluded from compilation. Each host also checks the native target selections present in its SwiftPM manifest. For a deliberate native import change, review additions and removals against the upstream revision, update the sorted list and review any changes to the three lwIP exclusions in the verifier.

```bash
swift package resolve
python3 -B Scripts/verify_public_boundary.py
python3 -B Scripts/test_public_boundary.py
```

For a published commit, set `FORGEKIT_SHA` to its full lowercase SHA and run the following command separately on macOS and Linux.

```bash
python3 -B Scripts/verify-external-consumer.py --revision "$FORGEKIT_SHA"
```

The verifier starts with empty caches and ignores global Git URL rewrites. It checks the consumer’s generated `Package.resolved`, checkout origins and revisions, and the fetched ForgeKit manifest and native files. The only direct dependency of ForgeKit is `apple/swift-nio`. Its allowed transitive packages are `swift-atomics`, `swift-collections` and `swift-system`, all from Apple on GitHub.

`AggregateProbe` uses only the `ForgeKit` product. `CompatCProbe` uses the compatibility products, including C and, on macOS, Objective-C and TunForge. It also imports `NIOCore` and `NIOPosix` directly from the same `https://github.com/apple/swift-nio.git` dependency as ForgeKit, with the same version range (from `2.0.0`). The lockfile must contain one shared SwiftNIO pin. The report records its version and revision.

On both platforms, `CompatCProbe` binds a silent UDP peer to an ephemeral port on `127.0.0.1` and starts the public `DNSUpstreamUDPRelay`. It verifies delivery of two distinct queries. The first must fail with `.timeout`. After the peer receives the second query, the probe stops the relay while that query is pending and requires `.stopped`. Each wait has a five-second limit, including event loop shutdown. The DNS check sends no queries outside loopback.

Both probes run in Debug and Release with `-Xswiftc -warnings-as-errors`. macOS checks two start/stop cycles each for the runtime and stack. Linux checks private log records from both Swift and C alongside other stderr output. Progress goes to stderr and the JSON report goes to stdout.

## Acceptance Verification Record

The table records the original imports and local macOS checks. Verify hosted CI and external consumer results separately for each candidate SHA.

| Module | Original Upstream Repo Record | Destination `ForgeKit` Monorepo Record |
|---|---|---|
| `ForgeBase` / `ForgeBaseC` | Pinned `main` at `9c4a6cf944740039d5c465494a64fc07bd02c251`; historical tags `v0.3.0`, `v0.2.1`, `v0.2.0`, `0.1.0`, `0.0.1`; tracked in `CoderQuinn/ForgeBase#13` and `#17`. | Imported in Batch 1; full upstream tests plus non-zero-offset `[1, 2, 3, 4]` `payloadBuffer` and portable `IPv4Address` checks verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. |
| `ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC` | Pinned `main` at `d06cb6c6eaae9b1101e63056de1831eaae74348a`; historical tags `0.2.0`, `0.1.0`; tracked in `CoderQuinn/ForgeLogKit#18`. | Imported in Batch 2 with `ForgeLogKitCTestSupport`, `ObjCRedactionHarness/canaries.json`, redaction, structured fields, C/ObjC concurrency teardown tests, and portable Linux C/Swift isolation; verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. |
| `TunForge` / `TunForgeCore` / `Lwip` | Pinned `main` at `f6c3fdc5aba3f4ffbfc7ed8d311c2376b9ff7994`; historical tags `v0.5.1`, `v0.5.0`, `v0.4.0`, `v0.3.1`, `v0.3.0`, `0.0.4`, `0.0.3`, `0.0.1`; tracked in `CoderQuinn/TunForge#88`. | Single copy imported in Batch 3 with vendored lwIP `src` + `custom`, macros, header search paths, excludes, all `TunForgeCoreTests` (ObjC repeatable start/stop & TCP) and `TunForgeTests` (Swift), and lwIP/NetBSD `NOTICE` clauses; verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. |
| `EchoForge` | Pinned `main` at `ba418ae2c9aff5971f6ad399415af57f45e3b9c3`; historical tags `v0.4.0`, `v0.3.0`, `0.2.0`, `0.1.0`; tracked in `CoderQuinn/EchoForge#50`. | Imported in Batch 4 with Swift 6 strict concurrency fixes, `FORGELOG_DISABLED` Release macro, public `apple/swift-nio` dependency only, bounded failure/shutdown, and full `EchoForgeTests`; verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. |
| `ForgeRuleCore` (`GeoMMDBBridge`, `libmaxminddb`) | Pinned `main` at `d4222f61b9d2cc0121c6a33eabe1dfef4637d4f5`; no prior release tags; tracked in `CoderQuinn/ForgeRuleCore#16`. | Inner `Sources/` and `Tests/` imported in Batch 5 with `GeoMMDBBridge`, `libmaxminddb` (`maxminddb.c`, `data-pool.c`, macros, Apache-2.0), `Fixtures` (MIT), MMDB `214.78.120.1 -> US`, bad rule diagnostics, missing data errors, and zero nested manifests or legacy dependencies; verified in Debug (with coverage) and Release (`-Xswiftc -warnings-as-errors`) on Apple macOS. |
