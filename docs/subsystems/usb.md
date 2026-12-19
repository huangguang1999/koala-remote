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
| `UsbmuxdDeviceConnector` | `Sources/KoalaMacKit/UsbmuxdDeviceConnector.swift` | Mac side: `Listen` on `/var/run/usbmuxd`, `Connect` to each USB device, retry timers. |
| `USBKeySelector`, `USBKeySelectorState`, `USBKeySelection`, `MacKeyHintCandidate` | `Sources/KoalaShared/USBKeySelector.swift` | Pure selection logic used by the phone during the USB handshake. |
| `PairingCrypto.computeKeyHint` | `Sources/KoalaShared/PairingSecurity.swift` | Computes the 8-byte key hint from a master key and `serverNonce`. |
| `KoalaSessionClient.startUSBAutoListener`, `stopUSBAutoListener` | `ios/StreamCore/KoalaSessionClient+USB.swift` | Phone-side `NWListener`, handshake, key rotation, user notices. |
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
accepting connections, first at short intervals and then with an
exponential backoff for repeated unauthenticated sessions (up to 30
seconds), resetting after a successful authentication
(`notifyDeviceSessionEnded(deviceIdentifier:wasAuthenticated:)`).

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
When a rebuild is needed, it waits for the previous listener to cancel
before binding. On `EADDRINUSE` it retries with a starting delay of 0.2
seconds for about 3 seconds while keeping the waiting state, then reports
the failure. `KoalaSessionClient.defaultUSBListenerRetryBudgetSeconds`
and `defaultUSBListenerInitialRetryDelaySeconds` hold these values.

## Related tests

- `Tests/KoalaSharedTests/USBKeySelectorTests.swift`
- `Tests/KoalaSharedTests/ProtocolAndSecurityTests.swift` (usbmuxd
  codec tests)
- `Tests/KoalaMacTests/UsbmuxdDeviceConnectorLifecycleTests.swift`
- `Tests/KoalaMacTests/UsbmuxdDeviceConnectorRetryTests.swift`
- `ios/Tests/USBMultiMacTests.swift`
- `ios/Tests/SavedHostStoreMultiMacTests.swift`
