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
  Switching the display source or reconnecting no longer counts a decode
  failure or asks the Mac for an extra keyframe when a frame reaches the
  phone before the new picture's parameter sets; if they are still missing
  after 30 frames or 1 second, the phone asks for one keyframe.
- iPhone input with trackpad and direct touch modes, momentum scrolling,
  three-finger desktop gestures, a floating keyboard with a Mac shortcut
  bar, hardware keyboard forwarding, and clipboard text sync. The phone reads
  its clipboard only while a Mac is connected, so opening Koala without one
  never shows the iOS paste prompt. While the iOS paste prompt waits for an
  answer, the picture, heartbeat and input keep running, so the session is
  not dropped; after "Don't Allow" the prompt does not come back until the
  clipboard changes. Text read after the connection dropped or reconnected
  is not sent, and the app says so.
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
  reserved addresses only and that the String Catalogs are complete and
  looked up, that the iPhone privacy manifest declares every required-reason
  API the code uses, that the website loads nothing from other sites and
  the App Store text fits its fields and names no Apple product, and it
  keeps design-system bypasses, `DispatchQueue.main.sync` and result texts
  without a reason code from growing. Pull requests that change `ios/Interaction`
  can get design-system preview images from `.github/workflows/ui-preview.yml`.
- The iPhone app, including the connection, file transfer and session texts,
  and the setup window of the Koala menu bar app follow the system language,
  English or Simplified Chinese. From protocol 9 the Mac sends the reason in
  its results (authentication, window and application actions, paste,
  unlock, display source and file transfer) as a code as well as text, and
  the phone shows it in its own language. A phone on protocol 8 or older
  receives exactly the bytes it did before, and a phone talking to an older
  Mac shows that Mac's text. Mac logs and command-line output stay in
  Chinese. The iPhone's permission prompts, its document type name and the
  connection errors described by the shared code follow the phone's
  language too, and the menu bar app's server start and relay setup errors
  follow the app's language. After the Mac rejects the phone's protocol
  version, the phone reads the Mac's version from the reason code rather
  than from the text.
- When macOS shows a password prompt (an authorization dialog) on a display
  the phone is not showing, the phone shows a banner that switches to that
  display with one tap and zooms onto the prompt. When the prompt closes,
  the zoom is undone and the banner offers to switch back for 6 seconds; it
  never switches back by itself. This needs protocol 10 on the Mac and the
  phone. The Mac reads only the owner and position of the prompt's window,
  never its title, text or what is typed into it, and it does not send the
  new message to an older phone.
- `scripts/release-koala-mac-app.sh` builds the menu bar app for Apple
  silicon, signs it with Developer ID and the hardened runtime, notarizes and
  staples it, and packages a DMG and a ZIP with `SHA256SUMS`. Its signing
  values stay outside the repository. A Mac that ran a copy you built
  yourself asks for Screen Recording and Accessibility again after you
  install a released copy.
- A static website under `website/` (home, privacy policy and support, in
  Simplified Chinese and English) with its build script and a Caddy example,
  and the App Store text, review notes and compliance answers under
  `appstore/`.
- The iPhone app asks for permission before Save Image in the share sheet
  adds a received image to the photo library. Its camera prompt and two
  pairing hints say that the pairing QR code and string are shown on the
  Mac, which is true for the menu bar app and the command line alike.
- Two phones paired to one Mac no longer take the session from each other
  in a loop. When another device connects, the Mac tells the phone it
  replaces before closing its connection, and that phone stops reconnecting
  on its own (relay, local network, USB, network changes and the return to
  the foreground) and says another device took over, with a Reconnect button
  that takes the session back. The same phone switching between USB, the
  local network and the relay, or reconnecting after a drop, is not treated
  as another device: from protocol 11 the phone sends a random installation
  identifier, kept in its settings, with its authentication response. Both
  the Mac and the phone need protocol 11; a phone on protocol 10 or older is
  only disconnected, as before. A replaced phone can no longer resize the
  display of the phone that took over while its connection is closing.

### Fixed

- A phone that fell back from USB to the relay while the cable stayed plugged
  in now returns to USB by itself. The phone rebuilt its USB listener every
  time a USB session ended, and a Mac tunnel that arrived during the rebuild
  was dropped without being closed; the Mac then waited on that tunnel and
  never tunneled to the phone again until the app was restarted. The phone
  now keeps the listener and closes any connection a replaced listener hands
  it, and the Mac closes a connection on any path that has not authenticated
  16 seconds after it arrived. On USB that closing counts as a failed
  attempt, so the Mac retries with its usual backoff.
- The picture-in-picture window no longer stays over the app after you
  return to Koala while iOS asks whether to allow pasting. iOS ignored the
  request to close it until the app became active; the app now closes it
  again at that point.
- The Mac setup window no longer cuts off the bottom of the Done button and
  the space above its title. The window limited its whole frame, title bar
  included, to the height of its contents, so the contents lost a title
  bar's height; it now sizes the content area instead.
- After you remove Koala from Screen Recording in System Settings, "Open
  Settings" in the Mac setup window puts it back in the list. Koala asked
  macOS for access only on the first click and remembered that for good, so
  the list opened without a Koala entry to turn on.
- The Mac setup window names the Accessibility page as the running macOS
  does. macOS 27 renamed it to Device Control and Data Access, so people
  looked for a page that was no longer in the list. The iPhone message about
  the missing permission and the documents give both names.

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
