# iOS client

The iPhone app is split into two layers. `ios/StreamCore` handles
connections, decoding, rendering, input sending, audio, files, and
diagnostics. `ios/Interaction` contains the SwiftUI views, gestures, and
the design system, and only uses the public interface of `StreamCore`.
`ios/App` is the entry point.

## Responsibilities

- Store saved Macs, relay credentials, and the active host.
- Connect over LAN (direct or Bonjour), USB listening, or the relay, and
  race LAN against the relay when both are available.
- Reconnect after drops and when the app returns to the foreground.
- Run the handshake, then decode and render video and send input.
- Offer trackpad and direct touch gestures, a floating keyboard, and
  hardware keyboard forwarding.
- Play system audio, transfer files, show window and application lists,
  unlock the Mac, and export redacted diagnostics.
- Present all of the above through the shared design system.

## Key types and files

Paths are written from the repository root. The `+Connection.swift` style
names in the first row are the `KoalaSessionClient` extension files next to
`ios/StreamCore/KoalaSessionClient.swift`.

### StreamCore

| Type | File | Role |
| --- | --- | --- |
| `KoalaSessionClient` | `ios/StreamCore/KoalaSessionClient.swift` (state and public API), with extensions in `+Connection.swift` (connection racing and reconnect), `+Inbound.swift` (incoming message handling), `+USB.swift` (USB auto-listening and Mac selection), `+Input.swift` (input sending), `+PictureInPicture.swift` (background picture in picture), and `+DisplayState.swift` (read-only display text) | Main-actor observable session object: connection and reconnect state, authentication, message handling, input sending, display source selection, USB auto-listening. |
| `SavedHostStore`, `SavedMacHost` | `ios/StreamCore/SavedHostStore.swift` | Saved Mac records, active host, USB auto-listen setting; relays stored via `RelayCredentialStore`. |
| `BonjourHostBrowser`, `DiscoveredBonjourHost` | `ios/StreamCore/SavedHostStore.swift` | Browses `_koala._tcp`. |
| `RelayCredentialStore`, `SystemRelayKeychainStore`, `InMemoryRelayCredentialStore` | `ios/StreamCore/RelayKeychainStore.swift` | Keychain-backed relay configuration per Mac. |
| `ConnectionRacePlanner`, `ConnectionRaceAction`, `ConnectionRaceLeg` | `ios/StreamCore/ConnectionRacePlanner.swift` | Pure state machine for LAN versus relay racing and retry policy. |
| `PhoneRelayBridge` | `ios/StreamCore/PhoneRelayBridge.swift` | Local TLS listener plus relay WebSocket for the phone side. |
| `ConnectionDiagnosticsRecorder`, `ConnectionDiagnosticsTextBuilder`, `ConnectionStage` | `ios/StreamCore/ConnectionDiagnostics.swift` | Staged connection diagnostics and redacted text export. |
| `StreamSurfaceUIView`, `StreamSurfaceContainerUIView`, `StreamSurfaceRepresentable` | `ios/StreamCore/StreamSurfaceView.swift` | `AVSampleBufferDisplayLayer` view backed by `IOSurface` for zero-black-bar display. |
| `MacAudioPlaybackController`, `AVAudioEngineMacAudioOutput` | `ios/StreamCore/MacAudioPlayback.swift` | Jitter buffer and playback of Mac system audio. |
| `PhoneFileTransferController` | `ios/StreamCore/PhoneFileTransferController.swift` | Upload and download state, SHA-256 checks, temporary file cleanup. |
| `LastKnownMacState` | `ios/StreamCore/LastKnownMacState.swift` | Last explicit session-ending reason reported by a Mac, persisted with the saved host and cleared after re-authentication. |
| `DisplaySourceMemoryStore`, `DisplaySourceScaleFormatter` | `ios/StreamCore/DisplaySourceSupport.swift` | In-memory per-Mac display source preference and scale formatting. |
| `MacSwitcherRowModel`, `MacSwitcherPresentation` | `ios/StreamCore/MacSwitcherSupport.swift` | Rows for switching between saved Macs. |
| `StreamPictureInPictureController` | `ios/StreamCore/PictureInPictureController.swift` | Picture in picture for the stream. |
| `ViewportZoomTransform`, `TouchInteractionMode` | `ios/StreamCore/ViewportZoomTransform.swift` | Local zoom state and input mode. |

### Interaction

| Type | File | Role |
| --- | --- | --- |
| `DesignSystem`, `AppBrand`, `DesignPalette` | `ios/Interaction/DesignSystem.swift` | Colors, radii, shadows, typography, brand strings. |
| `ConnectionHomeView` | `ios/Interaction/ConnectionHomeView.swift` | Home screen: pairing input, saved Macs, LAN list, status. |
| `StreamSettingsSheetView`, `AppStackSheetView`, `UnlockMacSheetView` | `ios/Interaction/ControlSheetsAndPanels.swift` | Settings, application switcher, unlock panels. |
| `RemoteStreamContainerView` | `ios/Interaction/RemoteStreamContainerView.swift` | Hosts the stream surface, controls, and overlays. |
| `TouchGestureOverlayUIView`, `TouchGestureOverlayRepresentable`, `DesktopSwipeGestureClassifier`, `MomentumScrollIntegrator` | `ios/Interaction/TouchGestureOverlayView.swift` | Trackpad and direct touch gestures, desktop swipes, momentum scrolling. |
| `FloatingMacShortcutBarView`, `FloatingKeyboardResponderViewController`, `RemoteHardwareAndIMETextView`, `SoftwareKeyboardFrameObserver`, `FloatingShortcutBarBottomLayout` | `ios/Interaction/FloatingKeyboardBridgeView.swift` | Floating keyboard bridge, shortcut bar, hardware keyboard forwarding. |
| `CommittedTextIMETracker`, `OneShotModifierBarState` | `ios/Interaction/MacModifierAndIMEState.swift` | Committed text filtering for IME and one-shot modifiers. |
| `FileTransferSheetView` | `ios/Interaction/FileTransferSheetView.swift` | File panel. |
| `QRCodeScannerSheet` | `ios/Interaction/QRCodeScannerSheet.swift` | Camera QR scanner. |
| `InputDebugLog` | `ios/Interaction/InputDebugLog.swift` | Opt-in input event log. |

### App

`ios/App/KoalaIOSApp.swift` contains `KoalaIOSApp`,
`KoalaIOSAppDelegate`, `LaunchOrientationCoordinator`, and
`KoalaIOSRootView`. Launch arguments handled there and in
`KoalaSessionClient`:

- `--orientation <landscape|landscapeRight|landscapeLeft|portrait>` locks
  the interface orientation when present.
- `--force-relay` skips LAN and USB candidates and uses only the saved
  relay.
- `--auto-pair <pairing string>` applies a pairing string at launch.

## Connection flow

`KoalaSessionClient.connect` and `applyPairingString` are the entry
points. A pairing string with a loopback host on a physical iPhone saves
the key and starts USB listening; a LAN address connects directly and
falls back to USB listening on failure if USB auto-connect is on. LAN
direct connections time out after 8 seconds without authentication.

When a relay is configured, `ConnectionRacePlanner` starts the LAN leg
first and schedules the relay leg after 300 ms unless LAN authenticates
sooner; the leg that finishes authentication first is promoted and the
other is cancelled. With a loopback pairing string, a 2-second USB grace
period runs before the relay starts. Relay close code `4404` (Mac offline)
and `4429` (room limit or standby replaced) back off and retry; `401`,
malformed room, and authentication failures are shown without retry.

After a drop, the client makes up to three quick reconnects 1.5 seconds
apart, then retries at 2, 4, 8, and 16 seconds and every 30 seconds while
in the foreground.

To switch between saved Macs, the settings panel calls
`switchToSavedMac(id:)`, which disconnects the current session first so the
Mac can restore pulled windows.

## Handshake and media flow

1. The phone sends `hello`, answers the challenge with its HMAC, and
   receives `authenticationResult`. On protocol 8, USB handshakes use
   `USBKeySelector` against the challenge's `keyHint`.
2. The phone sends its viewport and quality preset through
   `updateViewport` and `updateQualityPreset`, and receives
   `displayConfiguration` and `videoParameterSets`.
3. `videoFrame` payloads are decoded by `HardwareVideoDecoder` and shown
   in `StreamSurfaceUIView`; `receiverStatistics` is reported once per
   second. Pointer movement is coalesced with `CADisplayLink`.
4. Input leaves through `inputEvent` messages (pointer, scroll with phase
   and momentum, text, special keys, modifiers, desktop swipes). Window,
   application, clipboard, unlock, audio, and file messages use the same
   session.
5. The phone sends a heartbeat every second while in the foreground. The
   client pauses retries in the background and resumes on return.

## Related tests

Under `ios/Tests/`:

- `KoalaiOSTests.swift`
- `DisplaySourceSessionTests.swift`
- `RelayConnectionTests.swift`
- `ConnectionDiagnosticsTests.swift`
- `SavedHostStoreMultiMacTests.swift`
- `USBMultiMacTests.swift`
- `PhoneFileTransferControllerTests.swift`, `PhoneFileImportCleanupTests.swift`
- `MacAudioPlaybackTests.swift`
- `PictureInPictureSessionTests.swift`
- `ViewOnlyModeTests.swift`
