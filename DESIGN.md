# Koala 架构与设计说明

> 命名说明：产品、iOS 应用显示名称、配对 URI `koala://`、Bonjour 服务名 `_koala._tcp`、Mac 命令行工具 `koala-mac`、Swift 模块与目录名以及密钥派生字符串统一使用 Koala。bundle ID 在 `project.yml` 中引用整串变量（`KOALA_IOS_BUNDLE_ID`、`KOALA_IOS_TESTS_BUNDLE_ID`、`KOALA_MAC_BUNDLE_ID`），默认值是 `$(KOALA_BUNDLE_ID_PREFIX).ios`、`.ios.tests`、`.mac`，可在不提交的 `Config.xcconfig` 里覆盖。

## 1. 总体架构与分层

系统由三个核心模块组成，Mac 与 iOS 共享底层协议与安全编解码源码：

1. **`KoalaShared`（跨端共享层）**
   - 长度前缀大端序二进制帧协议（`BinaryCodec` + `ProtocolMessages`）。
   - 256 位随机密钥持久化（`0600` 权限）、双向 HMAC-SHA256 挑战应答状态机（`ServerSessionSecurityGate`）与基于 HKDF-SHA256 全密钥派生的 `Network.framework` TLS 1.2 PSK 传输通道（`NetworkTransport`）。
   - `VideoToolbox` 低延迟硬件解码器（`HardwareVideoDecoder`，同时支持 HEVC `hvcC` 与 H.264 `avcC`）及 `/var/run/usbmuxd` plist v1 协议报文编解码（`UsbmuxdProtocol`）。
2. **`KoalaMacKit` / `koala-mac`（Mac 服务端与压测端）**
   - `VirtualDisplayManager`：通过 `CVirtualDisplay` Objective-C 桥接层动态创建与原位切换 `2x HiDPI`（`60Hz` / `120Hz`）虚拟显示器，退出或收到 `SIGINT`/`SIGTERM` 时立即销毁。
   - `ScreenCaptureAndEncoder` & `AdaptiveStreamRateController`：`ScreenCaptureKit` 单显示器采集（`showsCursor = false`，`minimumFrameInterval = 1/120s`）+ 按脏区域 `64×64` 分块全像素哈希（`DirtyTileHashDetector`）实现闲时零发帧 + 单槽最新帧覆盖 + `VideoToolbox` 硬件实时编码 + 静止 `250ms` 高码率清晰刷新 P 帧 + 基于相对 RTT 基线与客户端统计的 `10~120 fps` 自适应码率帧率。
   - `InputInjector`、`CursorMonitor`、`WindowAndApplicationManager`、`PowerAssertionManager`、`ClipboardSyncManager`、`UsbmuxdDeviceConnector`。
3. **iOS App（严格双层解耦）**
   - **`StreamCore`（`ios/StreamCore/`）**：负责 TCP/TLS-PSK/Bonjour/USB 连接与自动重连、双向认证、硬件解码、`IOSurface` 全屏渲染视图（常规档位零黑边铺满；当宽窗口触发只放宽宽度突破手机宽高比时按等比居中显示并在上下留纯黑边）、本地高刷 `cursorLayer`、`CADisplayLink` 按帧合并指针事件，以及对外暴露完整的输入、视口、画质、窗口/应用栈、剪贴板和每秒接收统计接口。
   - **`Interaction`（`ios/Interaction/`）**：仅消费 `StreamCore` 接口，承载集中式视觉设计系统（`DesignSystem.swift`，统一管理浅/深色配色、圆角、1px 细边框、轻微阴影、系统字体层级与 `KoalaSegmentedControl`）、跟随系统浅/深色外观的连接首页与设置/应用栈/锁屏解锁面板、固定深色外观与半透明浮层提示的横竖屏安全区控件栏、触控板/直接触控手势状态机与惯性滚动（上下黑边内忽略直接触控）、本地画面放大逆映射、不顶起画面且紧贴软键盘/候选栏（外接键盘时背景铺至屏幕底边）的悬浮键盘与 Mac 快捷键栏、外接硬件键盘 `UIKeyCommand` 转发及中文输入法 `markedTextRange` 过滤（当快捷键栏已预设 `⌘`/`⌃`/`⌥` 时，首个单个 ASCII 字母或数字组字会取消组字并直接作为组合键发送）。

---

## 2. 二进制协议设计

所有报文在 TCP / TLS-PSK / `usbmuxd` 字节流上采用统一帧头（8 字节，Big-Endian）：

| 偏移 | 长度 | 字段 | 说明 |
|---|---|---|---|
| `0` | `2 B` | `magic` | 固定魔数 `0x5053` (`"PS"`) |
| `2` | `1 B` | `type` | `ProtocolMessageType` 消息类型 |
| `3` | `1 B` | `flags` | 保留标志位（当前 `0`） |
| `4` | `4 B` | `payloadLength` | 负载字节数（上限 `16 MiB`） |

主要消息类型涵盖：
- **握手与安全**：`hello (0x01)`、`authenticationChallenge (0x02)`、`authenticationResponse (0x03)`、`authenticationResult (0x04)`；协议 7 使用携带初始显示源的 `authenticationResponseWithInitialDisplaySource (0xA5)`，旧协议仍只接受原 `0x03`。协议版本现为 11（最低仍支持 1）；协议 9 起八种结果消息末尾附带原因代码（`ProtocolReason`），协议 10 新增 Mac 发往手机的 `systemAuthorizationPrompt (0xB0)`，协议 11 在 `authenticationResponseWithInitialDisplaySource` 末尾追加 16 字节安装标识，并新增 Mac 发往手机的 `sessionTakenOver (0x64)`：另一台设备接管会话时，Mac 先通知原来的手机再断开它，原来的手机不再自动重连，详见 `docs/reference.md`；协议 8 在认证挑战末尾追加 8 字节 `keyHint`（见下文「USB 多 Mac 识别」），Mac 只对 `hello.protocolVersion >= 8` 的手机附加，旧版手机收到的字节与协议 7 完全一致。
- **USB 多 Mac 识别（协议 8）**：`keyHint = HMAC-SHA256(HKDF-SHA256(masterSecret, info = "Koala-KeyHint-v1"), "Koala-KeyHint-v1:" || serverNonce)` 取前 8 字节；hint 密钥独立派生，不复用认证密钥。`AuthenticationChallengePayload` 的 `keyHint: Data?` 有值才编码在 `serverNonce` 之后，解码时有剩余字节才读取且必须正好 8 字节。每次握手 `serverNonce` 不同，所以 `keyHint` 只是当次握手的匹配线索，不是固定标识，也推不出主密钥。手机在 USB 上收到认证挑战后按以下规则选 Mac：
  1. **有 keyHint**：对每台已保存 Mac（以及当前 `activeCredentials`）计算 hint，命中哪台就用哪台的密钥回应，不要求它是最近连过的那台。当前没有已认证会话时，认证成功后把 `activeCredentials`、显示名、`lastKnownMacState`、中继配置都切到这台并更新 `lastConnectedTimestamp`；当前正经中继或局域网连着 Mac A 而 USB 上是 Mac B 时，不打断 A，放弃这次握手并给一次不打扰的提示「USB 上连着「B 的名字」，要切换请在设置里选它」，同一次插线不重复提示；没有任何一台匹配时不发送任何认证响应，提示「插着的这台 Mac 还没和这台手机配对，请在那台 Mac 上打开配对二维码扫码」并停止尝试直到 App 回到前台或重新插线，避免每秒重试的死循环提示。
  2. **无 keyHint（协议 7 旧 Mac）**：先按已保存顺序（最近连过在前）用第一台的密钥；USB 认证失败后下一次握手换下一台的密钥，每台最多一次；全部失败后显示同一条「还没配对」提示并停止轮换，直到回到前台或重新插线。只保存一台 Mac 时行为与之前一致（继续用它的密钥）；多台 Mac 且已有已认证会话时不打断当前会话。
  3. **保存记录 id**：非回环地址的已保存 Mac 仍用 `host:port` 作 id；回环地址（每台 Mac 默认配对串都是 `127.0.0.1:47800`，只有 `serve --lan` / 局域网配对才带真实局域网 IP）改用 `PairingCrypto.savedHostIdentifier` 生成的 `loopback-<16位hex>`：以独立 `HKDF-SHA256(masterSecret, info = "Koala-HostID-v1")` 子密钥对固定串做 HMAC 取前 8 字节（不复用认证密钥或 keyHint，不泄露密钥）。`SavedHostStore` 的写入、查找、中继配置 Keychain 键、`lastActiveHostID` 与设置页切换都统一经 `SavedHostStore.hostIdentifier` / `PairingCrypto.savedHostIdentifier`。加载时自动迁移旧版 `host:port` 的回环记录：keychain 中继配置按新 id 保存并回读确认成功后才删旧 id，`lastActiveHostID` 同步改，写入新 id 失败则保留旧记录下次重试；迁移幂等。
  4. 手机 USB 监听由 Mac 侧经 usbmuxd 连入，没有插拔事件可听；Mac 端 `UsbmuxdDeviceConnector` 在原有 20 次 × 250 ms 快速重试预算耗尽后，对同一设备连续未认证的会话把普通重试间隔从 1.5 秒逐次翻倍直到上限 30 秒，认证成功后立即复位，避免手机放弃握手时每秒重连刷日志。
- **显示源（协议 7）**：`displaySourceListRequest/ListResult (0xA0/0xA1)`、`displaySourceSelectionRequest/Result (0xA2/0xA3)` 和 `displaySourceReady (0xA4)`。目录返回物理屏 ID、名称、点尺寸、渲染像素和主屏标记；结果以非零 `changeID` 关联有序确认。协议 6 及更旧会话不收发这些消息。
- **显示与视口**：`displayConfiguration (0x05)`、`updateViewport (0x06)`（含可用点尺寸、横竖屏方向、大字/标准/更多空间三档与目标刷新率）、`updateQualityPreset (0x07)`（自动/文字更清晰/省流量）。
- **视频与统计**：`videoParameterSets (0x10)`（HEVC VPS/SPS/PPS 或 H.264 SPS/PPS）、`videoFrame (0x11)`（单调采集纳秒时间戳、PTS、关键帧与静止清晰帧标记、HVCC/AVCC 数据）、`requestKeyframe (0x12)`、`receiverStatistics (0x13)`（客户端 1Hz 上报帧数、丢帧、解码耗时均值/P95、RTT）。
- **指针与输入**：`inputEvent (0x20)`（按帧合并 `pointerMove`、左/右/中键点击与拖拽、带 `phase` 与 `momentumPhase` 的像素级滚动、Unicode 文本、特殊键、修饰键字符、三指桌面/调度中心/应用窗口切换手势 `desktopSwipeGesture`，以及预留的缩放消息）、`cursorShape (0x21)`（PNG + 热点坐标）、`cursorPosition (0x22)`。
- **窗口、应用栈、剪贴板与时钟校准**：`windowListRequest/Response (0x30/0x31)`、`moveWindowRequest/Response (0x32/0x33)`、`applicationListRequest/Response (0x34/0x35)`（含 48×48 PNG 图标）、`activateApplicationRequest/Response (0x36/0x37)`、`ping/pong (0x40/0x41)`、`clipboardText (0x50)`。
- **文件收发（协议 6）**：`fileTransferListRequest/ListResult (0x90/0x91)`、`fileTransferDownloadRequest (0x92)`、`fileTransferStart/Data/Acknowledgment/End/Result/Cancel (0x93~0x98)`。单文件上限 `2 GiB`，数据块最大 `64 KiB`，文件名最多 `255` 字节 UTF-8，目录列表最多 `500` 条；所有字符串、数组和数据字段均按类型设置严格解码上限，并继续执行整帧尾部消费检查。只有双方均完成协议 6 认证才允许接收或发送这些消息。
- **Mac 状态与锁屏解锁**：
  - `macStatus (0x60)`（服务端→客户端）：携带 `isScreenLocked`（是否锁屏）、`isAccessibilityTrusted`（`AXIsProcessTrusted()`）与 `hasPostEventAccess`（`CGPreflightPostEventAccess()`）。认证成功后立即下发一次，之后状态变化即推送。Mac 端同时订阅分布式通知 `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked` 与约 1 秒 `CGSessionCopyCurrentDictionary`（`CGSSessionScreenIsLocked`）兜底轮询，并以约 2 秒间隔调用不弹窗的预检 API 复查权限，用户在 Mac 授权后手机提示条自动消失。
  - `unlockMacRequest (0x61)`（客户端→服务端）：携带经会话密钥 AES-GCM 封装的加密密码（`nonce || ciphertext || tag`）。
  - `unlockMacResponse (0x62)`（服务端→客户端）：携带结果状态枚举（成功、仍锁着/可能密码错误、未锁屏、缺权限、正在处理、过于频繁、无法键入的字符、密文校验失败）与中文提示文案。
  - **中继配置下发**：`relayConfiguration (0x70)`（服务端→客户端）携带中继基础地址与可选访问令牌。协议版本已升至 2，服务端继续接受版本 1 客户端，但只向 `Hello.protocolVersion >= 2` 的客户端发送此消息，避免旧版 App 因遇到未知消息类型而断开。
- **配对 URI 约定**：`koala://pair?v=2&host=<主机>&port=<端口>&tls=<0|1>&key=<64位hex>&name=<名称>[&usb=1][&usb_port=<端口>][&relay=<中继基础地址>][&relay_token=<访问令牌>]`。Mac 端以 `--usb` 启动时附加 `usb=1`（非默认 `47801` 端口时同时附加 `usb_port`）；解析器向前兼容不含 `usb`/`usb_port` 参数的旧配对串与纯十六进制密钥。iOS 端将 `--auto-pair`、`onOpenURL`、粘贴、扫码、已保存列表与手动连接收敛到统一的应用配对串入口：真机上识别到回环地址（`127.0.0.0/8`、`::1`、`::ffff:127.x.y.z`、`localhost`）时立即保存密钥并进入 USB 自动监听，不再直连回环地址；非回环地址（包含 `serve --lan --usb` 生成的局域网地址加 `usb=1`）先尝试直连 TCP/TLS，直连失败或超时（8 秒未完成认证）且开启 USB 自动监听时自动持久化密钥并回退到 USB 监听；模拟器通过 `#if targetEnvironment(simulator)` 保留回环直连用于本机联调。USB 本地监听器采用幂等生命周期管理（同端口、同密钥处于 `setup`/`ready` 时即使 `forceRestart` 也不重建；确实需要重建时等待旧 `NWListener` 进入 `.cancelled` 后再绑定；遇到 `EADDRINUSE` 时以 200ms 起退避重试约 3 秒，期间保持等待状态不报错，耗尽后展示中文说明）。单条通道采用终态失败锁存，超时、`.waiting`、`.failed` 或认证拒绝确定原因后不再被后续断开回调覆盖，且仅当连接曾经 `.ready` 并认证成功后才允许显示「Mac 端结束了连接」。

---

## 3. 安全模型

1. **高熵主密钥与本地权限**：首次启动由 `SecRandomCopyBytes` 生成 256 位（32 字节）随机密钥，写入 `~/Library/Application Support/Koala/pairing.key` 并强制 `0600` 权限。
2. **严格认证门禁（`ServerSessionSecurityGate`）**：连接建立后服务端先下发 256 位随机 `serverNonce`；客户端返回 256 位随机 `clientNonce` 与 HMAC，服务端校验通过后才返回 `serverHMAC` 并开放会话。协议 7 的 HMAC 输入覆盖 hello 实际版本、长度前缀随机数和初始显示源，初始目标被篡改时认证失败；协议 1～6 的旧 HMAC 输入不变。**在认证完成前，服务端绝不发送任何显示器配置或视频帧，任何提前到达的输入/控制报文均被立即拒绝并断开连接。**
3. **网络监听边界与 TLS-PSK**：默认仅绑定 `127.0.0.1:<port>`。仅当显式传入 `--lan` 时才监听外部网卡，且此时强制使用 `Network.framework` TLS 1.2 `TLS_PSK_WITH_AES_128_GCM_SHA256`，其 32 字节 PSK 与客户端标识均由完整 256 位主密钥经 HKDF-SHA256 派生（不使用短数字码派生）。
4. **输入坐标硬夹紧**：`InputInjector` 在每次注入鼠标/滚轮事件前，均将当前显示源的局部坐标经 `DisplaySourceCoordinateMapper.globalPoint` 换算为 Quartz 全局坐标，并夹紧在该显示源当前有效边界内缩 `0.5 pt` 的范围内；支持物理屏的负原点。显示范围提供方为空、正在切换或输入代次已过期时拒绝注入，虚拟屏输入不会落到物理屏。同时在虚拟屏底边夹紧时保留向下的 `mouseEventDeltaY > 0`，兼容 macOS 原生程序坞（Dock）唤出。
5. **锁屏远程解锁加密与安全底线（`MacStatusMonitor`、`MacUnlockManager`）**：
   - **独立会话密钥加密（兼容无 TLS 的 USB 通道）**：两端在 HMAC 双向认证成功后各自保留当次会话的 `serverNonce` 与 `clientNonce`（断开时清零）。手机提交解锁密码时，通过 `HKDF-SHA256(masterSecret, salt = serverNonce || clientNonce, info = "koala-unlock-v1")` 派生 32 字节会话密钥，以 `AES-GCM` 封装密码并在附加认证数据（AAD）中绑定消息类型（`unlockMacRequest = 0x61`），确保即使在无 TLS 的 USB 隧道上也不会明文传输密码，且无法跨会话重放或篡改。
   - **仅锁屏时键入与二次复核**：Mac 端收到解锁请求后，先校验辅助功能（`AXIsProcessTrusted`）与事件发送权限（`CGPreflightPostEventAccess`）及锁屏状态；唤醒显示器（`IOPMAssertionDeclareUserActivity`）并等待约 1 秒后，在发送第一个按键前**再次复核**锁屏与权限状态，一旦未锁屏立即拒绝并返回「Mac 当前未锁屏」，绝不向已解锁的前台应用键入密码。
   - **防暴力、防并发与零留存**：同一时刻只允许一个解锁请求在途，两次请求至少间隔 3 秒；密码永不落盘、永不写入任何日志（包括 `--input-log`，控制台仅记「收到解锁请求」与结果状态），解码与按键映射直接在 UTF-8 字节数组上完成并用完立即调用 `memset_s` 清零内存。
   - **物理键码反查与系统限制说明**：键入前使用当前 ASCII 键盘布局（`TISCopyCurrentASCIICapableKeyboardLayoutInputSource` + `UCKeyTranslate`）反查每个字符对应的虚拟键码与修饰键，任一字符反查失败即发送 0 个按键并回报「密码包含无法键入的字符」；映射全部成功后从 `CGEventSource(stateID: .hidSystemState)` 以约 15ms 间隔逐键发送按下/抬起并按回车，随后最多轮询约 6 秒确认是否解锁。注意：macOS 的安全输入机制或锁屏环境可能限制合成 HID 按键注入锁屏密码框，端到端实际解锁效果需由用户在真机锁屏场景下完成最终验证。

---

## 4. 关键工程决策与低延迟流水线

1. **macOS 26 `525 pt` HiDPI 双轴下限、三档分辨率与宽窗口自适应放宽**：
   - 实测 macOS 26 WindowServer `CGDisplayMode.isUsableForDesktopGUI()` 要求逻辑宽与逻辑高**同时 `>= 525 pt`**（横屏 `832×440` 或 `1x` 非 HiDPI `440×894` 均不可用），且 `CGVirtualDisplayDescriptor` 总像素上限为 4K（`3840×2160 ≈ 8.29 MP`）。因此 descriptor 帧缓冲上限设为 `2840×2840`（`8.06 MP`），并在 `min(logicalW, logicalH) < 526` 时保持手机可用区域精确宽高比将短边等比抬升至偶数 `526 pt`，全部采用 `2x HiDPI`（如竖屏大字 `526×1068 pt` / `1052×2136 px`、标准 `604×1230 pt`、更多空间 `684×1390 pt`；横屏大字 `994×526 pt` / `1988×1052 px`），同一实例原位横竖屏切换耗时 `< 0.8s`。
   - **宽窗口自适应放宽与等比留黑边**：当拉入手机屏的窗口最小宽度（含 `--test-window-min-width <pt>` 启动测试窗口时的最小宽度）超过当前虚拟显示器宽度时，服务端先按手机可用视口比例等比放大虚拟显示器，直到长边触及 `1420 pt`（`2x` 对应 `2840 px`）上限；若仍不足以容纳，再放开比例限制仅继续放宽宽度（最多 `1420 pt`），此时手机端等比缩放并居中渲染画面、上下留纯黑边，黑边区域内的直接触控不向 Mac 发送输入（触控板指针移动同样限制在内容区内）。若窗口最小宽度仍超过 `1420 pt`，窗口锚定在手机屏左上角，右侧超出部分会落到相邻屏幕，并在手机端提示中说明已达上限与右侧超出宽度。
2. **零积压 120Hz 低延迟流水线与静止清晰帧**：
   - 虚拟显示器与 `SCStream` 以 `120Hz`（`minimumFrameInterval = 1/120s`）运行，减半合成器帧锁等待；会话期间同时持有 `IOPMAssertion` 与 `NSActivityOptions.latencyCritical` 防止显示器休眠及 App Nap 节流。
   - 采集回调采用 **按脏区域 `64×64` 像素分块全像素哈希**（`DirtyTileHashDetector` + `DirtyRectCoordinateMapper`）替代早期的 `32×32` 稀疏网格采样指纹：早期 `32×32` 稀疏采样在 `1052×2124` 屏幕上横向约每 32 像素、纵向约每 66 像素才取一个点，真机实测导致菜单栏时钟数字、单行文字、逐字打字与光标等小区域变化落在采样点之间而被误判「无变化」丢弃（进而连 `250ms` 静止清晰帧也不再触发）。新方案按 `SCStreamFrameInfo.dirtyRects` 结合 `contentRect`、`contentScale`、`scaleFactor` 换算像素坐标（存在点/像素坐标歧义时取保守并集，附件缺失或越界时自动退回整帧重算，帧尺寸变化时重建分块哈希表），仅对命中的 `64×64` 块做 4 路 64 位全像素哈希：任何块哈希变化即送编码并重新武装 `250ms` 清晰帧，全部一致则跳过保持闲时零发帧。Release 构建在 `1368×2780` BGRA 下整帧 968 块重算中位数 **`0.607 ms`**（P95 `0.728 ms`），单个 `40×40` 脏区域中位数 **`0.62 µs`（单块）~ `2.38 µs`（跨 4 块）**。配合单槽 `latestSampleSlot` 保证编码器永远只编码最新一帧；当网络发送队列 `inFlight >= 2` 时在进入编码器前直接丢弃运动帧，杜绝延迟累积。
   - 画面停止变化 `250ms` 后触发高码率（`24~32 Mbps`）残差增强 P 帧（不滥发大体积强制 IDR 帧，避免 `EnableLowLatencyRateControl` 硬件 CBR VBV 桶溢出丢弃下一次运动首帧，同时对硬件控码偶发 `.frameDropped` 具备即时补编兜底）。本机回环「滚动输入→首帧变化解码完成」Release 构建中位数 **`30.93 ms`（P95 `37.96 ms`）**，连续滚动 **`75.5~82.4 fps`**。
3. **窗口归还与重新拉回**（`WindowAndApplicationManager`）：
   - 虚拟显示器是独立的屏幕，不是镜像，一个窗口同一时刻只能在一块屏幕上。所以拉窗口到手机时记下它在 Mac 上的原位置，会话结束时先把窗口送回原位置，再销毁虚拟显示器。
   - 必须先送回再销毁：macOS 26 实测，虚拟显示器消失时仍与它重叠的窗口会从所有桌面空间里消失，辅助功能和 System Events 都列不出来，直到再接上一块显示器才回来。第一段按记录归还时采用**先设尺寸、再设位置并逐轮读回重试**（最多三轮），避免竖屏拉高后的窗口直接设位置被目标屏幕边界钳住变形；归还后读回仍与虚拟显示器重叠时改放主屏中央。
   - 第二段清理残留窗口（非本服务记录、手动拖过去或在虚拟屏新开的窗口）时，跳过第一段已按记录处理的窗口 ID，并对剩余候选窗口以辅助功能读回的实际 frame 作为权威值判断是否仍与虚拟显示器重叠——因为 `CGWindowListCopyWindowInfo` 的坐标更新比辅助功能设置滞后约 `100~150 ms`，直接信任窗口列表会把刚归还成功的窗口误挪到主屏中央；第二段实际移走残留窗口时会打印包含窗口标题、窗口 ID、原 frame 与新 frame 的日志。
   - **归还后等待 WindowServer 落定再销毁虚拟显示器**：移走窗口（第一段按记录归还或第二段移走残留窗口）后如果立刻销毁虚拟显示器，由于 `CGWindowList` 比辅助功能设置滞后约 `100~150 ms`，WindowServer 仍可能把窗口记在这台虚拟显示器名下；而进程每次首个虚拟显示器都使用固定起始序列号 `1`（`VirtualDisplayManager.serialCounter`），下次启动重新接入同一台虚拟显示器时，macOS 会把「断开瞬间仍记录在它名下」的窗口在约 `0.4 s` 内自动挪回虚拟显示器旧位置。因此 `restorePulledWindows` 返回本次实际移动过的窗口 ID，`teardownActiveSession` 仅在列表非空时调用 `waitForWindowsToLeaveVirtualDisplay`：每 `50 ms` 通过 `CGWindowListCopyWindowInfo` 轮询这些窗口，直到全部不再与虚拟显示器边界相交（窗口从列表消失也算离开）后再额外等待 `0.2 s` 落定余量，最长等待 `1.0 s`（超时打印剩余窗口 ID 并照常继续销毁），随后再调用 `virtualDisplayManager.destroy()`；主线程上使用 `VirtualDisplayManager.pumpMainThreadBriefly` 避免阻塞本进程窗口事件，未移动任何窗口时不等待。
   - **不改虚拟显示器序列号策略**：刻意不采用每次启动随机生成显示器序列号来规避系统窗口记忆，因为每次更换序列号都会导致 macOS 显示器偏好设置中持续累积新的显示器条目；通过归还后等待 WindowServer 落定从根因解决，不污染系统显示器配置。
   - 跨屏拉入手机屏用「位置→尺寸→位置」最多三轮并逐轮读回：第一轮的尺寸会被旧屏幕的边界钳住，窗口到了新屏幕后再设一次才精确。窗口最小宽度只在窗口确实落到目标原点且仍比目标宽时才记录（本进程测试窗口则读取其 `minSize`/`contentMinSize`），否则会把被钳住的尺寸误当成最小宽度并错误放宽显示器。
   - 手机重连时把上次送回的窗口重新拉回，条件是窗口仍在送回后的位置，且人不在 Mac 前：本机键鼠闲置 20 秒以上，或者自手机最后一次输入以来本机没有任何键鼠事件。后一条是必要的，因为手机输入以 HID 事件注入，和本机键鼠共用同一个闲置计时，只看闲置时长会把刚用过手机误判为刚用过 Mac。
4. **会话存活检测**（`MacStreamServer`、`PosixSocketTransportChannel`）：
   - 手机在前台每秒发一次心跳；Mac 端 10 秒收不到任何消息就主动结束会话。原因是 USB 隧道下手机关闭连接后 usbmuxd 不一定给 Mac 送来 EOF，手机锁屏或切到后台时连接也不会关，单靠 EOF 判断会让虚拟显示器和窗口一直留在看不见的屏幕上。
   - 任何路径上连接后 16 秒仍未完成认证的连接，Mac 也会关闭（`unauthenticatedSessionTimeoutSeconds`）。手机在每条路径上都比这更早放弃握手（局域网 8 秒、中继 16 秒，都从 Mac 看到连接之前算起；USB 探测在手机接下连接后 4 秒），所以被关闭的只是已经没有手机在握手的连接。USB 隧道关闭后按未认证结束通知 `UsbmuxdDeviceConnector`，Mac 按原有退避重新连 USB。原因是隧道建立后手机一直不说话时（例如手机重建了 USB 监听器，把排队中的连接丢下却没有关闭），Mac 会一直把这台设备当作已连接而不再重试，手机就一直停在中继上。手机端现在也会关闭旧监听器交来的连接，并且 USB 会话结束后不再重建同端口、同密钥的监听器。
   - USB 发送遇到对端不收数据时最多等 5 秒，之后按断开处理。之前的实现在持有写锁的情况下无限轮询，后续所有发送都排在它后面，服务端永远发现不了手机已离开。
   - 手机心跳计时器放在 `.common` 运行循环模式，滚动设置面板时也不会停，避免被误判断开。
5. **断线重连与局域网/USB 并行回退**（`KoalaSessionClient`）：
   - 已认证的局域网会话断开后，先执行 3 次快速重连（每次间隔 1.5 秒）；全部失败且未主动断开时，转入 `2 / 4 / 8 / 16` 秒递增、之后固定每 `30` 秒一次的持续退避重试。
   - 切到后台（`didEnterBackgroundNotification`）时暂停退避并取消在途静默重试；回到前台（`willEnterForegroundNotification`）或网络路径恢复时立即重试；连上或用户主动 `disconnect()` 后停止退避并清零重试计数。
   - 开启 USB 自动监听时，前台重试与持续退避期间同时保留已有 USB 本地监听，局域网与 USB 谁先连上用谁（USB 先连入即取消在途局域网通道并停止退避）。等待框文案按三态对齐实际行为：持续退避重试中显示「正在重试局域网连接…」与「也可以插上数据线走 USB」；直连失败回退但未自动重试时显示「等待 Mac 通过 USB 连接…」与「局域网没连上：可以点上方「重试」再试一次，或插上数据线走 USB」；纯 USB 保持原提示不变。
6. **启动方向参数与 Scene 激活时机**（`KoalaIOSApp`、`KoalaIOSAppDelegate`、`LaunchOrientationCoordinator`）：
   - 启动参数 `--orientation` 支持 `landscape`、`landscapeRight`、`landscapeLeft`、`portrait`（大小写不敏感，忽略连字符/下划线）。仅在显式传参时由 `KoalaIOSAppDelegate.application(_:supportedInterfaceOrientationsFor:)` 将支持方向锁定为目标掩码；未传参时返回 `[.portrait, .landscapeLeft, .landscapeRight]`，不影响正常自由旋转。
   - 在 `onAppear`、`scenePhase == .active` 与 `UIScene.didActivateNotification` 处等待存在 `.foregroundActive` 且已挂载 `rootViewController` 的 `UIWindowScene`，随后先对去重后的根视图控制器调用 `setNeedsUpdateOfSupportedInterfaceOrientations()`，再调用 `requestGeometryUpdate(_:errorHandler:)`，并将延迟、执行与失败详情写入 `os_log`（subsystem 为 iOS App 的 Bundle ID，category `launch`，`privacy: .public`）。
7. **悬浮快捷键栏底部贴合与外接键盘延伸**（`FloatingKeyboardBridgeView`、`RemoteStreamContainerView`）：
   - 系统软键盘或中文候选栏弹出时，快捷键栏底部偏移按「键盘遮挡高度减去底部安全区高度」（下限 `0`）计算，避免容器底部安全区与键盘绝对高度被重复计入导致空隙，使快捷键栏与软键盘/候选栏顶边紧贴；仅连接外接硬件键盘（无软键盘遮挡）时，快捷键栏背景向下铺满至屏幕底边，上方浮层提示条的底部留白同步跟随调整。
8. **三指桌面滑动手势、macOS 快捷键映射与系统编辑手势抑制**（`TouchGestureOverlayView`、`FloatingKeyboardBridgeView`、`InputInjector`）：
   - **iOS 识别与方向语义**：在触控板与直接触控两种模式下均启用三指拖动手势识别器（`minimumNumberOfTouches = 3`、`maximumNumberOfTouches = 3`），每次三指滑动最多触发一次 `desktopSwipeGesture`。方向语义与 Mac 触控板保持一致：向左滑切到右侧桌面（`nextSpace`）、向右滑切到左侧桌面（`previousSpace`）、向上滑打开调度中心（`missionControl`）、向下滑显示应用窗口（`applicationExpose`）。
   - **纯函数方向分类**：`DesktopSwipeGestureClassifier.classify(translation:velocity:)` 要求标准滑动满足主轴位移 `>= 60 pt` 且主轴/副轴位移比 `>= 1.5`；快速轻甩满足主轴位移 `>= 40 pt`、主轴速度 `>= 550 pt/s` 且主轴/副轴位移比与速度比均 `>= 1.5`；位移不足、斜向滑动或明显反向回拉（反向速度 `> 150 pt/s`）均返回 `nil` 不触发。
   - **既有手势防回归**：三指轻点（中键）与三指双击（本地画面放大）均通过 `require(toFail: threeFingerPanRecognizer)` 避免手指明显移动时误触发；双指捏合识别器在 `gestureRecognizerShouldBegin` 中拦截 `numberOfTouches > 2`，避免直接触控模式下三指滑动被捏合抢占；四指轻点显隐控件与单指/双指手势维持原状。
   - **系统三指编辑手势抑制**：悬浮键盘展开时，隐藏的 `RemoteHardwareAndIMETextView` 持有第一响应者，默认 `editingInteractionConfiguration == .default` 会触发 iOS 系统三指编辑手势（三指左右滑撤销/重做、三指捏合复制粘贴及顶部撤销提示条）。已对 `RemoteHardwareAndIMETextView`、托管控制器 `FloatingKeyboardResponderViewController` 与手势层 `TouchGestureOverlayUIView` 统一覆写 `editingInteractionConfiguration = .none`，屏蔽串流画布上的系统三指编辑拦截，同时保留连接首页与设置/解锁面板输入框的正常文本编辑能力。
   - **Mac 端快捷键映射与系统设置依赖**：`InputInjector.shortcut(for:)` 将四个方向映射为 macOS 调度中心默认快捷键：`previousSpace` → `⌃←`（keyCode `123`）、`nextSpace` → `⌃→`（keyCode `124`）、`missionControl` → `⌃↑`（keyCode `126`）、`applicationExpose` → `⌃↓`（keyCode `125`）。注入复用隔离的 `.privateState` 特殊键序列（每帧显式设置 `flags`，成对发送 `flagsChanged(⌃) → keyDown → keyUp → flagsChanged([])`），避免 `⌃` 粘连且不污染本机物理键盘状态。该手势依赖 macOS「系统设置 → 键盘 → 键盘快捷键 → 调度中心」中上述四项快捷键保持开启（系统默认开启；若用户手动关闭或改绑，对应方向不会触发系统切换）。
9. **相对 RTT 基线自适应码率与帧率**（`AdaptiveStreamRateController`、`ScreenCaptureAndEncoder`、`MacStreamServer`）：
   - **背景与解耦**：原先 `ScreenCaptureAndEncoder.handleClientReceiverStatistics` 使用固定 `85 ms / 40 ms` 绝对 RTT 阈值，在跨网或 VPN 等稳态 RTT 100–200 ms 的远程链路上会持续误判拥塞并锁死在 `10 fps`。现将拥塞/健康/不变分类与码率帧率阶梯计算独立为纯值类型 `AdaptiveStreamRateController`，编码器仅喂入统计与应用返回的目标参数。
   - **滑动窗口 RTT 基线**：维护最近 `60` 个有效 RTT 样本（`rtt > 0` 且为有限值，约 60 秒）的最小值作为当前链路基线；`rtt <= 0`（尚未测得）的样本不计入基线，也不作为拥塞依据，且零丢帧时沿用旧逻辑允许计为健康以保持 USB 建连首秒行为一致。有效样本先入窗再取最小值，避免远程建连首秒按固定阈值误降档，同时对突发高延迟尖峰保持即时敏感；网络切回低延迟（如远程 `150 ms` → USB `3 ms`）并在滑出旧窗口后基线自动回落。
   - **浮动阈值与低延迟兼容**：拥塞阈值 `max(85.0, baseline * 1.5 + 40.0)`、健康阈值 `max(40.0, baseline * 1.25 + 2.5)`，尚无有效基线时退回固定 `85.0 ms / 40.0 ms`。两式均精确锚定在 `baseline == 30 ms`（`30 × 1.5 + 40 = 85`、`30 × 1.25 + 2.5 = 40`），因此在 `baseline <= 30 ms` 时与旧代码判定结果逐一相同；在远程 `150 ms` 基线下对应拥塞 `265 ms`、健康 `190 ms`，保留 `75 ms` 迟滞死区并允许 `140–170 ms` 正常抖动稳定恢复至预设帧率上限。
   - **阶梯、保底与调试日志**：保留原有降档阶梯（`>30→30`、`>20→20`、`>15→15`、保底 `10 fps`）、升档阶梯（`<15→15`、`<20→20`、`<30→30`、预设上限）、码率系数（`* 0.72` / `* 1.25`、保底 `0.8 Mbps`）、精修码率策略（拥塞 `max(reduced * 2, 3 Mbps)`、恢复切回预设峰值）以及「自上次拥塞以来累计 2 次健康统计才恢复（`unchanged` 不清零健康计数）」。每次实际调整目标帧率或码率时，若服务端启用了 `--test-log`，往测试日志追加一行 `[RATE_ADAPT]`（记录 `reason`、`fps`、`bitrate`、`rttMs`、`baselineMs`、`localDrops`）；未启用 `--test-log` 不写。
10. **ProMotion 120 Hz 按真实时间积分的惯性滚动**（`MomentumScrollIntegrator`、`TouchGestureOverlayView`）：
   - **刷新率与真实步长**：将惯性滚动 `CADisplayLink.preferredFrameRateRange` 调整为 `(minimum: 60, maximum: 120, preferred: 120)`，使 ProMotion 设备的惯性阶段与手指拖动阶段同样按最高 120 Hz 发送滚动事件，消除 60 Hz 节流导致的掉帧感。每帧 `dt` 取相邻两次回调的 `CADisplayLink.timestamp` 差值（首帧取 `targetTimestamp - timestamp`），并夹在 `[1/240, 1/30]` 秒范围内防止卡顿跳变。
   - **纯值类型与几何级数精确积分**：惯性运动抽离为纯值类型 `MomentumScrollIntegrator`，内部速度仍以「每 1/60 秒基准帧的位移」表示（初值 `velocity / 60`，启动阈值 `110 pt/s`，停止阈值 `0.45 pt/基准帧`，基准衰减因子 `r = 0.935`）。推进归一化步长 `u = clampedDt * 60` 时，按衰减等比级数精确分段积分输出位移 `v * (1 - r^u) / (1 - r)`，再将速度衰减为 `v * r^u`；当 `dt == 1/60 s`（`u == 1`）时与旧版 60 Hz 按次算法逐项完全一致，而在 120 Hz 及 60/120 Hz 交替抖动下各步严格裂项相消，消除了朴素欧拉约 `-1.65%` 的系统性位移误差，保证总位移误差 `< 1%` 且总时长差在 `1/60 s` 以内。
   - **Mac 端滚动小数余量累积（`ScrollDeltaAccumulator`、`InputInjector`）**：macOS `CGEvent` 的 `.scrollWheelEventPointDeltaAxis1/2` 与 `wheel1/wheel2` 均为整数字段，逐事件截断或四舍五入会丢弃不足 `1 pt` 的小数位移，导致慢速滚动丢距离以及 120 Hz 惯性末段提前停住。Mac 端现通过纯值类型 `ScrollDeltaAccumulator` 按 X、Y 两轴分别累积余量并向零截断取整，将同一整数同时写入 `wheel1/wheel2` 与 `setIntegerValueField(.scrollWheelEventPointDeltaAxis1/2)`，保证任意序列的累计整数总和与计划总和之差始终小于 `1 pt`；仅在手指按下的新手势开始（`phase == .began`）时清零余量，惯性阶段（`phase == .none`）保持延续。

11. **自部署 WebSocket 中继与局域网竞速**（`RelaySupport`、`MacRelayBridge`、`PhoneRelayBridge`、`ConnectionRacePlanner`）：
   - **中继只转发密文字节**：Mac 在 `127.0.0.1` 随机端口额外启动 TLS-PSK 监听器，手机也在本机随机端口启动仅接受本机连接的监听器。两端的桥接器分别用 `URLSessionWebSocketTask` 连接自部署中继，再把 WebSocket 二进制帧与本地 TCP 字节流双向对接。这样中继看不到画面、输入或配对密钥，手机与 Mac 之间仍复用原有 TLS-PSK、HMAC 双向认证、协议解码和硬件解码路径，而不为中继另写一套会话协议。
   - **房间号与访问令牌分离**：房间号由 `HKDF-SHA256(masterSecret, salt="koala-relay-room-v1", info="room")` 取 32 字节并编码为 64 位小写十六进制，中继无法由房间号反推主密钥；可选令牌只放在 `Authorization: Bearer` 请求头。配对串可携带 `relay` 与 `relay_token`，iOS 把中继配置和令牌存入钥匙串，`SavedMacHost` 的 `UserDefaults` 编码键不包含这些字段；同一 Mac 的旧配对串没有中继参数时保留已有配置。日志与设置页不展示令牌或完整房间号。
   - **配对前暂存与双向反压**：Mac 每房间保持一条待命连接，收到 `paired` 后先补新待命再连接本机 TLS 监听器；手机收到本地 TLS 的 `ClientHello` 后先在最多 64 KiB 的缓冲区暂存，必须等 `paired` 才能向中继发送二进制数据。转发器按 64 KiB 分块，TCP→WebSocket 方向最多允许 256 KiB 在途字节，另一方向等待本地写完成后再读下一条消息，避免中继或弱网积压无限增长。手机不额外发送 WebSocket ping，沿用应用层每秒心跳与中继保活。
   - **300 ms 竞速与 USB 优先**：未配置中继时仍只创建原来的单条直连通道。配置中继后先发起局域网直连，300 ms 内未完成 TLS 与 HMAC 认证则并发启动中继；若局域网提前失败则立即启动中继。每条候选链路独立保存认证随机数、通道、超时与桥接状态，先完成认证的链路晋升，另一条和未触发的计时器立即取消；USB 连入仍走原有独立监听入口并取消其他候选链路。回环配对串无论是否带中继都先进入 USB 监听，绝不向手机自己的回环地址发起局域网候选；默认给 USB **2 秒宽限期**（Mac 的 usbmuxd 首次尝试约在 0.8 秒、之后每 1.5 秒重试），宽限期内 USB 完成认证就不创建中继，超时后仅启动中继兜底。中继连接期间也保留 USB 监听，插线后由同一入口抢占；USB 会话断开则重新经过宽限期再转入既有自动重连。`--force-relay` 只在显式传入时跳过 USB 与局域网直连，用于中继验收。
   - **重连与错误策略**：Wi-Fi、蜂窝和前后台切换复用原有网络路径监测及退避重连。中继 `4404`（Mac 不在线）与 `4429`（连接数超限或被替换）按既有梯度退避，HTTP 401、房间号错误和认证失败不自动重试；`4413`、不可达和协议错误均映射为不含敏感信息的中文原因。Mac 待命连接自身使用 1 秒起、最长 30 秒的指数退避，并在网络恢复时立即重建。

12. **连接阶段与隐私诊断**（`ConnectionDiagnostics`、`KoalaSessionClient`）：
   - **分阶段且以首帧为成功边界**：局域网按「连接 Mac → 端到端认证 → 等待首帧 → 可操作」、中继按「连接中继服务器 → 等待 Mac 上线 → 端到端认证 → 等待首帧 → 可操作」、USB 按「等待 Mac 经 USB 连入 → 端到端认证 → 等待首帧 → 可操作」记录。竞速期间展示进度最远的一路，失败原因仍由既有竞速决策选择并带上同一路阶段；每条路径的第一个真实失败锁存，后续断开回调不能覆盖。认证或收到显示配置都不记为「可操作」，只有首帧成功解码并交付显示才记录完成和本次耗时；这只是诊断阶段，不改变现有连接、重试与退避状态机。
   - **内存事件与导出边界**：诊断仅保留最近 20 条内存事件，导出包含版本、系统与机型、链路指标、中继主机名和状态、重连次数、连接耗时及事件时间线；不包含配对串、配对密钥、令牌、完整房间号、随机数、解锁密码、输入文字、剪贴板正文或物理显示器名称，房间号默认不导出。最终文本还会遮蔽当前会话已持有的敏感值，防止异常错误文案意外带出这些内容。接收码率按最近 1 秒视频帧数据计算，重连次数按本次 App 运行累计。「显示器尺寸」的倍率与设置页共用 `DisplaySourceScaleFormatter`，保留最多两位小数并去除尾零。

13. **物理显示源、运行期记忆与 ready 确认**（`MacStreamServer`、`KoalaSessionClient`、`TouchGestureOverlayView`）：
   - **初始双路径与内存恢复**：认证响应直接携带初始目标。物理目标由 Mac 直接采集，不创建虚拟屏或重拉窗口；虚拟目标保持原建屏、首帧和窗口恢复路径，不增加 ready。手机冷启动默认虚拟屏，成功选择且 ready 已交给有序通道后才按配对密钥的完整 SHA-256 更新 `preferredDisplaySourceByMac`；该字典和失败计数只在当前 App 运行内存中保存，认证成功后仅请求目录，不重复自动选择。
   - **切换屏障与七步清理**：收到新的非零 `changeID` 后，手机依次禁止输入和再次选择、清空 `CADisplayLink` 合并缓冲且不 flush、复用 `stopMomentumScrollIfNeeded()` 停止惯性、通过触控覆盖层统一取消拖拽和长按、丢弃其他未发普通输入、应用配置并清除旧画面/缩放/指针和解码器代次，最后在同一有序通道发送 ready。主线程帧发布不额外跨队列，避免旧帧越过清理。重复或旧 `changeID` 不重复确认；ping、心跳、文件、声音和解锁不经过普通输入屏障。
   - **失败防循环与断线分类**：同一 Mac、同一物理屏的采集失败、ready 超时和非本机原因的确认前断线累计两次后，记忆清回虚拟屏并显示最近原因；只有该物理屏自己的成功 ready 清零，失败后的虚拟屏 ready 不清零。本机切后台、锁屏、正常断屏回退和目标已消失不累计失败，后两者清回虚拟屏并显示指定中文。旧目录结果和初始物理屏尚未确认时均不能提前解除屏障。
   - **界面与坐标一致性**：协议 7 的「显示内容」位于「显示尺寸」之前，虚拟屏固定第一项；物理屏显示名称、点尺寸、渲染像素和主屏标记，同名屏附 ID。物理屏模式下三档只更新保存值和视口，切回虚拟屏后应用最新档位。任意物理画面均按宽高比居中，横屏画面在竖屏手机出现上下黑边，竖屏画面在横屏手机出现左右黑边；黑边输入被拒绝，内容矩形、光标和输入坐标使用同一变换。

---

## 5. 双向文件收发与背压

- **目录与生命周期**：Mac 默认以 `~/Koala` 为根目录，也可用 `serve --files-dir <目录>` 指定，根目录下分别为「收件箱」和「发到手机」，只在首次接收或列出时创建；`serve --no-files` 完全关闭并返回中文原因。启用文件传输时，Mac 控制器启动会清理已存在「收件箱」中的普通 `.koala-part` 残留，不为清理创建目录。手机下载先写入 App 临时目录，校验成功后才移动到 Koala Documents，通过 `UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace` 出现在「文件」App 的「我的 iPhone › Koala」中，也可直接调用系统分享；App 启动清空导入、上传和下载暂存目录，并删除旧版本可能留在 Documents 的 `.koala-part`。
- **完整性优先于完成状态**：每个方向同时只有一个活动传输，其余保持队列。发送端以 `64 KiB` 为最大块大小增量计算 SHA-256，已发送未确认最多 `256 KiB`，接收方累计确认后才继续读取；只有接收方核对文件总字节数与 SHA-256 均一致才进入完成状态。双方还会核对最终回执摘要，摘要不一致、偏移错误、取消、断开或会话替换都会删除 `.koala-part` 临时文件。接收成功先关闭文件，再原子改名为最终文件；同名使用「名字 (2).扩展名」形式。单文件最大 `2 GiB`，不做断点续传和后台传输，App 进入后台会中断活动传输。
- **文件安全边界**：Mac 接收时只取文件名最后一段，移除路径分隔符、冒号、NUL 和控制字符，拒绝空名、`.` 和 `..`，超长时保留扩展名按 UTF-8 边界截断。可用空间小于文件大小加 `1 GiB` 时预先拒绝。列表通过 `lstat` 只纳入直接放置的普通文件，排除目录、符号链接、隐藏文件和 `.koala-part`，按修改时间倒序且最多返回 `500` 条；下载重新以 `O_NOFOLLOW` 打开并用 `fstat` 复核普通文件类型、大小和纳秒修改时间，任一项与列表快照不同即返回「文件已变化，请刷新」。
- **不阻塞控制的公平发送**：`FairMessageTransportChannel` 把文件开始、数据块和结束放进同一条有序文件通道，同一时刻最多一个文件消息提交到底层，因此结束不会越过数据；心跳、输入、ACK、取消与结果等控制消息可越过尚未提交的数据块，同时保持它们自身的相对顺序。该通道包装局域网、中继和 USB 的既有传输，不增加视频或音频的全局串行化；POSIX 写入另用串行写队列保证提交顺序。主动关闭或底层断开都会让未完成的文件发送恰好失败一次，并保留原断开通知语义。Mac 的发送完成错误回调统一切回文件控制器串行队列，再按会话和传输实例确认；已移除会话的迟到错误直接忽略，不重新创建状态。
- **手机入口与临时 URL 所有权**：竖屏顶栏和横屏侧栏在剪贴板前提供文件按钮。文件面板使用系统文档多选、照片原始文件选择与 Mac 文件列表，显示进度、速度和当前链路；系统分享或 `onOpenURL` 收到的文件在未连接时内存排队，认证到协议 6 后自动发送，协议 5 及更旧 Mac 显示不支持。文档选择回调、照片 `FileRepresentation.importing` 和 `onOpenURL` 都在系统临时 URL 失效前同步复制到 Koala 自有导入目录，security-scoped 资源在复制结束后立即释放；准备上传时直接移动这份自有副本，不再复制第二次，失败和取消均清理暂存文件。连接状态在主线程和 I/O 串行队列各保存一份，界面初始状态只读主线程副本。日志和诊断不包含文件名或路径。

---

## 6. 已知限制（v1 范围边界）

- **音频仅支持 Mac 到手机的单向系统声音**：暂不支持手机声音或麦克风回传到 Mac；后台会停止播放，回到前台后按保存的开关恢复。
- **三指桌面切换依赖 macOS 默认调度中心快捷键**：三指左右/上下滑在 Mac 端通过合成 `⌃←`、`⌃→`、`⌃↑`、`⌃↓` 实现，要求「系统设置 → 键盘 → 键盘快捷键 → 调度中心」对应四项快捷键保持开启（系统默认开启）。
- **锁屏远程解锁受系统安全输入机制约束**：已提供基于会话密钥加密与物理键码反查的锁屏远程解锁链路；但 macOS 的安全输入机制或锁屏环境可能限制向锁屏密码框注入合成 HID 按键，具体解锁效果仍需用户在真机锁屏场景下完成最终验证。
- **单显示源单活跃会话**：同一时刻服务一台手机连接，并采集一个虚拟屏或物理屏；新认证连接接入时会平顺接管并关闭旧连接。显示源偏好只在本次 App 运行内记忆，重启 App 后回到手机比例虚拟屏。
- **跨公网连接需要可达的自部署中继或既有虚拟组网**：Koala 不内置默认中继地址，也不内置第三方 VPN SDK。配置 `serve --relay-config` 后可经用户自己的 WebSocket 中继连接；仍可在 iOS 连接页填写用户自有的 Tailscale / WireGuard 地址进行直连，并由局域网与中继竞速自动选择可用路径。
- **部分固定最小宽度的桌面应用**：窗口最小宽度大于当前显示宽度时，服务端先按手机比例放大虚拟显示器，长边到 `1420 pt` 后再仅放宽宽度（最多 `1420 pt`），此时手机端上下留黑边（黑边内直接触控不发送）且该档位下文字变小；窗口最小宽度超过 `1420 pt` 时贴手机屏左上角放置，右侧超出部分会落到相邻屏幕并在提示中说明。
- **Mac 锁屏时不能操作窗口**：锁屏期间辅助功能列不出任何窗口，拉窗口、归还和重新拉回都不会生效。
