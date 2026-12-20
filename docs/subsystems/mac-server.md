# Mac server

The Mac side is a Swift package with two modules used by both the
`koala-mac` command-line tool and the Koala menu bar app, plus a
small Objective-C bridge for virtual displays.

## Responsibilities

- Manage the virtual display and, on protocol 7, capture a physical
  display as an alternative source.
- Capture one display, detect changed regions, and encode frames with
  VideoToolbox.
- Run the session: authenticate, accept viewport and input messages, send
  video and cursor data, and end sessions when the phone goes quiet.
- Inject pointer, scroll, and keyboard events within the current display
  source.
- List and move windows and applications, and restore pulled windows when
  the session ends.
- Stream system audio, sync clipboard text, transfer files, and unlock the
  Mac on request.
- Connect to a cabled iPhone through usbmuxd and bridge a relay tunnel.

## Key types and files

### Virtual display

| Type | File |
| --- | --- |
| `PSVirtualDisplayHandle`, `PSVirtualDisplayModeSpec` | `Sources/CVirtualDisplay/include/CVirtualDisplayBridge.h`, `CVirtualDisplayBridge.m` |
| `VirtualDisplayManager` | `Sources/KoalaMacKit/VirtualDisplayManager.swift` |
| `ComputedVirtualDisplaySpec` | `VirtualDisplaySpec.swift` |
| `VirtualDisplayPlacementPlanner`, `VirtualDisplayPlacementPlan` | `VirtualDisplayPlacementPlanner.swift` |
| `DisplaySourceSnapshot`, `DisplaySourceState` (internal) | `Sources/KoalaMacKit/DisplaySourceSupport.swift` |

`VirtualDisplayManager` creates a `2x` HiDPI virtual display through the
private `CGVirtualDisplay` API and switches it in place between portrait
and landscape. macOS 26 needs both logical dimensions to be at least
`526 pt` for a HiDPI desktop mode, so smaller phone viewports are scaled up
proportionally. When a window needs more width than the current display,
`VirtualDisplaySpec` first grows the display at the phone's aspect ratio
up to a `1420 pt` long edge (`2840 px`), then widens only the width up to
`1420 pt`; the phone shows the result centered with black bars.
`VirtualDisplayPlacementPlanner` chooses where the new display sits
relative to existing displays and restores saved arrangement.

### Capture and encoding

| Type | File |
| --- | --- |
| `ScreenCaptureAndEncoder` | `ScreenCaptureAndEncoder.swift` |
| `DirtyTileHashDetector`, `DirtyRectCoordinateMapper` | `DirtyTileHashDetector.swift` |
| `AdaptiveStreamRateController`, `StreamRateParameters` | `AdaptiveStreamRateController.swift` |
| `FinalFrameDeliveryTracker` | `FinalFrameDeliveryTracker.swift` |
| `VideoDiagnosticsReporter` | `VideoDiagnosticsReporter.swift` |

`ScreenCaptureAndEncoder` runs a `ScreenCaptureKit` stream for one display
with `showsCursor = false`. Changed regions reported by the stream are
mapped to pixels and checked per `64×64` tile by `DirtyTileHashDetector`;
frames with no changed tile are skipped. It keeps only the newest sample
(`latestSampleSlot`), encodes with `VideoToolbox` (HEVC preferred, H.264
fallback), sends a high-bitrate refinement frame after motion stops, and
drops motion frames before the encoder when too many frames are in flight.

`AdaptiveStreamRateController` is a value type that turns the phone's
`receiverStatistics` (frame counts, drops, decode time, RTT) into target
frame rate and bitrate. It keeps a sliding window of the last 60 valid RTT
samples as a baseline, with congestion and healthy thresholds
`max(85.0, baseline * 1.5 + 40.0)` and `max(40.0, baseline * 1.25 + 2.5)`,
so a high-latency but stable link is not throttled while USB and LAN keep
their original `85 ms / 40 ms` behaviour. With `--test-log` enabled, each
adjustment appends a `[RATE_ADAPT]` line.

### Server core

| Type | File |
| --- | --- |
| `MacStreamServer` | `MacStreamServer.swift` (listeners, sessions, state), with extensions in `MacStreamServer+DisplaySource.swift` (display source switching), `MacStreamServer+Messages.swift` (authenticated message handling), and `MacStreamServer+OverflowingPanel.swift` (temporary widening for oversized panels) |
| `MacServerOptions`, `parseServeArguments` | `ServeArguments.swift` |
| `AccessibilityApplicationLocator`, `MacActiveSessionSummary` | `AccessibilityApplicationLocator.swift`, `MacActiveSessionSummary.swift` |
| `FairMessageTransportChannel` | `Sources/KoalaShared/FairMessageTransportChannel.swift` |
| `PeerVersionGatedChannel` | `PeerVersionGatedChannel.swift` (wraps each session's channel and removes protocol 9 reason codes for older phones) |
| `MacAudioStream.swift` internals: `MacAudioSessionController`, `ScreenCaptureMacAudioCaptureSource` | `MacAudioStream.swift` |
| `MacFileTransferController` | `MacFileTransferController.swift` |
| `MacStatusMonitor`, `MacUnlockManager`, `ASCIIKeyboardLayoutReverseMapper`, `HIDLockScreenKeystrokeTyper` | `MacStatusAndUnlockManager.swift` |
| `PowerAssertionManager`, `ClipboardSyncManager` | `PowerAndClipboardManagers.swift` |
| `KeepAwakeAssertionController` | `KeepAwakeAssertionController.swift` |
| `MacRelayBridge` | `MacRelayBridge.swift` |
| `UsbmuxdDeviceConnector` | `UsbmuxdDeviceConnector.swift` |
| `RelayConfigurationFileStore` | `RelayConfigurationFileStore.swift` |
| `KoalaLaunchOverrides`, `KoalaPermissionPollSchedule`, `KoalaLogRedirector` | `KoalaAppSupport.swift` |

`MacStreamServer` owns the listeners and sessions. `MacServerOptions` is
parsed by `parseServeArguments` from the `serve` subcommand. Depending on
the options it starts:

- a loopback listener on `127.0.0.1:<port>` without TLS (default), or a
  LAN listener on all interfaces with TLS-PSK and Bonjour service
  `_koala._tcp` when `--lan` is set;
- a `UsbmuxdDeviceConnector` when `--usb` is set;
- a random loopback TLS-PSK listener and a `MacRelayBridge` when a relay
  configuration is present.

There is one active phone session at a time. A new authenticated
connection takes over and the old one is closed. The server ends a session
when it receives no message for about 10 seconds, which also covers phones
that lock or go to background without closing the USB tunnel.

### Input

| Type | File |
| --- | --- |
| `InputInjector`, `ScrollDeltaAccumulator`, `DesktopSwipeShortcut` | `InputInjector.swift` |
| `CursorMonitor` | `CursorMonitor.swift` |
| `TestPatternWindowController`, `TestPatternEventLogger` | `TestPatternWindowController.swift` |

`InputInjector` converts phone coordinates to Quartz global coordinates
with `DisplaySourceCoordinateMapper.globalPoint`, clamps them to `0.5 pt`
inside the current display source, and rejects input while the source is
missing or switching. Scroll deltas are accumulated per axis in
`ScrollDeltaAccumulator` so fractional points are not lost. Three-finger
desktop gestures are mapped to the default Mission Control shortcuts
(`⌃←`, `⌃→`, `⌃↑`, `⌃↓`). `ProbeClient` is the headless client behind
`koala-mac probe`.

### Windows and applications

| Type | File |
| --- | --- |
| `WindowAndApplicationManager` | `WindowAndApplicationManager.swift` |
| `AXWindowCandidate`, `PrimaryWindowLookupOutcome` | `WindowAndApplicationManager+AXWindowQuery.swift` |
| `VirtualDisplayDepartureWaitResult` | `WindowAndApplicationManager+VirtualDisplayDepartureWaiter.swift` |
| `OverflowingPanelPlanner` | `OverflowingPanelPlanner.swift` |

`WindowAndApplicationManager` uses the Accessibility API to list normal
windows and running GUI applications, pull a window onto the virtual
display, and restore it. A pulled window's original frame is recorded and
restored with size before position and read-back retries. Before the
virtual display is destroyed, the manager waits until moved windows are no
longer recorded on it, because macOS can otherwise move windows back to a
later display with the same serial number. On reconnect, windows are pulled
back only when the Mac's own keyboard and mouse have been idle for at least
20 seconds (`noteRemoteInputInjected` distinguishes injected input).

### macOS app

`mac/App/KoalaAppController.swift`, `KoalaStatusBarController.swift`,
`KoalaOnboardingWindow.swift`, and `KoalaMacAppMain.swift` make up the menu
bar app. It starts `MacStreamServer` on `127.0.0.1:47800` with USB enabled
and the relay from `RelayConfigurationFileStore` (`~/.config/koala/relay.json`)
when present, and does not open a LAN listener. It shows the pairing QR
code, polls permissions, and manages login item and keep-awake settings.

The app's text is looked up in `mac/App/Localizable.xcstrings` (source
language zh-Hans). Text it takes from `KoalaMacKit` goes through
`String(localized:)` as well: `SessionConnectionPath.localizedTitle` and
`RelayConfigurationStoreError.localizedMessage` in
`Sources/KoalaMacKit/MacAppLocalizedText.swift`, and the listener failure
reason from `MacStreamServer.describeListenerFailure`. `koala-mac` has no
String Catalog, so the same lookups return the Chinese key there, and
`displayTitle` and `errorDescription`, which the command-line output and
the logs print, stay Chinese.

## Data flow

1. A phone connects (LAN listener, USB tunnel, or relay loopback). The
   channel is registered with `MacStreamServer`, which runs
   `ServerSessionSecurityGate` and answers the handshake.
2. After authentication the server selects the display source from the
   authentication response or a later selection request. For a virtual
   display it creates or switches `VirtualDisplayManager`, captures, and
   encodes. For a physical display it captures that display directly.
3. Encoded frames become `videoFrame` messages; cursor shapes come from
   `CursorMonitor`. Heartbeats use `ping` and `pong`.
4. Input, clipboard, window, application, unlock, audio, and file messages
   are handled on the session; file messages go through
   `FairMessageTransportChannel` so control messages are not blocked.
   Results report their reason as a `ProtocolReason`; the session channel,
   a `PeerVersionGatedChannel`, drops the code for a phone below protocol 9,
   which then reads the same Chinese text as before.
5. When the session ends, pulled windows are restored, the virtual display
   is destroyed, and `PowerAssertionManager` and audio are stopped.

## Related tests

Under `Tests/KoalaMacTests/`:

- `AdaptiveStreamRateControllerTests.swift`
- `DirtyTileHashDetectorTests.swift`
- `DisplaySourceSwitchTests.swift`
- `OverflowingPanelWideningTests.swift`
- `VirtualDisplayPlacementTests.swift`
- `FullscreenWindowPullTests.swift`, `OwnWindowNumberTests.swift`
- `MacBridgeSmokeTests.swift`
- `MacAudioSessionControllerTests.swift`
- `MacFileTransferControllerTests.swift`
- `MacUnlockManagerTests.swift`
- `ClipboardSyncManagerTests.swift`
- `ProtocolReasonGateTests.swift`: a phone below protocol 9 receives the
  protocol 8 payload with the Chinese reason; a phone on protocol 9 also gets
  the reason code.
- `FinalFrameDeliveryTrackerTests.swift`, `VideoDiagnosticsReporterTests.swift`
- `UsbmuxdDeviceConnectorLifecycleTests.swift`, `UsbmuxdDeviceConnectorRetryTests.swift`
- `KoalaMacAppSupportTests.swift`, `KoalaLogLineTimestamperTests.swift`, `KoalaLogRedactionTests.swift`
- `MacAppLocalizedTextTests.swift`: the texts the menu bar app looks up in
  its String Catalog are the Chinese texts the code produced before.
