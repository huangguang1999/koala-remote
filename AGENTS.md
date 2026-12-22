# AGENTS.md

Notes for AI coding assistants working on this repository. Keep changes
within the rules below and run the checks that cover what you changed.

## What this project is

Koala streams a Mac display or virtual display to an
iPhone and lets the iPhone control the Mac. It has two Swift apps for macOS
and iOS, a shared Swift package, a command-line server for the Mac, and a
small Go WebSocket relay for connections across networks. The protocol is a
length-prefixed binary format with HMAC-SHA256 mutual authentication on
every connection. Transport encryption depends on the path: the LAN listener
(`serve --lan`), the relay path and the relay's local loopback listener run
over TLS 1.2 with a pre-shared key derived from the pairing key, built by
`NetworkParametersBuilder.makeParameters(enableTLS:...)` in
`Sources/KoalaShared/NetworkTransport.swift`. The USB path and the
default loopback listener (`serve` without `--lan`, reachable only on
127.0.0.1) use plain TCP with HMAC authentication and no TLS
(`MacStreamServer.startNetworkListener` passes `enableTLS: options.allowLAN`;
the iOS `createAndStartUSBListener` passes `enableTLS: false`).

## Repository layout

| Path | Responsibility |
| --- | --- |
| `Sources/KoalaShared` | Protocol messages, pairing and key derivation, TLS-PSK settings, relay transport, audio, file transfer, usbmuxd encoding. Shared by Mac and iOS. |
| `Sources/KoalaMacKit` | Mac server core: display and capture, encoding, input injection, window and application handling, virtual displays, USB device connection, relay bridge. |
| `Sources/KoalaMacCLI` | `koala-mac` command-line tool: `serve`, `probe`, `testpattern`, `diagnose`. |
| `Sources/CVirtualDisplay` | Objective-C bridge to the private `CGVirtualDisplay` API used to create virtual displays. |
| `ios/StreamCore` | iOS session layer: connection, Bonjour and USB listeners, reconnect, decoding, rendering, input, audio, file transfer. |
| `ios/Interaction` | SwiftUI views, gestures, panels and the design system. |
| `ios/App` | iOS app entry point and app-level settings. |
| `mac/App` | Koala menu bar app for macOS. |
| `relay/` | Go WebSocket relay server (`koala-relay`), its tests and deployment notes. |
| `website/` | The static website (home page, privacy policy, support) in Chinese and English, its build script and a Caddy example. See `website/README.md`. |
| `appstore/` | App Store text in the fastlane layout, App Review notes and the compliance answers. See `appstore/README.md`. |
| `Tests/` | SwiftPM tests for `KoalaShared` and `KoalaMacKit`. |
| `ios/Tests/` | Tests for the iOS session layer and views. |

## Build and test

Run commands from the repository root. The `Makefile` wraps the common ones:

| Target | What it does |
| --- | --- |
| `make generate` | Regenerate `Koala.xcodeproj` with `xcodegen`. |
| `make build-mac` | Build the Swift package for Mac. |
| `make test-mac` | Run SwiftPM tests. |
| `make build-ios` | Generate the project and build the iOS app unsigned. |
| `make test-ios` | Generate the project and run iOS tests on a simulator (`IOS_SIMULATOR=<name>`, or the first available iPhone simulator). |
| `make test-relay` | Run `gofmt -l`, `go vet` for Linux and macOS, and `go test -race` for the relay. |
| `make test-scripts` | Run the tests of the leak scanner, of `website/build.sh`, and the dry-run tests of the Mac release script (macOS only). |
| `make guards` | Run the source guard tests in `scripts/guards/`: document paths, test names and links, the protocol and CLI references, test addresses, String Catalogs, the iPhone privacy manifest, the website and the App Store text, and the design-system, `DispatchQueue.main.sync` and result-reason ratchets. |
| `make leak-scan` | Export `HEAD` as the public snapshot and scan it for leaks. |
| `make check` | Build Mac, test Mac, build iOS, test relay, test scripts, run the source guards. |
| `make check-all` | `make check`, then the iOS simulator tests. |

Equivalent commands without `make`:

```bash
swift build                                   # build-mac
swift test                                    # test-mac
xcodegen generate                             # generate
xcodebuild build -project Koala.xcodeproj -scheme KoalaiOS \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO              # build-ios
xcodebuild test -project Koala.xcodeproj -scheme KoalaiOS \
  -destination 'platform=iOS Simulator,name=iPhone 17' CODE_SIGNING_ALLOWED=NO  # test-ios
(cd relay && go vet ./... && go test -race ./...)                            # test-relay
```

`Koala.xcodeproj` is generated from `project.yml`; edit `project.yml`
and regenerate rather than editing the project file by hand. Signing identity,
Team ID and bundle ID prefix are read from `Config.xcconfig`, which is
ignored by git. Copy `Config.example.xcconfig` to `Config.xcconfig` and fill
in your own values for device or App Store builds. Without that file the
project still builds unsigned with placeholder identifiers.

## Rules that must not be broken

- **Protocol changes need both ends.** `Sources/KoalaShared` defines
  the messages. A change to a message, field, or handshake behavior must be
  made on the Mac side and the iOS side in the same change. Raise
  `ProtocolConstants.protocolVersion` when the wire format or handshake
  changes, and keep older clients working: gate new messages behind a
  `*MinimumProtocolVersion` check so a peer on an older version never
  receives what it cannot parse.
- **Never log secrets.** Logs, diagnostics and error messages must never
  contain the pairing string or key, the unlock password, the relay token, or
  a full relay room identifier. Show at most the first 8 characters of a room
  identifier. Keep the existing redaction paths when you touch them.
- **UI goes through the design system.** Colors, radii, shadows, typography
  and brand strings in iOS views come from `ios/Interaction/DesignSystem.swift`.
- **Tests must be self-contained.** No test may require a physical iPhone, a
  USB cable, or access to an external network. Use fakes, injected clocks and
  loopback listeners.
- **Protocol and storage identifiers use the Koala name.** `koala://`,
  `_koala._tcp`, the `koala-mac` executable name, the module and directory
  names, the HKDF `info` and `salt` strings, the HMAC and transcript prefixes,
  and the `Koala.*` settings keys are shared protocol and storage identifiers.
  Changing one of them requires changing Mac and iOS together in the same
  change, and either raising `ProtocolConstants.protocolVersion` or migrating
  the data that was stored under the old value.

## Naming

The product, code, commands, documentation and identifiers are all called
Koala. There is no compatibility alias for any earlier name. Bundle IDs are
resolved from `KOALA_IOS_BUNDLE_ID`, `KOALA_IOS_TESTS_BUNDLE_ID` and
`KOALA_MAC_BUNDLE_ID` in `Config.defaults.xcconfig`; a local, untracked
`Config.xcconfig` may override them with complete identifiers.

## Read before changing code

- [LESSONS.md](LESSONS.md): read before any change. It lists what earlier
  changes got wrong and the rule that would have caught it.
- [docs/code-standards.md](docs/code-standards.md): read before writing or
  reviewing a change. It holds the rules, the acceptance criteria and the
  review steps.
- [docs/subsystems/README.md](docs/subsystems/README.md) and the page for the
  subsystem you change: read before changing protocol, Mac server, iOS client,
  USB or relay code, then check the files and symbols it links. The same page
  says how to describe and review a change.
- [docs/design-system.md](docs/design-system.md): read before changing an iOS
  view, color, font, radius, shadow or brand string.
- [SECURITY.md](SECURITY.md): read before changing pairing, key derivation,
  authentication, TLS-PSK, the relay, or what logs and diagnostics contain.
- [docs/reference.md](docs/reference.md): read before adding or changing a
  command-line flag, a protocol message, or a file or setting Koala stores.
  It is the reference for CLI flags, protocol messages and stored files.
- [For maintainers: look for harm first](CONTRIBUTING.md#for-maintainers-look-for-harm-first):
  read before building, running or reviewing a pull request from someone
  else.

## Before you finish

- Run the checks that cover your change (`make check`, or the individual
  targets), and report any check you did not run.
- Follow `docs/code-standards.md` and `CONTRIBUTING.md`.
- Update the owning page under `docs/subsystems/` in the same change when a
  documented responsibility, file, symbol or failure behavior changes.
- Add an entry under `[Unreleased]` in `CHANGELOG.md` for any change users
  can see.
- Commit messages follow the format in `docs/code-standards.md`.
