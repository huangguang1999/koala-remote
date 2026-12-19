# Contributing to Koala

Thanks for taking the time to improve Koala. This document explains how to
set up a development environment, build and test the project, and open a
pull request. For code rules, read [docs/code-standards.md](docs/code-standards.md);
if you use an AI coding assistant, put [AGENTS.md](AGENTS.md) in its context.

## Requirements

| Tool | Version | Used for |
| --- | --- | --- |
| macOS | 26 or later | Building and running the Mac side |
| Xcode | 27 | Swift toolchain, iOS and macOS SDKs, simulator |
| Swift | 6.4 (shipped with Xcode 27) | Mac command-line tool and shared package |
| XcodeGen | 2.48 or later | Generating `Koala.xcodeproj` from `project.yml` |
| Go | version in `relay/go.mod` (currently 1.27.4) | Building and testing `relay/` |

XcodeGen can be installed with Homebrew (`brew install xcodegen`). The
Swift package targets macOS 26 and iOS 18; the iOS app needs Xcode 27 and
the macOS 26 SDK.

## Building from source

Clone the repository and run the commands from the repository root. The
`Makefile` wraps the common steps:

```bash
make generate    # xcodegen generate
make build-mac   # swift build
make build-ios   # xcodegen generate, then xcodebuild build for generic iOS, unsigned
make test-relay  # go vet and go test -race in relay/
```

You can run the same steps without `make`:

```bash
xcodegen generate
swift build
xcodebuild build -project Koala.xcodeproj -scheme KoalaiOS \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
(cd relay && go vet ./... && go test -race ./...)
```

`Koala.xcodeproj` is generated. Do not edit it by hand; change
`project.yml` and run `xcodegen generate` again.

### Local configuration

Signing identity, Apple Team ID and bundle ID prefix are read from
`Config.xcconfig`, which is ignored by git. To build for a device or install
your own copy:

```bash
cp Config.example.xcconfig Config.xcconfig
```

Then fill in your own values. Without `Config.xcconfig` the project builds
unsigned with placeholder identifiers, which is enough for the simulator,
the command-line tool and tests.

## Running tests

| Suite | Command | Notes |
| --- | --- | --- |
| Shared package and Mac kit | `swift test` | Runs `Tests/KoalaSharedTests` and `Tests/KoalaMacTests`. |
| iOS | `make test-ios` or the equivalent `xcodebuild test` shown by `make help` | Runs `ios/Tests` on an iOS simulator. Pass `IOS_SIMULATOR="iPhone 17"` to pick the simulator by name. |
| Relay | `make test-relay` | Runs `go vet ./...` and `go test -race ./...` in `relay/`. |

`make check` runs the Mac build and tests, the unsigned iOS build, and the
relay checks. Tests must not depend on a physical iPhone, a USB cable or an
external network; see [docs/code-standards.md](docs/code-standards.md) for
the rules on writing tests.

## Opening a pull request

1. Fork the repository and create a branch from the default branch.
2. Keep the change focused on one problem. Unrelated refactors belong in a
   separate pull request.
3. Follow [docs/code-standards.md](docs/code-standards.md). In particular:
   - Protocol changes update the shared code and both the Mac and iOS sides
     together, raise `ProtocolConstants.protocolVersion` when the wire format
     changes, and keep older peers working.
   - Never put a pairing string or key, the unlock password, a relay token,
     or a full relay room identifier in logs, diagnostics, error messages,
     tests or the pull request text.
   - iOS user interface code uses `ios/Interaction/DesignSystem.swift`.
4. Add or update tests for the change, and say in the pull request which
   test fails without the fix.
5. Run the checks that cover your change and paste the results into the
   pull request description. The pull request template lists them.
6. Describe the behavior before and after the change. If the change affects
   the protocol, the pairing flow or the connection paths (USB, LAN, relay),
   say which combinations you tested.

## Reporting bugs and requesting features

Use the issue templates in the repository. When reporting a bug, include the
Koala version, your iPhone model and iOS version, your Mac model and macOS
version, and the connection type. Never paste a pairing string, a QR code
screenshot, or a relay token into an issue; redact them from logs and
diagnostics first. Connection diagnostics copied from the iOS app are already
redacted and are safe to attach.

## Code of conduct

Be respectful and constructive; this project follows the
[Contributor Covenant](https://www.contributor-covenant.org/version/2/1/code_of_conduct/).
