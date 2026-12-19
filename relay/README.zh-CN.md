# koala-relay 自部署指南

[English](README.md)

`koala-relay` 是 Koala 的跨网 WebSocket 中继。iPhone 与 Mac 不在同一网络时，两端都主动连到中继，由中继在两者之间转发字节，手机不需要开启 VPN。

Koala 不内置任何公共中继。每台 Mac 使用其主人自己部署的中继。中继只能看到 Mac 与手机之间的加密数据流，见[安全与隐私](#安全与隐私)。

全部参数、接口和状态码也列在 [docs/reference.md](../docs/reference.md#koala-relay)（英文）。

## 获取二进制

`koala-relay` 是不依赖 cgo 的静态二进制文件，运行时不需要其他文件。

### 从源码编译

装好 `relay/go.mod` 指定的 Go 版本后，在 `relay/` 目录运行构建脚本。脚本会生成 `linux/amd64`、`linux/arm64`、`darwin/arm64` 三个平台的二进制，文件名为 `koala-relay-<goos>-<goarch>`：

```bash
cd relay
./build.sh ./dist
```

在仓库根目录运行 `make build-relay` 效果相同，产物写到 `relay/dist/`。脚本用环境变量 `VERSION` 设置 `-version` 打印的版本号；没有设置 `VERSION` 时取 `git describe` 的结果。

只编译一个平台，例如 Linux x86-64 服务器：

```bash
cd relay
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags "-s -w" -o koala-relay .
```

这样编译出的二进制，`-version` 输出 `dev`。

把对应服务器架构的二进制安装到 `/usr/local/bin/koala-relay`：

```bash
sudo install -m 0755 koala-relay-linux-amd64 /usr/local/bin/koala-relay
```

### 下载发布版并校验

第一个中继发布版发布之后，才能使用这种方式。

中继发布版的 tag（git 标签）格式为 `relay-v<版本号>`。每个发布版包含三个二进制（`koala-relay-linux-amd64`、`koala-relay-linux-arm64`、`koala-relay-darwin-arm64`）和一个 `SHA256SUMS` 文件。从发布页面或用 GitHub CLI 下载需要的二进制和 `SHA256SUMS`，然后校验：

```bash
gh release download relay-v<version> --repo <owner>/<repo> \
  --pattern koala-relay-linux-amd64 --pattern SHA256SUMS
shasum -a 256 -c SHA256SUMS --ignore-missing
```

`--ignore-missing` 只校验已经下载的文件；你下载的那个二进制对应的行必须显示 `OK`。Linux 上没有 `shasum` 时，`sha256sum -c SHA256SUMS --ignore-missing` 效果相同。

如果发布版带有 GitHub 构建证明（build attestation），还可以确认文件是由仓库的发布工作流构建的：

```bash
gh attestation verify koala-relay-linux-amd64 --repo <owner>/<repo>
```

之后按上一节的方法安装，并检查版本号：

```bash
koala-relay -version
```

## 访问令牌与文件权限

中继从令牌文件读取允许接入的 Bearer 令牌：每行一个令牌，空行和以 `#` 开头的行会被忽略。建议每台 Mac 单独用一行令牌，方便分别发放和吊销。

1. 创建专用系统用户和配置目录：

   ```bash
   sudo useradd --system --no-create-home --shell /usr/sbin/nologin koala-relay
   sudo mkdir -p /etc/koala-relay
   ```

2. 用 `openssl rand -hex 32` 生成 256 位随机令牌，追加到令牌文件，并收紧权限：

   ```bash
   sudo sh -c 'umask 077 && openssl rand -hex 32 >> /etc/koala-relay/tokens'
   sudo chown root:koala-relay /etc/koala-relay
   sudo chmod 0750 /etc/koala-relay
   sudo chown koala-relay:koala-relay /etc/koala-relay/tokens
   sudo chmod 0600 /etc/koala-relay/tokens
   ```

3. 新增或吊销令牌后，向进程发送 `SIGHUP`（或运行 `sudo systemctl reload koala-relay`）。中继会重新读取令牌文件，不需要重启，也不会断开已有连接。

> 没有配置 `-token-file` 时，中继启动时会记录一条警告，并接受不带令牌的连接。这种模式只适合在可信网络里测试。令牌文件里一个令牌都没有时，中继会用 HTTP `401` 拒绝所有客户端。

## systemd 服务

`relay/systemd/koala-relay.service` 是加固过的单元文件模板，包括专用用户、`Environment=GOMEMLIMIT=48MiB`、`MemoryMax=64M`、`NoNewPrivileges=yes`、`ProtectSystem=strict` 等设置。

`MemoryMax=64M` 是 Linux 控制组（cgroup）强制执行的内存硬上限。Go 运行时默认等堆内存翻倍才做垃圾回收；设置 `GOMEMLIMIT=48MiB` 后，内存接近 48 MiB 时回收会更频繁，进程就不容易碰到 64 MiB 上限而被内核的内存耗尽终止机制（OOM killer）杀掉。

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

安装并启动服务：

```bash
sudo cp systemd/koala-relay.service /etc/systemd/system/koala-relay.service
sudo systemctl daemon-reload
sudo systemctl enable --now koala-relay
sudo systemctl status koala-relay
```

在服务器上检查健康检查接口。它不需要令牌，返回 HTTP `200` 和正文 `ok`：

```bash
curl -i http://127.0.0.1:18700/koala-relay/healthz
```

## 反向代理

`koala-relay` 默认只监听 `127.0.0.1:18700`，可以放在服务器上已有的、在 443 端口终止 TLS 的反向代理后面，不需要额外开放防火墙端口。反向代理必须保留 `/koala-relay` 路径前缀，因为中继按完整路径匹配。

### Caddy

使用 `handle`，不要用 `handle_path`，这样才会保留前缀；并在 `reverse_proxy` 中开启流式转发：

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

- `flush_interval -1`：关闭响应缓冲，每一帧立即转发，反压（backpressure）能传到两端。
- `stream_timeout 24h`：一条流最长保持 24 小时。
- `stream_close_delay 5m`：配置重载时，已有的流最多再保留 5 分钟。**没有这一项时，每次 `caddy reload` 都会立即断开所有中继会话和待命连接。**

### Nginx

保留 `/koala-relay` 前缀（`proxy_pass` 末尾不要多加斜杠），透传 WebSocket 的 `Upgrade` 请求头，关闭代理缓冲，并把 `proxy_read_timeout` 设为至少 `120s`。中继每 20 秒发一次 WebSocket ping，60 秒内没有收到任何入站帧或 pong 就关闭连接。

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

> `X-Forwarded-For` 请设为 `$remote_addr`，不要用 `$proxy_add_x_forwarded_for`。后者会保留客户端自带的 `X-Forwarded-For` 请求头并在末尾追加；中继记录的是这个请求头里的第一个地址，不覆盖的话，客户端就能决定日志里出现的来源地址。

### 不使用反向代理

中继也可以自己终止 TLS，最低版本为 TLS 1.2：

```bash
koala-relay -listen 0.0.0.0:18700 \
  -tls-cert /path/to/fullchain.pem -tls-key /path/to/privkey.pem \
  -token-file /etc/koala-relay/tokens
```

## 参数与状态码

### 命令行参数

Go 的参数解析同时接受 `-name` 和 `--name` 两种写法；上面的单元文件用的是双横线写法。

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `-listen` | `127.0.0.1:18700` | 监听地址。 |
| `-path-prefix` | `/koala-relay` | URL 前缀。中继提供 `<前缀>/v1/mac`、`<前缀>/v1/phone` 和 `<前缀>/healthz` 三个接口。 |
| `-token-file` | 空 | 令牌文件，每行一个令牌，收到 `SIGHUP` 时重新读取。 |
| `-tls-cert` | 空 | TLS 证书，由中继自己终止 TLS 时使用，必须和 `-tls-key` 一起提供。 |
| `-tls-key` | 空 | TLS 私钥。 |
| `-stats-interval` | `1h` | 流量汇总日志的输出间隔。 |
| `-pair-timeout` | `10s` | 手机等待 Mac 待命连接的最长时间，超时关闭码为 `4404`。 |
| `-write-timeout` | `30s` | 单次转发帧或控制帧写操作的最长阻塞时间，超时关闭码为 `4413`。 |
| `-max-message-bytes` | `1048576`（1 MiB） | 单条 WebSocket 消息的最大字节数，超过时关闭码为 `4413`。 |
| `-max-backlog-bytes` | `8388608`（8 MiB） | 单方向待写出字节数的上限，超过时关闭码为 `4413`。 |
| `-version` | | 打印构建版本号后退出。 |

### 退出码

| 退出码 | 触发条件 |
| --- | --- |
| `0` | 使用 `-version` 或 `-h`；或收到 `SIGINT`、`SIGTERM` 后正常停止。 |
| `1` | 无法读取令牌文件，或监听失败（例如端口已被占用）。 |
| `2` | 参数无法解析，或配置无效：只提供了 `-tls-cert` 和 `-tls-key` 中的一个，或者某个超时或大小不是正数。 |

### HTTP 状态码

| 状态码 | 触发条件 |
| --- | --- |
| `401` | 缺少 `Authorization: Bearer <令牌>` 或令牌错误，握手被拒绝。 |
| `400` | 缺少 `room` 参数，或它不是 64 位小写十六进制，握手被拒绝。 |
| `405` | 请求方法不是 `GET`（`/healthz` 另外接受 `HEAD`）。 |
| `404` | 路径不是这三个接口之一。 |

### WebSocket 关闭码

`close_reason` 一列是中继连接日志里的取值。

| 关闭码 | `close_reason` | 触发条件 |
| --- | --- | --- |
| `1008` | `data_before_paired` | 客户端在收到 `paired` 之前发送了二进制数据，中继关闭这条连接。 |
| `4404` | `pair_timeout` | 手机连入后，在 `-pair-timeout` 内没有可用的 Mac 待命连接。 |
| `4413` | `message_too_large`、`write_timeout`、`backlog_exceeded` | 单条消息超过 `-max-message-bytes`，写操作阻塞超过 `-write-timeout`，或单方向待写出字节超过 `-max-backlog-bytes`。已配对时两端一起关闭。 |
| `4429` | `standby_replaced` | 房间里已有 2 条 Mac 待命连接时又有 Mac 连入，中继关闭最旧的一条，保留最新的 2 条。 |
| `4429` | `room_limit_exceeded` | 房间里已有 2 对连接（进行中的配对加上正在等待 Mac 的手机），新手机被拒绝。 |
| `1000` | `peer_closed` | 配对的另一端断开，中继随之关闭这一端。 |
| 客户端发送的关闭码 | `client_closed` | 客户端主动关闭连接。日志记录客户端发送的关闭码；TCP 连接直接断开时记为 `1006`。 |
| `1001` | `keepalive_timeout`、`server_shutdown` | 60 秒内没有收到任何入站帧或 pong，或中继正在停止。 |
| `1006` | `io_error` | 连接出错。只记录在日志里，不会发送关闭帧。 |

## Mac 端配置

Mac 从一个 JSON 文件读取中继地址（含路径前缀）和令牌。菜单栏 App 读取 `~/.config/koala/relay.json`；在它的设置窗口里填写中继后，App 会以 `0600` 权限写入这个文件。命令行服务需要你自己创建文件：

```json
{
  "url": "wss://relay.example.com/koala-relay",
  "token": "<openssl rand -hex 32 生成的 64 位十六进制令牌>"
}
```

```bash
chmod 0600 ~/.config/koala/relay.json
koala-mac serve --relay-config ~/.config/koala/relay.json
```

地址必须使用 `wss://`；明文 `ws://` 只允许用于 `127.0.0.1`、`::1` 和 `localhost`。令牌放在文件里而不是命令行参数里，是为了让 Mac 上的其他进程无法通过 `ps` 看到它。

扫描新配对串的手机会直接从配对串里拿到中继设置。之前已经配对的手机，会在下一次通过 USB 或局域网完成认证时，从 Mac 收到中继设置。

## 日志与流量统计

`koala-relay` 把日志以每行一个 JSON 对象的形式写到标准输出：

- **连接日志（`"type": "connection"`）**：每条连接结束时一行，包含房间号前 8 位（`room`）、角色（`role`）、对端地址（`remote_ip`）、起止时间、两个方向的转发字节数（`bytes_in`、`bytes_out`），以及关闭码和原因。只有直接连接来自 `127.0.0.1` 时，`remote_ip` 才取自 `X-Forwarded-For` 的第一个地址。
- **汇总日志（`"type": "stats"`）**：每个 `-stats-interval`（默认每小时）一行，包含该周期的配对次数（`paired_count`）、两个方向的字节数（`mac_to_phone_bytes`、`phone_to_mac_bytes`、`total_bytes`）以及累计总量。

实时查看服务日志：

```bash
sudo journalctl -u koala-relay -f
```

只看汇总日志（需要 `jq`）：

```bash
sudo journalctl -u koala-relay -o cat | jq -c 'select(.type == "stats")'
```

## 流量估算

中继流量几乎全部是 Mac 发往手机的视频：

- 画面变化时，Mac 按目标码率编码。目标码率取决于画质档位和显示器像素数：以 1052 × 2136 像素的显示器为例，「自动」（`automatic`）为 8 Mbps，「文字更清晰」（`crispText`）为 16 Mbps，「省流量」（`dataSaver`）为 2.5 Mbps；像素更多的显示器按比例提高，更少的按比例降低，最低降到 60%。
- 画面停止变化后，Mac 会用更高的码率补发一帧更清晰的静止帧。
- 画面完全没有变化时，Mac 不发送视频帧。
- 网络拥塞时目标码率会降低，最低到 0.8 Mbps。

（见 `Sources/KoalaMacKit/` 下的 `ScreenCaptureAndEncoder.targetParameters` 和 `AdaptiveStreamRateController`。）

粗略换算：1 Mbps 持续一小时约为 0.45 GB。阅读和打字为主时，用量远低于连续滚动画面。实际用量以 `stats` 日志为准。

中继一次只转发一条消息，上一条完整写出后才读取下一条。因此手机网络变慢时，Mac 一侧也会随之变慢，旧画面不会堆积在中继里。

## 安全与隐私

1. **中继看不到会话内容。** Mac 与手机在中继连接内部端到端运行 TLS 1.2，预共享密钥由配对密钥派生。中继只原样转发加密后的字节，看不到屏幕画面、剪贴板和输入，也无法从 64 位十六进制房间号推算出配对密钥。
2. **中继日志不含机密。** 中继从不记录 Bearer 令牌、完整房间号或任何转发内容。
3. **令牌的作用。** 没有配对密钥的人即使连上你的中继，也无法解密或加入你的会话；令牌用来防止陌生人占用你服务器的带宽。请使用足够长的随机令牌，并保持令牌文件权限为 `0600`。

完整的威胁模型见 [SECURITY.md](../SECURITY.md)（英文）。
