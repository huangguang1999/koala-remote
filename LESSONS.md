<!-- reviewed-through: 2026-12-22 -->
# Lessons

What earlier changes to Koala got wrong, and the rule that would have caught
it. Read this before changing code. Rules that kept coming back have already
moved into [docs/code-standards.md](docs/code-standards.md); the rest are
here until they either come back or expire.

## How this file works

- Each lesson is a rule in bold, then why it matters, then the evidence,
  then a `Seen` line.
- Evidence is a test name, a date and one sentence. Commit hashes are not
  used, because the public repository is published as exported snapshots and
  its history does not contain the commits where the work was done.
- `Seen` counts the separate days on which the problem turned up. Several
  fixes for it on one day count once, and one piece of work that runs over
  several days counts once.
- At `Seen 3×` the rule moves into `docs/code-standards.md`, and a guard is
  added if a script or test can check it. Here only a one-line pointer stays,
  under [Moved to the code standards](#moved-to-the-code-standards).
- A lesson seen once that has not turned up again within 60 days of its date
  is deleted.
- To review, list the candidate commits since the date at the top of this
  file, read each one, add evidence or new lessons, and then move the date
  forward. The pattern has English and Chinese words because commit subjects
  in this history use both:

  ```bash
  git log --since="$(sed -n 's/^<!-- reviewed-through: \([0-9-]*\) -->$/\1/p' LESSONS.md)" \
    --date=short --format='%h %ad %s' -i -E \
    --grep='fix|revert|regress|again|flak|修复|修正|修掉|回退|偶发|再次'
  ```

## Lessons

**Publish a change that others observe as one step: related values go out
in one main-queue block, and a replacement is live before what it replaces
is invalidated.**
- Why: an observer that runs between two steps sees a state that should
  never exist, and acts on it.
- 2026-12-20: for a Mac without file transfer, the phone failed the queued
  transfers and set the list error in separate main-queue blocks, so the
  panel could show failed items without a reason.
  `testOldMacFailsQueuedTransfersAndShowsListErrorInOneMainQueueUpdate`.
- 2026-12-20: replacing the video decoder invalidated the old one before
  the new one and its generation were published, so a frame still decoding
  on the old decoder counted as a decode failure and asked the Mac for an
  extra keyframe.
  `testDecoderReplacementIgnoresInFlightFrameFailingBecauseOldDecoderWasInvalidated`.
- Seen 1× (2026-12-20).

**When a file or symbol moves, splits or is renamed, the same commit updates
every document that names it, and a fact a document states (a protocol
version, a count) changes with the code.**
- Why: `AGENTS.md` and the subsystem pages are the first thing a coding
  assistant reads. A stale path sends it to a file that does not exist, and
  a stale fact is copied into new code.
- 2026-12-19: after the shared relay code, the Mac server and the iOS
  session client were split into smaller files, five follow-up commits only
  fixed file tables, references in the code standards and the security
  policy, and a protocol version the documents still gave as 7 after it had
  become 8. `make guards` now checks this: `TestDocsBacktickPathsExist` and
  `TestDocsTestNamesExist` fail on a path or test name that does not exist,
  and the protocol reference guards compare documented versions with the
  source (see `scripts/guards/README.md`).
- 2026-12-22: a Chinese sentence in `DESIGN.md` still gave 8 as the
  protocol version at protocol 10, because the version guard matched only
  English sentences. It now matches
  the Chinese ones too (`TestCurrentVersionSentenceSamples`).
- Seen 2× (2026-12-19, 2026-12-22).

**Guards and test data never contain the real values they guard against:
build scan patterns at run time, use only loopback addresses, documentation
address ranges and `example.com` names in tests, and make up every sample
name.**
- Why: the public repository is updated by exporting a snapshot, and a value
  that has been pushed cannot be taken back. A guard is the easiest place to
  leak the very value it looks for.
- 2026-12-19: a leak-scan rule spelled out the private name it searched for,
  and an example in a comment of the allow list matched the email rule; the
  rule moved to a word list kept outside the repository.
- 2026-12-19: new tests used private-network IPv4 literals and a real Mac
  name; they now use documentation ranges and neutral names
  (`RelayLoopbackSchemeTests`, `ManualConnectionTLSTests`).
- Done right: `scripts/tests/test-leak-scan.sh` builds every fake value from
  separate pieces at run time, so the file itself contains nothing a scanner
  would flag.
- Seen 1× (2026-12-19).

**Program logic reads codes and numbers, never text written for people.**
- Why: text gets translated and reworded; a decision that parses it stops
  working without any error.
- 2026-12-22: after a version rejection the phone found the Mac's version
  by looking for 「服务端 v」 in the Chinese text, which a translation would
  have broken. It now reads the argument of the `protocolVersionMismatch`
  code and falls back to the text only for a Mac before protocol 9
  (`testVersionRejectionReadsTheMacVersionFromTheCodeAndFromTheTextOnlyWithoutACode`).
- Seen 1× (2026-12-22).

**Every protected resource the app can reach, including through a system
sheet it presents, has its usage description in the Info.plist.**
- Why: iOS ends the app at once when it touches a protected resource
  without one, and a simulator test rarely gets there.
- 2026-12-22: the share sheet offers Save Image for a received picture, and
  without `NSPhotoLibraryAddUsageDescription` that tap would crash. It was
  found by reading the Info.plist against the features, not by a test; the
  text is now in `project.yml` and `ios/Resources/InfoPlist.xcstrings`.
- Seen 1× (2026-12-22).

**Public text (the privacy policy, the store text, the review notes) states
only what the code does, and each claim is checked against the code.**
- Why: App Review and users hold the project to these words, and a claim
  that is not true is worse than a missing one.
- 2026-12-22: a draft said the developer runs no server, while the website
  itself runs on one, and the phone read the clipboard on every return to
  the foreground even with no Mac connected. The text now says no server
  runs for the app, and the phone reads the clipboard only while connected
  (`testClipboardIsNeverReadWithoutAnAuthenticatedSession`).
- Seen 1× (2026-12-22).

**Shell scripts that print Chinese write `${VAR}`, and their tests run
under macOS's `/bin/bash` 3.2 as well.**
- Why: bash 3.2 reads a full-width character right after `$VAR` as part of
  the name, so the message loses its value; bash 5 does not.
- 2026-12-22: messages of `scripts/release-koala-mac-app.sh` lost their
  values under `/bin/bash` 3.2 while it was written;
  `scripts/tests/test-release-koala-mac-app.sh` now runs every case under
  both shells.
- Seen 1× (2026-12-22).

**Anything that can wait for the user, such as a system permission prompt,
never runs on the main thread.**
- Why: while the main thread waits, the picture, the heartbeat and input
  stop, and the other end decides the session is dead.
- 2026-12-22: reading the clipboard text waits until the user answers the
  iOS paste prompt. The phone read it on the main thread, so the session
  froze, the Mac ended the USB session after 10 seconds of silence, and the
  text was lost. It is now read on a serial background queue
  (`testClipboardReadWaitingForPastePermissionKeepsMainActorRunningAndSendsTextAfterAllow`).
- 2026-12-22, same fix: once the main thread stopped waiting, a
  picture-in-picture stop retry ran while the prompt still kept the app
  inactive, iOS ignored it, and the small window stayed over the app. When
  a wait moves off the main thread, check what used to run after it
  (`testPictureInPictureStillShownWhenTheAppBecomesActiveIsStoppedAgain`).
- Seen 1× (2026-12-22).

**Every connection has an owner and a deadline: a connection that reaches a
handler that no longer wants it is closed at once, and one that never
finishes authentication is closed after a timeout.**
- Why: a connection that is open but unused looks busy to the side that
  would otherwise retry, so it never retries.
- 2026-12-22: the phone rebuilt its USB listener after every USB session,
  and a Mac tunnel that reached the replaced listener was dropped without
  being cancelled, which Network.framework keeps open until the app exits.
  The Mac's silence check covered only authenticated sessions, so it waited
  on that tunnel and the phone stayed on the relay for minutes with the
  cable in.
  `testUSBTunnelWhosePhoneNeverAuthenticatesIsClosedAndTheDeviceIsTunneledAgainWithTheUsualBackoff`,
  `testConnectionFromAUSBListenerTheClientNoLongerUsesIsClosed`.
- Seen 1× (2026-12-22).

**When one end closes a session on purpose, it tells the other end why
before it closes.**
- Why: a peer that sees only a closed connection treats it as a network
  failure and reconnects, which can undo the reason for closing.
- 2026-12-22: when a second phone connected, the Mac closed the first one
  without a reason; the first phone reconnected and closed the second, and
  the two phones took turns about every three seconds. The Mac now sends
  `sessionTakenOver` first on protocol 11
  (`testProtocol11PhoneTakenOverByAnotherDeviceIsToldBeforeItsChannelCloses`).
- Seen 1× (2026-12-22).

**A test that times a window stops everything that can act on its own
during that window, and pays one-time start-up costs before the window
opens.**
- Why: a display link, a timer or the first use of a system service runs
  on its own schedule. When it lands inside the window, the test fails on a
  slower machine even though the code under test did nothing wrong.
- 2026-12-22: on the public CI runner the display link flushed a queued
  pointer move before the display source cleanup, which the phone starts
  in a main-actor `Task`, so the assertion counted a move sent before the
  switch as one flushed by the cleanup. It failed 4 to 7 of 60 runs under
  load on a Mac; the test now stops the display link before queuing the
  move (`testIOS06ReadyCleanupOrderClearsInputGesturesZoomAndDecoderWithoutFlush`).
- 2026-12-22, same CI run: the first VideoToolbox decompression session in
  the test process took about 1.6 seconds and later ones about 7
  milliseconds, so a drain test that waits 1.5 seconds saw only the
  parameter sets. The sample helper now creates one session before any
  test starts timing
  (`testBonjourSingleChannelHoldsVideoUntilServerAuthenticatedThenDrainsInOrder`).
- 2026-12-22, next CI run: three tests sent a message in the same burst as
  the authentication result and then slept a fixed 60 or 80 milliseconds.
  Such a message is held until authentication and drained on a background
  queue, and on the runner the display configuration was not applied in
  time, so a touch on the black bar was judged without it. A 0.3-second
  delay on that queue failed all three tests every time; they now wait for
  the result itself with `waitUntil`
  (`testDirectTouchInLetterboxBlackBarsIgnoredWhileContentAndOngoingDragWork`).
- 2026-12-25: waiting for the result was not enough when a low-priority
  queue produces it. On the public CI runner the phone's file transfer queue
  did not run within the 1.5 seconds the test waited for its file-list
  request. With a 2-second delay on that queue, three tests failed before
  and passed after. They now call `flushForTesting` first, which waits for
  the queue however long it takes and lends it the test's priority
  (`testIOS07DuplicateResultsAndOrdinaryInputBlockedWhileIndependentChannelsWork`).
- Seen 2× (2026-12-22, 2026-12-25).

**A saved "already done" flag is not used to skip a step whose result the
user can undo outside the app.**
- Why: the app keeps believing the flag after the result is gone, and
  nothing in the app can bring it back.
- 2026-12-24: the Mac app requested Screen Recording once and remembered
  it. After the user removed Koala from the list in System Settings, which
  the release notes tell people to do when the signature changes, "Open
  Settings" showed a list without Koala. It now requests access on every
  click
  (`testScreenCaptureSettingsClickRequestsAccessEveryTimeSoARemovedEntryComesBack`).
- Seen 1× (2026-12-24).

**Text that sends the user to a system page uses the name that page has on
every macOS or iOS version Koala supports.**
- Why: Apple renames pages between versions, and a link that opens the page
  keeps working, so nothing fails while the user looks for a name that is
  not there.
- 2026-12-25: macOS 27 renamed Accessibility in Privacy & Security to
  Device Control and Data Access. The setup window, the message on the
  iPhone, the README, the release notes and the website gave only the old
  name. The setup window now picks the name by macOS version, and text that
  cannot know the version gives both
  (`testAccessibilityPageNameFollowsTheMacOSVersion`). The names come from
  `SecurityPrivacyExtension.appex` in the system, not from memory.
- Seen 1× (2026-12-25).

## Moved to the code standards

- **Measure before calling a test flaky, fix the cause rather than the
  timeout, and when the result depends on an operating system default, let
  CI on that system decide** (Seen 3×: 2026-12-19, 2026-12-20, 2026-12-22).
  Now in [Tests](docs/code-standards.md#tests). The third time,
  `UsbmuxdDeviceConnectorRetryTests` measured retry gaps on the wall clock
  and failed 2 of 20 runs under load; with an injected manual clock it
  passed 100 of 100, and the iOS tests' port picker failed 13 of 1800
  starts before it chose ports below the automatic range and 0 of 1800
  after. No guard: whether a test is flaky only shows by running it many
  times under load.
- **A failed read, decode or operation means "unknown": keep what was saved,
  and treat it neither as empty nor as old** (Seen 3×: 2026-12-17,
  2026-12-19, 2026-12-20). Now in
  [What a change contains](docs/code-standards.md#what-a-change-contains)
  and [Protocol and storage changes](docs/code-standards.md#protocol-and-storage-changes).
  No guard: whether a failure path keeps or deletes data depends on what
  the data is, which a script cannot tell.
- **A fix covers every path and entry point with the same behavior** (Seen 3×:
  2026-12-10, 2026-12-17, 2026-12-18). Now in
  [What a change contains](docs/code-standards.md#what-a-change-contains).
- **Stopping never waits for main-queue work from a lock or a serial queue,
  and a component restores the process-wide state it changed** (Seen 3×:
  2026-12-11, 2026-12-16, 2026-12-17). Now in
  [Concurrency](docs/code-standards.md#concurrency).
