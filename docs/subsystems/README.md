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
