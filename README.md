# Koala

[简体中文](README.zh-CN.md)

Koala lets you view and control a Mac from an iPhone over USB, the local
network, or a self-hosted relay. It consists of a Mac server, an iOS app, a
shared Swift package, and a small Go WebSocket relay.

## Is Koala for you?

Koala is for you if you have a Mac and an iPhone and want to see and control
the Mac from the phone: over a cable at your desk, on the same network, or
from another network through a relay you run yourself. The Mac menu bar app
is released as a signed and notarized download (see
[Mac menu bar app](#mac-menu-bar-app)); everything else you build from
source, and installing your own build of the iPhone app on a device needs
your own Apple signing identity.

It is not for you if:

- you want to control a Windows or Linux computer, or you have no Mac. The
  server side runs on macOS 26 or later only.
- you want to use an iPad or an Android phone. The app is built for iPhone
  only, on iOS 18 or later.
- you want to reach your Mac from anywhere without running a server or a
  VPN. Koala has no public relay.
- several people need to watch the same Mac at once. The Mac serves one
  phone at a time; a new connection ends the previous session.

## Quick start

**1 · Start the Mac side.** Build the command-line server and start it with
USB enabled:

```bash
swift build
.build/debug/koala-mac serve --usb
```

Grant Screen Recording and Accessibility when it asks; when you start it
from a terminal, the permissions go to the terminal app. See
[First run and macOS permissions](#first-run-and-macos-permissions). To use
the menu bar app instead, install a release or build it yourself; see
[Mac menu bar app](#mac-menu-bar-app).

**2 · Install the iPhone app.** Copy `Config.example.xcconfig` to
`Config.xcconfig` and set `DEVELOPMENT_TEAM` and `KOALA_BUNDLE_ID_PREFIX` to
your own values. Run `make generate`, open `Koala.xcodeproj`, and run the
`KoalaiOS` scheme on your iPhone.

**3 · Pair and connect.** In the iPhone app, scan the QR code that `serve`
printed, then connect the iPhone to the Mac with a cable. For a connection
over Wi-Fi, run `koala-mac serve --lan` instead; across networks, set up a
[relay](relay/README.md).

## How it connects

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/architecture-dark.svg">
  <img src="docs/images/architecture.svg" width="960" alt="Koala connection paths: the iPhone reaches the Mac over a USB cable with plain TCP and HMAC authentication, over the local network with TLS 1.2 PSK, or through your own koala-relay, which forwards only TLS 1.2 PSK ciphertext.">
</picture>

Every connection starts with an HMAC-SHA256 challenge and response in both
directions, using a key derived from the pairing key. The local network
listener and the relay path also run TLS 1.2 with a pre-shared key derived
from the pairing key. The USB path uses plain TCP with HMAC authentication
and no TLS. Details are in [Connection paths](#connection-paths) and
[SECURITY.md](SECURITY.md).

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
| `website/` | The project website: home page, privacy policy and support page |
| `appstore/` | App Store text, App Review notes and compliance answers |
| `Tests/`, `ios/Tests/` | SwiftPM and iOS unit tests |
| `docs/` | Reference, subsystem notes, code standards, design system notes |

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
make test-scripts # tests of the leak scanner, the website build and the Mac release script
make leak-scan    # export HEAD as the public snapshot and scan it
make check        # build-mac, test-mac, build-ios, test-relay, test-scripts
make check-all    # check, then the iOS simulator tests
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
do not edit it by hand. To run the iOS tests on a simulator (without
`IOS_SIMULATOR`, the first available iPhone simulator on the newest iOS
runtime is used):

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

Releases of Koala.app are tagged `mac-v<version>` on this repository's
releases page, with a DMG, a ZIP holding the same app, and `SHA256SUMS`. They
are signed with a Developer ID and notarized by Apple, and run on Macs with
Apple silicon and macOS 26 or later. To install one:

1. Open the DMG and drag Koala to the Applications folder. "Open at Login"
   only works for a copy in Applications.
2. Open Koala from Applications and grant Screen Recording and Accessibility
   in its setup window (see
   [First run and macOS permissions](#first-run-and-macos-permissions)).
3. Scan the QR code it shows with the iPhone app.

If you used a Koala.app you built yourself before, grant the two permissions
again after installing a release, and again if you go back: macOS ties them
to the app's signature, so they stop applying when the signature changes,
even while System Settings still lists Koala as allowed. In System Settings >
Privacy & Security, select Koala under Screen Recording and under
Accessibility (called Device Control and Data Access since macOS 27), remove
it with the minus button, then open Koala and grant both. Later releases
keep the permissions. Pairing is not affected, because the key stays in
`~/Library/Application Support/Koala/`.

To build the app yourself, `scripts/build-koala-mac-app.sh <output-dir>
[--unsigned]` generates the project, builds the `KoalaMac` scheme in
Release, and copies `Koala.app` into `<output-dir>`. With `--unsigned` the
build skips code signing. Releases are made with
`scripts/release-koala-mac-app.sh`; see
[Releasing the Mac app](docs/code-standards.md#releasing-the-mac-app).

## First run and macOS permissions

The Mac side needs two macOS permissions:

- **Screen Recording** (`CGPreflightScreenCaptureAccess`), to capture the
  display.
- **Accessibility** (`AXIsProcessTrusted`), to inject pointer and keyboard
  events. Since macOS 27 System Settings calls it Device Control and Data
  Access.

The menu bar app guides you through both in its setup window and checks
them again about every two seconds, so the server starts as soon as both
are granted. The command-line server checks the same two permissions at
startup, prints their status, and warns when one is missing.

macOS records both permissions for the app's code signature. When Koala.app
is replaced by a copy signed differently, such as a release after a build of
your own, remove Koala from both lists in System Settings and grant them
again; see [Mac menu bar app](#mac-menu-bar-app).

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

The full list, including the diagnostic options, the `probe` test client,
`testpattern`, `diagnose` and `--version`, is in
[docs/reference.md](docs/reference.md#koala-mac).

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
own `koala-relay` from `relay/`. The relay guide,
[relay/README.md](relay/README.md) (also in
[简体中文](relay/README.zh-CN.md)), covers building or downloading the
binary, tokens, systemd, Caddy and Nginx, and the relay's flags and close
codes. Configure the Mac with the relay URL and optional bearer token, via
`~/.config/koala/relay.json` for the menu bar app or `--relay-config` for
the command-line server. The relay only forwards the end-to-end TLS-PSK
encrypted stream between Mac and phone. When a relay is configured and LAN
is also reachable, the app tries both and uses whichever completes
authentication first; USB remains preferred.

## Privacy

- Your screen, audio, input, clipboard and files travel only between your
  Mac and your iPhone. On the local network and through a relay they are
  encrypted with TLS 1.2 using a key derived from the pairing key. Over USB
  they run as plain TCP through the cable, authenticated with HMAC but not
  encrypted.
- A relay you configure forwards only bytes that are encrypted end to end,
  so it cannot read the session. It does not log tokens, full room
  identifiers or forwarded data.
- Koala has no telemetry. There is no analytics, tracking or crash
  reporting code and no third-party Swift package; the relay's only
  dependency is `gorilla/websocket`. The apps connect only to each other
  (over USB, the local network and Bonjour discovery) and to the relay you
  configure. The iPhone app's privacy manifest (`ios/App/PrivacyInfo.xcprivacy`)
  declares no tracking and no collected data.
- Connection diagnostics stay on the phone. "Copy diagnostics" puts a
  redacted report on the clipboard and sends it nowhere.

Where each file and setting is stored is listed in
[docs/reference.md](docs/reference.md#files-and-stored-state).

## Security

The design, threat model, cryptographic details, and known limitations are
described in [SECURITY.md](SECURITY.md). The command-line server prints the
pairing string to the terminal on purpose; the menu bar app's log file and
the diagnostics export redact pairing keys, unlock passwords, relay tokens,
and full relay room identifiers. SECURITY.md lists the known exceptions.

## Documentation

| Document | Contents |
| --- | --- |
| [docs/reference.md](docs/reference.md) | Every `koala-mac` and `koala-relay` option, every protocol message, and every file and setting Koala stores |
| [relay/README.md](relay/README.md) | Deploying `koala-relay`: binaries, tokens, systemd, reverse proxy |
| [docs/subsystems/](docs/subsystems/) | Protocol and pairing, Mac server, iOS client, USB, relay |
| [DESIGN.md](DESIGN.md) | Architecture and design notes (Chinese) |
| [docs/code-standards.md](docs/code-standards.md) | Coding rules |
| [docs/design-system.md](docs/design-system.md) | The iOS design system |
| [CHANGELOG.md](CHANGELOG.md) | User-facing changes |
| [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) | Third-party components |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for how to set up a build, run
tests, and open a pull request. Please report security issues privately as
described in [SECURITY.md](SECURITY.md).

## License

Koala is released under the MIT License. See [LICENSE](LICENSE).
