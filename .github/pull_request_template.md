## What changed

Describe the behavior before and after this change.

## Why

Link the issue or explain the problem this solves.

## Testing

- [ ] `swift test`
- [ ] `make build-ios` (unsigned iOS build)
- [ ] `make test-ios` (if iOS code changed)
- [ ] `make test-relay` (if `relay/` changed)

Commands run and results:

Which test fails without this change:

## Checklist

- [ ] The change is focused on one problem.
- [ ] Protocol changes update the Mac and iOS sides together, raise `ProtocolConstants.protocolVersion` if the wire format changed, and keep older peers working.
- [ ] No pairing string or key, unlock password, relay token, or full relay room identifier appears in logs, diagnostics, tests, or this description.
- [ ] iOS user interface code uses `ios/Interaction/DesignSystem.swift`.
- [ ] New or changed tests do not require a physical iPhone, a USB cable, or an external network.
