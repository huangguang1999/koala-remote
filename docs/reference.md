# Koala reference

This page lists every command-line option, every protocol message and every
file or setting Koala keeps. It is written by hand from the source. Each
section names the file it was taken from; when this page and the source
disagree, the source is right and this page has a bug.

- [`koala-mac`](#koala-mac): `serve`, `testpattern`, `probe`, `diagnose`,
  `--version`
- [Menu bar app launch arguments](#menu-bar-app-launch-arguments)
- [`koala-relay`](#koala-relay): flags, endpoints, exit codes, HTTP status
  codes, WebSocket close codes
- [Protocol](#protocol): framing, versions, handshake, message types
- [Files and stored state](#files-and-stored-state): Mac, iPhone, relay
  server

For how the pieces fit together, see [docs/subsystems/](subsystems/README.md).
For the threat model and cryptography, see [SECURITY.md](../SECURITY.md).

## `koala-mac`

`koala-mac` is the command-line server and test tool. `swift build` puts it
in `.build/debug/`. Subcommands are parsed in
`Sources/KoalaMacCLI/main.swift`; `serve` options are parsed by
`MacServerOptions.parseServeArguments` in
`Sources/KoalaMacKit/ServeArguments.swift`.

```
koala-mac serve [options]
koala-mac testpattern [options]
koala-mac probe [options]
koala-mac diagnose [output-dir]
koala-mac --version
koala-mac help | -h | --help
```

Without a subcommand it prints the usage text. An unknown subcommand prints
the usage text and exits with status 1. The built-in usage text and most
runtime messages are currently in Chinese.

### `serve`

Starts the Mac server: it checks Screen Recording and Accessibility, prints
the pairing string and a QR code to the terminal, and waits for the phone.
A missing or invalid option value, an unknown option, or a relay
configuration that cannot be loaded prints an error to stderr and exits with
status 1.

| Option | Default | Meaning |
| --- | --- | --- |
| `--port <port>` | `47800` | TCP port of the network listener. Without `--lan` the listener binds `127.0.0.1` only. |
| `--lan` | off | Listen on all interfaces with TLS 1.2 PSK and advertise the Bonjour service `_koala._tcp` under the Mac's host name. |
| `--usb` | off | Reach a cabled iPhone through `/var/run/usbmuxd`. |
| `--usb-port <port>` | `47801` | Port on the iPhone that the Mac dials through usbmuxd. |
| `--relay-config <file>` | none | Load a relay configuration JSON file (`{"url": "...", "token": "..."}`, `token` optional). The URL must use `wss://`; `ws://` is accepted only for `127.0.0.1`, `::1` and `localhost`. |
| `--codec <hevc\|h264>` | `hevc` | Preferred codec. `h264` selects H.264; any other value selects HEVC. HEVC is used only when the phone reports HEVC support. |
| `--files-dir <dir>` | `~/Koala` | Root folder for file transfer. A leading `~` is expanded. |
| `--no-files` | off | Turn file transfer off. The phone is told that the Mac turned it off. |
| `--no-audio` | off | Turn Mac to iPhone system audio off. |
| `--data-dir <dir>` | `~/Library/Application Support/Koala` | Folder that holds `pairing.key`. |
| `--pairing-out <path>` | none | Also write the pairing string to this file, mode `0600`, through a temporary file and an atomic rename. |
| `--input-log <path>` | none | Append one line per input event received from the phone. Typed text is recorded only by its length. |
| `--test-window` | off | Open the built-in test window on the virtual display. The server then uses a private pasteboard instead of the general pasteboard. |
| `--test-window-min-width <pt>` | none | Minimum content width of the test window, a positive number of points. |
| `--test-log <path>` | `/tmp/koala-evidence/test-window-events.log` | Event log of the test window. Passing the option also turns on `[RATE_ADAPT]` lines. With the test window on, this log records typed text in plain text (see [SECURITY.md](../SECURITY.md)). |
| `-h`, `--help` | | Print the usage text and exit. |

### `testpattern`

`koala-mac testpattern [options]` is the same as
`koala-mac serve --test-window [options]`.

### `probe`

`probe` is a headless test client. It connects to a running server the way
the phone does (its `hello` describes a 440 × 956 pt, 3x iPhone),
authenticates, decodes the video and writes a report. The default run sends
taps, typed text and scroll events at the coordinates of the test window, so
run it against `koala-mac testpattern`, not against a Mac you are using.
Options are parsed in `runProbe` in `Sources/KoalaMacCLI/main.swift`; the
client is `ProbeClient` in `Sources/KoalaMacKit/ProbeClient.swift`.

| Option | Default | Meaning |
| --- | --- | --- |
| `--pairing <string-or-file>` | none | A `koala://` pairing string, or the path of a file that contains one. |
| `--data-dir <dir>` | `~/Library/Application Support/Koala` | Without `--pairing`, read the key from `pairing.key` in this folder. If the file does not exist, a new key is created there. |
| `--host <host>` | `127.0.0.1` | Host to connect to; overrides the pairing string. |
| `--port <port>` | `47800` | Port to connect to; overrides the pairing string. A value that is not a valid port is ignored. |
| `--tls` | off | Force TLS-PSK. Without it, the `tls` value of the pairing string is used. |
| `--output-dir <dir>` | `/tmp/koala-evidence/probe` | Decoded sample frames (PNG), still-frame comparison images and the JSON report. |
| `--test-log <path>` | `/tmp/koala-evidence/test-window-events.log` | Test window log to read layout coordinates from, for click checks. |
| `--frames <n>` | `5` | Number of sample frames to save, at least 1. |
| `--unauthenticated` | off | Security self-check: over plain TCP, send input before authenticating and then try a wrong key, and confirm that the server rejects both. Runs only this check. |
| `--landscape-check` | off | After the benchmark, send a landscape `updateViewport` and time the switch. |
| `--send-desktop-swipe <direction>` | none | Authenticate, wait for the first video frame, send one three-finger desktop swipe, wait 1.5 s and disconnect. `<direction>` is `previous-space`, `next-space`, `mission-control` or `app-expose`. |
| `--send-right-hold-menu <ms>:<points>` | none | In the test window's right-click area: hold the right button for `<ms>` milliseconds, drag down `<points>` points (may be `0`), release, then press Esc. Example: `1000:0`, `600:45`. Cannot be combined with `--send-desktop-swipe`. |
| `-h`, `--help` | | Print the usage text and exit. |

An unknown option, or an error during the run, exits with status 1.

### `diagnose`

`koala-mac diagnose [output-dir]` runs a fixed series of display
experiments (`MacEmpiricalDiagnostics.runAll` in
`Sources/KoalaMacKit/MacEmpiricalDiagnostics.swift`): it creates temporary
virtual displays, switches their modes, takes screenshots, compares HEVC and
H.264 encoding, and moves the pointer (restoring it at the end). Screenshots
go to `output-dir`, default `/tmp/koala-evidence/mac-experiments`. It exits
with status 1 on failure.

### `--version`

Prints `koala-mac <version>`. The version string is
`KoalaMacVersion.versionString` in `Sources/KoalaMacKit/KoalaMacVersion.swift`.

## Menu bar app launch arguments

`Koala.app` takes no command-line options of its own. By default it runs the
server on `127.0.0.1:47800` with USB on and no LAN listener, and loads
`~/.config/koala/relay.json` if it exists. For automated tests and local
checks it reads a few overrides from the launch arguments, for example
`open Koala.app --args -KoalaPort 47911`. They are read from
`UserDefaults.argumentDomain` and are never stored (`KoalaLaunchOverrides`
in `Sources/KoalaMacKit/KoalaAppSupport.swift`).

| Argument | Meaning |
| --- | --- |
| `-KoalaPort <port>` | Use another local port instead of `47800`. |
| `-KoalaDataDir <dir>` | Use another folder for `pairing.key`. |
| `-KoalaFilesDir <dir>` | Use another file transfer root instead of `~/Koala`. |
| `-KoalaUSB NO` | Turn the USB path off. |
| `-KoalaRelay NO` | Do not load the relay configuration or connect to a relay. |
| `-KoalaStartWithoutPermissions YES` | Start the server even when Screen Recording or Accessibility is missing. |
| `-KoalaLogPath <file>` | Write the app log here instead of `~/Library/Logs/Koala/koala.log`. |

## `koala-relay`

`koala-relay` is the self-hosted WebSocket relay in `relay/`. Flags are
defined in `relay/main.go`, defaults in `DefaultConfig` in
`relay/server.go`. Go's `flag` package accepts `-name` and `--name`
equally. Building, tokens, systemd and reverse proxy setup are in
[relay/README.md](../relay/README.md).

| Flag | Default | Meaning |
| --- | --- | --- |
| `-listen <addr>` | `127.0.0.1:18700` | TCP listen address. |
| `-path-prefix <path>` | `/koala-relay` | URL path prefix of all endpoints. |
| `-token-file <file>` | none | Bearer token file: one token per line; empty lines and lines starting with `#` are ignored. Re-read on `SIGHUP`. Without it the relay accepts connections without a token and logs a warning. |
| `-tls-cert <file>` | none | TLS certificate, for terminating TLS in the relay itself. Must be given together with `-tls-key`. |
| `-tls-key <file>` | none | TLS private key. |
| `-stats-interval <duration>` | `1h` | Interval of the traffic summary log line. |
| `-pair-timeout <duration>` | `10s` | How long a phone waits for a standby Mac before close code `4404`. Must be positive. |
| `-write-timeout <duration>` | `30s` | How long one outbound write may block before close code `4413`. Must be positive. |
| `-max-message-bytes <n>` | `1048576` (1 MiB) | Largest WebSocket message accepted. Must be positive. |
| `-max-backlog-bytes <n>` | `8388608` (8 MiB) | Largest number of bytes waiting to be written in one direction. Must be positive. |
| `-version` | | Print the build version and exit. Release builds set it with `-ldflags "-X main.version=<version>"`; a plain `go build` prints `dev`. |

Fixed values that have no flag: the relay pings each WebSocket every 20 s
and closes it after 60 s without any incoming frame or pong; a room holds at
most 2 standby Mac connections and at most 2 pairs (active pairs plus phones
waiting for a Mac).

### Endpoints

| Path | Method | Meaning |
| --- | --- | --- |
| `<prefix>/healthz` | `GET`, `HEAD` | Returns `200` and `ok`. No token needed. |
| `<prefix>/v1/mac?room=<room>` | `GET` (WebSocket) | A Mac waits here as a standby connection. |
| `<prefix>/v1/phone?room=<room>` | `GET` (WebSocket) | A phone is paired with a standby Mac of the same room. |

`<room>` is 64 lowercase hexadecimal digits that both ends derive from the
pairing key (`PairingCrypto.deriveRelayRoomIdentifier` in
`Sources/KoalaShared/PairingSecurity.swift`). When both ends are connected
the relay sends each of them the text message `{"type":"paired","v":1}` and
from then on copies binary messages between them unchanged. Text messages
from clients are never forwarded.

### Exit codes

| Code | When |
| --- | --- |
| `0` | `-version` or `-h`; or a clean shutdown after `SIGINT` or `SIGTERM`. |
| `1` | The token file cannot be read, or the listener fails. |
| `2` | A flag cannot be parsed, or the configuration is invalid (only one of `-tls-cert` and `-tls-key`, or a timeout or size that is not positive). |

### HTTP status codes

| Status | When |
| --- | --- |
| `401` | `Authorization: Bearer <token>` is missing or does not match a token in the token file. Checked first. |
| `405` | The method is not `GET` (or `HEAD` for `/healthz`). |
| `400` | `room` is missing, repeated, or not 64 lowercase hexadecimal digits. |
| `404` | Any other path. |

### WebSocket close codes

The `close_reason` value appears in the relay's connection log.

| Code | `close_reason` | When |
| --- | --- | --- |
| `1000` | `peer_closed` | The other side of the pair went away. |
| client's code | `client_closed` | The client closed the connection. The log records the code the client sent, or `1006` when the TCP connection just ended. |
| `1001` | `keepalive_timeout`, `server_shutdown` | No frame or pong for 60 s, or the relay is stopping. |
| `1006` | `io_error` | The connection failed. Logged only; no close frame can be sent. |
| `1008` | `data_before_paired` | A client sent binary data before it was paired. |
| `4404` | `pair_timeout` | No standby Mac in the room within `-pair-timeout`. |
| `4413` | `message_too_large`, `write_timeout`, `backlog_exceeded` | A message exceeded `-max-message-bytes`, a write blocked longer than `-write-timeout`, or one direction exceeded `-max-backlog-bytes`. Once paired, both sides are closed. |
| `4429` | `standby_replaced`, `room_limit_exceeded` | A third standby Mac replaced the oldest one, or the room already has 2 pairs. |

## Protocol

The message types and constants are in
`Sources/KoalaShared/ProtocolMessages.swift`. The Mac handles messages in
`MacStreamServer.handleIncomingMessage` and `handleAuthenticatedMessage`
(`Sources/KoalaMacKit/MacStreamServer.swift`,
`Sources/KoalaMacKit/MacStreamServer+Messages.swift`); the phone handles them
in `KoalaSessionClient.handleIncomingMessage`
(`ios/StreamCore/KoalaSessionClient+Inbound.swift`).

### Framing

Every message is one frame. Integers are big-endian.

| Bytes | Field |
| --- | --- |
| 2 | Magic `0x5053` |
| 1 | Message type (table below) |
| 1 | Reserved, `0` |
| 4 | Payload length, at most 16 MiB |
| n | Payload |

A peer that receives a type code it does not know cannot decode the frame
and closes the connection. That is why every message added after version 1
is only sent to a peer whose `hello` reports a high enough version.

### Versions

The current protocol version is `ProtocolConstants.protocolVersion` (11). The
Mac accepts a `hello` from version `minimumSupportedProtocolVersion` (1) up
to the current version and rejects anything else.

| Constant | Value | Gates |
| --- | --- | --- |
| `sessionEndingMinimumProtocolVersion` | 3 | `sessionEnding` |
| `atomicClipboardPasteMinimumProtocolVersion` | 4 | `clipboardPasteRequest`, `clipboardPasteResult` |
| `audioMinimumProtocolVersion` | 5 | `audioStreamRequest`, `audioConfiguration`, `audioFrame` |
| `fileTransferMinimumProtocolVersion` | 6 | all `fileTransfer*` messages (`Sources/KoalaShared/FileTransferSupport.swift`) |
| `displaySourceMinimumProtocolVersion` | 7 | all `displaySource*` messages and `authenticationResponseWithInitialDisplaySource` (`Sources/KoalaShared/DisplaySourceSupport.swift`) |
| `keyHintMinimumProtocolVersion` | 8 | the 8-byte key hint at the end of `authenticationChallenge` |
| `reasonCodeMinimumProtocolVersion` | 9 | the reason code at the end of `authenticationResult`, `moveWindowResponse`, `activateApplicationResponse`, `clipboardPasteResult`, `unlockMacResponse`, `displaySourceSelectionResult`, `fileTransferResult` and `fileTransferListResult` (see [Reason codes](#reason-codes)) |
| `systemAuthorizationPromptMinimumProtocolVersion` | 10 | `systemAuthorizationPrompt` (`Sources/KoalaShared/SystemAuthorizationPrompt.swift`, see [System authorization prompt](#system-authorization-prompt)) |
| `sessionTakeoverMinimumProtocolVersion` | 11 | `sessionTakenOver` and the 16-byte installation identifier at the end of `authenticationResponseWithInitialDisplaySource` (see [Session takeover](#session-takeover)) |

`relayConfiguration` has no named constant; `handleIncomingMessage` sends it
only when `hello.protocolVersion >= 2`.

`ProtocolMessageType.minimumPeerProtocolVersion` lists the same minimum for
every message type in code. `PeerVersionGatedChannel`
(`Sources/KoalaMacKit/PeerVersionGatedChannel.swift`), which wraps every
session channel on the Mac, does not send a message to a phone whose `hello`
reports a lower version, or before a `hello` arrives, and reports
`MessageNotSentToOlderPeer` to the sender instead.

### Handshake

The handshake is enforced by `ServerSessionSecurityGate` in
`Sources/KoalaShared/PairingSecurity.swift`.

1. The phone sends `hello`.
2. The Mac checks the version and answers with `authenticationChallenge`: a
   32-byte nonce, plus a key hint for version 8 and later.
3. The phone answers with `authenticationResponse` (version 6 and earlier)
   or `authenticationResponseWithInitialDisplaySource` (version 7 and later):
   its own nonce and an HMAC-SHA256 over both nonces with a key derived from
   the pairing key. From version 11 the response ends with the phone's
   16-byte installation identifier (see [Session takeover](#session-takeover)).
4. The Mac verifies the HMAC and sends `authenticationResult` with its own
   HMAC, which the phone verifies. On success the Mac then sends
   `relayConfiguration` (if a relay is configured), `macStatus`, and the
   display and video messages.

Any other message before step 4 completes, or a handshake message after it,
closes the connection.

### Message types

Direction is the side that sends the message. "Base" means the message
exists since version 1 and is not gated.

| Code | Message | Direction | Payload | Min. version | Purpose |
| --- | --- | --- | --- | --- | --- |
| `0x01` | `hello` | iPhone → Mac | `HelloPayload` | base | Opens a session: protocol version, device model, screen size, safe area, viewport, quality preset, HEVC support. |
| `0x02` | `authenticationChallenge` | Mac → iPhone | `AuthenticationChallengePayload` | base | Server nonce; from version 8 also a key hint that tells the phone which Mac is on USB. |
| `0x03` | `authenticationResponse` | iPhone → Mac | `AuthenticationResponsePayload` | base | Client nonce and client HMAC, for peers below version 7. |
| `0x04` | `authenticationResult` | Mac → iPhone | `AuthenticationResultPayload` | base | Accepts or rejects; carries the server HMAC; from version 9 a rejection also carries a reason code. |
| `0x05` | `displayConfiguration` | Mac → iPhone | `DisplayConfigurationPayload` | base | Size, scale, refresh rate, orientation and codec of the streamed display. |
| `0x06` | `updateViewport` | iPhone → Mac | `ViewportConfigurationPayload` | base | The phone's usable area changed (rotation, size tier); the Mac resizes the virtual display. |
| `0x07` | `updateQualityPreset` | iPhone → Mac | `VideoQualityPreset` | base | The user picked another quality preset. |
| `0x10` | `videoParameterSets` | Mac → iPhone | `VideoParameterSetsPayload` | base | Codec parameter sets (HEVC VPS, SPS, PPS or H.264 SPS, PPS). |
| `0x11` | `videoFrame` | Mac → iPhone | `VideoFramePayload` | base | One encoded video frame with sequence number and timestamps. |
| `0x12` | `requestKeyframe` | iPhone → Mac | none | base | Asks for a keyframe now. |
| `0x13` | `receiverStatistics` | iPhone → Mac | `ReceiverStatisticsPayload` | base | Received and dropped frames, decode time and round-trip time; drives frame rate and bitrate adaptation. |
| `0x20` | `inputEvent` | iPhone → Mac | `InputEventPayload` | base | Pointer move, click, drag, scroll, text, special key, shortcut or desktop swipe. |
| `0x21` | `cursorShape` | Mac → iPhone | `CursorShapePayload` | base | Cursor image (PNG), size, hotspot and visibility. |
| `0x22` | `cursorPosition` | Mac → iPhone | `CursorPositionPayload` | base | Cursor position and whether it is on the streamed display. |
| `0x30` | `windowListRequest` | iPhone → Mac | none | base | Asks for the Mac's windows. |
| `0x31` | `windowListResponse` | Mac → iPhone | `[WindowInformation]` | base | The window list. |
| `0x32` | `moveWindowRequest` | iPhone → Mac | `MoveWindowRequestPayload` | base | Moves a window to the streamed virtual display or back to the main display. |
| `0x33` | `moveWindowResponse` | Mac → iPhone | `MoveWindowResponsePayload` | base | Result of a window move. |
| `0x34` | `applicationListRequest` | iPhone → Mac | none | base | Asks for the running applications. |
| `0x35` | `applicationListResponse` | Mac → iPhone | `[RunningApplicationInfo]` | base | Running applications with icons. |
| `0x36` | `activateApplicationRequest` | iPhone → Mac | `ActivateApplicationRequestPayload` | base | Brings an application to the streamed display. |
| `0x37` | `activateApplicationResponse` | Mac → iPhone | `ActivateApplicationResponsePayload` | base | Result of the activation. |
| `0x40` | `ping` | iPhone → Mac | `PingPongPayload` | base | Round-trip time sample. |
| `0x41` | `pong` | Mac → iPhone | `PingPongPayload` | base | Answer to `ping` with the Mac's timestamp. |
| `0x50` | `clipboardText` | Both | `ClipboardTextPayload` | base | Clipboard text. The Mac sends its clipboard when it changes; the phone sends when the user syncs. |
| `0x51` | `clipboardPasteRequest` | iPhone → Mac | `ClipboardPasteRequestPayload` | 4 | Sets the Mac clipboard and presses ⌘V as one step. |
| `0x52` | `clipboardPasteResult` | Mac → iPhone | `ClipboardPasteResultPayload` | 4 | Result of the paste. |
| `0x60` | `macStatus` | Mac → iPhone | `MacStatusPayload` | base | Whether the screen is locked and whether input permissions are granted. |
| `0x61` | `unlockMacRequest` | iPhone → Mac | `UnlockMacRequestPayload` | base | The unlock password sealed with AES-GCM under a per-session key. |
| `0x62` | `unlockMacResponse` | Mac → iPhone | `UnlockMacResponsePayload` | base | Result of the unlock attempt. |
| `0x63` | `sessionEnding` | Mac → iPhone | `SessionEndingPayload` | 3 | Why the Mac is about to end the session: sleep, power off, service stopping, or Screen Recording missing. |
| `0x64` | `sessionTakenOver` | Mac → iPhone | none | 11 | Another device took over the session; the Mac closes this phone's connection next, and the phone does not reconnect on its own. |
| `0x70` | `relayConfiguration` | Mac → iPhone | `RelayConfigurationPayload` | 2 | Relay URL and token, sent after authentication so that a paired phone learns the relay. |
| `0x80` | `audioStreamRequest` | iPhone → Mac | `AudioStreamRequestPayload` | 5 | Turns system audio on or off for this session. |
| `0x81` | `audioConfiguration` | Mac → iPhone | `AudioConfigurationPayload` | 5 | Audio codec (AAC-ELD or AAC-LC) parameters, or why audio is unavailable. |
| `0x82` | `audioFrame` | Mac → iPhone | `AudioFramePayload` | 5 | One encoded audio packet. |
| `0x90` | `fileTransferListRequest` | iPhone → Mac | `FileTransferListRequestPayload` | 6 | Asks for the files the Mac offers to the phone. |
| `0x91` | `fileTransferListResult` | Mac → iPhone | `FileTransferListResultPayload` | 6 | The file list, or why it is unavailable. |
| `0x92` | `fileTransferDownloadRequest` | iPhone → Mac | `FileTransferDownloadRequestPayload` | 6 | Asks the Mac to send one listed file. |
| `0x93` | `fileTransferStart` | Both | `FileTransferStartPayload` | 6 | Starts a transfer with name and size; the phone sends it for uploads, the Mac for downloads. |
| `0x94` | `fileTransferData` | Both | `FileTransferDataPayload` | 6 | One chunk of file data at an offset. |
| `0x95` | `fileTransferAcknowledgment` | Both | `FileTransferAcknowledgmentPayload` | 6 | Bytes received so far; the receiver sends it for flow control. |
| `0x96` | `fileTransferEnd` | Both | `FileTransferEndPayload` | 6 | End of data with the SHA-256 of the whole file. |
| `0x97` | `fileTransferResult` | Both | `FileTransferResultPayload` | 6 | The receiver's verdict: final name and SHA-256, or a failure reason. |
| `0x98` | `fileTransferCancel` | iPhone → Mac | `FileTransferCancelPayload` | 6 | The user cancelled a transfer. |
| `0xA0` | `displaySourceListRequest` | iPhone → Mac | `DisplaySourceListRequestPayload` | 7 | Asks for the Mac's physical displays. |
| `0xA1` | `displaySourceListResult` | Mac → iPhone | `DisplaySourceListResultPayload` | 7 | Display list and current source; the Mac also pushes it unrequested (request ID 0) when displays change. |
| `0xA2` | `displaySourceSelectionRequest` | iPhone → Mac | `DisplaySourceSelectionRequestPayload` | 7 | Switches between the virtual display and a physical display. |
| `0xA3` | `displaySourceSelectionResult` | Mac → iPhone | `DisplaySourceSelectionResultPayload` | 7 | Outcome of the switch and the source actually in use. |
| `0xA4` | `displaySourceReady` | iPhone → Mac | `DisplaySourceReadyPayload` | 7 | The phone shows the new source; the Mac turns input back on and sends a keyframe. |
| `0xA5` | `authenticationResponseWithInitialDisplaySource` | iPhone → Mac | `AuthenticationResponseWithInitialDisplaySourcePayload` | 7 | Replaces `authenticationResponse` from version 7; the HMAC also covers the display source to start with. From version 11 it ends with the phone's installation identifier. |
| `0xB0` | `systemAuthorizationPrompt` | Mac → iPhone | `SystemAuthorizationPromptPayload` | 10 | A macOS authorization prompt appeared, moved to another display, or closed: the display source that shows it and its frame on that display. |

### Session takeover

The Mac runs one phone session at a time. When a phone authenticates while
another session is active, `MacStreamServer.activateAuthenticatedSession`
makes the new session active and ends the old one with
`MacStreamServer.endReplacedSession` (`Sources/KoalaMacKit/SessionTakeover.swift`).
Before version 11 the old phone only saw its connection close, took that for
a dropped connection and reconnected, which took the session back; with two
phones paired to one Mac the two kept taking it from each other.

- **Installation identifier.** From version 11 the phone ends
  `authenticationResponseWithInitialDisplaySource` with 16 random bytes that
  identify this installation of the app (`PhoneInstallationIdentifier` in
  `ios/StreamCore/PhoneInstallationIdentifier.swift`). The same phone sends
  the same bytes on USB, the LAN and the relay and on every reconnect. The
  identifier is not in `hello`: a Mac rejects a payload with bytes it does
  not expect, and a Mac below version 11 would then fail to decode the
  `hello` instead of rejecting its version, so the phone could not fall back
  to the older version. The response goes only to a Mac that answered a
  version 11 `hello` with a challenge, which a Mac below version 11 never
  does. The phone does not add the identifier to a response for version 10
  or lower. The identifier is not covered by the HMAC; it only decides
  whether the Mac sends `sessionTakenOver`, and the Mac logs at most its
  first 8 hexadecimal digits.
- **When the Mac sends `sessionTakenOver`.** `SessionTakeoverPolicy.action`
  sends it only when the replaced phone is on version 11 or later and sent an
  identifier, and the new session's identifier differs or is missing (a
  phone below version 11). A phone that connects again or over another path
  sends the same identifier and is closed without the message, as before.
  A phone below version 11 is always closed without it; it would not
  understand type `0x64`.
- **Order and deadline.** `SessionTakeoverPolicy.notifyThenClose` sends the
  message and closes the old connection when the send completes, or after
  `noticeDeadlineSeconds` (1 second) if it does not, so a stalled link cannot
  keep the old connection open. The wait runs on a background queue, never
  on the main queue, a serial queue of the server or under `sessionLock`.
  Until it closes, `handleAuthenticatedMessage` ignores everything the old
  session sends, so the old phone cannot resize the new phone's display or
  get answers.
- **What the phone does.** `KoalaSessionClient.applySessionTakenOver`
  (`ios/StreamCore/KoalaSessionClient+SessionTakeover.swift`) ends the
  session as if the user had disconnected, which stops USB listening, and
  sets `sessionTakeover`. While it is set the phone makes no connection on
  its own: no reconnect after the drop, none from the network monitor or on
  the return to the foreground, and a USB connection the Mac opens is closed
  without a handshake. The home screen shows that another device took over,
  with a Reconnect button. The state ends when the user reconnects, enters a
  pairing string, chooses a Mac, starts USB listening, or disconnects; it is
  not kept across launches. The notice and the close that follows each
  queue work on the main actor; whichever runs first applies the takeover
  (`ChannelAttemptState.sessionTakenOverReceived`).

### System authorization prompt

From version 10 (`systemAuthorizationPromptMinimumProtocolVersion`) the Mac
tells the phone when a macOS authorization prompt, the password dialog that
`SecurityAgent` shows, is on screen. Such a prompt is often on the main
display while the phone shows the virtual display, so the user cannot see
what the Mac is waiting for.

- **Detection.** While a session runs, `SystemAuthorizationPromptMonitor`
  (`Sources/KoalaMacKit/SystemAuthorizationPromptMonitor.swift`) reads the
  on-screen window list about once a second. A window counts as a prompt when
  its owner is in `SystemAuthorizationPromptDetector.promptOwnerNames`
  (only `SecurityAgent`), it is visible, and both sides are at least 40 pt.
  The monitor reads the owner, layer, alpha and bounds of each window, never
  its title or content.
- **When it is sent.** Once when a session starts with a prompt already on
  screen, and then only when the prompt appears, closes, or moves to another
  display. Moving within one display is not sent.
- **Payload.** `SystemAuthorizationPromptPayload`: a `Bool` that says whether
  a prompt is on screen; the display source that shows it as a
  `DisplaySourceTarget` (a `UInt8` kind and a `UInt32` display identifier,
  the same identifier as in `displaySourceListResult`, or the virtual display
  when the prompt is on Koala's own virtual display); a `Bool` for the main
  display; and the prompt's frame in that display's points as four `Double`
  values (x, y, width, height). A closed prompt sends the virtual display and
  zeros, and the receiver ignores them. The phone rejects a payload for an
  open prompt whose frame is not finite, larger than 16384 pt, or empty.
- **Older phones.** `PeerVersionGatedChannel` does not send the message to a
  phone below version 10, which therefore never receives a type code it
  cannot decode, and the Mac does not start the monitor for such a session.
- **What the phone does.** It shows a banner. When the prompt is on another
  display, the banner offers to switch to it with the normal
  `displaySourceSelectionRequest`; once the phone shows that display, it zooms
  onto the prompt with the local zoom (2× to 4×). After the prompt closed, a
  phone that switched from the banner offers to switch back for 6 seconds and
  never switches back by itself.

### Reason codes

From version 9 (`reasonCodeMinimumProtocolVersion`) the Mac appends a
reason to the eight Mac → iPhone results that carry a free-text reason:
`authenticationResult`, `moveWindowResponse`, `activateApplicationResponse`,
`clipboardPasteResult`, `unlockMacResponse`, `displaySourceSelectionResult`
(`message`), `fileTransferResult` (`failureReason`) and
`fileTransferListResult` (`unavailableReason`). The type is `ProtocolReason`
in `Sources/KoalaShared/ProtocolReason.swift`.

- **Wire format.** After the payload's existing fields: a `UInt16` code, then
  the arguments as a `UInt32` count (at most 8) and that many strings (at
  most 1024 bytes each). A payload without these bytes has no reason.
- **The text field is unchanged.** It still holds the Simplified Chinese
  text (`ProtocolReason.chineseText`) the Mac sent before version 9, and the
  Mac's logs print it.
- **Older phones.** Every session channel on the Mac is a
  `PeerVersionGatedChannel`
  (`Sources/KoalaMacKit/PeerVersionGatedChannel.swift`), which removes the
  reason for a phone whose `hello` reports a version below 9, or before a
  `hello` arrives. Such a phone receives the version 8 payload byte for byte.
- **Older Macs.** A Mac before version 9 sends no reason; the phone shows the
  Mac's text as it did before.
- **Version rejections.** When the Mac rejects the phone's `hello` with
  code 1, the phone connects again with the Mac's version, the code's second
  argument. It reads the version from the text only when there is no
  reason, that is from a Mac before version 9. A second argument that is
  not a version leaves the version unknown, and the phone does not connect
  again (`ConnectionErrorFormatter.serverProtocolVersion(ofVersionRejection:)`
  in `Sources/KoalaShared/ConnectionErrorFormatter.swift`).
- **Unknown codes.** A code the phone does not know, or a code with the wrong
  number of arguments, is shown as a general message that names the code and
  asks the user to update the app (`ProtocolReason.localizedText` in
  `ios/StreamCore/ProtocolReasonText.swift`).
- **Numbers and names.** Numbers are sent as decimal text. An application
  the Mac cannot name is sent as an empty name, which the phone shows in its
  own language.

A released code never changes meaning; a new reason gets a new code.
Arguments are listed in the order the text uses them.

| Code | Case | Arguments | Chinese text |
| --- | --- | --- | --- |
| 1 | `protocolVersionMismatch` | phone version, Mac version | 协议版本不匹配：客户端 v…，服务端 v… |
| 2 | `authenticationFailed` | | HMAC 校验失败 |
| 3 | `unexpectedMessage` | message type, two hex digits | 拒绝未认证连接发送的消息（type=0x…） |
| 100 | `windowPullNotNeededOnPhysicalDisplay` | | 物理屏模式下不需要拉窗口，切回手机比例虚拟屏后再拉 |
| 101 | `virtualDisplayNotReady` | | 虚拟显示器未就绪 |
| 102 | `testModeWindowMoveBlocked` | | 测试模式安全限制：禁止移动非本进程窗口 |
| 103 | `ownWindowMoved` | | 已移动本进程窗口 |
| 104 | `ownWindowMoveFailed` | | 移动本进程窗口失败 |
| 105 | `windowNotFound` | | 未找到目标 AXUIElement 窗口 |
| 106 | `windowMoved` | | 窗口移动完成 |
| 107 | `windowPositionFailed` | | AX 设置窗口位置失败 |
| 108 | `windowPullFailed` | application name | … 的窗口没能移到手机屏 |
| 109 | `fullScreenExitFailed` | application name | … 正在全屏显示，没能退出全屏。请先在 Mac 上退出全屏再试 |
| 110 | `testModeActivationBlocked` | | 测试模式安全限制：禁止激活非本进程应用 |
| 111 | `testModeActivationAndMoveBlocked` | | 测试模式安全限制：禁止激活或移动非本进程应用 |
| 112 | `applicationNotRunning` | | 目标应用未运行 |
| 113 | `applicationActivated` | | 已激活应用 |
| 114 | `applicationActivatedAndFilled` | | 已激活并铺满手机屏 |
| 115 | `applicationHasNoMovableWindow` | | 应用已激活，但当前无可移动窗口 |
| 116 | `applicationWindowPositionFailed` | | 应用窗口设置位置失败 |
| 117 | `applicationWindowNotInAccessibility` | application name | … 已激活，但辅助功能里找不到它的窗口，暂时没法移到手机屏 |
| 118 | `displayWidenedForWindow` | window minimum width, display width | 这个窗口最窄 … pt，手机屏已放宽到 … pt 以完整显示 |
| 119 | `displayWidenedToLimitForWindow` | window minimum width, width limit, clipped width | 这个窗口最窄 … pt，手机屏已放宽到上限 … pt，右侧仍超出约 … pt |
| 120 | `displayAtLimitForWindow` | window minimum width, width limit, clipped width | 这个窗口最窄 … pt，手机屏已达上限 … pt，右侧仍超出约 … pt |
| 121 | `displayWidenedForPanel` | panel width, temporary display width | 弹出的面板宽 … pt，手机屏已临时放宽到 … pt，面板关闭后恢复 |
| 122 | `panelWiderThanDisplayLimit` | panel width | 弹出的面板宽 … pt，超过手机屏上限，右侧仍有部分超出 |
| 200 | `pasteDisplaySourceSwitching` | | 正在切换显示内容 |
| 201 | `pasteSessionEnded` | | 连接已结束，未粘贴 |
| 202 | `pasteTimedOut` | | Mac 处理超时，未粘贴 |
| 203 | `pasteTextTooLarge` | | 剪贴板文字超过 2 MB，未粘贴 |
| 204 | `pasteClipboardWriteFailed` | | Mac 剪贴板写入失败，未粘贴 |
| 205 | `pasteClipboardCheckFailed` | | Mac 剪贴板读回核对失败，未粘贴 |
| 206 | `pasteKeystrokeFailed` | | Mac 无法发送 ⌘V，请检查辅助功能权限 |
| 300 | `unlockInProgress` | | 正在处理上一次解锁请求，请稍候 |
| 301 | `unlockRateLimited` | | 解锁请求过于频繁，请 3 秒后再试 |
| 302 | `unlockMissingPermission` | | Mac 缺少辅助功能或事件发送权限，无法远程解锁 |
| 303 | `unlockNotLocked` | | Mac 当前未锁屏 |
| 304 | `unlockRequestInvalid` | | 解锁请求校验失败，请重试 |
| 305 | `unlockPasswordEmpty` | | 解锁密码为空 |
| 306 | `unlockUntypableCharacter` | | 密码包含无法键入的字符 |
| 307 | `unlockKeyEventsFailed` | | 无法向系统发送键盘事件，请检查 Mac 辅助功能权限 |
| 308 | `unlockSucceeded` | | Mac 已解锁 |
| 309 | `unlockStillLocked` | | Mac 仍处于锁屏状态，可能密码错误，请重试 |
| 310 | `unlockSessionNonceMissing` | | 当前会话缺少安全随机数，请重新连接后再试 |
| 400 | `displaySourceSwitchInProgress` | | 正在切换显示内容，请稍候 |
| 401 | `physicalCaptureFailed` | | 物理屏采集失败，已切回手机比例虚拟屏 |
| 402 | `selectedPhysicalDisplayDisconnected` | | 所选物理屏已断开，已切回手机比例虚拟屏 |
| 403 | `displaySourceReadyTimedOut` | | 等待手机确认显示内容超时 |
| 404 | `physicalDisplayDisconnected` | | 那块屏幕已断开，已切回手机比例虚拟屏 |
| 500 | `fileTransferUnavailable` | | 文件传输不可用 |
| 501 | `fileTransferTurnedOff` | | Mac 关闭了文件传输 |
| 502 | `outboxUnreadable` | | 无法读取 Mac 发到手机目录 |
| 503 | `macDiskFull` | | Mac 磁盘空间不足 |
| 504 | `fileTooLarge` | | 文件超过 2 GB |
| 505 | `invalidFileName` | | 文件名无效 |
| 506 | `receivedFileCreateFailed` | | Mac 无法创建接收文件 |
| 507 | `invalidDataOffset` | | 文件数据偏移无效 |
| 508 | `receivedFileWriteFailed` | | Mac 写入接收文件失败 |
| 509 | `checksumMismatch` | | 校验不一致已删除 |
| 510 | `receivedFileFinishFailed` | | Mac 无法完成接收文件 |
| 511 | `invalidFileNameOrPath` | | 文件名或路径无效 |
| 512 | `fileChanged` | | 文件已变化，请刷新 |
| 513 | `fileReadFailed` | | Mac 读取文件失败 |
| 514 | `connectionLost` | | 连接断开，传输中断 |
| 515 | `cancelled` | | 已取消 |

On success the phone shows a `moveWindowResponse` or
`activateApplicationResponse` only for codes 118, 119 and 121
(`ProtocolReasonCode.isWideningNotice`); from a Mac before version 9, only a
text that contains 放宽. A rejection in `authenticationResult` with code 1, or
with a code the phone does not know, is shown as the version mismatch; any
other code as a pairing key mismatch.

## Files and stored state

"Logs" says whether the value can appear in a log file, the terminal or the
phone's diagnostics. The redaction rules are in the Logging section of
[docs/code-standards.md](code-standards.md#logging) and in
[SECURITY.md](../SECURITY.md).

### Mac

| Path or key | Written by | Mode | Contents | Logs |
| --- | --- | --- | --- | --- |
| `~/Library/Application Support/Koala/` | `serve`, `probe`, menu bar app | `0700`, reset on each start | Folder of `pairing.key`. Changed with `--data-dir` or `-KoalaDataDir`. | No. |
| `~/Library/Application Support/Koala/pairing.key` | Created on first start (`PairingKeyStore` in `Sources/KoalaShared/PairingSecurity.swift`) | `0600`, reset on each start | The 256-bit master key as one line of 64 hexadecimal digits. Deleting it unpairs every phone. | `serve` prints the pairing string, which contains the key, to the terminal on purpose. The menu bar app does not print it, and its log passes through `LogRedaction.redact`. |
| `~/.config/koala/relay.json` | Menu bar app setup window (`RelayConfigurationFileStore` in `Sources/KoalaMacKit/RelayConfigurationFileStore.swift`); you, for `serve --relay-config` | Folder `0700`, file `0600` when the app writes it; set `0600` yourself otherwise | `{"url": "wss://...", "token": "..."}` | The token is never logged; `RelayConfiguration.description` shows only whether a token is set, and the relay bridge log replaces the token and the full room identifier. |
| `~/Library/Logs/Koala/koala.log` | Menu bar app only (`KoalaLogRedirector` in `Sources/KoalaMacKit/KoalaAppSupport.swift`) | `0600` when created | The app's stdout and stderr. stdout lines get a timestamp and pass through `LogRedaction.redact`; stderr is written directly so that crash output is kept. | This is the log. |
| `~/Library/Logs/Koala/koala.log.1` | Menu bar app | as above | At app start, a `koala.log` larger than 5 MiB is renamed to `koala.log.1`, replacing the previous one. | This is the log. |
| `~/Koala/收件箱/` | File transfer (`MacFileTransferController` in `Sources/KoalaMacKit/MacFileTransferController.swift`) | default | Files received from the phone ("Inbox"). A file is written as `<name>.koala-part` until its SHA-256 matches, then renamed. Leftover `.koala-part` files are deleted at start. An upload is refused when free space is below its size plus 1 GiB. | `[File]` lines carry transfer ID, direction, byte count, a SHA-256 prefix and the result; no file names. |
| `~/Koala/发到手机/` | You | default | Files offered to the phone ("Send to phone"). Hidden files and `.koala-part` files are not listed. | As above. |
| `--pairing-out` file | `serve` | `0600` | The full pairing string. | It is the secret; delete it when done. |
| `--input-log`, `--test-log` files | `serve` | default | Input and test window events. | `--input-log` records typed text by length only; the test window log records typed text in plain text. |
| `/tmp/koala-evidence/` | `serve --test-window`, `probe`, `diagnose` defaults | default | Test logs, probe frames and report, diagnose screenshots. | Screenshots show your screen. |

The menu bar app also keeps these keys in its own `UserDefaults` domain
(`KoalaAppController` in `mac/App/KoalaAppController.swift`). None of them
holds a secret.

| Key | Meaning |
| --- | --- |
| `KoalaOnboardingCompleted` | The setup window was finished. |
| `KoalaHasRequestedScreenCapturePrompt` | Access to Screen Recording was requested before. Every click on "Open Settings" requests it again; once this is set, the click also opens the System Settings page. |
| `KoalaHasRequestedAccessibilityPrompt` | The Accessibility prompt was already shown. |
| `KoalaPreventSleepOnACPower` | "Keep awake while on power"; `true` until you turn it off. |
| `KoalaHasInitializedLoginItem` | The app registered itself to open at login once, on its first start from `/Applications` or `~/Applications`. |

### iPhone

Keychain items are generic passwords with accessibility
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so they are not moved to
another device. `<bundle id>` is the app's bundle identifier; without one the
prefix is `koala`.

| Item | Account | Contents | Logs |
| --- | --- | --- | --- |
| Service `<bundle id>.pairing-secrets.v1` (`SystemPairingSecretStore` in `ios/StreamCore/PairingSecretStore.swift`) | Saved Mac ID | The pairing key in hexadecimal. | No; the diagnostics report passes the key to the redactor as a value to hide. |
| Service `<bundle id>.relay-configuration.v1` (`SystemRelayKeychainStore` in `ios/StreamCore/RelayKeychainStore.swift`) | Saved Mac ID | Relay URL and optional token. | No; diagnostics show only whether a relay is configured and whether it uses `wss://`. |

`UserDefaults` keys (`SavedHostStore` in `ios/StreamCore/SavedHostStore.swift`,
`KoalaSessionClient` in `ios/StreamCore/KoalaSessionClient.swift` and
`PhoneInstallationIdentifier` in `ios/StreamCore/PhoneInstallationIdentifier.swift`):

| Key | Contents |
| --- | --- |
| `Koala.SavedMacHosts.v1` | JSON list of paired Macs: ID, name, host, port, TLS flag, last connection time, USB flag and port, and the last known reason a session ended. The pairing key stays here only while it cannot yet be moved into the Keychain; the relay configuration is never stored here. |
| `Koala.LastActiveHostID.v1` | ID of the Mac used last. |
| `Koala.USBAutoListen.v1` | Whether the app waits for a USB connection automatically (on by default). |
| `Koala.interactionMode` | Trackpad or direct touch. |
| `Koala.isViewOnlyModeEnabled` | View-only mode. |
| `Koala.displaySizeTier` | Display size tier. |
| `Koala.qualityPreset` | Video quality preset. |
| `Koala.isMacAudioPlaybackEnabled` | Whether Mac audio plays on the phone. |
| `Koala.isBackgroundPictureInPictureEnabled` | Whether the stream continues in Picture in Picture in the background. |
| `Koala.InstallationIdentifier.v1` | A random UUID created on first use, not derived from the hardware or any Apple identifier. From protocol 11 the phone sends its 16 bytes to each Mac it authenticates with, so the Mac can tell another device from this phone connecting again (see [Session takeover](#session-takeover)). A stored value that cannot be read as a UUID is kept, and each launch then uses an identifier of its own. It is not in the diagnostics and is deleted with the app. |

Other state on the phone:

- Files downloaded from the Mac go to the app's Documents folder, which the
  Files app shows. While a transfer runs, temporary copies live in the app's
  temporary folder (`PhoneFileTransferStorage` in
  `ios/StreamCore/PhoneFileTransferController.swift`).
- The unlock password is not stored. It is sealed and sent for each unlock
  request.
- "Copy diagnostics" in the control panel builds a fixed list of lines (app
  and iOS version, model, path, latency, frame rate, bitrate, codec, display
  size, relay configured or not, reconnect count and the last 20 connection
  events) and puts it on the clipboard. Nothing is sent anywhere
  (`ConnectionDiagnosticsTextBuilder` in
  `ios/StreamCore/ConnectionDiagnostics.swift`).

### Relay server

| Item | Contents |
| --- | --- |
| Token file (`-token-file`) | One bearer token per line; keep it at mode `0600`. |
| Log (stdout, usually journald) | One JSON object per line: system events, one `connection` line per closed connection (first 8 characters of the room, role, remote IP, start and end time, bytes in and out, close code and reason) and a periodic `stats` line. Tokens, full room identifiers and forwarded payloads are never logged (`relay/logger.go`). |
