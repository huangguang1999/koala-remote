## What changed

Describe the behavior before and after this change.

## Why

Link the issue or explain the problem this solves.

## Testing

- [ ] `swift test`
- [ ] `make build-ios` (unsigned iOS build)
- [ ] `make test-ios` (if iOS code changed)
- [ ] `make test-relay` (if `relay/` changed)
- [ ] `make test-scripts` and `make leak-scan` (if `scripts/` changed or files were added)

Commands run, the commit they ran on, and results:

Which test fails without this change:

Checks not run (and why):

Connection paths tested: USB / LAN / relay / not applicable

Real device: model and OS version, or not tested

## Checklist

- [ ] The change is focused on one problem.
- [ ] Protocol changes update the Mac and iOS sides together, raise `ProtocolConstants.protocolVersion` if the wire format changed, and keep older peers working.
- [ ] No pairing string or key, unlock password, relay token, or full relay room identifier appears in logs, diagnostics, tests, or this description.
- [ ] iOS user interface code uses `ios/Interaction/DesignSystem.swift`.
- [ ] New or changed tests do not require a physical iPhone, a USB cable, or an external network.
- [ ] Changed subsystem behavior is updated under `docs/subsystems/`, and a change users can see has an entry in `CHANGELOG.md`.

Does this change repeat a lesson in `LESSONS.md`? If so, which one:

## For maintainers

- [ ] Before building or running this pull request, I read the diff against "For maintainers: look for harm first" in `CONTRIBUTING.md`.
