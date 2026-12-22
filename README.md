# ForgeKit

Foundation for reusable networking components in Swift.

## Status

ForgeKit is in its initial Swift 6 concurrency and CI/CD baseline stage. This repository currently provides the standalone Swift Package Manager scaffold, Swift 6 concurrency verification tests, and GitHub Actions CI/CD; no public networking APIs have been implemented yet.

## Requirements

- Swift tools-version `6.3` (Swift 6.3.3+ with Xcode 26.6 on Apple platforms; verified on Swift 6.4.4 on Linux)
- Swift 6 language mode on all targets (complete concurrency checking enabled inherently)
- `NonisolatedNonsendingByDefault` enabled consistently for library and test targets via safe `SwiftSetting`s (no `unsafeFlags`, no global `@MainActor` default isolation)
- macOS 13+ / iOS 15+ (plus Linux via SwiftPM)
- No external dependencies

## Concurrency Policy

All targets in `ForgeKit` are configured with Swift 6 language mode and the `NonisolatedNonsendingByDefault` upcoming feature:

- **`async`/`await`**: Use native `async`/`await` APIs as the standard asynchronous contract; avoid completion-handler wrappers and blocking waits.
- **`Sendable`**: All values crossing isolation boundaries must be safely `Sendable` under Swift 6 strict concurrency checking. Do not introduce `@unchecked Sendable` or `nonisolated(unsafe)` in the baseline.
- **Actor isolation & caller-isolation inheritance**: Do not enable global `@MainActor` default isolation. Isolate mutable shared state inside explicit `actor` types. With `NonisolatedNonsendingByDefault`, plain `nonisolated async` functions inherit the caller's isolation by default instead of hopping off the caller's actor.
- **Explicit `@concurrent` where needed**: Functions that intentionally need to leave the caller's actor and execute on the concurrent executor pool (for example, CPU-bound or parallel background work) must opt in explicitly with `@concurrent`.
- **Structured child tasks & cancellation**: Prefer structured concurrency (`async let`, `withTaskGroup`, `withThrowingTaskGroup`) over unstructured tasks, and avoid `Task.detached`. Support cooperative cancellation deterministically via `Task.isCancelled`, `Task.checkCancellation()`, and `withTaskCancellationHandler` without relying on sleep-based synchronization.

## Local Checks

Open the package directly in Xcode:

```bash
open Package.swift
```

Or run local SwiftPM verification checks from the command line:

```bash
swift package describe
swift test --configuration debug -Xswiftc -warnings-as-errors
swift test --configuration release -Xswiftc -warnings-as-errors
```

To verify the unsigned generic iOS device build locally on macOS with Xcode:

```bash
xcodebuild build \
  -scheme ForgeKit \
  -configuration Debug \
  -destination 'generic/platform=iOS' \
  -derivedDataPath .build/xcode-ios \
  CODE_SIGNING_ALLOWED=NO \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=YES

xcodebuild build \
  -scheme ForgeKit \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath .build/xcode-ios \
  CODE_SIGNING_ALLOWED=NO \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
```

## CI & Release Process

CI and manual release publishing live in a single workflow: [`.github/workflows/ci-cd.yml`](.github/workflows/ci-cd.yml).

### Continuous Integration

Runs automatically on `pull_request`, pushes to `main`, and manual `workflow_dispatch` on read-only hosted runners (`contents: read`, `persist-credentials: false`, pinned action SHA and container digest):

- **macOS & iOS (`macos-26`, default Xcode 26.6)**: `swift package describe`, Debug & Release `swift test -Xswiftc -warnings-as-errors`, and unsigned Debug & Release generic iOS device builds (`CODE_SIGNING_ALLOWED=NO`, `SWIFT_TREAT_WARNINGS_AS_ERRORS=YES`).
- **Linux (`ubuntu-24.04`, pinned `swift:6.4.4` container)**: verifies `Swift version 6.4.4`, `swift package describe`, and Debug & Release `swift test -Xswiftc -warnings-as-errors`.

### Manual Release Steps

Releases are never published automatically on push or tag creation. To publish a release:

1. Ensure the target commit is merged to `main` and create and push a stable SemVer tag (`vMAJOR.MINOR.PATCH`, annotated or lightweight) pointing to that exact `main` commit SHA.
2. Run a **read-only dry run** via **Actions → CI / CD → Run workflow** on `main` with:
   - `tag`: `vMAJOR.MINOR.PATCH`
   - `publish`: `false` (default)
   This executes both CI jobs on `main` and runs `release-verify` (`contents: read`, no repo checkout) to confirm the tag, `main` HEAD SHA, and absence of an existing release.
3. Run the **publish** workflow via **Actions → CI / CD → Run workflow** on `main` with:
   - `tag`: `vMAJOR.MINOR.PATCH`
   - `publish`: `true`
   Only after `macos`, `linux`, and `release-verify` succeed on the same commit SHA does `release-publish` recheck all preconditions via `gh api` and publish the GitHub source release using `gh release create --verify-tag --generate-notes`.

### Release Limits and Safeguards

- **Branch restriction**: Only `refs/heads/main` is eligible for release verification and publishing; moved `main` (`HEAD != tested SHA`) is rejected.
- **Tag restriction**: Only preexisting stable `vMAJOR.MINOR.PATCH` tags pointing to the exact tested `main` commit SHA (including dereferenced annotated tags) are accepted. Missing, invalid, prerelease, build-metadata, or mismatched tags are rejected, and CI never creates tags.
- **Idempotency / no overwrite**: Existing GitHub releases (published or draft) for the target tag are rejected.
- **Least privilege**: Only the gated `release-publish` job has `contents: write`. It performs no repository checkout and runs no repository build code; all workflow inputs are passed through environment variables with no direct expression interpolation in shell scripts.
- **Scope**: Currently publishes a GitHub source release with generated release notes only (no prebuilt binaries, XCFrameworks, or package registry publication).

## License

Licensed under the [Apache-2.0 License](LICENSE).
