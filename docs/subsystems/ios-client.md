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
| `KoalaSessionClient` | `ios/StreamCore/KoalaSessionClient.swift` (state and public API), with extensions in `+Connection.swift` (connection racing and reconnect), `+Inbound.swift` (incoming message handling), `+USB.swift` (USB auto-listening and Mac selection), `+Input.swift` (input sending), `+PictureInPicture.swift` (background picture in picture), `+SessionTakeover.swift` (what the phone does when another device takes over, protocol 11), `+Clipboard.swift` (reading the phone's clipboard off the main thread), and `+DisplayState.swift` (read-only display text) | Main-actor observable session object: connection and reconnect state, authentication, message handling, input sending, display source selection, USB auto-listening. |
| `SavedHostStore`, `SavedMacHost` | `ios/StreamCore/SavedHostStore.swift` | Saved Mac records, active host, USB auto-listen setting; relays stored via `RelayCredentialStore`. |
| `BonjourHostBrowser`, `DiscoveredBonjourHost` | `ios/StreamCore/SavedHostStore.swift` | Browses `_koala._tcp`. |
| `RelayCredentialStore`, `SystemRelayKeychainStore`, `InMemoryRelayCredentialStore` | `ios/StreamCore/RelayKeychainStore.swift` | Keychain-backed relay configuration per Mac. |
| `ConnectionRacePlanner`, `ConnectionRaceAction`, `ConnectionRaceLeg` | `ios/StreamCore/ConnectionRacePlanner.swift` | Pure state machine for LAN versus relay racing and retry policy. |
| `AtomicChannelPromotionGate`, `ChannelAttemptState` | `ios/StreamCore/AtomicChannelPromotionGate.swift`, `ios/StreamCore/ChannelAttemptState.swift` | Per-channel gate that holds every message except the authentication challenge and result until the server HMAC is verified, then hands them over in arrival order on the channel's receive queue; used on every connection path. |
| `PhoneRelayBridge` | `ios/StreamCore/PhoneRelayBridge.swift` | Local TLS listener plus relay WebSocket for the phone side. |
| `ConnectionDiagnosticsRecorder`, `ConnectionDiagnosticsTextBuilder`, `ConnectionStage` | `ios/StreamCore/ConnectionDiagnostics.swift` | Staged connection diagnostics and redacted text export. |
| `StreamSurfaceUIView`, `StreamSurfaceContainerUIView`, `StreamSurfaceRepresentable` | `ios/StreamCore/StreamSurfaceView.swift` | `AVSampleBufferDisplayLayer` view backed by `IOSurface` for zero-black-bar display. |
| `VideoParameterSetWait` | `ios/StreamCore/VideoParameterSetWait.swift` | Pure rule for frames that reach a decoder before its first parameter sets: drop them without counting a decode failure, and request one keyframe after 30 dropped frames or 1 second. |
| `MacAudioPlaybackController`, `AVAudioEngineMacAudioOutput` | `ios/StreamCore/MacAudioPlayback.swift` | Jitter buffer and playback of Mac system audio. |
| `PhoneFileTransferController` | `ios/StreamCore/PhoneFileTransferController.swift` | Upload and download state, SHA-256 checks, temporary file cleanup. The launch sweep of the system Inbox directories (`PhoneFileTransferStorage.cleanUpInboxes`) removes entries added more than 10 minutes ago and keeps any entry whose added date, type or directory contents it cannot read. |
| `LastKnownMacState` | `ios/StreamCore/LastKnownMacState.swift` | Last explicit session-ending reason reported by a Mac, persisted with the saved host and cleared after re-authentication. |
| `SessionTakeoverNotice` | `ios/StreamCore/KoalaSessionClient+SessionTakeover.swift` | Set in `KoalaSessionClient.sessionTakeover` when a Mac on protocol 11 reports that another device took over; holds the Mac's name and what the Reconnect button connects to. Not kept across launches. |
| `PhoneInstallationIdentifier` | `ios/StreamCore/PhoneInstallationIdentifier.swift` | The random installation identifier (`Koala.InstallationIdentifier.v1`) the phone sends with the authentication response from protocol 11. |
| `DisplaySourceMemoryStore`, `DisplaySourceScaleFormatter` | `ios/StreamCore/DisplaySourceSupport.swift` | In-memory per-Mac display source preference and scale formatting. |
| `MacSwitcherRowModel`, `MacSwitcherPresentation` | `ios/StreamCore/MacSwitcherSupport.swift` | Rows for switching between saved Macs. |
| `StreamPictureInPictureController` | `ios/StreamCore/PictureInPictureController.swift` | Picture in picture for the stream. |
| `ViewportZoomTransform`, `TouchInteractionMode` | `ios/StreamCore/ViewportZoomTransform.swift` | Local zoom state and input mode. |
| `SystemAuthorizationPromptBanner`, `SystemAuthorizationPromptZoom` | `ios/StreamCore/SystemAuthorizationPromptSupport.swift`, `ios/StreamCore/KoalaSessionClient+SystemAuthorizationPrompt.swift` | What the phone shows for a macOS authorization prompt the Mac reports (protocol 10): the banner and its button, the switch to the prompt's display, the 2× to 4× zoom onto the prompt, and the 6-second offer to switch back. |
| `ProtocolReason.localizedText`, `localizedMessage` and the like on the result payloads | `ios/StreamCore/ProtocolReasonText.swift` | The text of a Mac's protocol 9 reason code, looked up in the String Catalog; for a Mac before protocol 9 the Mac's own text; a general message for an unknown code. |
| `ConnectionErrorFormatter.localizedText` and `localizedUSBListenerText`; `localizedText` on `ConnectionFailureMessage`, `RelayConnectionError`, `RelayConfigurationError`, `PairingSecurityError`, `PairingStringProblem`, `BinaryCodecError` and `USBSelectionNotice` | `ios/StreamCore/SharedErrorText.swift` | The phone's text for the errors `KoalaShared` describes, looked up in the String Catalog by case and arguments. The `KoalaShared` texts stay Chinese for the Mac logs and `koala-mac` output. |
| `SessionConnectionPath.localizedTitle`, `DisplaySizeTier.localizedTitle`, `VideoQualityPreset.localizedTitle` | `ios/StreamCore/LocalizedTitles.swift` | Names of `KoalaShared` values as the phone shows them, looked up in the String Catalog; the segment titles are `LocalizedStringResource`. The `displayTitle` properties in `KoalaShared` stay Chinese for the Mac logs and `koala-mac` output. |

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
| `SystemAuthorizationPromptBannerView` | `ios/Interaction/SystemAuthorizationPromptBannerView.swift` | Banner over the stream for a macOS authorization prompt, also in view-only mode. |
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

After a version rejection the phone connects again with the Mac's version
(`ConnectionErrorFormatter.serverProtocolVersion(ofVersionRejection:)`): the
race legs and the USB listener through `retryWithLowerProtocolIfNeeded` and
`prepareLowerProtocolFallbackForUSBIfNeeded`, the automatic USB probe
through `usbAutoHelloProtocolVersionCeiling`. The version comes from the
reason code, or from the text of a Mac before protocol 9; when neither holds
a version, the phone does not connect again.

After a drop, the client makes up to three quick reconnects 1.5 seconds
apart, then retries at 2, 4, 8, and 16 seconds and every 30 seconds while
in the foreground.

A drop after `sessionTakenOver` (protocol 11) is not reconnected. The Mac
sends it when another device takes over, and
`applySessionTakenOver` ends the session the way `disconnect()` does, which
stops USB listening, then sets `sessionTakeover`. While that is set,
`connectDirect`, `scheduleRelayAfterUSBGrace` and `startUSBAutoListener`
return at once, the network monitor and the return to the foreground do
nothing because the disconnect counts as the user's, and a USB connection
the Mac opens is closed without a hello in `startUSBAutoHandshake`, as for
an unpaired Mac. The home screen shows a card that says another device took
over, with a Reconnect button (`reconnectAfterSessionTakeover`) that
connects to the same Mac and so takes the session back. Entering a pairing
string, choosing a Mac, a Bonjour Mac, the retry button, starting USB
listening by hand and disconnecting also clear the state. The notice and
the close that follows it each queue a main-actor task; the disconnect
handlers check `ChannelAttemptState.sessionTakenOverReceived`, set on the
receive queue, so the order of the two does not matter. A drop without the
notice, from a Mac below protocol 11 or from this phone's own reconnect over
another path, is reconnected as before.

To switch between saved Macs, the settings panel calls
`switchToSavedMac(id:)`, which disconnects the current session first so the
Mac can restore pulled windows.

## Handshake and media flow

1. The phone sends `hello`, answers the challenge with its HMAC, and
   receives `authenticationResult`. On protocol 8, USB handshakes use
   `USBKeySelector` against the challenge's `keyHint`. Until the phone has
   verified `serverHMAC` on the main actor, every other message on that
   channel, video included, is held in arrival order by the channel's
   `AtomicChannelPromotionGate` (at most 32 messages; later ones are
   dropped) and is not decoded, shown or applied. After verification the
   held messages are handed over in arrival order on the queue that
   delivers the channel's live messages (the `NWConnection` queue, named by
   `ClientSessionTransportChannel.messageDeliveryQueue`, or a session
   serial queue when the channel names none). Held video is therefore
   decoded where live video is, never on the main thread, and other held
   messages move from that queue to the main actor in the same order as
   live ones do. Messages that arrive while the held ones are being handed
   over join the end of the held queue; later messages are delivered
   directly only once it is empty. If the Mac rejects the phone, the
   server HMAC does not verify, or the channel fails or is replaced first,
   the held messages are discarded. USB, Bonjour without a relay, and the
   LAN and relay race legs all follow this rule.
2. The phone sends its viewport and quality preset through
   `updateViewport` and `updateQualityPreset`, and receives
   `displayConfiguration` and `videoParameterSets`.
3. `videoFrame` payloads are decoded by `HardwareVideoDecoder` and shown
   in `StreamSurfaceUIView`; `receiverStatistics` is reported once per
   second. Pointer movement is coalesced with `CADisplayLink`. A decode
   failure on the current decoder is counted and asks the Mac for a
   keyframe. When the channel closes or the display source changes,
   `replaceDecoder` installs the new decoder and its generation before it
   invalidates the old one, so a frame that was still decoding on the old
   decoder and fails because of the invalidation is ignored: it is not
   counted and does not request a keyframe. The old decoder is invalidated
   on `KoalaSessionClient.decoderInvalidationQueue`, a serial utility
   queue, and never on the main thread, because
   `VTDecompressionSessionInvalidate` waits for frames that are still
   decoding. A frame the old decoder still delivers carries the old
   generation and is dropped when it reaches the main thread, so it never
   reaches the screen. USB, LAN and relay sessions, and a session kept
   alive by picture in picture, all replace the decoder through
   `replaceDecoder`, so all of them behave this way.
   A new decoder can receive frames before its first `videoParameterSets`.
   While the Mac waits for `displaySourceReady` it drops the new display's
   parameter sets, and it sends them again only with the keyframe it
   encodes after that message, so a frame encoded in between arrives
   first. Such a frame fails with `VideoCodecError.missingFormatDescription`
   and is dropped without being counted and without a keyframe request
   (`VideoParameterSetWait`). If parameter sets still have not arrived
   after 30 dropped frames, or 1 second after the first dropped frame, the
   phone asks for one keyframe and starts counting again. When frames stop
   arriving, the once-a-second statistics tick checks the 1-second limit.
   After parameter sets have arrived once, even ones that fail to create a
   decoder session, a failure is counted and requests a keyframe as before.
4. Input leaves through `inputEvent` messages (pointer, scroll with phase
   and momentum, text, special keys, modifiers, desktop swipes). Window,
   application, clipboard, unlock, audio, and file messages use the same
   session. From protocol 9 their results carry a reason code, which the
   phone shows in its own language (`ProtocolReasonText.swift`).
5. The phone sends a heartbeat every second while in the foreground. The
   client pauses retries in the background and resumes on return.
6. From protocol 10 the Mac reports a macOS authorization prompt with
   `systemAuthorizationPrompt`. When the prompt is on a display the phone
   does not show, the banner offers to switch to it through
   `selectDisplaySource`, which view-only mode allows too; once the phone
   shows that display, it zooms onto the prompt. When the prompt closes, the
   zoom set for it is undone unless the user changed it, and a phone that
   switched from the banner offers to switch back for 6 seconds. It never
   switches back by itself.

## Clipboard

Every place that reads the phone's clipboard goes through
`KoalaSessionClient+Clipboard.swift`: the sync on return to the foreground
(`syncLocalClipboardToMacIfNeeded`), the paste button, the keyboard bar and
hardware ⌘V (`pasteClipboardToMac`), hardware ⌘ with other modifiers and V
(`syncLocalClipboardToMacThenSendModifiedCharacter`), and the pairing
「粘贴」 button on the home screen (`readClipboardTextForPairing`).

- Reading the text can block until the user answers the iOS paste prompt,
  for minutes if the user does not answer. The text is therefore read on
  `KoalaSessionClient.clipboardReadQueue`, never on the main thread; the
  main thread reads only `changeCount`, which does not show the prompt. The
  result comes back to the main actor in `finishClipboardRead`. While the
  prompt waits, the picture, heartbeat and input keep running, so the Mac
  does not end the session for silence.
- While the paste prompt is up on return to the foreground, the app is not
  yet active, and iOS ignores the request to stop picture in picture that
  `willEnterForegroundNotification` makes, as well as its retry one second
  later. The `didBecomeActiveNotification` observer in
  `setupLifecycleAndNetworkObservers` stops picture in picture again when
  the app becomes active and it is still shown.
- Only one read runs at a time (`pendingClipboardRead`). While one is
  running, the foreground sync does not start another, and the paste
  actions show 「正在读取手机剪贴板」.
- Nothing is read without an authenticated session, except the pairing
  read, which only fills in the pairing field. View-only mode neither reads
  nor sends.
- The sync records `changeCount` before it reads, so after "Don't Allow"
  the phone does not read again, and iOS does not ask again, until the
  clipboard changes. The paste button shows
  「未允许读取手机剪贴板，未粘贴」.
- Text goes only to the channel that was authenticated when the read
  started, and only if it is still the current one when the read returns.
  If the session dropped or reconnected in between, the text is discarded
  and the phone says so: 「连接已变化，手机剪贴板的文字没有发给 Mac」 for the
  sync, 「连接已变化，未粘贴」 for a paste. A discarded sync also restores the
  earlier `changeCount`, so the next return to the foreground syncs again.
  If the user disconnects or turns on view-only mode during the read, the
  text is discarded without a notice.

## Known thread priority report

Video is decoded on the queue that delivers the channel's messages. That
queue runs at user-interactive QoS: the `NWConnection` queue of
`NWConnectionTransportChannel` and the queue of
`FairMessageTransportChannel` (both in `Sources/KoalaShared`), or
`KoalaSessionClient.heldMessageDrainFallbackQueue`.
`HardwareVideoDecoder.decode` waits there in
`VTDecompressionSessionWaitForAsynchronousFrames` for VideoToolbox worker
threads that have no QoS class (base priority 31). Xcode's Thread
Performance Checker reports this as "Thread running at User-interactive
quality-of-service class waiting on a thread without a QoS class
specified". The decode queues keep their priority on purpose: at a lower
class every frame would wait behind other work, and the picture would lag.
The report is expected wherever real H.264 is decoded on these queues.

The tests that decode real H.264 through the session
(`testUSBSingleChannelHoldsVideoUntilServerAuthenticatedThenDrainsInOrder`
and the other single-channel gate tests,
`testRacingLegBuffersPostAuthenticationResultVideoUntilPromotedAndDropsOnRejection`)
give their channels a utility receive queue, on which the same wait is not
an inversion, so the report does not appear in test output. The tests
check on which queue and in which order video is decoded, not at what
priority. A report with this text from any other test is new.

## Related tests

Under `ios/Tests/`:

- `KoalaiOSTests.swift`
- `DisplaySourceSessionTests.swift`
- `RelayConnectionTests.swift` and `USBMultiMacTests.swift` also cover the
  version taken from the reason code, from an older Mac's text, and an
  unreadable version in the code.
- `RelayConnectionTests.swift`
- `ConnectionDiagnosticsTests.swift`
- `SavedHostStoreMultiMacTests.swift`
- `USBMultiMacTests.swift`
- `USBListenerConnectionTests.swift`
- `PhoneFileTransferControllerTests.swift`, `PhoneFileImportCleanupTests.swift`
- `MacAudioPlaybackTests.swift`
- `PictureInPictureSessionTests.swift`
- `ViewOnlyModeTests.swift`
- `SystemAuthorizationPromptTests.swift`: the banner, the switch and the
  zoom after it, the offer to switch back and its timeout, a prompt on the
  display already shown, view-only mode, and a phone on protocol 9.
- `SessionTakeoverTests.swift`: after `sessionTakenOver` on the relay, the
  LAN or USB, no reconnect from the drop, the network monitor, the return to
  the foreground, the timers or the Mac's next USB connection, also when the
  close is handled before the notice; the card text; the Reconnect button
  and every user connect action clear the state; the installation
  identifier in the authentication response and in `UserDefaults`.
- `ProtocolReasonTextTests.swift`: on a zh-Hans phone every reason code shows
  the Mac's Chinese text; an older Mac's text and unknown codes are shown as
  specified.
- `SimplifiedChineseTextTests.swift`: the compiled zh-Hans String Catalog
  table resolves every key to its Chinese source text, the en table has the
  same format arguments, and each text looked up in the catalog is the text
  the code produced before it was moved there. Every `KoalaShared` error case
  shows on a zh-Hans phone exactly the text `KoalaShared` writes, and the
  permission texts and the document type name in the compiled InfoPlist table
  for zh-Hans are the Info.plist values, with the en table translating each.

The permission prompts and the document type name are translated in
`ios/Resources/InfoPlist.xcstrings`; the Simplified Chinese text stays in
`project.yml`, which XcodeGen writes into `ios/Info.plist`. Saving a received
image with Save Image in the share sheet asks for permission to add to the
photo library (`NSPhotoLibraryAddUsageDescription`).
