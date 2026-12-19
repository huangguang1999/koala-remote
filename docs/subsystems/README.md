# Subsystem notes

These pages describe how each part of Koala is put together: what it is
responsible for, the main types and files, how data flows through it, and
which tests cover it. They are shorter and more code-oriented than
[DESIGN.md](../../DESIGN.md), which explains the design decisions in
Chinese.

- [Protocol and pairing](protocol-and-pairing.md): the shared binary
  protocol, pairing, authentication, TLS-PSK, and the protocol 8 `keyHint`.
- [Mac server](mac-server.md): capture and encoding, virtual displays,
  window management, input injection, and the server core.
- [iOS client](ios-client.md): session management, decoding and rendering,
  and the interaction layer.
- [USB](usb.md): the usbmuxd tunnel, the phone listener, and selecting the
  right Mac among several.
- [Relay](relay.md): the relay protocol on both clients and the Go relay
  server with its deployment notes.

## Maintain a page

Update the page that owns a subsystem in the same pull request when a change
alters its responsibilities, a file or type the page names, a state
transition, a connection path, compatibility with older peers, or failure
behavior. A refactor that keeps all of these does not need new prose, but a
moved, split or renamed file or symbol is updated in the same commit.

Keep each fact on one page and link to it from other pages. Name source
files and symbols rather than copying implementation details that change
often. Describe current behavior only; a proposal belongs in its issue or
pull request.

Write every path from the repository root, for example
`ios/StreamCore/KoalaSessionClient.swift` with the `ios/` prefix spelled
out, so the path can be checked as written. A bare file name with no
directory is allowed only in a table or section whose heading names the
directory.

## Describe a change in a pull request

For each subsystem the change affects, describe the trigger (what the user
does, or what state the session, server or relay is in) and the observable
behavior before and after the change. Include changes to interfaces, stored
state, compatibility and failure behavior when there are any, and link the
page, the code and the test that shows the new behavior. Say which
connection paths were tested: USB, LAN, relay, or not applicable. When a
refactor keeps the documented behavior, say so.

For example, a change to reconnecting after a network change names the path
it was on (LAN falling back to relay), the session state that triggers it,
what the user saw before and after, and the test that drives the transition.

This description is the author's account; the reviewer checks it against
the diff and the code around it.

## Review a change

1. Identify the subsystem and the path that actually runs: which connection
   path (USB, LAN, relay), which Mac entry point (`koala-mac serve` or the
   menu bar app), and which protocol versions are involved.
2. Compare the claimed before and after behavior with the code at the base
   and at the head. Follow callers and state changes beyond the changed
   lines.
3. Check that every path and symbol named on the changed pages still exists.
   `make guards` fails on a path written from the repository root, a test
   name or a relative link that does not exist (`scripts/guards/README.md`).
   For a quick look at one set of pages, this command prints each path in
   backticks that does not exist; replace `docs/subsystems` with the
   documents the change touches:

   ```bash
   rg -oN --no-filename '`[A-Za-z0-9_.+-]+(/[A-Za-z0-9_.+-]+)+/?`' docs/subsystems \
     | tr -d '`' | sort -u | while read -r p; do [ -e "$p" ] || echo "missing $p"; done
   ```

   For a symbol, search for its definition, for example
   `rg -n '(func|class|struct|enum|case|let|var) loadState\b' Sources ios mac`.
4. Check that the cited tests exercise the claimed behavior, and that checks
   which were not run are listed as not run.

A documentation change alone does not prove the implementation; a behavior
change still needs tests.
