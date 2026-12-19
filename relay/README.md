# koala-relay

[简体中文](README.zh-CN.md)

`koala-relay` is the WebSocket relay Koala uses when the iPhone and the Mac
are not on the same network. Both ends connect out to the relay, and the
relay copies bytes between them; the phone does not need a VPN.

Koala has no built-in public relay. Each Mac uses a relay that its owner
deploys. The relay only sees the encrypted stream between the Mac and the
phone; see [Security and privacy](#security-and-privacy).

Every flag, endpoint and code is also listed in
[docs/reference.md](../docs/reference.md#koala-relay).

## Get the binary

`koala-relay` is a static binary built without cgo. It needs no other files
to run.

### Build from source

With the Go version from `relay/go.mod` installed, run the build script from
the `relay/` directory. It builds `linux/amd64`, `linux/arm64` and
`darwin/arm64` binaries named `koala-relay-<goos>-<goarch>`:

```bash
cd relay
./build.sh ./dist
```

`make build-relay` from the repository root does the same and writes to
`relay/dist/`. The script sets the version that `-version` prints from the
`VERSION` environment variable, or from `git describe` when `VERSION` is not
set.

To build a single target, for example a Linux x86-64 server:

```bash
cd relay
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags "-s -w" -o koala-relay .
```

A binary built this way reports `dev` for `-version`.

Copy the binary for your server's architecture to `/usr/local/bin/koala-relay`:

```bash
sudo install -m 0755 koala-relay-linux-amd64 /usr/local/bin/koala-relay
```

### Download a release

This option is available once the first relay release is published.

Relay releases are tagged `relay-v<version>`. Each release carries the three
binaries (`koala-relay-linux-amd64`, `koala-relay-linux-arm64`,
`koala-relay-darwin-arm64`) and a `SHA256SUMS` file. Download the binary you
need together with `SHA256SUMS`, from the release page or with the GitHub
CLI, then check it:

```bash
gh release download relay-v<version> --repo <owner>/<repo> \
  --pattern koala-relay-linux-amd64 --pattern SHA256SUMS
shasum -a 256 -c SHA256SUMS --ignore-missing
```

`--ignore-missing` checks only the files you downloaded; the line for your
binary must say `OK`. On Linux without `shasum`, `sha256sum -c SHA256SUMS
--ignore-missing` does the same.

If the release has GitHub build attestations, you can also check that the
file was built by the repository's release workflow:

```bash
gh attestation verify koala-relay-linux-amd64 --repo <owner>/<repo>
```

Then install it as in the previous section, and check the version:

```bash
koala-relay -version
```

## Tokens and file permissions

The relay reads the bearer tokens it accepts from a token file: one token per
line; empty lines and lines starting with `#` are ignored. Give each Mac its
own line so that you can hand out and revoke tokens separately.

1. Create a system user and a configuration folder:

   ```bash
   sudo useradd --system --no-create-home --shell /usr/sbin/nologin koala-relay
   sudo mkdir -p /etc/koala-relay
   ```

2. Generate a 256-bit random token with `openssl rand -hex 32`, append it to
   the token file, and restrict the permissions:

   ```bash
   sudo sh -c 'umask 077 && openssl rand -hex 32 >> /etc/koala-relay/tokens'
   sudo chown root:koala-relay /etc/koala-relay
   sudo chmod 0750 /etc/koala-relay
   sudo chown koala-relay:koala-relay /etc/koala-relay/tokens
   sudo chmod 0600 /etc/koala-relay/tokens
   ```

3. After adding or revoking a token, send `SIGHUP` to the process (or run
   `sudo systemctl reload koala-relay`). The relay re-reads the token file
   without a restart and without dropping open connections.

> Without `-token-file` the relay logs a warning at startup and accepts
> connections without a token. Use that only for testing on a network you
> trust. A token file with no tokens makes the relay reject every client with
> HTTP `401`.

## systemd service

`relay/systemd/koala-relay.service` is a hardened unit file: a dedicated user,
`Environment=GOMEMLIMIT=48MiB`, `MemoryMax=64M`, `NoNewPrivileges=yes` and
`ProtectSystem=strict`, among others.

`MemoryMax=64M` is a hard memory limit enforced by the Linux control group.
By default the Go runtime lets the heap double before it collects garbage.
With `GOMEMLIMIT=48MiB` it collects more often as memory approaches 48 MiB,
so the process is less likely to hit the 64 MiB limit and be killed by the
kernel's out-of-memory killer.

```ini
[Unit]
Description=Koala WebSocket Relay Service (koala-relay)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=koala-relay
Group=koala-relay
ExecStart=/usr/local/bin/koala-relay \
  --listen 127.0.0.1:18700 \
  --path-prefix /koala-relay \
  --token-file /etc/koala-relay/tokens \
  --stats-interval 1h
ExecReload=/bin/kill -HUP $MAINPID
Restart=always
RestartSec=3

Environment=GOMEMLIMIT=48MiB
MemoryMax=64M
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ReadOnlyPaths=/etc/koala-relay
LockPersonality=yes
RestrictSUIDSGID=yes

StandardOutput=journal
StandardError=journal
SyslogIdentifier=koala-relay

[Install]
WantedBy=multi-user.target
```

Install and start the service:

```bash
sudo cp systemd/koala-relay.service /etc/systemd/system/koala-relay.service
sudo systemctl daemon-reload
sudo systemctl enable --now koala-relay
sudo systemctl status koala-relay
```

Check the health endpoint on the server. It needs no token and returns HTTP
`200` with the body `ok`:

```bash
curl -i http://127.0.0.1:18700/koala-relay/healthz
```

## Reverse proxy

By default `koala-relay` listens on `127.0.0.1:18700` only, so it can sit
behind the reverse proxy that already terminates TLS on port 443, and no
extra firewall port is needed. The proxy must keep the `/koala-relay` path
prefix: the relay matches the full path.

### Caddy

Use `handle`, not `handle_path`, so that the prefix is kept, and turn on
streaming in `reverse_proxy`:

```caddyfile
relay.example.com {
    handle /koala-relay* {
        reverse_proxy 127.0.0.1:18700 {
            flush_interval -1
            stream_timeout 24h
            stream_close_delay 5m
        }
    }
}
```

- `flush_interval -1` turns off response buffering, so each frame is passed
  on at once and backpressure reaches both ends.
- `stream_timeout 24h` lets a stream stay open for up to 24 hours.
- `stream_close_delay 5m` keeps existing streams open for up to 5 minutes
  during a configuration reload. **Without it, every `caddy reload` closes
  all relay sessions and standby connections at once.**

### Nginx

Keep the `/koala-relay` prefix (no extra slash at the end of `proxy_pass`),
pass the WebSocket `Upgrade` headers, turn off proxy buffering, and set
`proxy_read_timeout` to at least `120s`. The relay sends a WebSocket ping
every 20 seconds and closes a connection after 60 seconds without any
incoming frame or pong.

```nginx
server {
    listen 443 ssl http2;
    server_name relay.example.com;

    ssl_certificate     /etc/ssl/relay.example.com/fullchain.pem;
    ssl_certificate_key /etc/ssl/relay.example.com/privkey.pem;

    location /koala-relay/ {
        proxy_pass http://127.0.0.1:18700;
        proxy_http_version 1.1;

        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $remote_addr;

        proxy_buffering off;
        proxy_read_timeout 120s;
        proxy_send_timeout 120s;
    }
}
```

> Set `X-Forwarded-For` to `$remote_addr`, not `$proxy_add_x_forwarded_for`.
> The latter keeps any `X-Forwarded-For` header the client sent and appends
> to it. The relay logs the first address in that header, so a client could
> otherwise choose the address that appears in your logs.

### Without a reverse proxy

The relay can terminate TLS itself. TLS 1.2 is the minimum version:

```bash
koala-relay -listen 0.0.0.0:18700 \
  -tls-cert /path/to/fullchain.pem -tls-key /path/to/privkey.pem \
  -token-file /etc/koala-relay/tokens
```

## Flags and codes

### Flags

Go's flag parser accepts `-name` and `--name` alike; the unit file above uses
the double-dash form.

| Flag | Default | Meaning |
| --- | --- | --- |
| `-listen` | `127.0.0.1:18700` | Listen address. |
| `-path-prefix` | `/koala-relay` | URL prefix. The relay serves `<prefix>/v1/mac`, `<prefix>/v1/phone` and `<prefix>/healthz`. |
| `-token-file` | none | Token file, one token per line, re-read on `SIGHUP`. |
| `-tls-cert` | none | TLS certificate, for terminating TLS in the relay. Give it together with `-tls-key`. |
| `-tls-key` | none | TLS private key. |
| `-stats-interval` | `1h` | Interval of the traffic summary log line. |
| `-pair-timeout` | `10s` | How long a phone waits for a standby Mac before close code `4404`. |
| `-write-timeout` | `30s` | How long one forwarded or control frame write may block before close code `4413`. |
| `-max-message-bytes` | `1048576` (1 MiB) | Largest WebSocket message; larger ones cause close code `4413`. |
| `-max-backlog-bytes` | `8388608` (8 MiB) | Largest number of bytes waiting to be written in one direction; more causes close code `4413`. |
| `-version` | | Print the build version and exit. |

### Exit codes

| Code | When |
| --- | --- |
| `0` | `-version` or `-h`; or a clean shutdown after `SIGINT` or `SIGTERM`. |
| `1` | The token file cannot be read, or the listener fails (for example, the port is in use). |
| `2` | A flag cannot be parsed, or the configuration is invalid: only one of `-tls-cert` and `-tls-key`, or a timeout or size that is not positive. |

### HTTP status codes

| Status | When |
| --- | --- |
| `401` | `Authorization: Bearer <token>` is missing or wrong. The handshake is refused. |
| `400` | `room` is missing or is not 64 lowercase hexadecimal digits. The handshake is refused. |
| `405` | The method is not `GET` (or `HEAD` for `/healthz`). |
| `404` | The path is not one of the three endpoints. |

### WebSocket close codes

The `close_reason` column is the value in the relay's connection log.

| Code | `close_reason` | When |
| --- | --- | --- |
| `1008` | `data_before_paired` | The client sent binary data before it received `paired`; the relay closes that connection. |
| `4404` | `pair_timeout` | A phone connected, and no standby Mac was available within `-pair-timeout`. |
| `4413` | `message_too_large`, `write_timeout`, `backlog_exceeded` | A message exceeded `-max-message-bytes`, a write blocked longer than `-write-timeout`, or one direction exceeded `-max-backlog-bytes`. Once paired, both sides are closed. |
| `4429` | `standby_replaced` | A Mac connected while the room already had 2 standby Mac connections; the relay closes the oldest and keeps the newest 2. |
| `4429` | `room_limit_exceeded` | The room already has 2 pairs (active pairs plus phones waiting for a Mac); the new phone is refused. |
| `1000` | `peer_closed` | The other side of the pair went away, and the relay closed this side. |
| client's code | `client_closed` | The client closed the connection. The log records the code the client sent, or `1006` when the TCP connection just ended. |
| `1001` | `keepalive_timeout`, `server_shutdown` | No incoming frame or pong for 60 seconds, or the relay is stopping. |
| `1006` | `io_error` | The connection failed. Logged only; no close frame is sent. |

## Configure the Mac

The Mac reads the relay URL (including the path prefix) and the token from a
JSON file. The menu bar app reads `~/.config/koala/relay.json` and writes it
with mode `0600` when you enter the relay in its setup window. For the
command-line server, create the file yourself:

```json
{
  "url": "wss://relay.example.com/koala-relay",
  "token": "<the 64 hexadecimal digits from openssl rand -hex 32>"
}
```

```bash
chmod 0600 ~/.config/koala/relay.json
koala-mac serve --relay-config ~/.config/koala/relay.json
```

The URL must use `wss://`; plain `ws://` is accepted only for `127.0.0.1`,
`::1` and `localhost`. The token lives in a file rather than on the command
line so that other processes on the Mac cannot read it from `ps`.

A phone that scans a new pairing string gets the relay settings from it. A
phone that was paired before gets them from the Mac the next time it
authenticates over USB or the local network.

## Logs and traffic statistics

`koala-relay` writes one JSON object per line to stdout:

- **Connection lines (`"type": "connection"`)**, one per closed connection:
  the first 8 characters of the room (`room`), the role (`role`), the remote
  address (`remote_ip`), start and end time, bytes forwarded in each
  direction (`bytes_in`, `bytes_out`), and the close code and reason.
  `remote_ip` is taken from the first address in `X-Forwarded-For` only when
  the direct connection comes from `127.0.0.1`.
- **Summary lines (`"type": "stats"`)**, one per `-stats-interval` (hourly
  by default): pairs made in the interval (`paired_count`), bytes in each
  direction (`mac_to_phone_bytes`, `phone_to_mac_bytes`, `total_bytes`), and
  running totals.

Follow the service log:

```bash
sudo journalctl -u koala-relay -f
```

Show only the summary lines (needs `jq`):

```bash
sudo journalctl -u koala-relay -o cat | jq -c 'select(.type == "stats")'
```

## Bandwidth

Almost all relay traffic is video from the Mac to the phone:

- While the screen changes, the Mac encodes at a target bitrate that depends
  on the quality preset and the display's pixel count. For a 1052 × 2136
  pixel display the targets are 8 Mbps (`automatic`), 16 Mbps (`crispText`)
  and 2.5 Mbps (`dataSaver`); larger displays scale up, smaller ones scale
  down to no less than 60 %.
- When the screen stops changing, the Mac sends one sharper still frame at
  a higher bitrate.
- While nothing on the screen changes, the Mac sends no video frames.
- On a congested network the target drops, down to 0.8 Mbps.

(`ScreenCaptureAndEncoder.targetParameters` and `AdaptiveStreamRateController`
in `Sources/KoalaMacKit/`.)

As a rule of thumb, 1 Mbps sustained for an hour is about 0.45 GB. Reading
and typing use far less than scrolling continuously. The `stats` log lines
show what you actually use.

The relay forwards one message at a time and reads the next only after the
previous one is written, so when the phone's network slows down, the Mac
side slows down too instead of old frames piling up in the relay.

## Security and privacy

1. **The relay cannot read the session.** The Mac and the phone run TLS 1.2
   with a pre-shared key derived from the pairing key, end to end, inside the
   relay connection. The relay only copies the encrypted bytes. It cannot see
   the screen, the clipboard or the input, and it cannot work out the pairing
   key from the 64-digit room identifier.
2. **No secrets in the relay log.** The relay never logs bearer tokens, full
   room identifiers or forwarded payloads.
3. **What the token is for.** Someone without the pairing key cannot decrypt
   or join your session even if they reach your relay. The token stops
   strangers from using your server's bandwidth. Use a long random token and
   keep the token file at mode `0600`.

See [SECURITY.md](../SECURITY.md) for the full threat model.
