# Source guards

A guard test does not exercise a feature. It reads source files, documents
and configuration, and fails when one kind of mistake appears: a document
names a file that does not exist, a protocol message is missing from the
reference, a test uses a real network address. These guards are written in
Go with the standard library only, so they run on the Linux CI job in both
the private and the public repository, where the macOS job does not run on
every push.

```bash
make guards                                   # from the repository root
cd scripts/guards && go test -count=1 ./...   # the tests alone
```

Always pass `-count=1` when running `go test` by hand. Go caches test
results and only rechecks files inside this module, so after an edit
elsewhere in the repository a plain `go test ./...` can print a cached `ok`
for a tree that now fails.

`make guards` also runs `gofmt -l` and `go vet`, like the `guards` job in
`.github/workflows/ci.yml`. `scripts/guards/go.mod` uses the same Go version
as `relay/go.mod`.

## How the guards work

- **The repository root** is the first directory above this one that holds
  both `AGENTS.md` and `Package.swift`. No git command is used, so the guards
  run the same way in an exported snapshot. To check a modified copy of the
  tree, set `KOALA_GUARDS_ROOT=<copy>`.
- **What is checked is read from the files**, never from a list kept here:
  message types from `Sources/KoalaShared/ProtocolMessages.swift`, flags from
  the sources, targets and catalogs from `project.yml`, top-level names from
  the repository root.
- **Only published files are read.** Files that
  `scripts/public-export.exclude` drops from the public snapshot are skipped,
  and so are directories that a `.gitignore` names (build output).
- **Deliberate exceptions** are in `scripts/guards/testdata/`, one per line,
  each with a reason. An entry that no longer matches anything fails the
  test, so the lists only hold exceptions that still exist. Allow lists and
  test samples never contain a real private value: no real address, host
  name, person or machine. Samples that must look like a forbidden value are
  assembled from pieces at run time, as in `TestHostClassifierSamples`.
- **Every failure** names the file and line, what is wrong and how to fix it.

## The guards

### a. Documents name what exists (`docs_test.go`)

Documents read: `AGENTS.md`, `CONTRIBUTING.md`, `SECURITY.md`, `LESSONS.md`,
`DESIGN.md`, `CHANGELOG.md`, every `README*.md` in the root, `docs/**/*.md`,
`relay/README*.md`, the Markdown files at the top of `website/` and
`appstore/`, and this file.

- `TestDocsBacktickPathsExist`: a path in inline backticks that contains `/`
  and starts with a top-level name of the repository (`Sources/`, `ios/`,
  `docs/`, `.github/`, …) exists, with exactly this case, as on the Linux
  runner. A `:line` suffix and a `#anchor` are removed first; tokens with
  `*`, `<`, `{`, `$`, `=` or `\` are patterns and are skipped. A path that
  only exists in the private repository fails too. A path that does not start
  at the root but ends like a real file (for example a path missing its
  `relay/` prefix) is reported with the full path to write. A bare file name
  without a directory is not checked;
  [docs/subsystems/README.md](../../docs/subsystems/README.md#maintain-a-page)
  allows it under a heading that names the directory. Paths in fenced code
  blocks are not checked.
- `TestDocsTestNamesExist`: a test name in a document is the full name of a
  function in `Tests/`, `ios/Tests/`, `relay/` or `scripts/guards/`, matched
  as `func <name>(`, so a shortened name does not pass. A lower-case
  `test…` word is checked everywhere. An upper-case `Test…` word is checked
  only in backticks or fenced code, because in prose it is often ordinary
  text, such as Apple's TestFlight. A name in angle brackets is a
  placeholder and is skipped, and so is a name the sources declare as a type,
  variable or case, such as the class `TestPatternWindowController`.
- `TestDocsRelativeLinksResolve`: the target of every relative link
  (`[text](path)`, `[label]: path`, `src=`, `href=`, `srcset=`) exists, with
  exact case, inside the repository and in the public snapshot. Anchors are
  not checked.
- `TestDocsImagesAreReferenced`: every file under `docs/images/` is linked
  from some document.

Exceptions: `scripts/guards/testdata/docs-path-prefixes.txt`,
`<prefix> | <reason>`. Only build output belongs there (`build/`, `.build/`,
`relay/dist/`), because it exists on one machine and not on another.

### b. The protocol reference matches the source (`protocol_reference_test.go`)

- `TestProtocolMessagesAreInReference`: every case of `enum
  ProtocolMessageType` has a row in the message table of `docs/reference.md`
  that starts with its type code (`` `0x01` ``) and names it in backticks; the
  table has no row for a case that does not exist.
- `TestMinimumProtocolVersionsAreInReference`: every
  `static let …MinimumProtocolVersion` under `Sources/` has a row in the
  version table with the same value, and every message with a numeric
  minimum version is named in the "Gates" cell of a constant with that value
  (`fileTransfer*` style prefixes count).
- `TestDocumentedProtocolVersionsMatchSource`: wherever a document writes a
  protocol constant followed by its value, such as
  `` `ProtocolConstants.protocolVersion` (11) ``, or says "current protocol
  version N", the number matches the source. `CHANGELOG.md` is skipped
  because it records earlier releases.

Exceptions: `scripts/guards/testdata/protocol-ungated-messages.txt`,
`<message> | <version> | <reason>`, for a gate without a named constant
(`relayConfiguration`, version 2).

### c. Every flag is documented (`cli_reference_test.go`)

- `TestKoalaMacFlagsAreInReference`: every `"--flag"` string literal in the
  Swift files under `Sources/` (the `koala-mac` subcommands in
  `Sources/KoalaMacCLI` and the `serve` options parsed in
  `Sources/KoalaMacKit/ServeArguments.swift`) appears in `docs/reference.md`.
- `TestRelayFlagsAreInReadmes`: every flag `relay/main.go` defines appears as
  `-name` in each `relay/README*.md`.

A flag counts only as a whole token: `--test-window` does not count for
`--test-window-min-width`. There is no allow list; a flag is documented or
removed.

### d. Tests use reserved addresses only (`test_hosts_test.go`)

`TestTestsUseOnlyReservedHosts` reads every file under `Tests/` and
`ios/Tests/` and `relay/*_test.go`. Allowed are loopback (`127.0.0.0/8`,
`::1`, `localhost` and names under `.localhost`), `0.0.0.0` and `::`, the
documentation ranges `192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24` and
`2001:db8::/32`, and `example.com`, `example.net`, `example.org` with their
subdomains.

It reads IPv4 and IPv6 literals, the host of a URL, `host=` query values,
strings given to a field or argument whose name contains `host`, `name:port`
strings and the strings of a `…Hosts` array. The patterns are narrow so that
version numbers, timestamps and identifiers are not read as addresses: an
IPv4 literal cannot touch a letter, digit or dot, and a host name needs a
domain (two labels or more). `TestHostClassifierSamples` covers the rules.

Exceptions: `scripts/guards/testdata/test-hosts.txt`,
`<test file> | <address, CIDR prefix or host name> | <reason>`. A prefix
covers every address in it, so the shared address space samples are one line
per file.

### e. String Catalogs (`strings_catalog_test.go`, `strings_lookup_test.go`)

The catalogs and the Swift files of each app target are read from the
`sources:` of the target in `project.yml`: `ios/Resources/Localizable.xcstrings`
serves `ios/StreamCore`, `ios/Interaction` and `ios/App`, and
`mac/App/Localizable.xcstrings` serves `mac/App`. The package products a
target depends on (`product:` under `dependencies:`) are read too:
`Sources/KoalaShared` for both apps and `Sources/KoalaMacKit` for the Mac app.
A catalog named `InfoPlist.xcstrings` (`ios/Resources/InfoPlist.xcstrings`)
localizes the target's Info.plist instead; its keys are Info.plist keys, so
the checks of Swift literals below do not use it.

- `TestStringCatalogsHaveEnglish`: every entry whose `shouldTranslate` is not
  false has an `en` value in state `translated` (every plural variation
  too), and no English value contains Chinese, Japanese or Korean. An
  English value without plural variations has the same format specifiers
  as its key, in any order and with or without positions (`%1$@`), so it
  takes the same arguments; `TestFormatSpecifierSamples` covers the
  comparison. This covers the InfoPlist catalogs too.
- `TestChineseUITextIsInStringCatalog`: a Chinese literal written as
  `Text("…")`, `Button("…"`, `Label("…"`, `String(localized: "…")` or
  `LocalizedStringKey("…")`, either as the whole first argument or as a
  branch of a ternary that is, or returned from a property or function of
  type `LocalizedStringResource`, is a key of its target's catalog. An
  interpolation `\(…)` matches any format specifier (`%@`, `%lld`, `%1$@`)
  in the key.
- `TestChineseTextOutsideCatalogOnlyGoesDown`: in each Swift file of an app
  target, the string literals with Chinese text that are not a key of the
  target's catalog are counted, whatever form they are written in. That text
  is shown in Chinese on every device. The count may only go down (see
  [Ratchet baselines](#ratchet-baselines)); what is left is log messages,
  text matched against Chinese that an older Mac produces, and details of
  relay errors that only the Mac's log shows.
- `TestPackageTextIsInAppCatalogs`: a literal in one of the forms above in a
  package product the target depends on is a key of the target's catalog. A
  package has no catalog of its own; `String(localized:)` and SwiftUI look
  the text up in the app's main bundle. `koala-mac` has no catalog, so there
  the lookup returns the Chinese key.
- `TestSourceLanguageValuesAreTheirKeys`: a value in a catalog's source
  language (zh-Hans) is the key itself, apart from positional arguments
  (`%1$@`) in order, so a device set to Simplified Chinese shows the text
  written in the code.
- `TestInfoPlistTextIsInInfoPlistCatalog`: every value with Chinese text
  under `info:` → `properties:` of a target in `project.yml` (a permission
  prompt such as `NSCameraUsageDescription`, a document type name) has an
  entry in the target's `InfoPlist.xcstrings`, keyed by the Info.plist key,
  or by the name itself for `CFBundleTypeName` and `UTTypeDescription`. Its
  zh-Hans value is exactly the text in `project.yml`, which XcodeGen writes
  into the Info.plist, and the catalog has no other entries.
  `TestInfoPropertySamples` covers the reading of `project.yml`.
- `TestCatalogKeysAreLookedUp`: text that is a catalog key still reaches the
  screen in Chinese when nothing looks it up. In each Swift file of an app
  target it counts two rules (see [Ratchet baselines](#ratchet-baselines)):
  - `catalog-key-not-looked-up`: a literal whose text is a key of the
    target's catalog but is not in a looked-up position, such as
    `showToast("已连接")` with a `String` parameter. Looked-up positions
    are the forms of `TestChineseUITextIsInStringCatalog`; the first
    argument of a SwiftUI view or modifier whose title is a
    `LocalizedStringKey` (`Toggle`, `Picker`, `Section`, `.navigationTitle`,
    `.accessibilityLabel` and the others in `swiftUITitleViews` and
    `swiftUITitleModifiers`); an argument to a parameter of type
    `LocalizedStringKey` or `LocalizedStringResource` of a function or
    initializer declared in the target; and the value of a constant or
    variable declared with one of those types. In each case the literal is
    the whole argument or a branch of a ternary that is.
  - `chinese-only-shared-text`: a call of a `KoalaShared` text that is
    Chinese on every device because the Mac's logs print it
    (`ConnectionErrorFormatter.format`, `formatUSBListenerError`,
    `formatAuthenticationRejection`, `userFacingMessage`, `macLogReason`,
    `chineseText`). The iPhone uses the lookups in
    `ios/StreamCore/SharedErrorText.swift` and
    `ios/StreamCore/ProtocolReasonText.swift`; the menu bar app uses
    `Sources/KoalaMacKit/MacAppLocalizedText.swift`.

  `TestLookedUpArgumentSamples` covers both rules. What they do not see: a
  `String` that does not start as a literal in the app, such as an error's
  `localizedDescription` passed to `Text(_:)` (finding it needs the type of
  every expression); a literal nested inside the interpolation of another
  literal; and a function in the target whose parameter is a `String` but
  that shares its name and label with one declared as
  `LocalizedStringResource`, because parameters are matched by name and
  label across the target.

Exceptions: `scripts/guards/testdata/strings-english-cjk.txt` and
`scripts/guards/testdata/strings-not-in-catalog.txt`,
`<file> | <key or literal> | <reason>`, with the reason the text stays
untranslated.

### f. Design system bypasses only go down (`design_system_test.go`)

`TestDesignSystemBypassesOnlyGoDown` counts, in each Swift file under
`ios/Interaction` other than `DesignSystem.swift`, the rules `font-system`
(`.font(.system(…))`), `color-rgb` (`Color(red: …)`, `UIColor(red: …)`)
and `corner-radius-number` (`cornerRadius:` or `cornerRadius =` followed by a
number). Comments and string contents do not count.

### g. `DispatchQueue.main.sync` only goes down (`main_sync_test.go`)

`TestMainQueueSyncCallsOnlyGoDown` counts the rule `main-sync` in each Swift
file under `Sources/`, `ios/` and `mac/`. A synchronous wait for the main
queue from a lock or a serial queue deadlocks; see Concurrency in
[docs/code-standards.md](../../docs/code-standards.md#concurrency).

### h. The iPhone app's privacy manifest matches its code (`privacy_manifest_test.go`)

App Store Connect refuses an upload whose code calls a "required reason" API
that `PrivacyInfo.xcprivacy` does not declare (ITMS-91053). For every target in
`project.yml` with `type: application` and `platform: iOS`, the guard reads
the Swift and C files of its `sources:` and of the package products it links
(`Sources/KoalaShared`), and the one `.xcprivacy` file among those sources
(`ios/App/PrivacyInfo.xcprivacy`).

- `TestPrivacyManifestMatchesCode`: every category the code uses is declared,
  every declared category is used, and every reason code is one Apple lists
  for its category; the guard prints Apple's reasons for a category so the
  right one can be picked. `NSPrivacyTracking` is false and
  `NSPrivacyTrackingDomains` and `NSPrivacyCollectedDataTypes` are empty,
  because Koala tracks nothing and collects no data (README, Privacy).
- `TestPrivacyAPIPatternSamples` and `TestPlistReaderSamples` cover the
  patterns and the property list reader.

The patterns in `privacyCategories` run on code with comments and strings
blanked out, and name the APIs of Apple's list as Swift reaches them
(`UserDefaults`, `systemUptime`, `.creationDateKey`, `attributesOfItem(`,
`.volumeAvailableCapacityKey`, `activeInputModes`, `stat(` and so on). A use
they miss shows up as a declared category without a use: add the missing
form to the patterns rather than removing the declaration. Whether a reason
fits the use is left to review. There is no allow list.

### i. The website keeps its promises (`website_test.go`)

The privacy policy says that the website loads nothing from other sites and
runs no script; the site is hosted in mainland China, where third-party hosts
may not load at all. `website/README.md` lists the rules for the pages.

- `TestWebsiteLoadsNothingFromOtherSites`: no page under `website/` has a
  `<script>`, `<style>`, `style=` attribute, `on…=` handler, embedded frame,
  object, video, audio, form, `<base>` or `<meta http-equiv="refresh">`, and
  no `src`, `srcset` or `<link href>` points to another site. The stylesheet
  has no `@import` and no external `url(`. An `<a href>` may leave the site
  only for an address listed in
  `scripts/guards/testdata/website-external-links.txt`
  (`<address> | <reason>`; an address ending in `/` also allows everything
  below it). `{{KOALA_…}}` values filled in by `website/build.sh` are
  accepted, because the script validates them.
- `TestWebsiteLinksResolve`: every link inside the site resolves, with exact
  case, to a file under `website/` (a directory to its `index.html`), and a
  `#fragment` names an `id` on the target page.
- `TestWebsitePagesHaveLanguageAndCounterpart`: pages at the top of
  `website/` have `lang="zh-Hans"` and pages under `website/en/` have
  `lang="en"`; every page has a `<title>` and a viewport, exists in the
  other language, and links to it with `hreflang`.
- `TestWebsiteImagesHaveAltText`: every `<img>` has `alt`; an empty `alt`
  needs `aria-hidden="true"`.
- `TestWebsiteTextContrast`: the text colors in `website/assets/site.css`
  reach 4.5:1 against the backgrounds they are drawn on, in the light and in
  the dark palette, and every `color` and `background` rule uses one of the
  checked custom properties.
- `TestWebsiteDiagramsMatchDocs`: the `architecture*.svg` copies in
  `website/assets/` are identical to `docs/images/`.

Tags are read with a small lexer that understands quoted attribute values
and also reads the commented-out templates that `website/build.sh` turns on.
`TestWebsiteLexerSamples` covers it.

### j. The App Store text fits and names no Apple product (`appstore_test.go`)

`appstore/README.md` describes the files.

- `TestAppStoreMetadataFitsTheFields`: `appstore/metadata/zh-Hans/` and
  `appstore/metadata/en-US/` exist, every locale holds the nine fastlane
  `deliver` files and nothing else, each value ends with one newline, and the
  name and subtitle (30), promotional text (170), description and release
  notes (4000) fit the App Store Connect limits in characters.
- `TestAppStoreKeywordsAreWellFormed`: keywords are at most 100 UTF-8 bytes,
  separated by ASCII commas without spaces, with no empty or repeated entry.
- `TestAppStoreNamesAvoidAppleTrademarks`: the name, subtitle and keywords
  contain no Apple product or service name (Mac, macOS, iPhone, iPad, iOS,
  Apple, AirPlay, iCloud, Siri and others, as whole words), and the name
  contains "Koala".
- `TestAppStoreURLsPointAtTheWebsite`: the privacy, support and marketing
  addresses are `https://koala.example.com/` followed by the page in the
  locale's language, and that page exists under `website/`. The real host
  name is filled in when the text is uploaded and never written here.
- `TestAppStoreReviewNotesFitTheField`: the notes between the markers in
  `appstore/review-notes.md` fit the 4000 characters of the App Review
  notes field, and the file holds no email address.

`TestAppStoreCheckSamples` covers the trademark matcher and the keyword
rules.

### k. Result messages carry a reason (`result_reason_test.go`)

From protocol 9 the Mac sends a `ProtocolReason` with each of eight result
messages, and the phone shows the reason in its own language; the text field
of the payload only carries the reason's Chinese text for older phones.
`TestResultMessagesCarryAReason` counts the rule `result-text-without-reason`
in each Swift file under `Sources/`: a construction of
`AuthenticationResultPayload`, `MoveWindowResponsePayload`,
`ActivateApplicationResponsePayload`, `ClipboardPasteResultPayload`,
`UnlockMacResponsePayload`, `DisplaySourceSelectionResultPayload`,
`FileTransferResultPayload` or `FileTransferListResultPayload` (also as
`.init(…)` written directly inside its message case, such as
`.fileTransferResult(.init(…))`) that passes `message:`, `failureReason:` or
`unavailableReason:` and no `reason:`. A literal without Chinese or
interpolation (`"OK"`, `""`) is not a reason and is allowed, and the body of
a `func decode` is skipped. `TestResultTextWithoutReasonSamples` covers the
rule. It does not see a payload built with `.init(…)` whose type comes from
the context (`return .init(…)`), or a text field assigned after
construction; neither exists under `Sources/` today.

### Ratchet baselines

e, f, g and h compare their counts with
`scripts/guards/testdata/strings-outside-catalog.txt`,
`scripts/guards/testdata/strings-not-looked-up.txt`,
`scripts/guards/testdata/design-bypass.txt`,
`scripts/guards/testdata/main-sync.txt` and
`scripts/guards/testdata/result-reasons.txt`, one `<file> <rule> <count>`
per line, without line numbers so that moving code does not touch them.

- A count above the baseline fails with the lines found. Use the String
  Catalog, the design system, an asynchronous hop or a `ProtocolReason`
  instead. If an occurrence cannot be avoided,
  raise the count in the same change and say why in the pull request.
- A count below the baseline fails too: lower the count, or delete the line
  at zero, in the same change, so the baseline never allows more than there
  is.

## Adding a guard

Put it in a new `*_test.go` file in this directory, read what it checks from
the repository through the helpers in `helpers_test.go` (`repoRoot`,
`walkRepoFiles`, `lexSwift`, `loadAllowList`, `checkRatchet`), include a
sample test for its patterns, break the guarded thing once by hand to see the
failure, and describe the guard in this file.
