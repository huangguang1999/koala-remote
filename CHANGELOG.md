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

### Known limitations

- System audio is one-way, Mac to iPhone only.
- Three-finger desktop gestures rely on the default macOS Mission Control
  keyboard shortcuts.
- Remote unlock may be restricted by macOS secure input in some lock screen
  configurations.
- One active phone session per Mac at a time.
- Cross-network connections require your own relay deployment or a virtual
  network you manage.
