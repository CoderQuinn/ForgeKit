# ForgeKit

Foundation for reusable networking components in Swift.

## Status

Swift 6 strict-concurrency monorepo consolidating reusable networking modules with Apple (macOS 13+ / iOS 15+) and Linux CI/CD.

### Modules & Products

- **`ForgeKit`** (aggregate library product): Exposes `ForgeKit` alongside all platform-available Swift modules for direct `import`.
- **`ForgeBase` / `ForgeBaseC`** (Apple + Linux): IPv4/CIDR utilities, packet buffers/views, and UDP/IPv4 packet construction. Uses `Network.IPv4Address` on Apple and a tested compatible `IPv4Address` type on Linux.
- **`ForgeLogKit` / `ForgeLogKitC` / `ForgeLogKitOC`** (Swift & C on Apple + Linux; ObjC on Apple): Privacy-aware structured logging and secret redaction. Apple uses Unified Logging and offers an Objective-C adapter. On Linux, Swift and C write bounded, single-line records to local stderr. Public messages redact recognized secrets. Private records show only the level and `<private>`, hiding the category, fields and message.
- **`TunForge` / `TunForgeCore` / `Lwip`** (Apple: macOS 13+ / iOS 15+): Single vendored lwIP engine, Objective-C neutral runtime and TCP stack core, and Swift facade. Configure `TFGlobalScheduler` once before first use. See [TunForge startup](docs/MIGRATION.md#tunforge-startup) for queue and lifecycle requirements.
- **`EchoForge`** (Apple + Linux): DNS fast sniffer, RFC 1035 parser/builder, fake-IP pool, cache, circuit breaker, UDP relay, and `DNSService` built on public `apple/swift-nio` (no default runtime interception).
- **`ForgeRuleCore`** (Apple + Linux): Domain/IP/GeoSite/GeoIP rule engine, field routing compiler, bundle loader, and vendored `libmaxminddb` + `GeoMMDBBridge` MMDB country lookup. Apple App Group container resolution is isolated to Apple platforms.

See [`docs/MIGRATION.md`](docs/MIGRATION.md) for upstream provenance, rollback instructions, and platform scope, and [`NOTICE`](NOTICE) for attribution and third-party license terms.

## Requirements

- Swift tools-version `6.3` (CI toolchains include **Xcode 26.6 / Apple Swift 6.3.3** on macOS & iOS and **Swift 6.4.4** on Linux)
- Swift 6 language mode and `NonisolatedNonsendingByDefault` on all Swift targets (no `unsafeFlags`, no global `@MainActor` default isolation)
- macOS 13+ / iOS 15+ (plus Linux via SwiftPM); external public dependency: [`apple/swift-nio`](https://github.com/apple/swift-nio) (used by `EchoForge`)

## Concurrency Policy

All Swift targets use Swift 6 strict concurrency with `NonisolatedNonsendingByDefault`:

- **`async`/`await`**: Use native `async`/`await` APIs; avoid completion-handler wrappers and blocking waits.
- **`Sendable`**: Values crossing isolation boundaries must be safely `Sendable`; do not introduce `@unchecked Sendable` or `nonisolated(unsafe)` in the baseline.
- **Isolation**: No global `@MainActor` default isolation. Isolate shared mutable state in explicit `actor` types; plain `nonisolated async` functions inherit caller isolation by default.
- **`@concurrent`**: Opt in explicitly with `@concurrent` when work should leave the caller's actor for the concurrent pool.
- **Structured tasks & cancellation**: Prefer structured concurrency (`async let`, task groups) over unstructured tasks and avoid `Task.detached`. Support deterministic cooperative cancellation without sleep-based sync.

## Local Checks

Open `Package.swift` in Xcode or run the following commands from the package root. The Debug command passes both `-Xcc` flags to Clang to include C and Objective-C code in coverage reports.

```bash
swift package describe
swift test --configuration debug --enable-code-coverage -Xswiftc -warnings-as-errors \
  -Xcc -fprofile-instr-generate -Xcc -fcoverage-mapping
swift test --configuration release -Xswiftc -warnings-as-errors
```

On macOS, run the standalone ForgeLogKit redaction harness to check the C and Objective-C logging paths against the [shared test cases](Tests/ObjCRedactionHarness/canaries.json). Add `--coverage` to export `.build/objc-redaction/harness.lcov`.

```bash
./Scripts/test-objc-redaction.sh
```

Check the public dependency graph and native inputs from the package root with Python 3.9+, SwiftPM and Clang. Resolve first to generate the local `Package.resolved`.

```bash
swift package resolve
python3 -B Scripts/verify_public_boundary.py
python3 -B Scripts/test_public_boundary.py
```

To [verify an external consumer](docs/MIGRATION.md#external-consumer-verification), set `FORGEKIT_SHA` to a full 40-character commit SHA pushed to the official GitHub repository. Each invocation starts with empty caches and runs both probes in Debug and Release.

```bash
python3 -B Scripts/verify-external-consumer.py --revision "$FORGEKIT_SHA"
```

On macOS with Xcode 26.6, run unsigned Debug and Release builds for a generic iOS device after the boundary checks. Xcode can replace `Package.resolved`. The project-specific setting adds `-warnings-as-errors` only to ForgeKit's Swift targets and preserves inherited flags. This avoids a conflict with `-suppress-warnings` on external packages such as `swift-nio`.

```bash
for config in Debug Release; do
  xcodebuild build \
    -scheme ForgeKit \
    -configuration "$config" \
    -destination 'generic/platform=iOS' \
    -derivedDataPath .build/xcode-ios \
    CODE_SIGNING_ALLOWED=NO \
    'OTHER_SWIFT_FLAGS=$(inherited) $(CI_SWIFT_FLAGS_$(PROJECT_NAME))' \
    CI_SWIFT_FLAGS_ForgeKit=-warnings-as-errors
done
```

## CI & Release Process

Workflow: [`.github/workflows/ci-cd.yml`](.github/workflows/ci-cd.yml).

### Continuous Integration

Runs on `pull_request`, pushes to `main`, and `workflow_dispatch` on read-only runners (`contents: read`, `persist-credentials: false`, pinned action SHA and container digest). Both jobs verify `git HEAD == GITHUB_SHA`:

- **macOS & iOS (`macos-26`)** pins `DEVELOPER_DIR=/Applications/Xcode_26.6.app/Contents/Developer`, verifies **Xcode 26.6** and **Apple Swift 6.3.3**, and runs `swift package describe`. In both Debug and Release, CI runs `swift test -Xswiftc -warnings-as-errors` and builds for `generic/platform=iOS` with `CODE_SIGNING_ALLOWED=NO`. Each iOS build fails if the Swift driver log lacks `-warnings-as-errors` for any of the six first-party Swift modules. The macOS job also runs the standalone Objective-C redaction harness once after the Swift tests.
- **Linux (`ubuntu-24.04`, pinned `swift:6.4.4` container)**: asserts **Swift 6.4.4**, runs `swift package describe`, and Debug & Release `swift test -Xswiftc -warnings-as-errors`.

Both jobs check the public dependency graph and native sources, then run the boundary tests. For pull requests, these checks and the Swift tests use GitHub's test merge commit. Both jobs also run the external consumer with empty caches against the exact head SHA of a same-repository PR or the pushed SHA on `CoderQuinn/ForgeKit` main. Fork PRs skip only the external consumer because their head commits may be unavailable from the official repository.

### Manual Release Steps

Releases are never published automatically on push or tag creation.

> **Important (SwiftPM & Tag Protection):** SwiftPM discovers package versions directly from Git tags, so pushing a `vMAJOR.MINOR.PATCH` tag makes that version resolvable by SwiftPM consumers **before** the GitHub Release is published. Protect `v*` tags with repository tag protection / rulesets to prevent unauthorized creation, retargeting, or deletion.

1. Merge the target commit to `main`, then create and push a preexisting stable SemVer tag (`vMAJOR.MINOR.PATCH`, annotated or lightweight) pointing to that exact `main` commit SHA.
2. **Dry run**: run **Actions → CI / CD → Run workflow** on `main` with `tag: vMAJOR.MINOR.PATCH` and `publish: false` (default). Runs both CI jobs and read-only `release-verify` (no checkout).
3. **Publish**: run the same workflow on `main` with `tag: vMAJOR.MINOR.PATCH` and `publish: true`. After `macos`, `linux`, and `release-verify` pass on the same SHA, `release-publish` (`contents: write`, no checkout) repeats the exact tag/`main`/release verification immediately before `gh release create --verify-tag --generate-notes`.

### Safeguards & Scope

- **Branch & tag checks**: `refs/heads/main` only with `HEAD == tested SHA`; preexisting stable `vMAJOR.MINOR.PATCH` tags only (annotated tags dereferenced to the exact tested commit). CI never creates tags.
- **No overwrite**: Rejects any existing published or draft GitHub Release for the target tag.
- **Least privilege**: Only `release-publish` has `contents: write`; release jobs perform no checkout or build and pass all inputs via `env`.
- **Scope**: Publishes a GitHub source release with generated notes only (no binaries, XCFrameworks, or registry publication).

## License

Licensed under the [Apache-2.0 License](LICENSE).
