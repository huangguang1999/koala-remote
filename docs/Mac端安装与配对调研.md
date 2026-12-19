# Mac 端安装、授权与配对调研（2026-12-17）

## 一、起因

在手机上装好 TestFlight 版后，要把 Mac 接进来。按 Koala 现在的做法，使用者要做这几步：

1. 把 `koala-mac` 和 `koala-start.command` 两个文件复制到 Mac 上，再手写 `~/.config/koala/relay.json`（中继地址和令牌）。
2. 在「终端」里运行脚本。这个终端窗口要一直开着，关掉服务就停。
3. 在「系统设置 → 隐私与安全性」里给「终端」打开屏幕录制和辅助功能。授权记在终端名下，以后在终端里跑的任何程序都带着这两项权限。
4. 用手机扫终端里打印出来的二维码。

实际使用中的反馈是这种流程「很麻烦」，因此调研口碑好的产品是怎么让连接变方便的。

## 二、各产品的做法

| 产品 | Mac 端怎么装 | 权限怎么引导 | 手机怎么找到 Mac、怎么配对 | 不在同一网络时 | 常驻与防睡眠 |
|---|---|---|---|---|---|
| Yosei（最接近 Koala：iOS 26 + Mac 26，TestFlight 公测） | 手机 App 里点「Set Up a Mac」，用 AirDrop、信息或邮件把 Mac 版下载链接发到 Mac；签名并公证，自动更新；不上 Mac App Store，因为要加虚拟显示器和麦克风 | 首次运行依次请求屏幕录制、辅助功能、Yosei 麦克风，外加可选的 Tailscale 步骤 | 通过 USB 或 Wi-Fi 自动发现；输入 Mac 上显示的 6 位码，只配对一次 | Tailscale；没有 Yosei 账号和服务器 | 文章未提；Mac 必须开着并联网 |
| Jump Desktop Connect | 下载安装 | 6.10.33 起内置权限助手，之后可在「设置 → 诊断 → Check macOS Permissions」重新打开；要屏幕录制、辅助功能、后台运行，无人值守时还要「远程桌面」类权限 | 两端登录同一账号，Mac 自动出现在列表 | 账号 + 厂商中转 | 后台运行 |
| Screens 5（5.8.8 起） | Mac 版 Screens 内置远程访问（macOS 14+），不用另装服务端 | — | 登录 Screens Connect 账号后 Mac 出现在列表；局域网里的 Mac 出现在「附近」分区，不需要账号 | 账号 | 有「Keep Mac Awake」选项 |
| Parsec | 安装 App | Host 页用黄色列出缺少的权限；授权后重启 Parsec，再打开「Hosting Enabled」 | 账号 | 账号 | Mac 睡眠就连不上，文档提醒去电池设置里关掉睡眠 |
| Chrome 远程桌面 | 网页上点「设置」，给电脑起名、设 PIN，再装主机组件 | 装完 macOS 弹出屏幕录制和辅助功能请求 | 同一 Google 账号 + PIN | Google 中转 | — |
| RustDesk | 拖进「应用程序」 | App 把用户带到对应设置页；常见问题是授权后仍报警告，要删掉重加或用 `tccutil reset` 重置 | ID + 密码 | 公共或自建中转 | — |
| UU 远程 | 安装 App | 安全页有「允许本设备被控」勾选（来自评测文章，未核实官方文档） | 两端登录同一账号后自动识别设备，不用每次输入设备码 | 账号 | — |
| Moonlight + Sunshine | 安装 Sunshine | — | 局域网自动出现在列表；手机显示 4 位 PIN，在主机网页里输入 | 需自行组网 | — |
| TeamViewer | 安装 App | 文档明确：这些权限不能远程授予，必须在被控 Mac 本机操作；企业可用 MDM 描述文件预授权，但屏幕录制仍要用户本人打开 | 账号或 ID | 账号 | — |

## 三、共性结论

1. **Mac 端是一个正经的 App，不是终端命令。** 大多常驻菜单栏、开机自启，不需要开着某个窗口。权限记在 App 自己名下。
2. **权限引导做成 App 里的清单。** 每项一个按钮直达对应设置页，App 自动检测，授权后打勾；屏幕录制授权后需要重开 App，App 会提示。没有任何产品能跳过「用户在 Mac 前亲手打开开关」这一步，能做的只是把它变成两次点击。
3. **配对只要一步。** 两类做法：一是账号（Jump、Screens、Parsec、Chrome、UU），二是局域网或 USB 自动发现 + 短码（Yosei 6 位码、Moonlight 4 位 PIN）。没有账号体系的产品都走第二类。
4. **外网连接不需要用户编辑配置文件。** 要么厂商中转跟着账号走，要么接入 Tailscale。
5. **「去哪下载 Mac 版」由手机解决。** Yosei 在手机里直接把下载链接发到 Mac。
6. **防睡眠是 App 里的一个开关**（Screens 的 Keep Mac Awake），不是让用户自己去改系统设置。

## 四、Koala 自身的限制和已有基础

- **不能上 Mac App Store。** Mac 端用私有接口 CGVirtualDisplay 建虚拟显示器（`Sources/CVirtualDisplay`），还要模拟键盘鼠标事件，沙盒不允许。这一点和 Yosei 相同，只能在 App Store 外分发。
- **给别人分发需要 Developer ID 证书和公证。** 公证（notarization）是苹果对 App Store 外分发软件做的自动安全扫描。只有 Apple Development 和 Apple Distribution 证书不能用于 App Store 外的分发，还需要单独创建免费的 Developer ID Application 证书，由 Apple 开发者账户持有人创建。
- **只给自己的 Mac 用，可以先不公证。** 直接拷贝过去的文件（如通过 ssh、scp 或局域网共享）不带隔离标记，Gatekeeper（macOS 检查下载软件来源的机制）不会拦；通过 AirDrop 或浏览器下载的文件会被拦。
- **授权跟签名身份绑定。** TCC（macOS 的隐私权限数据库）按 App 的签名身份记录授权。用固定证书签名，App 更新后授权保留；临时签名（ad-hoc）每次重新编译都要重新授权。
- **macOS 27 新增了独立的「远程桌面」隐私项。** 它和「屏幕与系统录音」分开，目前没有公开接口能静默查询它的状态（苹果 DTS 工程师在论坛确认）。论坛里的例子是持有特殊授权（persistent-content-capture）的远控软件。在 macOS 27 的机器上，Koala 目前只靠屏幕录制权限就能工作；macOS 26 的机器没有这一独立权限项。先记下，做 App 时在 macOS 27 上实测一次。
- **已有基础。** 手机端已经会用 Bonjour（苹果的局域网服务发现协议）找 Mac（`ios/StreamCore/SavedHostStore.swift` 里的 NWBrowser），Mac 端加 `--lan` 时会广播；配对串已经能携带中继地址和令牌（`Sources/KoalaShared/PairingSecurity.swift`）。

## 五、建议方案

### 第一步：Koala for Mac 菜单栏 App（解决终端和授权两个痛点）

- 把现有的 serve 包成一个 `.app`，常驻菜单栏，复用 KoalaMacKit，协议不变。
- 首次打开显示引导窗口：屏幕录制、辅助功能两项清单，每项有「打开系统设置」按钮直达对应页面，App 每秒检测一次，授权后自动打勾；屏幕录制授权后提示并提供「重新打开 Koala」按钮。
- 同一个窗口显示配对二维码，不再在终端里打印。
- 菜单里有：连接状态、显示配对二维码、开机自动启动（SMAppService.mainApp，macOS 13 起的官方登录项接口）、接电源时保持唤醒、退出。
- 中继配置在 App 里填，不用手写 json。
- 用固定的 Apple Development 证书签名，更新后授权保留。给自己的 Mac 用时，直接拷贝应用文件即可。
- 做完后使用者只需要：打开 Koala.app，在引导窗口点两次「打开系统设置」并打开开关，手机扫码。之后开机自动运行。

### 第二步：免扫码配对，手机把中继配置带过去

- 手机和 Mac 在同一 Wi-Fi 或用 USB 连着时，手机首页自动出现「附近的 Mac」。点一下，Mac 显示 6 位码，手机输入后完成配对。短码配对要用 PAKE（一类用短口令协商出强密钥的协议，Yosei 用的是其中的 CPace），需要单独设计和评审。
- 配对后手机把已有的中继地址和令牌通过加密通道发给新 Mac，新 Mac 不用再配置中继。

### 第三步：给别人用

- 创建 Developer ID Application 证书，构建签名、公证并装订（staple）好的 DMG 安装包。
- 手机 App 加「设置一台 Mac」，用系统分享面板（AirDrop、信息、邮件）把下载链接发到 Mac。
- 加自动更新（例如 Sparkle 框架）。
- 下载地址要能公开访问。如果代码仓库是私有的，GitHub Release 不能匿名下载，需要把安装包放到可公开访问的托管地址。

## 六、来源

- Yosei：[iThinkDiff 介绍](https://www.ithinkdiff.com/yosei-remote-desktop-app-mac-iphone-duo/)
- Jump Desktop：[Connect 权限说明](https://support.jumpdesktop.com/hc/en-us/articles/14343257696269)、[社区帖：权限助手](https://support.jumpdesktop.com/hc/en-us/community/posts/47163865787149)
- Screens 5：[Mac 端安装](https://help.edovia.com/screens-connect-5/getting-started/installing-mac)、[Screens Connect](https://support.edovia.com/screens-5/connecting-anywhere/screens-connect)、[App Store 页面](https://apps.apple.com/us/app/screens-5-vnc-remote-desktop/id1663047912)
- Parsec：[Install Parsec app on macOS](https://support.parsec.app/hc/en-us/articles/4423549357837)（页面拒绝自动抓取，内容来自搜索摘要）
- Chrome 远程桌面：[Google 帮助](https://support.google.com/chrome/answer/1649523?hl=en)、[伊利诺伊大学 Mac 指南](https://answers.uillinois.edu/161455)
- RustDesk：[Mac 客户端文档](https://rustdesk.com/docs/en/client/mac/)、[gHacks 排障](https://www.ghacks.net/2024/10/17/how-to-fix-rustdesk-not-working-on-macos/)、[issue 3261](https://github.com/rustdesk/rustdesk/issues/3261)
- UU 远程：[凤凰网科技评测](https://tech.ifeng.com/c/8xy0dR6OhnN)、[App Store 页面](https://apps.apple.com/cn/app/1642306791)
- Moonlight：[Setup Guide](https://github.com/moonlight-stream/moonlight-docs/wiki/Setup-Guide)
- TeamViewer：[Remote control a Mac](https://www.teamviewer.com/pl/global/support/knowledge-base/teamviewer-remote/remote-control/remote-control-a-mac/)
- 苹果：[「远程桌面」权限状态无法静默查询](https://developer.apple.com/forums/thread/841530)、[SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice)、[Developer ID 与 Gatekeeper](https://developer.apple.com/developer-id/)、[常见公证问题](https://developer.apple.com/documentation/security/resolving-common-notarization-issues)
