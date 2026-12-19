# Relay

Koala can connect an iPhone and a Mac that are not on the same network
through `koala-relay`, a self-hosted Go WebSocket server. Koala ships no
default relay address and no VPN SDK; each Mac points at the relay its
owner deploys. The relay forwards only the end-to-end TLS-PSK encrypted
byte stream between Mac and phone.

## Responsibilities

- On the Mac: keep a standby WebSocket to the relay per room and bridge it
  to a random loopback TLS-PSK listener.
- On the phone: race the LAN against the relay, keep a local TLS listener
  that the stream connects to, and bridge its bytes over the relay.
- On the relay: authenticate clients with bearer tokens, pair one Mac and
  one phone per room, and forward binary frames with bounded buffers.
- Deployment: build script, systemd unit, reverse proxy examples, and
  token handling.

## Key types and files

### Shared client code (`Sources/KoalaShared/`)

| Type | File | Role |
| --- | --- | --- |
| `RelayConfiguration`, `RelayEndpointRole` | `RelayConfiguration.swift` | Validates the relay base URL, builds `<base>/v1/<mac|phone>?room=<64 hex>`, and formats the `Authorization: Bearer` header. `description` never prints the token. |
| `RelayConnectionError` | `RelayConnectionError.swift` | Maps HTTP status and WebSocket close codes to typed errors. |
| `RelayWebSocketConnection`, `RelayWebSocketConnector`, `URLSessionRelayWebSocketConnection`, `RelayControlMessage` | `RelayWebSocket.swift` | WebSocket abstraction, shared `URLSession` setup, the `{"type":"paired","v":1}` control frame. |
| `RelayByteStreamConnection`, `NWRelayByteStreamConnection`, `PrePairedBufferingByteStream`, `RelayBidirectionalPump` | `RelayByteStream.swift` | Local byte stream, pre-pair buffering (default 64 KiB), and the two-way pump with backpressure. |

### Mac side (`Sources/KoalaMacKit/`)

| Type | File |
| --- | --- |
| `MacRelayBridge` | `MacRelayBridge.swift` |
| `RelayConfigurationFileStore`, `RelayConfigurationLoadState` | `RelayConfigurationFileStore.swift` |

`MacStreamServer` starts a loopback TLS-PSK listener on a random port when
a relay configuration is present and hands it to `MacRelayBridge`. The
bridge keeps one standby connection, and after `paired` opens a fresh
standby before attaching the paired WebSocket to the local listener. It
reconnects with exponential backoff starting at 1 second up to 30 seconds
and rebuilds on network path changes.

The menu bar app reads `~/.config/koala/relay.json` through
`RelayConfigurationFileStore`; the command-line server takes
`--relay-config <file>`. Both accept `{"url": "...", "token": "..."}`
with `token` optional.

### Phone side (`ios/StreamCore/`)

| Type | File |
| --- | --- |
| `PhoneRelayBridge`, `PhoneRelayBridging` | `PhoneRelayBridge.swift` |
| `ConnectionRacePlanner`, `ConnectionRaceLeg`, `ConnectionRaceFailureRecord` | `ConnectionRacePlanner.swift` |
| `RelayCredentialStore`, `SystemRelayKeychainStore`, `InMemoryRelayCredentialStore` | `RelayKeychainStore.swift` |

`KoalaSessionClient` starts a local loopback TLS listener, accepts
the local TLS stream, buffers its first bytes in `PrePairedBufferingByteStream`
until the relay sends `paired`, and then pumps bytes both ways through
`PhoneRelayBridge`. Relay configuration and token are stored in the
Keychain, not in the `UserDefaults` record of the saved Mac.

### Relay server (`relay/`)

| File | Contents |
| --- | --- |
| `main.go` | Flags, startup validation, SIGHUP token reload, version. |
| `server.go` | HTTP routes (`<prefix>/healthz`, `<prefix>/v1/mac`, `<prefix>/v1/phone`), room state, pairing of standby Macs and waiting phones, limits. |
| `conn.go` | Peer connection, message limits, ping/pong keepalive, close codes (`4404`, `4413`, `4429`, `1008`). |
| `auth.go` | Token file loading, constant-time bearer token verification. |
| `logger.go` | Structured logs, room prefix (first 8 hex characters only), periodic stats. |
| `build.sh`, `relay/systemd/koala-relay.service`, `README.md` | Cross-compilation, hardened systemd unit, deployment guide. |
| `main_test.go`, `server_test.go` | Go tests. |

## Relay protocol

1. The room identifier is derived from the master key:
   `HKDF-SHA256(masterKey, salt = "koala-relay-room-v1", info = "room")`
   as 32 bytes, rendered as 64 lowercase hex characters
   (`PairingCrypto.deriveRelayRoomIdentifier`). The relay cannot recover
   the key from it.
2. Clients open a WebSocket to `<base>/v1/mac?room=<room>` or
   `<base>/v1/phone?room=<room>` with an optional
   `Authorization: Bearer <token>` header.
3. The relay authenticates `--token-file` tokens with HTTP `401` on failure
   and rejects a malformed room with HTTP `400`.
4. When a phone arrives and a Mac standby connection exists for the room,
   the relay pairs them and sends the text frame `{"type":"paired","v":1}`
   to both. The Mac then connects its local TLS listener and the phone
   flushes its buffered TLS handshake. Binary frames are forwarded
   unchanged; text is not interpreted beyond the pairing control.
5. Sending binary data before `paired` closes the connection with `1008`.
   The relay pings peers and closes with `1001` on keepalive timeout.
6. A phone that finds no standby Mac within `--pair-timeout` is closed
   with `4404`. Oversized messages, write timeouts, or backlog over the
   limit close the pair with `4413`. Room limits (2 standby Macs, 2 active
   pairs) close with `4429`.

Client handling of these codes: `4404` and `4429` retry with backoff;
HTTP `401`, bad room, and authentication failures are shown to the user
without automatic retry; `4413` and network errors become plain reasons
that never contain secrets.

## Connection race

When the phone has a saved relay, `ConnectionRacePlanner` drives the
choice:

1. Start the LAN leg. If LAN is not authenticated within 300 ms, start the
   relay leg as well; if LAN fails earlier, start the relay immediately.
2. Promote whichever leg completes TLS and HMAC authentication first and
   cancel the other.
3. For a loopback pairing string, skip LAN, listen for USB for 2 seconds,
   and start the relay only if USB has not authenticated by then.
4. `--force-relay` skips LAN and USB.

The relay leg uses a longer minimum authentication timeout (16 seconds) to
allow the relay to wait for the Mac's standby connection.

## Deployment

Follow [`relay/README.md`](../../relay/README.md) for building the static
binaries with `relay/build.sh` (also `make build-relay`, which also writes
`SHA256SUMS`) or downloading a `relay-v<version>` release and checking it
against `SHA256SUMS`, creating a token file, running the provided
`relay/systemd/koala-relay.service`, placing Caddy or Nginx in front for
TLS, and the full flag, status code, and logging reference. Releases are
built by `.github/workflows/release-relay.yml` from tags on `main`.
`make test-relay` runs `gofmt -l`, `go vet` for Linux and macOS and
`go test -race` on the relay; `relay/offline_test.go` keeps the tests on
loopback. The Go version is in `relay/go.mod`.

Logs never include tokens or the full room identifier; only the first 8
characters of the room may appear. Never put real relay URLs, tokens, or
test accounts in documentation or tests.

## Related tests

- `relay/main_test.go`, `relay/server_test.go`
- `ios/Tests/RelayConnectionTests.swift`
- `ios/Tests/ConnectionDiagnosticsTests.swift`
