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
| iOS | `make test-ios` | Runs `ios/Tests` on an iOS simulator. Without `IOS_SIMULATOR` it picks the first available simulator named `iPhone…` on the newest iOS runtime; pass `IOS_SIMULATOR="iPhone 17"` to choose one by name. The result bundle is written to `build/ios-tests.xcresult`. |
| Relay | `make test-relay` | Runs `gofmt -l`, `go vet ./...` for Linux and for macOS, and `go test -race ./...` in `relay/`. The relay tests can only dial loopback addresses (`relay/offline_test.go`). |
| Relay build | `make build-relay` | Cross-compiles every target listed in `relay/build.sh` into `relay/dist/` and writes `SHA256SUMS`. |
| Repository scripts | `make test-scripts` | Runs `scripts/tests/test-leak-scan.sh`, the tests of the leak scanner, and `scripts/tests/test-website-build.sh`, the tests of `website/build.sh`. |
| Source guards | `make guards` | Runs `gofmt -l`, `go vet` and `go test` in `scripts/guards/`: documents name files and tests that exist, `docs/reference.md` and the relay READMEs match the protocol and flags in the source, tests use reserved addresses only, the String Catalogs are complete, the website loads nothing from other sites and keeps its links, languages and contrast, the App Store text fits its fields and names no Apple product, and design system bypasses and `DispatchQueue.main.sync` calls only go down. Each guard and how to add an exception is in [scripts/guards/README.md](scripts/guards/README.md). |
| Leak scan | `make leak-scan` | Exports the committed `HEAD` with `scripts/export-public.sh` into `build/` and scans it. Uses the private denylist described in `scripts/leak-scan.sh` when it exists, otherwise the generic rules only. |
| Repeated runs | `make stress-mac FILTER=<test class> N=30`, `make stress-relay RUN=<test regex> N=30` | Repeats one test before it is called flaky or after a fix. `stress-mac` stops at the first failure and prints the run number. |

`make check` runs the Mac build and tests, the unsigned iOS build, the relay
checks, the script tests and the source guards; `make check-all` adds the iOS
simulator tests.
Tests must not depend on a physical iPhone, a USB cable or an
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

## For maintainers: look for harm first

Koala can see the Mac's screen, inject keyboard and mouse input, unlock the
Mac with a password sent from the phone, and create virtual displays through
a private API. A pull request can turn any of that against whoever builds and runs it,
and running the tests runs its code. Before building, testing or installing
a pull request from someone else, read the whole diff for anything that
reaches past its stated goal. Any one of the following stops the review:
say which line stopped it, and do not build or run the code on a machine
with a real pairing, relay token or unlock password until a maintainer has
read that part.

- It changes `.github/`, `Makefile`, `project.yml`, `relay/build.sh`,
  `scripts/release-koala-mac-app.sh`, `scripts/export-public.sh`,
  `scripts/leak-scan.sh`, `scripts/leak-scan.allow` or
  `scripts/public-export.exclude`.
- It changes key derivation, authentication or encryption: the HKDF
  strings, the HMAC handshake or the TLS-PSK settings in
  `Sources/KoalaShared/PairingSecurity.swift` and
  `Sources/KoalaShared/NetworkTransport.swift`.
- It changes how the relay checks tokens or what it logs, in
  `relay/auth.go` or `relay/logger.go`.
- It changes input injection (`InputInjector` in
  `Sources/KoalaMacKit/InputInjector.swift`) or remote unlock
  (`MacUnlockManager` in `Sources/KoalaMacKit/MacStatusAndUnlockManager.swift`).
- It changes entitlements (`mac/Koala.entitlements`, or
  `CODE_SIGN_ENTITLEMENTS` in `project.yml`), the privacy manifest
  `ios/App/PrivacyInfo.xcprivacy`, or a privacy usage description in
  `project.yml`, `ios/Info.plist`, `mac/Info.plist` or its translations in
  `ios/Resources/InfoPlist.xcstrings`, or anything in
  `Sources/CVirtualDisplay`.
- It adds a network address, telemetry or an upload; sends the pairing key,
  the unlock password, a relay token, clipboard text or file contents
  anywhere they did not go before; or removes a redaction.
- It adds a dependency (a Swift package in `Package.swift` or `project.yml`,
  a Go module in `relay/go.mod`), a binary, an encoded or minified blob, or
  code built from a string at run time.
