# Koala

[简体中文](README.zh-CN.md)

Koala lets you view and control a Mac from an iPhone over USB, the local
network, or a self-hosted relay. It consists of a Mac server, an iOS app, a
shared Swift package, and a small Go WebSocket relay.

## Features

- **Low-latency screen streaming.** The Mac captures one display with
  ScreenCaptureKit and encodes it with VideoToolbox (HEVC by default, H.264
  fallback) at up to 120 fps. Frame rate and bitrate adapt to reported
  network statistics.
- **Virtual or physical display source.** By default the Mac creates a
  HiDPI virtual display with the phone's aspect ratio through the private
  `CGVirtualDisplay` API. On protocol 7 sessions the phone can instead pick
  an existing physical display.
- **Touch and keyboard input.** The iPhone app offers trackpad and direct
  touch modes, momentum scrolling, a floating keyboard with a Mac shortcut
  bar, hardware keyboard forwarding, and a clipboard sync button.
- **Windows and applications.** Windows can be pulled from the Mac onto the
  phone display and are put back when the session ends; the app switcher
  lists running applications with icons.
- **System audio.** System sound from the Mac can be streamed to the phone
  (Mac to iPhone only).
- **File transfer.** Files can be sent from the phone to the Mac and
  downloaded from the Mac to the phone, with SHA-256 verification.
- **Remote unlock.** When the Mac is locked, the phone can send the unlock
  password encrypted with a per-session key.
- **Multiple Macs.** One phone can pair with and switch between several Macs.
- **Three connection paths.** USB through `usbmuxd`, direct LAN with
  TLS-PSK, and a self-hosted WebSocket relay that forwards only encrypted
  bytes.

## Requirements

| Component | Requirement |
| --- | --- |
| Mac side | macOS 26 or later |
| iPhone app | iOS 18 or later |
| Xcode | Xcode 27 (provides the Swift 6 toolchain and the macOS 26 and iOS SDKs) |
| XcodeGen | 2.48 or later, to generate `Koala.xcodeproj` from `project.yml` |
| Go | 1.27.4 (see `relay/go.mod`), only for building and testing `relay/` |

The Swift package (`Package.swift`) declares macOS 26 and iOS 18 as its
platforms. XcodeGen can be installed with Homebrew (`brew install xcodegen`).

## Repository layout

| Path | Contents |
| --- | --- |
| `Sources/KoalaShared` | Binary protocol, pairing and key derivation, TLS-PSK transport, relay transport, audio, file transfer, usbmuxd codec |
| `Sources/KoalaMacKit` | Mac server core: display capture, encoding, input injection, windows, virtual displays, USB connector, relay bridge |
| `Sources/KoalaMacCLI` | `koala-mac` command-line tool |
| `Sources/CVirtualDisplay` | Objective-C bridge to the private `CGVirtualDisplay` API |
| `ios/StreamCore`, `ios/Interaction`, `ios/App` | iOS session layer, SwiftUI views, app entry point |
| `mac/App` | Koala menu bar app for macOS |
| `relay/` | `koala-relay`, the Go WebSocket relay |
| `Tests/`, `ios/Tests/` | SwiftPM and iOS unit tests |
| `docs/` | Subsystem notes, code standards, design system notes |

## Building from source

Run the commands from the repository root. The `Makefile` wraps the common
steps:

```bash
make generate     # xcodegen generate
make build-mac    # swift build
make test-mac     # swift test
make build-ios    # xcodegen generate, then an unsigned generic iOS build
make test-relay   # go vet and go test -race in relay/
make build-relay  # cross-compile koala-relay into relay/dist/
make check        # build-mac, test-mac, build-ios, test-relay
```

The same steps without `make`:

```bash
xcodegen generate
swift build
swift test
xcodebuild build -project Koala.xcodeproj -scheme KoalaiOS \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
(cd relay && go vet ./... && go test -race ./...)
```

`Koala.xcodeproj` is generated from `project.yml` and is not tracked;
do not edit it by hand. To run the iOS tests on a simulator:

```bash
make test-ios IOS_SIMULATOR="iPhone 17"
```

### Local configuration

Signing identity, Apple Team ID, and bundle ID prefix are read from
`Config.xcconfig`, which is ignored by git. Without it the project still
builds unsigned with placeholder identifiers (`com.example.koala` as the
bundle ID prefix and no team). To build for a device or install your own
copy:

```bash
cp Config.example.xcconfig Config.xcconfig
```

Fill in your own values, then run `make generate`. See
`Config.example.xcconfig` for the keys.

### Mac menu bar app

`scripts/build-koala-mac-app.sh <output-dir> [--unsigned]` generates the
project, builds the `KoalaMac` scheme in Release, and copies `Koala.app`
into `<output-dir>`. With `--unsigned` the build skips code signing.

## First run and macOS permissions

The Mac side needs two macOS permissions:

- **Screen Recording** (`CGPreflightScreenCaptureAccess`), to capture the
  display.
- **Accessibility** (`AXIsProcessTrusted`), to inject pointer and keyboard
  events.

The menu bar app guides you through both in its setup window and checks
them again about every two seconds, so the server starts as soon as both
are granted. The command-line server checks the same two permissions at
startup, prints their status, and warns when one is missing.

Open the app from your Applications folder if you want "open at login" to
work. The menu bar menu shows the pairing QR code, restarts the server,
opens the file transfer folder, and toggles "keep awake while on power".

## Pairing

On first start the Mac creates a random 256-bit master key in
`~/Library/Application Support/Koala/pairing.key` with file mode
`0600`. The pairing string is derived from that key and looks like:

```
koala://pair?v=<protocol version>&host=<host>&port=<port>&tls=<0|1>&key=<64 hex digits>&name=<name>[&usb=1][&usb_port=<port>][&relay=<url>][&relay_token=<token>]
```

- The command-line server prints the pairing string and a UTF-8 QR code to
  the terminal. `serve --pairing-out <path>` also writes the string to a
  file.
- The menu bar app shows the same QR code in its setup window and from the
  menu item "Show pairing QR code…".

In the iPhone app, scan the QR code, paste the string, or enter the
key manually. The phone stores its own
copy of the key and the Mac record; later connections authenticate with an
HMAC-SHA256 challenge-response derived from that key.

## Running the Mac server

The command-line server is `koala-mac` (in `.build/debug/` or
`.build/release/` after `swift build`):

```bash
koala-mac serve                 # loopback only: 127.0.0.1:47800
koala-mac serve --usb           # add USB via usbmuxd (device port 47801)
koala-mac serve --lan           # listen on the LAN with TLS-PSK and Bonjour
koala-mac serve --lan --relay-config /path/to/relay.json
```

Common `serve` options:

| Option | Meaning |
| --- | --- |
| `--port <port>` | Listening port, default `47800`. Without `--lan` the listener binds `127.0.0.1` only. |
| `--lan` | Listen on all interfaces with TLS 1.2 PSK (key derived from the pairing key) and advertise Bonjour service `_koala._tcp`. |
| `--usb`, `--usb-port <port>` | Connect to a cabled iPhone through `/var/run/usbmuxd`; device-side port default `47801`. |
| `--relay-config <file>` | Enable the self-hosted WebSocket relay. JSON file: `{"url": "wss://relay.example.com/koala-relay", "token": "..."}`; `token` is optional. |
| `--codec <hevc\|h264>` | Preferred hardware codec, default `hevc`; falls back to `h264` when the client does not support it. |
| `--files-dir <dir>` | Root folder for file transfer, default `~/Koala`. |
| `--no-files` | Turn off file transfer completely. |
| `--no-audio` | Turn off Mac to phone system audio capture. |
| `--data-dir <dir>` | Key storage folder, default `~/Library/Application Support/Koala`. |
| `--pairing-out <path>` | Also write the current pairing string to a file. |
| `--input-log <path>` | Log each received input event; typed text is recorded only by length. |
| `--test-window`, `--test-window-min-width <pt>`, `--test-log <path>` | Built-in test window and test log for diagnostics and automated checks. |

Other subcommands: `probe` (headless test client, options in
`Sources/KoalaMacCLI/main.swift`), `testpattern` (same as
`serve --test-window`), `diagnose` (virtual display diagnostics), and
`--version`.

### The menu bar app

Koala.app starts a server that listens on `127.0.0.1:47800` only, with USB
enabled. It also loads a relay configuration from `~/.config/koala/relay.json`
if the file exists; when a relay is configured, new pairing strings include
the relay settings. The menu bar app does not open a LAN listener: for a
direct LAN connection run `koala-mac serve --lan` (optionally with
`--usb`).

## Connection paths

### USB

Run `serve --usb` (or use the menu bar app, which enables USB by default)
and connect the iPhone with a cable. The Mac finds the phone through
`/var/run/usbmuxd` and connects to the phone's local listener; the Mac side
does not need to know the phone's address. A pairing string generated with
USB enabled carries `usb=1` (and `usb_port` when the device port is not
`47801`). On a physical iPhone a loopback pairing string (`127.0.0.1`)
saves the key and waits for the USB connection instead of dialling the
phone's own loopback. If the direct connection fails and USB auto-connect
is on with the key already saved, the app falls back to USB listening. USB
auto-connect is on by default in the app.

### Local network

Run `serve --lan` and scan the pairing string or QR code from the terminal.
The server requires TLS 1.2 PSK on this listener and advertises
`_koala._tcp` over Bonjour, so a paired phone can also find the Mac
in the LAN list. If the iPhone and Mac are on different networks, a
user-managed VPN (for example Tailscale or WireGuard) also works as a LAN
path.

### Self-hosted relay

Koala has no built-in relay server. To connect across networks, deploy your
own `koala-relay` from `relay/`: build instructions, token handling, systemd
and Caddy / Nginx examples are in [`relay/README.md`](relay/README.md).
Configure the Mac with the relay URL and optional bearer token, via
`~/.config/koala/relay.json` for the menu bar app or `--relay-config` for
the command-line server. The relay only forwards the end-to-end TLS-PSK
encrypted stream between Mac and phone. When a relay is configured and LAN
is also reachable, the app tries both and uses whichever completes
authentication first; USB remains preferred.

## Security

The design, threat model, cryptographic details, and known limitations are
described in [SECURITY.md](SECURITY.md). The command-line server prints the
pairing string to the terminal on purpose; the menu bar app's log file and
the diagnostics export redact pairing keys, unlock passwords, relay tokens,
and full relay room identifiers. SECURITY.md lists the known exceptions.

## Documentation

- [DESIGN.md](DESIGN.md): architecture and design notes (Chinese)
- [docs/subsystems/](docs/subsystems/): protocol and pairing, Mac server, iOS client, USB, relay
- [docs/code-standards.md](docs/code-standards.md): coding rules
- [docs/design-system.md](docs/design-system.md): the iOS design system
- [CHANGELOG.md](CHANGELOG.md): user-facing changes
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md): third-party components

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for how to set up a build, run
tests, and open a pull request. Please report security issues privately as
described in [SECURITY.md](SECURITY.md).

## License

Koala is released under the MIT License. See [LICENSE](LICENSE).
