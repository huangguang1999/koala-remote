# koala-relay 自部署指南

`koala-relay` 是 Koala 的跨网 WebSocket 中继服务。当 iPhone 与 Mac 不在同一局域网时，两端通过 `koala-relay` 建立字节转发通道，手机无需开启任何 VPN。

Koala 客户端不内置任何默认公共中继地址；每台 Mac 连接用户自己部署的中继实例。

---

## 一、编译或获取二进制

`koala-relay` 是零 CGO 依赖的静态二进制文件，只需一个可执行文件即可运行。

### 1. 本地交叉编译（推荐）

在装有 Go 1.27+ 的机器上，进入仓库 `relay/` 目录执行构建脚本，一次生成 `linux/amd64`、`linux/arm64`、`darwin/arm64` 三个平台的静态二进制：

```bash
cd relay
chmod +x build.sh
./build.sh ./dist
```

也可以单独编译指定平台（例如 Linux x86_64 服务器）：

```bash
cd relay
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags "-s -w" -o koala-relay .
```

将对应架构的二进制上传到服务器的 `/usr/local/bin/koala-relay`，并赋予可执行权限：

```bash
sudo install -m 0755 koala-relay-linux-amd64 /usr/local/bin/koala-relay
```

---

## 二、生成访问令牌与权限设置

中继支持从令牌文件读取允许接入的 Bearer 令牌（每行一个令牌，空行与 `#` 开头注释行会被忽略）。建议为每台 Mac 单独生成一行令牌，方便独立发放与吊销。

1. 创建专用系统用户与配置目录：

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin koala-relay
sudo mkdir -p /etc/koala-relay
```

2. 使用 `openssl rand -hex 32` 生成 256 位随机令牌并写入令牌文件，严格限制文件权限为 `600`：

```bash
sudo sh -c 'umask 077 && openssl rand -hex 32 >> /etc/koala-relay/tokens'
sudo chown root:koala-relay /etc/koala-relay
sudo chmod 0750 /etc/koala-relay
sudo chown koala-relay:koala-relay /etc/koala-relay/tokens
sudo chmod 0600 /etc/koala-relay/tokens
```

3. 新增或吊销令牌后，无需重启服务或打断已有连接，向进程发送 `SIGHUP`（或执行 `sudo systemctl reload koala-relay`）即可热重读令牌文件。

> 注意：若未配置 `--token-file`，服务启动时会打印警告并允许无令牌连接，该模式仅适合受信内网联调，公网部署务必配置 `--token-file`。

---

## 三、systemd 服务配置

仓库已提供加固后的单元文件模板 `systemd/koala-relay.service`（专用低权限用户、`Environment=GOMEMLIMIT=48MiB`、`MemoryMax=64M`、`NoNewPrivileges=yes`、`ProtectSystem=strict`）。

其中 `MemoryMax=64M` 是 Linux `cgroup`（控制组）层面的内存硬上限；Go 运行时默认要等堆内存翻倍才触发垃圾回收（GC）。显式设置 `Environment=GOMEMLIMIT=48MiB` 后，进程内存接近 `48 MiB` 软上限时垃圾回收会更积极运行，避免瞬间触碰 `64 MiB` 硬上限而被内核 `OOM Killer`（内存耗尽终止机制）直接杀掉。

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

验证本机健康检查接口（无需令牌，返回 HTTP `200` 与 `ok`）：

```bash
curl -i http://127.0.0.1:18700/koala-relay/healthz
```

---

## 四、反向代理配置（Caddy / Nginx）

`koala-relay` 默认只监听本机回环地址 `127.0.0.1:18700`，可直接复用服务器上已有的 443 端口反向代理终止 TLS，无需额外开放防火墙端口。

### 1. Caddy 配置片段（保留路径前缀）

请使用 `handle`（**不要使用 `handle_path`**，避免剥离 `/koala-relay` 路径前缀），并在 `reverse_proxy` 中开启实时流刷新与重载延迟关闭：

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

- `flush_interval -1`：禁用响应缓冲，逐帧即时转发，保持端到端反压；
- `stream_timeout 24h`：将长连接流最长保持时间放宽到 24 小时；
- `stream_close_delay 5m`：在配置热重载期间保留存量流连接最多 5 分钟。**如果没有 `stream_close_delay`，每次执行 `caddy reload` 都会立刻断开所有正在进行的中继会话与待命连接。**

### 2. Nginx 配置片段

注意保留 `/koala-relay` 路径前缀（`proxy_pass` 末尾不要加多余斜杠）、透传 WebSocket `Upgrade` 请求头、关闭代理缓冲并将 `proxy_read_timeout` 设为至少 `120s`（`koala-relay` 每 20 秒发送一次 WebSocket ping，60 秒无入站帧或 pong 判定断开）：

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

> 说明：`X-Forwarded-For` 请使用 `$remote_addr` 而不是 `$proxy_add_x_forwarded_for`。`$proxy_add_x_forwarded_for` 会保留客户端自带的 `X-Forwarded-For` 请求头并在末尾追加，而中继读取该头的第一个 IP，若不覆盖则客户端可伪造日志中的来源 IP。
>
> 若没有反向代理，也可直接使用 `--listen 0.0.0.0:18700 --tls-cert /path/to/fullchain.pem --tls-key /path/to/privkey.pem` 由 `koala-relay` 自行终止 TLS。

---

## 五、命令行参数与错误码一览

### 1. 命令行参数

| 参数 | 默认值 | 说明 |
|---|---|---|
| `--listen` | `127.0.0.1:18700` | 监听地址 |
| `--path-prefix` | `/koala-relay` | 路由前缀（暴露 `<前缀>/v1/mac`、`<前缀>/v1/phone`、`<前缀>/healthz`） |
| `--token-file` | 空 | 令牌文件路径（每行一个令牌，收到 `SIGHUP` 重新加载） |
| `--tls-cert` | 空 | TLS 证书路径（直连终止 TLS 时与 `--tls-key` 同时提供） |
| `--tls-key` | 空 | TLS 私钥路径 |
| `--stats-interval` | `1h` | 周期性流量汇总日志输出间隔 |
| `--pair-timeout` | `10s` | 手机连入后等待 Mac 待命连接的超时时间（超时关闭码 `4404`） |
| `--write-timeout` | `30s` | 单条转发或控制帧写操作的超时时间（超时关闭码 `4413`） |
| `--max-message-bytes` | `1048576`（1 MiB） | 单条 WebSocket 消息最大字节数（超限关闭码 `4413`） |
| `--max-backlog-bytes` | `8388608`（8 MiB） | 单方向待写出字节数硬上限（超限关闭码 `4413`） |

### 2. HTTP 状态码与 WebSocket 关闭码

| 阶段 / 状态码 | 日志 `close_reason` | 触发条件与中继处理 |
|---|---|---|
| HTTP `401` | — | 缺少 `Authorization: Bearer <令牌>` 或令牌错误，握手直接拒绝 |
| HTTP `400` | — | `room` 参数缺失或不是 64 位小写十六进制，握手直接拒绝 |
| WebSocket `1008` | `data_before_paired` | 客户端在完成配对（收到 `paired`）之前发送了二进制数据，中继立即关闭该连接 |
| WebSocket `4404` | `pair_timeout` | 手机连入后在 `--pair-timeout` 内没有可用的 Mac 待命连接 |
| WebSocket `4413` | `message_too_large` / `write_timeout` / `backlog_exceeded` | 单条消息超过 `--max-message-bytes`、写操作阻塞超过 `--write-timeout`，或单方向待写出字节超过 `--max-backlog-bytes`，关闭整个配对 |
| WebSocket `4429` | `standby_replaced` | 房间已有 2 条 Mac 待命连接时新 Mac 连入，中继关闭最旧的一条待命连接并保留最新 2 条 |
| WebSocket `4429` | `room_limit_exceeded` | 房间进行中的配对数（含等待配对的手机连接）已达上限 2，拒绝新手机连接 |
| WebSocket `1000` | `peer_closed` / `client_closed` | 对端断开后由中继联动关闭，或客户端主动正常关闭 |
| WebSocket `1001` | `keepalive_timeout` / `server_shutdown` | 保活超时（60 秒内未收到任何入站帧或 Pong）或中继服务停机 |

---

## 六、Mac 端配置方式

在 Mac 上创建权限为 `600` 的 JSON 配置文件（例如 `~/.config/koala/relay.json`），填入中继地址（含路径前缀）和前面生成的令牌：

```json
{
  "url": "wss://relay.example.com/koala-relay",
  "token": "在此填入 openssl rand -hex 32 生成的 64 位十六进制令牌"
}
```

设置文件权限并启动 Mac 端服务：

```bash
chmod 0600 ~/.config/koala/relay.json
koala-mac serve --relay-config ~/.config/koala/relay.json
```

令牌放在独立的 JSON 文件中而不通过命令行参数传递，避免本机其他进程通过 `ps` 看到令牌。新扫码配对的手机会直接从配对串拿到中继配置；已配对过的手机在下次通过 USB 或局域网连接 Mac 完成认证后，会自动由加密通道同步中继配置。

---

## 七、查看日志与流量统计

`koala-relay` 以单行 JSON 格式输出所有日志：

- **连接日志（`type: "connection"`）**：每次连接结束输出一行，仅包含房间号前 8 位（`room`）、角色（`role`）、对端 IP（`remote_ip`，仅当直接连接来自 `127.0.0.1` 时读取 `X-Forwarded-For` 第一个地址）、起止时间、双向转发字节数（`bytes_in`、`bytes_out`）以及关闭状态码与原因。
- **周期汇总日志（`type: "stats"`）**：按 `--stats-interval`（默认每小时）输出一行，汇总该周期内的配对次数（`paired_count`）、双向字节数（`mac_to_phone_bytes`、`phone_to_mac_bytes`、`total_bytes`）以及累计总量。

实时查看服务日志：

```bash
sudo journalctl -u koala-relay -f
```

只筛选每小时流量统计汇总行（结合 `jq`）：

```bash
sudo journalctl -u koala-relay -o cat | jq -c 'select(.type == "stats")'
```

---

## 八、流量粗估

按照 Koala 当前编码策略：

- 画面持续变化时最高码率约 `10 Mbps`；
- 画面停下后会按 `24 Mbps` 码率补一帧高清静止帧；
- 画面完全静止时不发视频帧；
- 网络条件较差时码率最低会自动降至 `0.8 Mbps`（中继采用同步逐帧转发，手机网络变慢时 TCP 反压会直接传回 Mac 触发降码率与丢帧，不会在中继内存里积压旧画面）。

**粗略带宽消耗估算**：
- 连续不停滚动画面时，最高约 **4.5 GB / 小时**；
- 日常以阅读文档、看终端和打字为主时，静止期间不发帧，实际流量远低于上述峰值，可通过上一节的 `stats` 日志核对真实用量。

---

## 九、安全与隐私说明

1. **端到端加密，中继不可见内容**：Mac 与 iPhone 之间在配对通道之上运行端到端 `TLS-PSK` 加密与认证。`koala-relay` 只原样转发加密后的二进制密文，既看不到屏幕画面、剪贴板和触控键盘输入，也无法从 64 位十六进制房间号反推出配对密钥。
2. **零敏感日志**：中继日志绝不记录 Bearer 令牌、完整房间号或任何转发载荷内容。
3. **访问令牌的作用**：虽然未授权第三方即使连上中继也无法解密或接入你的 Mac 会话，但配置高强度随机令牌（并妥善设置 `0600` 权限）可以防止他人扫描并盗用你的云服务器带宽与配额。
