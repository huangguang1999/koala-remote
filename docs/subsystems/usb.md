# USB

The USB path connects the Mac to a cabled iPhone through `/var/run/usbmuxd`.
It needs no IP address or VPN and is the preferred path when a cable is
attached. After authentication the USB channel is plain TCP, so only the
unlock password is separately encrypted (see [SECURITY.md](../../SECURITY.md)).

## Responsibilities

- Encode and decode usbmuxd plist v1 packets (`Listen`, `ListDevices`,
  `Connect`, device attach and detach).
- On the Mac, watch for attached devices, open a tunnel to the phone's
  local port, and reconnect with backoff.
- On the phone, listen on a loopback port inside the app so a Mac connecting
  through usbmuxd reaches the session.
- When several Macs are saved, decide which one is on the other end of the
  cable.

## Key types and files

| Type | File | Role |
| --- | --- | --- |
| `UsbmuxdPacketCodec`, `UsbmuxdStreamDecoder`, `UsbmuxdDeviceRecord`, `UsbmuxdInboundMessage` | `Sources/KoalaShared/UsbmuxdProtocol.swift` | Packet encoding and stream decoding. |
| `UsbmuxdDeviceConnector`, `UsbmuxdTunnelTicket` | `Sources/KoalaMacKit/UsbmuxdDeviceConnector.swift` | Mac side: `Listen` on `/var/run/usbmuxd`, `Connect` to each USB device, retry timers. A ticket names one tunnel, so only the end of the tunnel that holds the device frees it. |
| `USBKeySelector`, `USBKeySelectorState`, `USBKeySelection`, `MacKeyHintCandidate`, `USBSelectionNotice` | `Sources/KoalaShared/USBKeySelector.swift` | Pure selection logic used by the phone during the USB handshake. It reports a problem as a `USBSelectionNotice` (`.unpaired`, `.usbMacDiffers(displayName:)`), which the phone words through `USBSelectionNotice.localizedText` (`ios/StreamCore/SharedErrorText.swift`). |
| `PairingCrypto.computeKeyHint` | `Sources/KoalaShared/PairingSecurity.swift` | Computes the 8-byte key hint from a master key and `serverNonce`. |
| `KoalaSessionClient.startUSBAutoListener`, `stopUSBAutoListener`, `acceptUSBListenerConnection` | `ios/StreamCore/KoalaSessionClient+USB.swift` | Phone-side `NWListener`, handshake, key rotation, user notices. |
| `SavedHostStore`, `SavedMacHost` | `ios/StreamCore/SavedHostStore.swift` | Saved keys and loopback host identifiers used for matching. |

## How the tunnel is set up

The default USB device port is `ProtocolConstants.defaultUSBDevicePort`
(`47801`). A pairing string generated with `serve --usb` carries `usb=1`,
and `usb_port=<port>` when the device port is not the default.

1. With `serve --usb` (or the menu bar app, which enables USB by default),
   the Mac starts `UsbmuxdDeviceConnector`. It opens `/var/run/usbmuxd`,
   sends a `Listen` packet, and for each attached USB device sends a
   `Connect` packet for the device port.
2. On the phone, `KoalaSessionClient` starts a local `NWListener` on
   the device port with TLS disabled. When the Mac's tunnel arrives, it
   looks like a loopback TCP connection to the listener.
3. Both sides run the normal framed handshake and session protocol from
   [Protocol and pairing](protocol-and-pairing.md) over that channel.

`UsbmuxdDeviceConnector` retries a device that is attached but not yet
accepting connections. A new `Attached` message tries at once. The first
failed attempt or session end opens a fast window of 20 retries 250 ms
apart; after it the device is retried every 1.5 seconds. Later failures
and unauthenticated session ends do not reopen the window, and from the
third unauthenticated end after it the interval doubles each time, up to
30 seconds. The end of an authenticated session
(`notifyDeviceSessionEnded(_:wasAuthenticated:)`) always
opens a new fast window, and a new `Attached` message or waking from sleep
(`recoverAfterWake`) resets the schedule. A `Detached` message stops the
retries for that device.

While a tunnel is open the connector makes no new attempt for that device,
so every tunnel must end in `notifyDeviceSessionEnded`:

- Each tunnel gets a `UsbmuxdTunnelTicket`, which `MacStreamServer` keeps
  with the session and passes back when the session ends. Only the ticket of
  the tunnel that currently holds the device frees it, so a session that
  ends after a wake or a reattachment has opened a newer tunnel does not
  start a second tunnel to the same phone.
- `MacStreamServer` closes a session that has not authenticated 16 seconds
  after it arrived (`MacStreamServer.unauthenticatedSessionTimeoutSeconds`),
  and its end counts as an unauthenticated end. Before this, a tunnel the
  phone accepted at the TCP level but never answered held the device until
  the app exited, and the Mac never tunneled to that phone again.
- A tunnel that arrives when no session handler is installed is closed and
  counted as an unauthenticated end.

The retry timers come from a `UsbmuxdRetryTimerFactory`, a
`DispatchSourceTimer` on the connector's work queue in production.
`UsbmuxdDeviceConnectorRetryTests` passes a manual clock and a serial
queue for tunnel attempts, and checks the virtual time of every attempt
exactly, so the result does not depend on how busy the machine is.

## Selecting a Mac among several

The phone listens; the Mac dials in. So the phone must decide which saved
key to answer with. The Mac adds `keyHint` to the authentication challenge
only when the phone announced protocol 8 or later.

With a hint (protocol 8 or later):

- `USBKeySelector` computes the hint for each saved Mac and for the active
  credentials, and uses the key of the Mac that matches. The match does not
  have to be the most recently used Mac.
- If no saved Mac matches, the phone sends no authentication response,
  shows a "not paired yet" notice, and stops trying until the app returns
  to the foreground or the cable is reconnected.
- If the phone is already in an authenticated session with another Mac
  (LAN or relay), the USB handshake is abandoned without interrupting that
  session and the user is told to switch Macs in Settings. The notice is
  shown once per attachment.
- If the cable carries the Mac the phone is already connected to over the
  LAN or the relay, the USB session takes over and the other channel is
  closed. The phone keeps its USB listener open during a LAN or relay
  session for this, and the Mac keeps tunneling to an attached phone, so a
  phone that fell back to the relay returns to USB by itself.

Without a hint (a protocol 7 Mac):

- The phone tries saved keys in order, starting with the most recently
  connected Mac, one key per USB handshake.
- After all keys fail it shows the same not-paired notice and stops until
  the next foreground entry or reattachment.
- With a single saved Mac the behaviour is unchanged.

Loopback saved records (every Mac's default pairing string uses
`127.0.0.1:47800`) get an id from `PairingCrypto.savedHostIdentifier`
(`loopback-<16 hex>`) instead of the shared address, so several Macs can be
saved and switched. `SavedHostStore` migrates older records to the new id.

## USB listener lifecycle on the phone

The listener is created idempotently. If the same port and key are already
being set up or ready, a requested restart does not rebuild the listener.
The key compared is the one the listener uses: a caller that names the
current Mac's key and one that leaves it out ask for the same listener.
(The app starts the listener with the key named, and the end of a USB
session asks again without it; counting those as different rebuilt the
listener every time a USB session ended.)
When a rebuild is needed, it waits for the previous listener to cancel
before binding. A connection that reaches the main actor after its listener
was replaced or cancelled is cancelled in `acceptUSBListenerConnection`.
Network.framework keeps a connection that is neither started nor cancelled
open until the app exits, so dropping it would leave the Mac waiting on a
tunnel that nobody answers. On `EADDRINUSE` it retries with a starting delay of 0.2
seconds for about 3 seconds while keeping the waiting state, then reports
the failure. `KoalaSessionClient.defaultUSBListenerRetryBudgetSeconds`
and `defaultUSBListenerInitialRetryDelaySeconds` hold these values.

After a Mac on protocol 11 reports that another device took over
(`sessionTakenOver`), the phone stops the listener and does not start it
again on its own, so the Mac's connector finds nothing to connect to while
it keeps retrying. A connection that still reaches the phone is closed
without a hello in `startUSBAutoHandshake`, the way an abandoned attachment
is, so a USB handshake never takes the session back from the other device.
Listening starts again when the user reconnects, starts USB listening, or
pairs (see [iOS client](ios-client.md#connection-flow)).

## Related tests

- `Tests/KoalaSharedTests/USBKeySelectorTests.swift`
- `Tests/KoalaSharedTests/ProtocolAndSecurityTests.swift` (usbmuxd
  codec tests)
- `Tests/KoalaMacTests/UsbmuxdDeviceConnectorLifecycleTests.swift`
- `Tests/KoalaMacTests/UsbmuxdDeviceConnectorRetryTests.swift`
- `Tests/KoalaMacTests/UnauthenticatedSessionTimeoutTests.swift`: a tunnel
  whose phone never answers is closed and tunneled again with the usual
  backoff, on a fake usbmuxd and a manual clock.
- `ios/Tests/USBMultiMacTests.swift`
- `ios/Tests/USBListenerConnectionTests.swift`: a connection from a
  replaced listener is closed.
- `ios/Tests/RelayConnectionTests.swift`
  (`testUSBSessionEndKeepsTheListenerSoTheNextMacTunnelGetsTheHandshake`)
- `ios/Tests/SessionTakeoverTests.swift` (no USB handshake after a takeover)
- `ios/Tests/SavedHostStoreMultiMacTests.swift`
