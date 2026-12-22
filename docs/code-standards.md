# Code standards

These rules describe how the existing code in this repository is written.
New rules come from problems that keep coming back: [LESSONS.md](../LESSONS.md)
records each one, and it moves here once it has been seen on three separate
days. A reviewer checks the rules that apply to a change and asks for the
missing part. Every rule below has real examples in the code; when one does
not fit a new situation, discuss it in the pull request rather than adding a
silent exception. How to describe and review a change to one subsystem is in
[docs/subsystems/README.md](subsystems/README.md).

## What a change contains

| Rule | What a reviewer looks at |
| --- | --- |
| A fix covers every path and entry point with the same behavior, not only the case in the report. | The description says, for each of the three connection paths (USB, LAN, relay), the two Mac entry points (`koala-mac serve` and the menu bar app in `mac/App`) and the protocol versions still accepted, whether the change applies. The author has searched for the same pattern in the sibling input, layout and window paths. Three fixes each needed a second fix for a sibling the first one missed: atomic paste from a hardware keyboard (`testHardwareKeyboardAtomicPasteRequiresExactlyCommandV` in `ios/Tests/RelayConnectionTests.swift`), mounting the stream surface in a zero-size container (`testZeroSizeContainerMountPreservesVideoFramesUntilNonEmptyLayout` in `ios/Tests/PictureInPictureSessionTests.swift`), and leaving full screen while a transitional Accessibility element is still present (`testFullScreenExitWaitsUntilAXUnknownPlaceholderDisappearsEvenWhenTargetWindowStaysInList` in `Tests/KoalaMacTests/FullscreenWindowPullTests.swift`). |
| A failed read, decode or operation means unknown, not empty or old, and it never deletes what was saved. | On failure the code keeps the existing record and reports the error; it does not generate a new key, write an empty list or delete a record. A test feeds the failing input. `PairingKeyStore.loadOrCreateSecretKey` in `Sources/KoalaShared/PairingSecurity.swift` throws when the stored key cannot be read instead of generating a new one. `RelayConfigurationFileStore.loadState` in `Sources/KoalaMacKit/RelayConfigurationFileStore.swift` returns `.invalid` for a file that does not parse, separately from `.notConfigured`. `testFailedSubsequentPullPreservesExistingPulledWindowRecord` in `Tests/KoalaMacTests/FullscreenWindowPullTests.swift` keeps a window's restore record when a later pull fails. The phone's launch sweep of its Inbox directories keeps an entry whose date or type it cannot read and a directory it cannot list (`testLaunchInboxCleanupKeepsDirectoriesItCannotListOrIdentify` in `ios/Tests/PhoneFileImportCleanupTests.swift`). |

## Concurrency

The Swift targets compile in Swift 5 language mode (`Package.swift` sets
`.swiftLanguageMode(.v5)` and `project.yml` sets `SWIFT_VERSION: "5.0"`), so
the compiler does not enforce data-race safety. Concurrency rules are checked
by review.

| Rule | What a reviewer looks at |
| --- | --- |
| UI state and session state that views observe live on the main actor. | `KoalaSessionClient` is `@MainActor` (`ios/StreamCore/KoalaSessionClient.swift`). The same holds for `KoalaIOSAppDelegate` and `LaunchOrientationCoordinator` in `ios/App/KoalaIOSApp.swift`, `KoalaAppController` in `mac/App/KoalaAppController.swift`, and the `ObservableObject` types in `ios/Interaction` such as `SoftwareKeyboardFrameObserver` in `ios/Interaction/FloatingKeyboardBridgeView.swift`. Asynchronous work that updates them hops back with `Task { @MainActor ... }`, for example in `scheduleRelayAfterUSBGrace`, `processRaceActions`, and `startCandidateLeg` in `KoalaSessionClient`. |
| Type-level constants that do not touch isolated state are marked `nonisolated`. | `KoalaSessionClient` marks its timeout constants (such as `directConnectAuthenticationTimeoutSeconds` and `defaultBackoffReconnectIntervalsSeconds`) as `public nonisolated static let`, and its receive-gate store `receiveGateStore` as `private nonisolated let`, so other isolation domains can read them without awaiting. |
| Value types that cross isolation boundaries conform to `Sendable`. | `ProtocolMessageType` in `Sources/KoalaShared/ProtocolMessages.swift`, `RelayConfiguration` in `Sources/KoalaShared/RelayConfiguration.swift`, and every nested type in `OverflowingPanelPlanner` in `Sources/KoalaMacKit/OverflowingPanelPlanner.swift` are `Sendable` value types. New payload and snapshot types should be `struct` or `enum` with `Sendable`, not classes. |
| Classes that cross boundaries and hold mutable state are reference types with all shared state guarded by one lock or one serial queue. | `KeepAwakeAssertionController` in `Sources/KoalaMacKit/KeepAwakeAssertionController.swift` holds an `NSLock` around its assertion ID and enabled flag. `SystemRelayKeychainStore` and `InMemoryRelayCredentialStore` in `ios/StreamCore/RelayKeychainStore.swift` do the same. `MacRelayBridge` (`Sources/KoalaMacKit/MacRelayBridge.swift`) and `PhoneRelayBridge` (`ios/StreamCore/PhoneRelayBridge.swift`) run their state on a dedicated queue. |
| Do not add `@unchecked Sendable` without a written reason. | The existing uses are a small set: the Network.framework and URLSession wrappers in `Sources/KoalaShared/RelayByteStream.swift` and `Sources/KoalaShared/RelayWebSocket.swift` (`NWRelayByteStreamConnection`, `PrePairedBufferingByteStream`, `RelayBidirectionalPump`, `RelayWebSocketConnector`, `URLSessionRelayWebSocketConnection`, `RelayURLSessionMultiplexer`) whose state is protected by `NSLock` or a private `DispatchQueue`; the two relay bridges (`MacRelayBridge`, `PhoneRelayBridge`); the Keychain stores (`SystemRelayKeychainStore`, `InMemoryRelayCredentialStore`); `KeepAwakeAssertionController`; and two small lock-protected helpers inside `KoalaSessionClient` (`SessionReceiveGateStore`, `AtomicChannelPromotionGate`). A new `@unchecked Sendable` needs a comment stating what guards the mutable state and why the type cannot be an actor or a value type. Prefer fixing the design over annotating it. |
| Stopping never waits synchronously for work that needs the main queue while it holds a lock or runs on a serial queue. | A new `DispatchQueue.main.sync`, or a `sync` call into a queue whose work can itself wait for the main queue, has a comment saying why it cannot deadlock. Stopping the server and reconnecting in the background have each deadlocked the main thread before. Teardown is tested from the main queue (`testStopFromMainQueueAllowsSetupTeardownToSynchronouslyEnterMainAndTerminatesOnce` in `Tests/KoalaMacTests/MacBridgeSmokeTests.swift`), and messages received on the network queue reach observed state only on the main thread (`testNetworkQueueAudioAndClipboardMessagesPublishOnlyOnMainThread` in `ios/Tests/RelayConnectionTests.swift`). |
| A component that changes process-wide state restores it when its last instance stops. | Signal handling, the keep-awake power assertion and virtual displays are put back on stop, and the test starts and stops two instances in an interleaved order. `testTerminationSignalSourceRestoresDefaultDispositionWhenLastInstanceStops` in `Tests/KoalaMacTests/KoalaMacAppSupportTests.swift` checks that SIGINT and SIGTERM return to their default handling only after the last `DispatchMacTerminationSignalSource` stops. Before that fix, the menu bar app could not be ended with `kill` after its server failed to start. |

## Error handling

| Rule | What a reviewer looks at |
| --- | --- |
| Do not swallow an error that changes behavior. Convert it into a typed error, surface it to the caller, or record why it cannot happen. | `RelayConfiguration.loadFromJSONFile(at:)` in `Sources/KoalaShared/RelayConfiguration.swift` maps read, decode and validation failures to specific `RelayConfigurationError` cases and never echoes file contents or the token. `NWConnectionTransportChannel.receiveNextChunk()` in `Sources/KoalaShared/NetworkTransport.swift` closes the connection and reports the failure once when decoding fails. `MacUnlockManager.handleUnlockRequest` in `Sources/KoalaMacKit/MacStatusAndUnlockManager.swift` returns a failure status to the phone instead of an empty result. There are no empty `catch {}` blocks in the codebase. |
| Re-throw errors that are already typed; do not wrap them into a generic message. | `PairingCrypto.encryptUnlockPasswordBytes` in `Sources/KoalaShared/PairingSecurity.swift` rethrows `PairingSecurityError` unchanged and only wraps unknown errors. `RelayConfiguration.loadFromJSONFile(at:)` rethrows `RelayConfigurationError` and `DecodingError` cases as they are. |
| `try?` is allowed only for best-effort cleanup where the caller has nothing to do with the failure, and never for writes that must succeed. | `PhoneFileTransferController` in `ios/StreamCore/PhoneFileTransferController.swift` uses `try?` to remove temporary files and close handles during cleanup, for example in `cancel(identifier:)` and `failUpload(_:reason:state:)`. Code that writes files the user depends on, such as `RelayConfigurationFileStore.saveConfiguration(_:)` in `Sources/KoalaMacKit/RelayConfigurationFileStore.swift`, uses `try` and propagates the error. |
| Do not add force casts or new `fatalError` calls on data received from outside. | `as!` and `fatalError` already exist in a few places for Objective-C and CoreGraphics types (`readAXFullScreen`, `readAXFrame` and `findAXWindow` in `Sources/KoalaMacKit/WindowAndApplicationManager.swift`; `DirtyTileHashDetector.decodeRect(from:)` in `Sources/KoalaMacKit/DirtyTileHashDetector.swift`) and for `init(coder:)` or unreachable decode branches (`FloatingKeyboardResponderViewController.init(coder:)` in `ios/Interaction/FloatingKeyboardBridgeView.swift`; `InputEventPayload.decode(from:)` in `Sources/KoalaShared/ProtocolMessages.swift`). New code should use `as?` with `guard` or a typed error. |

## Logging

| Rule | What a reviewer looks at |
| --- | --- |
| Logs, diagnostics and error text never contain a pairing string or key, the unlock password, a relay token, or a full relay room identifier. | `RelayConfiguration.description` and `debugDescription` in `Sources/KoalaShared/RelayConfiguration.swift` print only `hasToken` and never the token. `MacRelayBridge.emitLog` in `Sources/KoalaMacKit/MacRelayBridge.swift` replaces the relay token and the full room identifier with a redacted prefix before the line reaches the log handler. The room prefix is at most 8 characters (`PairingCrypto.redactedRelayRoomPrefix` in `Sources/KoalaShared/PairingSecurity.swift`). The relay server logs only the first 8 characters of the room (`Logger.LogConnection` in `relay/logger.go`). `ConnectionDiagnosticsTextBuilder.makeText` runs every exported line through `redact(_:sensitiveValues:)` in `ios/StreamCore/ConnectionDiagnostics.swift`. Pairing output to the terminal is a deliberate flow controlled by `printsPairingToConsole`, which `KoalaAppController.startServerIfEligible` in `mac/App/KoalaAppController.swift` turns off. |
| Diagnostics export only the fields that are already listed. | `ConnectionDiagnosticsTextBuilder.makeText` in `ios/StreamCore/ConnectionDiagnostics.swift` builds its report from a fixed list of lines and keeps only the last 20 events. Add a field only after checking it cannot carry a secret or a physical display name. |
| iOS logs use `os.Logger` with a category that names the subsystem, and interpolated values are marked `privacy: .public` only when they are not sensitive. | `KoalaSessionClient` has `networkLogger` and `sessionLogger` in `ios/StreamCore/KoalaSessionClient.swift` and logs state transitions with `privacy: .public` only for enum names and counts. `StreamPictureInPictureController` (`ios/StreamCore/PictureInPictureController.swift`), `MacAudioPlaybackController` (`ios/StreamCore/MacAudioPlayback.swift`), `StreamSurfaceUIView` (`ios/StreamCore/StreamSurfaceView.swift`), and `LaunchOrientationCoordinator` (`ios/App/KoalaIOSApp.swift`) follow the same pattern. Do not copy a category from a neighbouring file; pick the category for the file you are in. |
| Mac server output uses a short bracketed English tag, written to stdout/stderr or a `logSink` closure that tests can replace. | `MacStreamServer` prints `[Session]`, `[Security]`, `[Unlock]`, `[Window]` and `[Display]` tags across `registerIncomingChannel`, `handleIncomingMessage`, `activateAuthenticatedSession`, `setupOrUpdateDisplayAndStream` and `handleAuthenticatedMessage` (`Sources/KoalaMacKit/MacStreamServer.swift`). Subcomponents accept a `logSink` or `logHandler` closure so tests can capture lines in an array (`restoreWindowFrame` in `Sources/KoalaMacKit/WindowAndApplicationManager.swift`, which defaults `logSink` to `WindowAndApplicationManager.defaultLogSink`; captured in `testWindowRestoreSetsSizeBeforePositionRetriesOnceAndLogsMismatch` and `testWaitForWindowsToLeaveVirtualDisplayAllFiveScenarios` in `Tests/KoalaMacTests/MacBridgeSmokeTests.swift`). Do not leave a new default sink as `{ _ in }` if the path is needed for diagnosis. |
| The relay server logs one JSON object per line with `level`, `time`, `event` and `message`. | `relay/logger.go` defines `SystemLogEntry` and `ConnectionLogEntry`; `Logger` is documented and written never to log bearer tokens, full room identifiers or forwarded payloads. |

## Tests

| Rule | What a reviewer looks at |
| --- | --- |
| Tests do not require a physical iPhone, a USB cable, or an external network. | USB tests use `T27FakeUsbmuxdServer` in `Tests/KoalaMacTests/UsbmuxdDeviceConnectorLifecycleTests.swift`, and retry tests wait on its recorded attempts with `waitForAttemptCount` in `Tests/KoalaMacTests/UsbmuxdDeviceConnectorRetryTests.swift`. Relay and transport tests use loopback listeners and fake connections such as `RelayMockPhoneBridge` and `FakePhoneRelayWebSocket` in `ios/Tests/RelayConnectionTests.swift`, and a real local NWListener in `testTLSPSKEncryptedChannelRoundTrip` in `Tests/KoalaSharedTests/ProtocolAndSecurityTests.swift`. The relay server tests start a local `httptest.NewServer` through `newTestRelayEnv` in `relay/server_test.go`. |
| When a test does not depend on real time, wait for a condition with a timeout instead of sleeping a fixed duration. | Swift tests wait on `XCTestExpectation` with `wait(for:timeout:)` or `await fulfillment(of:timeout:)` (`testTLSPSKEncryptedChannelRoundTrip` in `Tests/KoalaSharedTests/ProtocolAndSecurityTests.swift`; `testStopFromMainQueueAllowsSetupTeardownToSynchronouslyEnterMainAndTerminatesOnce` in `Tests/KoalaMacTests/MacBridgeSmokeTests.swift`). Where a condition is not tied to one callback, tests use a `waitUntil` or `waitFor...Count` helper that polls a condition until a deadline and then asserts (`ViewOnlyModeTests.waitUntil` in `ios/Tests/ViewOnlyModeTests.swift`, `DisplaySourceSessionTests.waitUntil` in `ios/Tests/DisplaySourceSessionTests.swift`, `ControlledFileRawChannel.waitForSendCount(_:)` in `Tests/KoalaSharedTests/FileTransferSupportTests.swift`). A fixed sleep or `asyncAfter` is only for code under test that itself depends on wall-clock time. |
| A bug fix comes with a test that fails without the fix. | Commit history includes tests added with each fix, for example the overflowing-panel planner tests in `Tests/KoalaMacTests/OverflowingPanelWideningTests.swift` added with `OverflowingPanelPlanner` and the restore/retest coverage for panel widening. State in the pull request which test would fail without the change. |
| Run the suite that covers your change and report the result. | `swift test` for `Sources/KoalaShared` and `Sources/KoalaMacKit`, `xcodebuild test` for `ios/Tests`, `go test -race ./...` in `relay/`. `make check` runs all of them except the simulator tests; `make check-all` adds those. |
| Test data for system behavior that Apple does not document is sampled from a real system, and the test names the OS version it was sampled on. | Fixtures for Accessibility window lists, `CGVirtualDisplay` behavior and usbmuxd messages come from a recorded sample, not a guess, and a comment names the macOS or iOS version. The check for when leaving full screen has finished changed its signal three times, and each wrong guess was found only on a real Mac; `testIsFullScreenTransitionFinishedPurePredicateCoversAllWindowListCombinations` in `Tests/KoalaMacTests/FullscreenWindowPullTests.swift` now covers every window-list combination. |
| Whatever a test starts ends when the test does. | Fake servers, listeners, timers and signal sources are stopped in `defer`, `tearDown`, `addTeardownBlock` or `t.Cleanup` before the test returns, so the next test does not meet a busy port or a stray message. `newTestRelayEnv` in `relay/server_test.go` closes its `httptest` server through `t.Cleanup`; the tests in `Tests/KoalaMacTests/UsbmuxdDeviceConnectorLifecycleTests.swift` close their fake usbmuxd server with `defer`. |
| A test is called flaky only after it has been run many times, and the fix removes the cause instead of raising a timeout. | The commit body gives the run counts before and after the fix: run `swift test --filter <TestName>` in a loop, or `go test -race -count=20 -run <TestName> ./...` in `relay/`. The fix drains a queue, injects a clock or pins a buffer size; a longer timeout on its own is sent back. `testReplacementDuringPhysicalCaptureStartStopsOldCaptureWithoutOldMessages` in `Tests/KoalaMacTests/DisplaySourceSwitchTests.swift` failed 4 of 30 runs until the test drained the session setup queue again with `MacStreamServer.flushSessionSetupQueueForTesting`, and then passed 50 of 50. |
| A test whose result depends on an operating system default is judged by CI on that system. | A relay change is merged after the Linux CI job is green, not on a local macOS run alone. `TestStalledReceiverDoesNotGrowRelayBufferAndTimesOutWith4413` in `relay/server_test.go` passed on macOS and failed on Linux, which grows loopback socket buffers; the backpressure tests now set `SO_RCVBUF` and `SO_SNDBUF` before connecting (`relay/sockbuf_unix_test.go`). |
| A test that checks a value was removed uses a value nothing else can spell. | Sample secrets are long and distinctive, and the assertion compares the whole output where it can. `LogRedactionTests` in `Tests/KoalaSharedTests/LogRedactionTests.swift` uses 64-character key and room values and asserts the exact redacted line. A short sample can appear inside a port number or a random name, and a check that it is absent then fails although nothing leaked. |

## Protocol and storage changes

| Rule | What a reviewer looks at |
| --- | --- |
| A protocol change is made on both Mac and iOS in one change. | Message types and constants live in `Sources/KoalaShared/ProtocolMessages.swift`. Any new message type or field needs handling in the Mac server (`MacStreamServer.handleAuthenticatedMessage`), the iOS session client (`KoalaSessionClient`), and tests in `Tests/KoalaSharedTests` (`ProtocolAndSecurityTests`). |
| Raising the protocol version keeps older peers working. | `ProtocolConstants.protocolVersion` is the current version (`ProtocolMessages.swift`), with `minimumSupportedProtocolVersion` for the oldest accepted peer. Features added after version 1 are each gated by a `*MinimumProtocolVersion` constant and are only sent to peers at or above it: `sessionEndingMinimumProtocolVersion` (3), `atomicClipboardPasteMinimumProtocolVersion` (4), `audioMinimumProtocolVersion` (5), `fileTransferMinimumProtocolVersion` (6, `Sources/KoalaShared/FileTransferSupport.swift`), and `displaySourceMinimumProtocolVersion` (7, `Sources/KoalaShared/DisplaySourceSupport.swift`), `keyHintMinimumProtocolVersion` (8), `reasonCodeMinimumProtocolVersion` (9, `Sources/KoalaShared/ProtocolReason.swift`) and `systemAuthorizationPromptMinimumProtocolVersion` (10, `Sources/KoalaShared/SystemAuthorizationPrompt.swift`). `ServerSessionSecurityGate.processIncomingMessage(_:)` in `Sources/KoalaShared/PairingSecurity.swift` checks the hello version against both bounds and throws `PairingSecurityError.protocolVersionMismatch` otherwise. The server checks feature gates before handling a message (`pushDisplaySourceCatalogs` and `handleAuthenticatedMessage` in `Sources/KoalaMacKit/MacStreamServer.swift`). A field appended to an existing payload is removed for older peers in one place, the session channel (`PeerVersionGatedChannel` and `ProtocolMessage.adapted(toPeerProtocolVersion:)`), because a peer on an older version rejects bytes it does not expect. The same channel drops a whole message whose type the peer cannot decode (`ProtocolMessageType.minimumPeerProtocolVersion`); a new message type gets its minimum there. |
| Transport encryption matches the connection path. | `NetworkParametersBuilder.makeParameters(enableTLS:masterSecret:loopbackOnlyPort:)` in `Sources/KoalaShared/NetworkTransport.swift` adds TLS 1.2 with the pre-shared key derived from the pairing key only when `enableTLS` is true; otherwise it returns plain TCP (`tls: nil`). `MacStreamServer.startNetworkListener` passes `enableTLS: options.allowLAN`, so only LAN has TLS; the default loopback listener and the USB path have no TLS and rely on the HMAC-SHA256 handshake. `startRelayLoopbackListenerAndBridge` passes `enableTLS: true`, and `KoalaSessionClient.createAndStartUSBListener` passes `enableTLS: false`. Do not assume TLS on every path or describe the protocol as always running over TLS-PSK. |
| Protocol and storage identifiers use the Koala name. | `koala://` is built by `PairingCredentials.toPairingURIString()` in `Sources/KoalaShared/PairingSecurity.swift`; `_koala._tcp` is `ProtocolConstants.bonjourServiceType` (`ProtocolMessages.swift`); the HKDF strings are `PairingCrypto.hmacDerivationInfo`, `tlsPSKDerivationInfo`, `unlockKeyDerivationInfo`, `relayRoomSalt` and `relayRoomInfo` in `PairingSecurity.swift`; the default ports are `ProtocolConstants.defaultServerPort` and `defaultUSBDevicePort` (`ProtocolMessages.swift`). Changing any of these strings or the `Koala.*` settings keys requires updating both Mac and iOS in the same change and either raising `ProtocolConstants.protocolVersion` or providing a migration for stored data. |
| Stored data stays readable by the previous release. | A change to a stored record keeps writing every field the previous release requires, and a test decodes the new data with that release's strict decoder (`testPersistedJSONStillDecodesWithLegacyStrictDecoderRequiringSecretKeyHex` in `ios/Tests/PairingSecretStoreTests.swift`). A migration that fails keeps the value the user already had (`testWhenKeychainWriteFailsLoadUsesUserDefaultsSecretNotStaleKeychainValue` in the same file). Without this, a user who goes back to an earlier build loses every saved Mac. |

## Acceptance criteria

A pull request is merged only when its description shows each of the
following. Say what was run, on which commit, and what it printed. A check
that was not run is listed as not run, with the reason; it is never left out.

| Rule | What a reviewer looks at |
| --- | --- |
| A test fails without the change. | The author put the old code back, ran the new test and saw it fail on an assertion that names the behavior; a compile error or a skipped test does not count. The description names the test and what it printed, and the test passes again with the change restored. |
| Every suite that covers the change ran on the final commit. | `swift test` for `Sources/`; `make test-ios` for `ios/` and for `Sources/KoalaShared`, which the iOS app also builds; `make test-relay` for `relay/`. Each comes with the commit it ran on and its summary line, such as `Executed N tests, with 0 failures`. |
| Behavior that only real hardware shows is tried on real hardware, or the description says it was not. | A change to a connection path, USB, input, capture, virtual displays, Accessibility, picture in picture or audio names the iPhone and Mac models and OS versions it was tried on, and the connection paths used (USB, LAN, relay). Unit tests and the simulator do not exercise usbmuxd, `CGVirtualDisplay`, Accessibility or picture in picture. "Not tried on a device" is an acceptable answer; leaving the question out is not. |
| Documents change with the code. | A changed responsibility, file, symbol or failure behavior is updated in its page under `docs/subsystems/`. A changed command-line flag, protocol message or stored file is updated in `docs/reference.md`. A change users can see has an entry under `[Unreleased]` in `CHANGELOG.md`. |

## Reviewing a change

A reviewer checks each item that applies. Before building or running a pull
request from someone else, read its diff against
[For maintainers: look for harm first](../CONTRIBUTING.md#for-maintainers-look-for-harm-first).

| Rule | What a reviewer looks at |
| --- | --- |
| Run it. | Check out the head, run the acceptance checks above and write on the pull request what ran and at which commit. Reading the diff alone is not a review. A description that leaves out a check, a connection path or the device question is asked for it. |
| Break it on purpose. | Revert the fix, or break the code it guards by hand, and check that the new test fails; a test named for a guarantee must fail when that guarantee is broken. Then restore the change and check the test passes. |
| Follow every path. | Check the claim against USB, LAN and relay, against `koala-mac serve` and the menu bar app, against peers on older protocol versions, and against the previous release reading the stored data (see [What a change contains](#what-a-change-contains)). |
| Documents match the source. | Every path and symbol named in a changed document still exists; the command is under "Review a change" in [docs/subsystems/README.md](subsystems/README.md#review-a-change). A test named in this file or in `LESSONS.md` exists under that name. `make guards` checks paths written from the repository root, test names, links, the protocol and CLI references and the String Catalogs (`scripts/guards/README.md`); symbols are still checked by hand. |

## Releases

Two things are released as binaries outside the App Store: the relay and
the Mac menu bar app. People run `koala-relay` on servers that are reachable
from the internet and install Koala.app from a download, so a release has to
be one they can check. Relay tags are written `relay-v<version>`, Mac app
tags `mac-v<version>`. The iPhone app is released only through TestFlight
and the App Store.

| Rule | What a reviewer looks at |
| --- | --- |
| A tag goes only on a commit on `main` whose CI run finished green. | `git merge-base --is-ancestor <tag> origin/main` succeeds, and a CI run on that commit, or on a later commit that contains it, finished green. A run cancelled by a later push is not a pass. |
| A relay release is complete only when the three binaries and `SHA256SUMS` are all attached. | The release for `relay-v<version>` has four assets: the three binaries `relay/build.sh` builds (Linux amd64, Linux arm64, macOS arm64) and `SHA256SUMS`, and `shasum -a 256 -c SHA256SUMS` passes on the downloaded files. Until then the version is not announced or named to anyone. |
| The Mac app is built, signed and notarized on a maintainer's Mac by `scripts/release-koala-mac-app.sh`, from a clean checkout of the commit that is released. CI never signs, and no certificate, private key or notarization key is stored in the repository or in GitHub Secrets. | The release text is the `release-notes.md` the script wrote. No workflow under `.github/workflows/` imports a certificate or runs `codesign` or `notarytool`. |
| A Mac app release is complete only when `Koala-<version>.dmg`, `Koala-<version>.zip` and `SHA256SUMS` are all attached and the downloaded app passes Gatekeeper on another Mac. | On a Mac other than the one that built it, `shasum -a 256 -c SHA256SUMS` passes on the downloaded files; Koala.app copied from the DMG into Applications opens without a Gatekeeper warning, `spctl --assess --type execute --verbose=2` on it prints `source=Notarized Developer ID`, and `xcrun stapler validate` passes for the app and for the DMG. Until then the version is not announced or named to anyone. |
| The Mac app's version is `MARKETING_VERSION` of the `KoalaMac` target in `project.yml`, the same as the iPhone app's and as `KoalaMacVersion.versionString`; its build number is the build time as YYYYMMDDHHMM, the rule the iPhone app's TestFlight builds use. | `CFBundleShortVersionString` of the released app matches the tag and `CFBundleVersion` is larger than the previous release's. The script refuses to release when `KoalaMacVersion.versionString` differs from `MARKETING_VERSION`. |
| Every Mac release keeps the same bundle ID and Team ID. | A different bundle ID or Team ID is a different app to macOS: Screen Recording and Accessibility are lost and "Open at Login" registers a second item. The script refuses the `com.example` placeholder bundle ID. |
| A failed release gets an issue; the next tag does not cover it. | An issue names the tag and the step that failed, and stays open until that version is published or withdrawn. |

### Releasing the Mac app

Koala.app uses the private `CGVirtualDisplay` API, so it cannot be on the Mac
App Store. It is distributed with a Developer ID signature, the hardened
runtime and Apple's notarization, as a DMG and a ZIP on the release page and
the website; App Review downloads it from there too.

**Who.** A maintainer whose Mac has the team's Developer ID Application
certificate with its private key in the login keychain, and an App Store
Connect API key with the Developer role or higher for `notarytool`. By
default only the Account Holder of the Apple Developer team can create a
Developer ID Application certificate.

**Private configuration.** None of it is written into the repository or
into GitHub Secrets.

| Setting | Where | What |
| --- | --- | --- |
| `KOALA_DEVELOPER_ID_IDENTITY` | Environment, or `Config.xcconfig` | Full name of the Developer ID Application certificate, or its SHA-1 hash |
| `KOALA_TEAM_ID` | Environment, or `DEVELOPMENT_TEAM` in `Config.xcconfig` | The Team ID the signature must carry |
| `KOALA_MAC_BUNDLE_ID` or `KOALA_BUNDLE_ID_PREFIX` | `Config.xcconfig` | The bundle ID earlier builds were given to users with |
| `KOALA_NOTARY_KEY_PATH`, `KOALA_NOTARY_KEY_ID`, `KOALA_NOTARY_ISSUER_ID` | Environment | The API key file (`.p8`, outside the repository, mode 600), its Key ID and its Issuer ID |

**Steps.**

1. For a new version, raise `MARKETING_VERSION` of both app targets in
   `project.yml` and `KoalaMacVersion.versionString` in one reviewed commit,
   and wait for CI on `main`.
2. In a clean checkout of that commit, run
   `scripts/release-koala-mac-app.sh --dry-run <output-dir>`. It prints every
   command of the release with placeholders for the private values and says
   which settings are missing, without printing any value.
3. Run `scripts/release-koala-mac-app.sh <output-dir>`, with the output
   directory outside the repository. It builds Release for Apple silicon
   without signing and strips the executable; checks the version, the bundle
   ID and that no path of the build Mac is left in the app; signs nested code
   deepest first and the app last with `mac/Koala.entitlements`, `--options
   runtime` and `--timestamp`, and checks the signature; notarizes the app
   and staples it; packs the ZIP and the DMG; signs, notarizes and staples
   the DMG; and writes `SHA256SUMS` and `release-notes.md`. Any failed check
   stops it with a non-zero status. A rejected submission leaves Apple's log
   in `work/notarization/` of the output directory and prints it with the
   private values replaced.
4. Copy the DMG to another Mac, install from it, open Koala once and run the
   checks of the rule above.
5. Fill in "What's new" in `release-notes.md` from `CHANGELOG.md`. Create the
   tag `mac-v<version>` in the repository that publishes the release (in the
   public repository, on the commit synced from the one that was built), and
   create the release with the DMG, the ZIP and `SHA256SUMS` attached and
   `release-notes.md` as its text. The `work/` and `symbols/` folders (the
   dSYM for crash reports) stay with the maintainer.

The notes come from `docs/mac-release-notes-template.md`. Its section on
permissions stays in every release: macOS ties Screen Recording and
Accessibility to the app's signature, so a Mac that ran a copy built locally
(ad hoc or Apple Development) has to grant both again once after installing
the Developer ID build.

## Commit messages

Commit messages follow a short subject line and a bullet-point body:

- Subject: `<area>: <what changed and why it matters>`, one line, no trailing
  period. Write it in English; the area is the subsystem, such as `Protocol`,
  `Mac capture`, `iOS session`, `UI`, or `Relay`.
- Body: explain the reason for the change, the behavior before and after,
  and which tests or commands you ran. Mention any test that fails without
  the change.
- Keep one logical change per commit.
