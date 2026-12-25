# Koala

[English](README.md)

Koala 让你用 iPhone 通过 USB、局域网或自部署中继查看和控制一台 Mac。项目由 Mac 端服务、iOS App、共享 Swift 包和一个小型 Go WebSocket 中继组成。

## Koala 适合你吗？

如果你有一台 Mac 和一部 iPhone，想在手机上查看和控制这台 Mac，Koala 适合你：在桌边用数据线连接，在同一网络内直连，或者通过你自己运行的中继从其他网络连接。Mac 菜单栏 App 以签名并公证的安装包发布（见 [Mac 菜单栏 App](#mac-菜单栏-app)）；其余部分需要从源码构建，把自己构建的 iPhone App 安装到真机还需要你自己的 Apple 签名身份。

以下情况不适合使用 Koala：

- 你想控制 Windows 或 Linux 电脑，或者你没有 Mac。服务端只能运行在 macOS 26 及以上。
- 你想用 iPad 或 Android 手机。App 只为 iPhone 构建，要求 iOS 18 及以上。
- 你想不运行任何服务器或 VPN 就从任何地方连到 Mac。Koala 没有公共中继。
- 需要多人同时观看同一台 Mac。Mac 同一时间只服务一部手机，新连接会结束之前的会话。

## 三步上手

**1 · 启动 Mac 端。** 构建命令行服务，并以启用 USB 的方式启动：

```bash
swift build
.build/debug/koala-mac serve --usb
```

按提示授予「屏幕录制」和「辅助功能」权限；从终端启动时，这两项权限要授予终端 App。详见[首次运行与 macOS 权限](#首次运行与-macos-权限)。如果想改用菜单栏 App，可以安装发布版或自己构建，见 [Mac 菜单栏 App](#mac-菜单栏-app)。

**2 · 安装 iPhone App。** 把 `Config.example.xcconfig` 复制为 `Config.xcconfig`，把 `DEVELOPMENT_TEAM` 和 `KOALA_BUNDLE_ID_PREFIX` 设为你自己的值。运行 `make generate`，打开 `Koala.xcodeproj`，在你的 iPhone 上运行 `KoalaiOS` scheme。

**3 · 配对并连接。** 在 iPhone App 里扫描 `serve` 打印的二维码，然后用数据线把 iPhone 连到 Mac。想通过 Wi-Fi 连接时改为运行 `koala-mac serve --lan`；跨网络连接请部署[中继](relay/README.zh-CN.md)。

## 连接方式一览

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/architecture-zh-dark.svg">
  <img src="docs/images/architecture-zh.svg" width="960" alt="Koala 的连接路径：iPhone 可以通过 USB 数据线（明文 TCP 加 HMAC 认证）、局域网（TLS 1.2 PSK）或你自己部署的 koala-relay 连接 Mac；中继只转发 TLS 1.2 PSK 密文。">
</picture>

每条连接都先用配对密钥派生的密钥做 HMAC-SHA256 双向挑战应答认证。局域网监听和中继路径还会运行 TLS 1.2，预共享密钥同样由配对密钥派生。USB 路径使用明文 TCP 加 HMAC 认证，没有 TLS。详见[连接方式](#连接方式)和 [SECURITY.md](SECURITY.md)（英文）。

## 功能

- **低延迟画面串流。** Mac 用 ScreenCaptureKit 采集一块显示器，用 VideoToolbox 硬件编码（默认 HEVC，可回退 H.264），最高 120 fps，并根据手机上报的网络统计调整帧率和码率。
- **虚拟屏或物理屏作为显示源。** 默认通过私有 `CGVirtualDisplay` API 创建与手机同宽高比的 HiDPI 虚拟显示器；在协议 7 会话中，手机也可以改选 Mac 上现有的物理显示器。
- **触控与键盘输入。** iPhone App 提供触控板和直接触控两种模式、惯性滚动、带 Mac 快捷键栏的悬浮键盘、外接硬件键盘转发，以及剪贴板同步按钮。
- **窗口与应用。** 可以把 Mac 上的窗口拉到手机画面里，会话结束时归还原位；应用切换面板列出正在运行的应用及其图标。
- **系统声音。** 可以把 Mac 的系统声音串流到手机（只支持 Mac 到 iPhone 单向）。
- **文件收发。** 手机可以向 Mac 发送文件、从 Mac 下载文件，并用 SHA-256 校验完整性。
- **远程解锁。** Mac 锁屏时，手机可以用按会话派生的密钥加密后发送解锁密码。
- **多台 Mac。** 一台手机可以配对并切换多台 Mac。
- **三种连接路径。** 通过 `usbmuxd` 的 USB、启用 TLS-PSK 的局域网直连，以及只转发加密字节的自部署 WebSocket 中继。

## 系统要求

| 组件 | 要求 |
| --- | --- |
| Mac 端 | macOS 26 及以上 |
| iPhone App | iOS 18 及以上 |
| Xcode | Xcode 27（提供 Swift 6 工具链与 macOS 26、iOS SDK） |
| XcodeGen | 2.48 及以上，用于从 `project.yml` 生成 `Koala.xcodeproj` |
| Go | 1.27.4（见 `relay/go.mod`），仅构建和测试 `relay/` 时需要 |

Swift 包（`Package.swift`）声明的平台为 macOS 26 和 iOS 18。XcodeGen 可以用 Homebrew 安装（`brew install xcodegen`）。

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `Sources/KoalaShared` | 二进制协议、配对与密钥派生、TLS-PSK 传输、中继传输、音频、文件传输、usbmuxd 编解码 |
| `Sources/KoalaMacKit` | Mac 服务核心：显示采集、编码、输入注入、窗口、虚拟显示器、USB 连接器、中继桥接 |
| `Sources/KoalaMacCLI` | `koala-mac` 命令行工具 |
| `Sources/CVirtualDisplay` | 私有 `CGVirtualDisplay` API 的 Objective-C 桥接 |
| `ios/StreamCore`、`ios/Interaction`、`ios/App` | iOS 会话层、SwiftUI 界面、App 入口 |
| `mac/App` | Koala macOS 菜单栏 App |
| `relay/` | Go WebSocket 中继 `koala-relay` |
| `website/` | 项目网站：首页、隐私政策和支持页 |
| `appstore/` | App Store 商店文字、审核备注和合规问答 |
| `Tests/`、`ios/Tests/` | SwiftPM 与 iOS 单元测试 |
| `docs/` | 参考文档、子系统说明、代码规范、设计系统说明 |

## 从源码构建

在仓库根目录运行命令。`Makefile` 封装了常用步骤：

```bash
make generate     # xcodegen generate
make build-mac    # swift build
make test-mac     # swift test
make build-ios    # 先 xcodegen generate，再做无签名通用 iOS 构建
make test-relay   # relay/ 下运行 go vet 和 go test -race
make build-relay  # 交叉编译 koala-relay 到 relay/dist/
make test-scripts # 泄漏扫描脚本、网站构建脚本和 Mac 发布脚本的测试
make leak-scan    # 把 HEAD 导出为公开快照并做泄漏扫描
make check        # 依次执行 build-mac、test-mac、build-ios、test-relay、test-scripts
make check-all    # 先执行 check，再在模拟器上运行 iOS 测试
```

不用 `make` 的等价命令：

```bash
xcodegen generate
swift build
swift test
xcodebuild build -project Koala.xcodeproj -scheme KoalaiOS \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
(cd relay && go vet ./... && go test -race ./...)
```

`Koala.xcodeproj` 由 `project.yml` 生成，不纳入版本控制，不要手工修改。要在模拟器上运行 iOS 测试（不传 `IOS_SIMULATOR` 时，自动选最新 iOS 运行时上第一台可用的 iPhone 模拟器）：

```bash
make test-ios IOS_SIMULATOR="iPhone 17"
```

### 本地配置

签名身份、Apple Team ID 和 Bundle ID 前缀从 `Config.xcconfig` 读取，该文件被 git 忽略。没有它时工程仍可用占位标识做无签名构建（Bundle ID 前缀 `com.example.koala`，不指定 Team）。要构建到真机或安装自己的副本：

```bash
cp Config.example.xcconfig Config.xcconfig
```

填入自己的值后运行 `make generate`，可用键名见 `Config.example.xcconfig`。

### Mac 菜单栏 App

Koala.app 的发布版在本仓库的发布页面上，标签为 `mac-v<版本号>`，附带 DMG、装着同一个 App 的 ZIP 和 `SHA256SUMS`。发布版使用 Developer ID 签名并经过 Apple 公证，支持搭载 Apple 芯片、macOS 26 及以上的 Mac。安装步骤：

1. 打开 DMG，把 Koala 拖进「应用程序」文件夹。只有放在「应用程序」里，「开机时自动打开」才会生效。
2. 从「应用程序」打开 Koala，在设置窗口里授予「屏幕录制」和「辅助功能」权限（见[首次运行与 macOS 权限](#首次运行与-macos-权限)）。
3. 用 iPhone App 扫描它显示的二维码。

如果之前用过自己构建的 Koala.app，装上发布版后要重新授予这两项权限，换回自己构建的版本时也一样：macOS 把权限绑定在 App 的签名上，签名一变权限就不再生效，即使「系统设置」里 Koala 仍显示为已允许。请在「系统设置 > 隐私与安全性」里，分别在「屏幕录制」和「辅助功能」（macOS 27 起叫「设备控制和数据访问」）中选中 Koala，点减号移除，再打开 Koala 重新授予。之后的发布版会保留权限。配对不受影响，因为密钥保存在 `~/Library/Application Support/Koala/`。

自己构建时，`scripts/build-koala-mac-app.sh <输出目录> [--unsigned]` 会生成工程、以 Release 构建 `KoalaMac` scheme，并把 `Koala.app` 复制到 `<输出目录>`。带 `--unsigned` 时跳过代码签名；不带时脚本会校验签名。发布版由 `scripts/release-koala-mac-app.sh` 制作，见 [Releasing the Mac app](docs/code-standards.md#releasing-the-mac-app)。

## 首次运行与 macOS 权限

Mac 端需要两项 macOS 权限：

- **屏幕录制**（`CGPreflightScreenCaptureAccess`），用于采集画面。
- **辅助功能**（`AXIsProcessTrusted`），用于注入指针和键盘事件。macOS 27 起，「系统设置」里叫「设备控制和数据访问」。

菜单栏 App 会在设置窗口中引导你完成这两步，并大约每 2 秒复查一次，两项都授予后自动启动服务。命令行服务在启动时检查同样两项权限、打印状态，缺失时给出警告。

macOS 按 App 的代码签名记录这两项权限。Koala.app 换成签名方式不同的副本后（例如自己构建的版本换成发布版），要在「系统设置」的两个列表里移除 Koala 再重新授予，见 [Mac 菜单栏 App](#mac-菜单栏-app)。

把 App 放进「应用程序」文件夹后，「开机时自动打开」才会生效。菜单栏菜单提供显示配对二维码、重新启动服务、打开收发文件夹，以及「接电源时不让 Mac 睡眠」开关。

## 配对

首次启动时，Mac 在 `~/Library/Application Support/Koala/pairing.key` 生成 256 位随机主密钥（文件权限 `0600`）。配对串由该密钥派生，格式如下：

```
koala://pair?v=<协议版本>&host=<主机>&port=<端口>&tls=<0|1>&key=<64 位十六进制>&name=<名称>[&usb=1][&usb_port=<端口>][&relay=<地址>][&relay_token=<令牌>]
```

- 命令行服务把配对串和 UTF-8 字符二维码打印到终端；`serve --pairing-out <路径>` 还会把配对串写入文件。
- 菜单栏 App 在设置窗口和菜单项「显示配对二维码…」中显示同一个二维码。

在 iPhone App 里扫码、粘贴配对串或手动输入密钥都可以完成配对。手机会保存自己的密钥副本和这台 Mac 的记录，之后的连接都基于该密钥做 HMAC-SHA256 双向挑战应答认证。

## 运行 Mac 服务端

命令行服务是可执行文件 `koala-mac`（`swift build` 后在 `.build/debug/` 或 `.build/release/` 中）：

```bash
koala-mac serve                 # 仅本机回环：127.0.0.1:47800
koala-mac serve --usb           # 增加 usbmuxd USB 通道（设备侧端口 47801）
koala-mac serve --lan           # 监听局域网，启用 TLS-PSK 与 Bonjour
koala-mac serve --lan --relay-config /path/to/relay.json
```

`serve` 常用选项：

| 选项 | 含义 |
| --- | --- |
| `--port <端口>` | 监听端口，默认 `47800`。不带 `--lan` 时只绑定 `127.0.0.1`。 |
| `--lan` | 监听所有网卡，强制启用 TLS 1.2 PSK（密钥由配对密钥派生），并广播 Bonjour 服务 `_koala._tcp`。 |
| `--usb`、`--usb-port <端口>` | 通过 `/var/run/usbmuxd` 连接插线的 iPhone；设备侧端口默认 `47801`。 |
| `--relay-config <文件>` | 启用自部署 WebSocket 中继。JSON 文件：`{"url": "wss://relay.example.com/koala-relay", "token": "..."}`，`token` 可省略。 |
| `--codec <hevc\|h264>` | 首选硬件编码格式，默认 `hevc`；客户端不支持时自动回退 `h264`。 |
| `--files-dir <目录>` | 文件收发根目录，默认 `~/Koala`。 |
| `--no-files` | 完全关闭文件传输。 |
| `--no-audio` | 关闭 Mac 到手机的系统声音采集。 |
| `--data-dir <目录>` | 密钥存储目录，默认 `~/Library/Application Support/Koala`。 |

完整参数列表见 [docs/reference.md](docs/reference.md#koala-mac)（英文），包括诊断用参数、`probe` 测试客户端、`testpattern`、`diagnose` 和 `--version`。

### 菜单栏 App

Koala.app 启动的服务只监听 `127.0.0.1:47800`，并默认启用 USB。如果 `~/.config/koala/relay.json` 存在，它会加载该中继配置，新生成的配对串会带上中继设置。菜单栏 App 不开放局域网监听；需要局域网直连时，请运行 `koala-mac serve --lan`（可同时加 `--usb`）。

## 连接方式

### USB

运行 `serve --usb`（或直接使用默认启用 USB 的菜单栏 App），用数据线连接 iPhone。Mac 通过 `/var/run/usbmuxd` 发现手机并连接到手机上的本机监听器，Mac 侧不需要知道手机的地址。以 USB 模式生成的配对串附带 `usb=1`（设备端口不是 `47801` 时还附带 `usb_port`）。在真机上，目标是回环地址（`127.0.0.1`）的配对串会直接保存密钥并等待 USB 连接，不会去连手机自己的回环地址。直连失败且已开启 USB 自动连接、密钥已保存时，App 会自动回退到 USB 监听。App 默认开启 USB 自动连接。

### 局域网

运行 `serve --lan`，扫描终端打印的配对串或二维码。该监听器强制使用 TLS 1.2 PSK，并通过 Bonjour 广播 `_koala._tcp`，因此已配对的手机也能在局域网列表中找到这台 Mac。iPhone 和 Mac 不在同一网段时，用户自己管理的 VPN（例如 Tailscale 或 WireGuard）也可以作为局域网路径直连。

### 自部署中继

Koala 不内置中继服务器。需要跨网连接时，用 `relay/` 部署你自己的 `koala-relay`。中继指南 [relay/README.zh-CN.md](relay/README.zh-CN.md)（英文版为 [relay/README.md](relay/README.md)）介绍了编译或下载二进制、令牌、systemd、Caddy 和 Nginx，以及中继的参数和关闭码。在 Mac 上通过 `~/.config/koala/relay.json`（菜单栏 App）或 `--relay-config`（命令行服务）配置中继地址和可选的 Bearer 令牌。中继只转发 Mac 与手机之间端到端 TLS-PSK 加密后的字节流。配置了中继且局域网也可达时，App 同时尝试两条路径，谁先完成认证就用谁；USB 仍然优先。

## 隐私

- 屏幕画面、声音、输入、剪贴板和文件只在你的 Mac 和 iPhone 之间传输。经局域网和中继传输时，数据用 TLS 1.2 加密，密钥由配对密钥派生。经 USB 传输时，数据以明文 TCP 通过数据线传输，有 HMAC 认证，但不加密。
- 你配置的中继只转发端到端加密后的字节，无法读取会话内容；中继也不记录令牌、完整房间号或转发的数据。
- Koala 没有遥测。代码里没有分析、追踪或崩溃上报功能，也没有第三方 Swift 包；中继唯一的依赖是 `gorilla/websocket`。两个 App 只连接彼此（通过 USB、局域网和 Bonjour 发现）以及你配置的中继。iPhone App 的隐私清单（`ios/App/PrivacyInfo.xcprivacy`）声明不追踪、不收集任何数据。
- 连接诊断信息只留在手机上。「复制诊断信息」会把脱敏后的报告放到剪贴板，不会发送到任何地方。

每个文件和设置存放在哪里，见 [docs/reference.md](docs/reference.md#files-and-stored-state)（英文）。

## 安全

设计、威胁模型、密码学细节和已知限制见 [SECURITY.md](SECURITY.md)。命令行服务端会按设计把配对串打印到终端；菜单栏 App 的日志文件和诊断导出会隐去配对密钥、解锁密码、中继令牌和完整的中继房间号。已知例外见 SECURITY.md。

## 文档

| 文档 | 内容 |
| --- | --- |
| [docs/reference.md](docs/reference.md) | `koala-mac` 和 `koala-relay` 的全部参数、全部协议消息，以及 Koala 存储的每个文件和设置（英文） |
| [relay/README.zh-CN.md](relay/README.zh-CN.md) | 部署 `koala-relay`：二进制、令牌、systemd、反向代理 |
| [docs/subsystems/](docs/subsystems/) | 协议与配对、Mac 服务端、iOS 客户端、USB、中继 |
| [DESIGN.md](DESIGN.md) | 架构与设计说明 |
| [docs/code-standards.md](docs/code-standards.md) | 代码规范 |
| [docs/design-system.md](docs/design-system.md) | iOS 设计系统 |
| [CHANGELOG.md](CHANGELOG.md) | 面向使用者的变更记录 |
| [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) | 第三方组件 |

## 贡献

构建、测试和提交拉取请求的方法见 [CONTRIBUTING.md](CONTRIBUTING.md)。安全问题请按 [SECURITY.md](SECURITY.md) 私下报告。

## 许可证

Koala 以 MIT 许可证发布，见 [LICENSE](LICENSE)。
