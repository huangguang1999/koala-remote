# Changelog

All notable user-facing changes to Koala are recorded in this file. The
format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed

- Everything is now named Koala: the pairing URI scheme is `koala://`, Bonjour
  discovery uses `_koala._tcp`, the Mac master key lives in
  `~/Library/Application Support/Koala/pairing.key`, the command-line tool is
  `koala-mac`, and the key derivation labels and stored settings use the
  Koala prefix. This release is not compatible with earlier builds: update the
  Mac and the iPhone app together and pair again. Macs that already had a
  pairing key generate a new one on first start and show a new pairing string
  or QR code.

### Added

- Screen streaming from a Mac to an iPhone over USB, the local network
  (TLS-PSK with Bonjour discovery), and a self-hosted WebSocket relay, with
  hardware HEVC encoding (H.264 fallback) and adaptive frame rate and
  bitrate.
- A HiDPI virtual display sized to the phone's aspect ratio, and on protocol
  7 a choice of an existing physical display as the streaming source.
- iPhone input with trackpad and direct touch modes, momentum scrolling,
  three-finger desktop gestures, a floating keyboard with a Mac shortcut
  bar, hardware keyboard forwarding, and clipboard text sync.
- Pulling Mac windows onto the phone display, an application switcher, and
  automatic window restoration when the session ends or the phone goes to
  background.
- System audio from the Mac to the iPhone.
- Bidirectional file transfer with SHA-256 verification and a file panel in
  the iOS app.
- Encrypted remote unlock of a locked Mac from the phone.
- Pairing by QR code, pairing string, link, or manual key entry, with
  several Macs saved on one phone and automatic USB identification of the
  connected Mac.
- The Koala menu bar app for macOS with a permission setup guide, QR code
  display, relay configuration, open-at-login, and keep-awake options.
- User-facing English and Simplified Chinese README, subsystem documentation
  under `docs/subsystems/`, security policy, contribution guide, and
  third-party notices.
- `docs/reference.md`: every `koala-mac` and `koala-relay` option, every
  protocol message with the version that introduced it, and every file,
  Keychain item and setting Koala stores, with whether it can appear in logs.
- The README now says who Koala is for, gives a three-step quick start, shows
  the three connection paths in a diagram, and states what stays private.
  The relay guide is now in English (`relay/README.md`), with the Chinese
  version in `relay/README.zh-CN.md`.
- Relay releases: pushing a `relay-v<version>` tag on `main` publishes the
  `koala-relay` binaries for Linux amd64, Linux arm64 and macOS arm64 with a
  `SHA256SUMS` file, and a build provenance attestation in the public
  repository. `make build-relay` also writes `SHA256SUMS`.
- `KoalaStatusDot` and `KoalaStatusTag` accept an optional `symbol` (✓, !, ×)
  so a status is not told apart by color alone; VoiceOver reads the status
  word. It is off by default and the current screens look the same.
- For contributors: `LESSONS.md` and new sections in `docs/code-standards.md`
  (change scope, acceptance criteria, review, releases), a harm review for
  maintainers in `CONTRIBUTING.md`, `make check-all`, `make leak-scan`,
  `make test-scripts`, `make stress-mac` and `make stress-relay`. CI now runs
  the leak scan and its tests, the iOS unit tests, `gofmt`, `go vet` for
  Linux and macOS and a relay cross-build, and the relay tests refuse to
  dial anything but loopback. `make guards` (also part of `make check` and
  CI) checks that documents name files and tests that exist, that
  `docs/reference.md` and the relay guides match the source, that tests use
  reserved addresses only and that the String Catalogs are complete, and it
  keeps design-system bypasses and `DispatchQueue.main.sync` from growing. Pull requests that change `ios/Interaction`
  can get design-system preview images from `.github/workflows/ui-preview.yml`.
- The iPhone app, including the connection, file transfer and session texts,
  and the setup window of the Koala menu bar app follow the system language,
  English or Simplified Chinese. From protocol 9 the Mac sends the reason in
  its results (authentication, window and application actions, paste,
  unlock, display source and file transfer) as a code as well as text, and
  the phone shows it in its own language. A phone on protocol 8 or older
  receives exactly the bytes it did before, and a phone talking to an older
  Mac shows that Mac's text. Mac logs and command-line output stay in
  Chinese.

### Security

- Mutual HMAC-SHA256 challenge-response authentication on every connection.
- TLS 1.2 PSK on the LAN listener and on the relay path, with keys derived
  from the pairing master key; the relay forwards only encrypted bytes.
- Per-session AES-GCM encryption of the remote unlock password, including on
  the unencrypted USB path.
- Pairing keys, unlock passwords, relay tokens, and full relay room
  identifiers are redacted from the menu bar app's log and the diagnostics
  export.
- Bounded file transfer and protocol decoding limits for received data.
- The iPhone app does not decode, show or apply anything a Mac sends before
  the Mac has proved the pairing key. On every connection path such
  messages are held in arrival order (at most 32), handled after the Mac is
  verified, and discarded if it is not.

### Known limitations

- System audio is one-way, Mac to iPhone only.
- Three-finger desktop gestures rely on the default macOS Mission Control
  keyboard shortcuts.
- Remote unlock may be restricted by macOS secure input in some lock screen
  configurations.
- One active phone session per Mac at a time.
- Cross-network connections require your own relay deployment or a virtual
  network you manage.
