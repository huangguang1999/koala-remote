# Protocol and pairing

Koala's Mac and iOS sides share one Swift module for the wire protocol,
pairing, transport parameters, and codecs. Everything that crosses the
network or the USB tunnel is defined here.

## Responsibilities

- Length-prefixed binary framing and message payloads.
- The pairing master key, the pairing URI, and key derivation.
- Mutual HMAC-SHA256 challenge-response authentication before any session
  message is accepted.
- TLS-PSK parameters for the LAN listener and the relay path.
- Transport abstraction used by both apps and by the relay bridges.
- Codecs shared by both ends: video decoding, AAC audio, usbmuxd packets,
  and file transfer payloads.

## Key types and files

All paths are under `Sources/KoalaShared/`.

| Type | File | Role |
| --- | --- | --- |
| `BinaryEncoder`, `BinaryDecoder` | `BinaryCodec.swift` | Big-endian reading and writing with length limits. |
| `ProtocolConstants`, `ProtocolMessageType` | `ProtocolMessages.swift` | Frame magic `0x5053`, message type codes, protocol version and minimum version gates, default ports (`47800` for the server, `47801` for the USB device port). |
| `HelloPayload`, `AuthenticationChallengePayload` | `ProtocolMessages.swift` | Handshake messages; the challenge carries an optional 8-byte `keyHint` from protocol 8 onward. |
| `ProtocolReason`, `ProtocolReasonCode` | `ProtocolReason.swift` | The reason code the Mac appends to eight result messages from protocol 9, its arguments, and the Chinese text the Mac writes into the message field; `ProtocolMessage.adapted(toPeerProtocolVersion:)` removes it for older peers. |
| `SystemAuthorizationPromptPayload` | `SystemAuthorizationPrompt.swift` | The protocol 10 `systemAuthorizationPrompt` message: whether a macOS authorization prompt is on screen, the display source that shows it, and its frame on that display; also `systemAuthorizationPromptMinimumProtocolVersion`. |
| `PairingCrypto`, `PairingCredentials`, `PairingKeyStore` | `PairingSecurity.swift` | Key generation and storage, pairing URI generation and parsing, HKDF derivation, HMAC, key hint, relay room identifier, unlock password encryption. |
| `ServerSessionSecurityGate` | `PairingSecurity.swift` | Mac-side authentication state machine; from protocol 11 it also keeps the installation identifier the phone sent (`authenticatedInstallationIdentifier`). |
| `NetworkParametersBuilder`, `MessageTransportChannel`, `NWConnectionTransportChannel`, `PosixSocketTransportChannel` | `NetworkTransport.swift` | Builds `NWParameters` with or without TLS-PSK; channel implementations for Network.framework and POSIX sockets. |
| `FairMessageTransportChannel` | `FairMessageTransportChannel.swift` | Orders file transfer messages while letting control messages pass. |
| `HardwareVideoDecoder`, `VideoFormatUtilities` | `H264VideoFormatUtilities.swift` | VideoToolbox decoder for HEVC and H.264. |
| `AACAudioEncoder`, `AACAudioDecoder` | `AACAudioCodec.swift` | Audio codec wrappers. |
| `UsbmuxdPacketCodec`, `UsbmuxdStreamDecoder` | `UsbmuxdProtocol.swift` | plist v1 packets over `/var/run/usbmuxd`. |
| `RelayConfiguration`, `RelayEndpointRole` | `RelayConfiguration.swift` | Relay URL validation, endpoint construction, the role (`mac` or `phone`) on the relay path. |
| `RelayByteStreamConnection`, `PrePairedBufferingByteStream`, `RelayBidirectionalPump` | `RelayByteStream.swift` | Bridges local TCP/TLS bytes to a relay connection. |
| `RelayWebSocketConnection`, `RelayWebSocketConnector`, `RelayControlMessage` | `RelayWebSocket.swift` | WebSocket transport and the `paired` control frame. |
| `USBKeySelector`, `USBKeySelectorState`, `USBSelectionNotice` | `USBKeySelector.swift` | Chooses which saved Mac answers a USB challenge, and which notice the phone shows when it uses none. |
| `ConnectionErrorFormatter`, `ConnectionFailureMessage`, `PairingStringProblem` | `ConnectionErrorFormatter.swift`, `ConnectionFailureMessage.swift` | Turns network, TLS, authentication, USB listener and pairing string errors into a message value, whose Chinese text the Mac's logs and `koala-mac` print. |
| `LogRedaction` | `LogRedaction.swift` | Removes secrets from log text. |

## Framing and handshake

Every message on TCP, TLS-PSK, or the USB tunnel starts with an 8-byte
header: `magic` (2 bytes, `0x5053`), `type` (1 byte), `flags` (1 byte), and
`payloadLength` (4 bytes, big-endian, at most 16 MiB). The payload format
depends on `type`.

The current protocol version is 11, and the Mac still accepts version 1
clients. New messages are sent only when the peer's `HelloPayload.protocolVersion`
meets the matching minimum constant, for example
`ProtocolConstants.sessionTakeoverMinimumProtocolVersion` (11),
`systemAuthorizationPromptMinimumProtocolVersion` (10),
`reasonCodeMinimumProtocolVersion` (9),
`keyHintMinimumProtocolVersion` (8),
`audioMinimumProtocolVersion` (5), and
`atomicClipboardPasteMinimumProtocolVersion` (4).

A session proceeds as follows:

1. The phone sends `hello`.
2. The Mac generates a random `serverNonce` and sends
   `authenticationChallenge`. From protocol 8, for a phone that announced
   version 8 or later, the challenge also carries `keyHint`.
3. The phone computes the client HMAC with a key derived from the master
   key and answers with `authenticationResponse` (or, from protocol 7,
   `authenticationResponseWithInitialDisplaySource`, which from protocol 11
   ends with the phone's installation identifier).
4. The Mac verifies the response in `ServerSessionSecurityGate`, replies
   with `authenticationResult` and the server HMAC, and only then opens the
   session. Until this point no display configuration, video frame, or
   session message is sent, and early message types are rejected.

After authentication the Mac may send `relayConfiguration` to version 2 and
newer clients, and the phone reports its viewport and quality preset. Video,
input, cursor, window, application, clipboard, ping, status, audio, and
file transfer messages follow for the rest of the session.

## Pairing and key derivation

The Mac generates 32 random bytes with `SecRandomCopyBytes` and stores
them as hex in `~/Library/Application Support/Koala/pairing.key`
with mode `0600` in a `0700` directory (`PairingKeyStore`). The pairing
URI carries the host, port, TLS flag, key, name, optional USB parameters,
and optional relay URL and token:

```
koala://pair?v=<protocol version>&host=<host>&port=<port>&tls=<0|1>&key=<64 hex>&name=<name>[&usb=1][&usb_port=<port>][&relay=<url>][&relay_token=<token>]
```

`PairingCrypto` derives separate keys from the master key with
HKDF-SHA256, each with its own `info` or `salt`, so no purpose reuses
another's key:

- Authentication HMAC key.
- TLS pre-shared key for TLS 1.2 with
  `TLS_PSK_WITH_AES_128_GCM_SHA256` and `TLS_PSK_WITH_AES_256_GCM_SHA384`,
  built by `NetworkParametersBuilder.makeParameters(enableTLS:masterSecret:loopbackOnlyPort:)`.
- Key hint key (`Koala-KeyHint-v1`), used only for protocol 8
  USB identification.
- Saved-host identifier key (`Koala-HostID-v1`), which gives
  loopback Mac records a stable `loopback-<16 hex>` id.
- Relay room identifier: salt `koala-relay-room-v1`, info `room`, 32 bytes
  rendered as 64 lowercase hex characters.
- Unlock session key: `koala-unlock-v1`, salted with the session
  nonces, used with AES-GCM for the unlock password.

The pairing string itself is sensitive: anyone who reads it holds the
master key. Logs, diagnostics, and error messages must not contain the
pairing string, the key, the unlock password, the relay token, or more
than the first 8 characters of a relay room identifier.

## Protocol 8 keyHint

`AuthenticationChallengePayload.keyHint` is present only when the Mac sees
`hello.protocolVersion >= 8`. Its value is
`HMAC-SHA256(hintKey, "Koala-KeyHint-v1:" || serverNonce)` truncated
to 8 bytes (`PairingCrypto.computeKeyHint`). Because `serverNonce` changes
on every handshake, the hint only identifies a saved Mac for that one
handshake. It is not a stable identifier and does not reveal the master
key.

On the phone, `USBKeySelector` compares the hint against each saved Mac
(and the active credentials). A match selects that Mac's key. When no Mac
matches, or when an older Mac sends no hint, the selector either rotates
through saved keys one at a time (protocol 7) or reports that the cabled
Mac is not paired yet. See [USB](usb.md) for the full decision flow.

In protocol 8, loopback saved-host records also get an id from
`PairingCrypto.savedHostIdentifier` instead of the shared `127.0.0.1:47800`
address, and `SavedHostStore` migrates older records to it.

## Protocol 9 reason codes

Eight Mac → iPhone results carry a free-text reason (`message`,
`failureReason`, `unavailableReason`). Up to protocol 8 it is only
Simplified Chinese text. From protocol 9 the Mac also appends a
`ProtocolReason`: a code and its arguments, which the phone turns into text
in its own language. The text field keeps the same Chinese text, so the
Mac's logs and older phones see what they saw before. A result built with a
text and no `ProtocolReason` reaches every phone in Chinese;
`TestResultMessagesCarryAReason` in `scripts/guards/` counts such
constructions under `Sources/` against a baseline that only goes down. The
one left is the authentication rejection for the Mac's own failures during
the handshake, in `MacStreamServer.handleIncomingMessage`.

`ServerSessionSecurityGate.peerProtocolVersion` records the version from the
phone's `hello`, also when the version is rejected.
`ProtocolMessage.adapted(toPeerProtocolVersion:)` removes the reason for a
peer below 9 or before a `hello`, and the Mac sends every session message
through it (`PeerVersionGatedChannel` in `Sources/KoalaMacKit`). The codes,
their arguments and the rules for unknown codes are listed under
[Reason codes](../reference.md#reason-codes).

When the Mac rejects the phone's version, the phone connects again with
the Mac's version. `ConnectionErrorFormatter.serverProtocolVersion(ofVersionRejection:)`
reads it from the second argument of the `protocolVersionMismatch` code,
and from the Chinese text only for a Mac before protocol 9, which sends no
code. An argument that is not a version leaves the version unknown, so the
phone does not connect again.

## Protocol 10 system authorization prompt

From protocol 10 the Mac sends `systemAuthorizationPrompt` when a macOS
authorization prompt appears, closes, or moves to another display, so that a
phone showing another display can switch to it. The payload names the
display source and the prompt's frame on it; it never carries the prompt's
title, text or what the user types. The format and the phone's behavior are
in [System authorization prompt](../reference.md#system-authorization-prompt).

`ProtocolMessageType.minimumPeerProtocolVersion` names the version that can
decode each message type, and `isDecodable(byPeerProtocolVersion:)` answers
it for a peer. `PeerVersionGatedChannel` uses it to drop any gated message
for a peer below its version or before a `hello`, so a new message type can
never reach a phone that would close the connection on it.

## Protocol 11 session takeover

From protocol 11 the phone ends `authenticationResponseWithInitialDisplaySource`
with a 16-byte installation identifier
(`AuthenticationResponseWithInitialDisplaySourcePayload.installationIdentifier`,
`ProtocolConstants.installationIdentifierByteCount`), which
`ServerSessionSecurityGate.authenticatedInstallationIdentifier` keeps for a
phone whose `hello` reported 11 or later. `PairingCrypto.makeClientAuthenticationResponse`
adds it only for version 11 and later, so a Mac on an older version receives
the bytes it always received; `decodePayload` rejects trailing bytes, which is
also why the identifier is not in `hello`. When a session from another
identifier replaces a phone on protocol 11, the Mac sends `sessionTakenOver`
(`0x64`, no payload) before it closes that phone's connection. The decision,
the deadline and the phone's behavior are in
[Session takeover](../reference.md#session-takeover).

## Error texts

The Mac and the phone describe connection errors from the same values.
`ConnectionErrorFormatter.message(for:)` maps an error to a
`ConnectionFailureMessage`, a case with its arguments, and
`PairingSecurityError.invalidPairingString` carries a `PairingStringProblem`
instead of a text. Their `chineseText`, `RelayConnectionError.userFacingMessage`
and the `errorDescription` of the error types are Simplified Chinese and do
not follow the system language: the Mac's logs, the `koala-mac` output and
`ConnectionErrorFormatter.format` print them. The phone looks up each case
and its arguments in its String Catalog
(`ios/StreamCore/SharedErrorText.swift`), the way it shows reason codes, and
words a detail that is itself a `KoalaShared` error the same way.

## Related tests

- `Tests/KoalaSharedTests/ProtocolAndSecurityTests.swift`
- `Tests/KoalaSharedTests/ProtocolReasonTests.swift`
- `Tests/KoalaSharedTests/SystemAuthorizationPromptTests.swift`
- `Tests/KoalaSharedTests/SessionTakeoverProtocolTests.swift`
- `Tests/KoalaSharedTests/ConnectionFailureMessageTests.swift`
- `Tests/KoalaSharedTests/DisplaySourceSupportTests.swift`
- `Tests/KoalaSharedTests/USBKeySelectorTests.swift`
- `Tests/KoalaSharedTests/FileTransferSupportTests.swift`
- `Tests/KoalaSharedTests/LogRedactionTests.swift`
- `Tests/KoalaSharedTests/AACAudioCodecTests.swift`
