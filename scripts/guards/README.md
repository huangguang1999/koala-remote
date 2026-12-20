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
`relay/README*.md` and this file.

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
  `` `ProtocolConstants.protocolVersion` (9) ``, or says "current protocol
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

### e. String Catalogs (`strings_catalog_test.go`)

The catalogs and the Swift files of each app target are read from the
`sources:` of the target in `project.yml`: `ios/Resources/Localizable.xcstrings`
serves `ios/StreamCore`, `ios/Interaction` and `ios/App`, and
`mac/App/Localizable.xcstrings` serves `mac/App`. The package products a
target depends on (`product:` under `dependencies:`) are read too:
`Sources/KoalaShared` for both apps and `Sources/KoalaMacKit` for the Mac app.

- `TestStringCatalogsHaveEnglish`: every entry whose `shouldTranslate` is not
  false has an `en` value in state `translated` (every plural variation
  too), and no English value contains Chinese, Japanese or Korean.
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
  text matched against Chinese that KoalaShared or the Mac produces, and
  details of KoalaShared errors.
- `TestPackageTextIsInAppCatalogs`: a literal in one of the forms above in a
  package product the target depends on is a key of the target's catalog. A
  package has no catalog of its own; `String(localized:)` and SwiftUI look
  the text up in the app's main bundle. `koala-mac` has no catalog, so there
  the lookup returns the Chinese key.
- `TestSourceLanguageValuesAreTheirKeys`: a value in a catalog's source
  language (zh-Hans) is the key itself, apart from positional arguments
  (`%1$@`) in order, so a device set to Simplified Chinese shows the text
  written in the code.

A literal whose text is a catalog key but that is used as a plain `String`
(`showToast("已连接")` with a `String` parameter) is not looked up, and no
guard sees it. Text the interface shows therefore goes through
`String(localized:)` or a property of type `LocalizedStringResource`: the
segment titles (`localizedTitle`, returned from the `title` closure of
`KoalaSegmentedControl` in `ios/Interaction/DesignSystem.swift`) and the
status line under the home title (`headerStatusText` in
`ios/Interaction/ConnectionHomeView.swift`) are both
`LocalizedStringResource`.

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

### Ratchet baselines

e, f and g compare their counts with
`scripts/guards/testdata/strings-outside-catalog.txt`,
`scripts/guards/testdata/design-bypass.txt` and
`scripts/guards/testdata/main-sync.txt`, one `<file> <rule> <count>` per
line, without line numbers so that moving code does not touch them.

- A count above the baseline fails with the lines found. Use the String
  Catalog, the design system or an asynchronous hop instead. If an occurrence cannot be avoided,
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
