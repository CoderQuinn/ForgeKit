# ForgeKit

Foundation for reusable networking components in Swift.

## Status

ForgeKit is in its initial bootstrap stage. This repository currently provides the minimal Swift Package Manager layout and an import smoke test; no public networking APIs have been implemented yet.

## Requirements

- Swift 5.9+
- macOS 13+ / iOS 15+
- No external dependencies

## Opening and Testing

Open the package directly in Xcode:

```bash
open Package.swift
```

Or inspect and test from the command line using Swift Package Manager:

```bash
swift package describe
swift test
swift test -c release
```

## License

Licensed under the [Apache-2.0 License](LICENSE).
