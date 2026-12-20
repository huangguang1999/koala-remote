<!-- reviewed-through: 2026-12-20 -->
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

**Measure before calling a test flaky, fix the cause rather than the
timeout, and when the result depends on an operating system default, let CI
on that system decide.**
- Why: a test that fails now and then teaches people to ignore red, and a
  real regression hides among the reruns.
- 2026-12-19:
  `testReplacementDuringPhysicalCaptureStartStopsOldCaptureWithoutOldMessages`
  failed 4 of 30 runs because the new session's setup block was queued after
  the drain barrier; draining the setup queue again passed 50 of 50.
- 2026-12-19: `TestStalledReceiverDoesNotGrowRelayBufferAndTimesOutWith4413`
  and `TestPingDoesNotKillStalledConnectionBelowWriteTimeout` passed on macOS
  and failed on Linux CI, which grows loopback socket buffers; the tests now
  set `SO_RCVBUF` and `SO_SNDBUF` before connecting.
- 2026-12-20: the first iOS run on the GitHub macOS runner failed two tests
  that always passed locally. `testDesignSystemLightAndDarkColorTokensAndDynamicTraitResolution`
  compares Chinese strings, and the runner's simulator is English; the
  `KoalaiOS` test action in `project.yml` now pins the language to `zh-Hans`
  and the region to `CN`.
  `testIOS07DuplicateResultsAndOrdinaryInputBlockedWhileIndependentChannelsWork`
  took its starting count before the automatic file-list request had been
  sent, so on a slow machine the count rose by 2. A 0.1 s delay on the file
  transfer queue failed it 5 of 5 runs; after the test waits for the
  automatic request it passed 20 of 20 with the delay.
- 2026-12-20: `testProtocolV5SessionNeverSendsOrAcceptsFileTransferMessages`
  failed 2 of 150 runs because the failed items and the list error were
  published in two main-queue blocks; after one block it passed 150 of 150.
  The listener tests in `KoalaMacAppSupportTests` probed a port by binding
  port 0 and closing it, and under load another process took it in 10 of
  900 starts; picking a port below the automatic range failed 0 of 1800.
- Rules: the flaky-test and operating-system rows in
  [Tests](docs/code-standards.md#tests).
- Seen 2× (2026-12-19, 2026-12-20).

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
- Seen 1× (2026-12-19).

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

## Moved to the code standards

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
