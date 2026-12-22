# App Store 提交合规问答

本文件逐项列出在 App Store Connect（下文简称 ASC，Apple 的开发者后台）里提交
Koala 远程（iPhone App）时要回答的合规问题，给出建议答案和理由。理由里引用的代码
和文档路径都在本仓库里，可以逐条核对。

说明：

- 这是根据代码和 Apple 公开说明整理的建议，不是法律意见。ASC 的题目和措辞会变，
  提交时以 ASC 实际显示的题目为准；题目和这里不一致时，按这里写的事实重新判断。
- 备案号、Bundle ID、Team ID、证书指纹、联系人姓名和邮箱都只填在 ASC 和备案系统
  里，不写进本仓库。
- App 的功能、加密方式或数据流向变了，要在同一个改动里更新本文件、
  `ios/App/PrivacyInfo.xcprivacy`、`website/privacy.html` 和
  `website/en/privacy.html`。

## 1. 价格、销售范围和名称

| 项目 | 建议 | 理由 |
| --- | --- | --- |
| 价格 | 免费 | 用户已决定：免费，没有 App 内购买，没有订阅。 |
| App 内购买 | 无 | 代码里没有 StoreKit。 |
| 销售范围 | 包括中国大陆 | 用户已决定。中国大陆需要先拿到 App 备案号，见第 3 节。 |
| 商店名称 | 简体中文「Koala 远程」，英文「Koala Remote」 | 「Koala」在 App Store 已被占用。名称和副标题不含 Apple 商标，见第 10 节。 |
| 主屏幕上的名称 | 「Koala」 | `project.yml` 里的 `CFBundleDisplayName`。商店名称以它开头，两者一致，不会让用户认错。 |

## 2. 加密出口合规（Export Compliance）

### 建议答案

- `ITSAppUsesNonExemptEncryption`（Info.plist 里声明「是否使用不豁免的加密」的键）
  保持 `false`。`project.yml` 的 `KoalaiOS` 目标已经写了
  `ITSAppUsesNonExemptEncryption: false`，所以每次上传构建版本时 ASC 不会再问。
- 如果 ASC 仍然显示加密问卷：「App 是否使用加密」回答「是」，算法类型选
  「以上算法均不是」（None of the algorithms mentioned above），也就是只使用 Apple
  操作系统内置的加密。这个选项不需要上传出口合规文件。

### 依据

Apple 的说明（App Store Connect 帮助「Complying with encryption export
regulations」）：App 只使用操作系统内置的加密（例如通过 URLSession 发起的 HTTPS
连接）时，一般豁免上传出口合规文件；使用自有算法、非标准算法，或者不是操作系统
提供的加密实现时，才需要文件。

Koala 用到的加密全部是标准算法，并且全部调用 Apple 系统框架：

| 用途 | 算法 | 实现 | 代码位置 |
| --- | --- | --- | --- |
| 局域网和中继路径的传输加密 | TLS 1.2 PSK（预共享密钥），密码套件 `TLS_PSK_WITH_AES_128_GCM_SHA256`、`TLS_PSK_WITH_AES_256_GCM_SHA384` | Network.framework 和 Security 框架的 `sec_protocol_options` | `Sources/KoalaShared/NetworkTransport.swift` |
| 手机到用户自建中继服务器的连接 | WSS（TLS 上的 WebSocket） | `URLSessionWebSocketTask` | `Sources/KoalaShared/RelayWebSocket.swift` |
| 配对密钥派生和双向认证 | HKDF-SHA256、HMAC-SHA256 | CryptoKit | `Sources/KoalaShared/PairingSecurity.swift` |
| 远程解锁密码的加密 | AES-GCM | CryptoKit | `Sources/KoalaShared/PairingSecurity.swift` |
| 文件完整性校验 | SHA-256 | CryptoKit | `ios/StreamCore/PhoneFileTransferController.swift` |
| 随机数 | 系统随机数 | `SecRandomCopyBytes` | `Sources/KoalaShared/PairingSecurity.swift` |
| 配对密钥和中继令牌的保存 | 钥匙串 | Security 框架 | `ios/StreamCore/PairingSecretStore.swift`、`ios/StreamCore/RelayKeychainStore.swift` |

没有第三方加密库：

- `Package.swift` 没有任何外部依赖，所有目标只依赖本仓库里的目标。
- `project.yml` 的 `packages:` 只有指向本仓库的本地包 `KoalaPackage`（`path: .`）。
- 中继服务器 `koala-relay`（`relay/`，Go 语言）是用户自己部署的独立程序，不在
  iPhone App 里。

### 什么情况下要重新判断

加入 OpenSSL、libsodium、WireGuard 之类的第三方加密实现，或者自己实现加密算法，
都会改变上面的答案，需要重新回答问卷，可能还要上传文件。

## 3. 中国大陆 App 备案号

- 在中国大陆 App Store 提供的 App 需要在 ASC 填写 App 备案号（工业和信息化部的
  ICP 备案号）。没有备案号，App 不能在中国大陆上架。填写位置在 ASC 的「App 信息」
  页，以当时界面为准。
- App 备案和网站备案是两件事，号码也不同。网站 `koala.<站点域名>` 的备案号通过
  `KOALA_ICP_TEXT` 显示在网站页脚（见 `website/README.md`）；ASC 里填的是 App 的
  备案号。
- 备案通过接入商（服务器所在的阿里云）的备案系统办理。iOS App 一般需要提供 App
  名称、Bundle ID、发布证书的公钥和签名指纹等信息，具体以备案系统的要求为准。
  备案时填写的 App 名称建议和商店名称「Koala 远程」一致。
- 备案审核需要时间，要在提交审核前留出余量。备案号下来之前，可以先只在中国大陆
  以外的地区上架，或者整体推迟发布（待用户决定）。
- 备案号、Bundle ID、证书公钥和指纹都不写进本仓库。

## 4. App 隐私（App Privacy，商店页上的隐私标签）

### 建议答案

「数据未收集」（Data Not Collected）。

### 理由

Apple 对「收集」的定义是：把数据传出设备，并且开发者或其第三方合作方能在超出
实时处理这次请求所需的时间里访问这些数据。Koala 的情况：

| 数据 | 去向 | 开发者能否访问 | 出处 |
| --- | --- | --- | --- |
| 屏幕画面、声音、触控和键盘输入、剪贴板文本、文件 | 只在用户的手机和用户自己的 Mac 之间直接传输 | 不能 | `docs/subsystems/README.md`；网站隐私政策「使用中传输的内容」 |
| 经过中继的会话 | 经过用户自己部署的中继，内容端到端 TLS-PSK 加密，中继只转发字节 | 不能；开发者不运营公共中继 | `SECURITY.md`；`relay/README.md` |
| 配对密钥、中继令牌 | 手机钥匙串，不随备份转移 | 不能 | `ios/StreamCore/PairingSecretStore.swift`、`ios/StreamCore/RelayKeychainStore.swift` |
| 已保存的 Mac 列表和设置 | 手机本地的 UserDefaults | 不能 | `docs/reference.md` |
| 诊断信息 | 只在用户点「复制诊断信息」时写到剪贴板，App 不发送 | 不能 | 网站隐私政策「诊断信息」 |
| 统计、广告、崩溃上报 | 没有这类代码，也没有第三方 SDK | 不适用 | `Package.swift`、`project.yml` |

`ios/App/PrivacyInfo.xcprivacy`（隐私清单）与此一致：`NSPrivacyTracking` 为
false，`NSPrivacyCollectedDataTypes` 为空；声明的「需说明理由的 API」只有
UserDefaults（CA92.1）、文件时间戳（C617.1、3B52.1）和系统启动时间（35F9.1）。

Apple 自己处理的数据（App Store 下载和购买、用户选择「与 App 开发者共享」的崩溃
报告）由 Apple 负责说明，网站隐私政策的「Apple 处理的数据」一节已经写明。

### 什么情况下要改

加入崩溃上报、统计、反馈表单、开发者运营的公共中继或任何开发者服务器时，隐私
标签、隐私清单和网站隐私政策都要一起改。

### 隐私政策网址

- 简体中文：`https://koala.example.com/privacy.html`
- 英文：`https://koala.example.com/en/privacy.html`

`koala.example.com` 是占位，部署后换成真实域名（`appstore/metadata/*/privacy_url.txt`）。

## 5. 年龄分级

Apple 在 2025 年改版了年龄分级问卷，增加了 13+、16+、18+ 等级。下面按 ASC 的题目
分组列出建议答案，题目以 ASC 实际显示的为准。全部按建议回答时，分级应为 4+。

| 分组 | 题目 | 建议答案 | 理由 |
| --- | --- | --- | --- |
| App 内控制 | 家长控制（Parental Controls） | 否 | App 没有家长控制功能。 |
| App 内控制 | 年龄验证（Age Assurance） | 否 | App 不做年龄验证，也没有账号。 |
| 功能 | 不受限制的网页访问（Unrestricted Web Access） | 否（待用户决定） | 见下文。 |
| 功能 | 用户生成内容（User-Generated Content） | 否 | 用户之间不能分享或浏览彼此的内容。 |
| 功能 | 消息和聊天（Messaging and Chat） | 否 | 没有用户之间的通信功能。 |
| 功能 | 广告（Advertising） | 否 | 没有广告。 |
| 成熟主题 | 粗俗用语或低俗幽默 | 无 | App 本身不提供任何内容。 |
| 成熟主题 | 恐怖或惊悚主题 | 无 | 同上。 |
| 成熟主题 | 酒精、烟草或药物的使用或提及 | 无 | 同上。 |
| 医疗或健康 | 医疗或治疗信息 | 无 | 同上。 |
| 医疗或健康 | 健康或养生话题 | 否 | 同上。 |
| 性或裸露 | 成熟或暗示性主题 | 无 | 同上。 |
| 性或裸露 | 性内容或裸露 | 无 | 同上。 |
| 性或裸露 | 露骨的性内容和裸露 | 无 | 同上。 |
| 暴力 | 卡通或幻想暴力 | 无 | 同上。 |
| 暴力 | 写实暴力 | 无 | 同上。 |
| 暴力 | 长时间、血腥或虐待性的写实暴力 | 无 | 同上。 |
| 暴力 | 枪支或其他武器 | 无 | 同上。 |
| 概率类活动 | 模拟赌博 | 无 | 同上。 |
| 概率类活动 | 竞赛（Contests） | 无 | 同上。 |
| 概率类活动 | 赌博（Gambling） | 否 | 同上。 |
| 概率类活动 | 战利品箱（Loot Boxes） | 否 | 同上。 |

关于「不受限制的网页访问」：

- 建议回答「否」。Koala 本身没有网页视图，也没有浏览器功能；它显示的是用户自己的
  电脑屏幕，作用相当于一根显示器线。屏幕上有什么，由用户在自己的电脑上决定。
- 回答「是」时，分级会变成 18+。
- 这是一个判断题，由用户决定。如果审核员认为通过 Mac 上的浏览器可以访问网页，
  属于「不受限制的网页访问」，按审核意见改成「是」即可，不影响其他答案。

## 6. 内容权利（Content Rights）

题目：App 是否包含、显示或访问第三方内容（Does your app contain, show, or access
third-party content?）。

- 建议回答「否」（待用户决定）。
- 理由：Koala 不附带、不下载、也不从第三方服务获取任何内容。它只显示用户自己的
  Mac 屏幕上已经有的东西，和用户直接看自己的显示器一样。
- 如果选择「是」，ASC 会要求确认拥有或获得了使用这些内容的权利。对于只显示用户
  自己电脑屏幕的 App，这一确认没有实际对象，所以建议选「否」。

## 7. 分类

| 项目 | 建议 | 理由 |
| --- | --- | --- |
| 主要分类 | 工具（Utilities） | 和 Mac 端一致：`project.yml` 里 Mac App 的 `LSApplicationCategoryType` 是 `public.app-category.utilities`。远程桌面是连接和控制自己设备的工具。 |
| 次要分类 | 效率（Productivity） | 主要用途是离开工位时继续使用自己的电脑、把手机当副屏、在手机和电脑之间传文件。 |

## 8. 审核指南 4.2.7：远程桌面客户端

4.2.7 的附加条件 (a) 到 (e)（只连接局域网内用户自己的电脑、所有软件在主机上运行、
账号在主机上创建、不得有商店式界面、不得是云端 App 的瘦客户端）适用于「镜像特定
软件或服务，而不是通用地镜像主机」的远程桌面 App。Koala 是通用镜像：

- 显示的是 Mac 的整块屏幕，或者 Mac 为手机新建的整块虚拟显示器，而不是某个特定
  App 的界面。把窗口拉到手机这块屏幕上、在列表里切换 App，操作的是 Mac 上任意
  App 的窗口，这些 App 都在 Mac 上运行。
- 所有软件都在用户的 Mac 上运行和渲染；手机只解码画面、发送输入。
- 没有账号，没有商店式界面，不能浏览、选择或购买软件。
- 只连接用户自己的、已经配对的 Mac。配对需要扫描 Mac 屏幕上显示的二维码，也就是
  需要能直接使用这台 Mac。
- 不是云端 App 的瘦客户端：开发者没有任何云端服务。

因此条件 (a) 里的「只限局域网」不适用于 Koala。即使这样，跨网络连接也只经过用户
自己部署的中继，连到的仍然是用户自己的 Mac。审核备注（`appstore/review-notes.md`）
开头已经说明这一点。

## 9. 审核指南 2.1：审核员没有可连接的 Mac

此前同一作者的另一个 App 因 2.1（审核员需要演示）被拒。应对：

- 审核备注提供演示视频链接（`<DEMO_VIDEO_URL>` 占位，提交前替换），视频展示安装
  Mac 端、授权、扫码配对、USB 连接、控制 Mac、传文件和画中画。
- 审核备注写明审核员如何用自己的 Mac 试用：从 GitHub Releases 下载开源的 Mac 端，
  授予屏幕录制和辅助功能权限，扫码配对，插线连接，约 5 分钟。
- 没有账号，所以不需要演示账号；ASC 的登录信息栏留空。
- App 没有内置演示模式。如果再次因 2.1 被拒，可选做法是加一个不需要 Mac 的演示
  模式（需要改 Swift 代码，属于其他开发线），待用户决定。
- 提交前要确认 GitHub Releases 上已有签名并公证过的 Mac 端，否则审核员按备注操作
  会在第一步失败。

## 10. 审核指南 5.2.5 和 Apple 商标

此前同一作者的另一个 App 因副标题含「Mac」按 5.2.5 被拒。本仓库的做法：

- 名称、副标题、关键词不含任何 Apple 商标（Mac、macOS、iPhone、iPad、iOS、Apple、
  AirPlay、iCloud 等）。`scripts/guards/appstore_test.go` 的
  `TestAppStoreNamesAvoidAppleTrademarks` 在 `make guards` 里检查这一点。
- 描述和推广文本只在说明兼容性时使用「你的 Mac」「macOS 26」这类说法，不把 Apple
  的产品名当作 Koala 名称的一部分，也不使用 Apple 的标志或图片。
- 截图里不要出现 Apple 标志，也不要把 Apple 的产品照片当作主体。

## 11. 审核指南 2.5.4：后台模式

`project.yml` 声明了后台模式 `audio`。它只用于画中画（Picture in Picture）：会话中
离开 App 时，Mac 的画面继续显示在画中画小窗里，用户打开了「播放 Mac 声音」时也
带声音。关闭设置里的「切到后台时用小窗继续显示」后，会话在后台暂停。审核备注里已
说明。代码在 `ios/StreamCore/KoalaSessionClient+PictureInPicture.swift`。

## 12. 审核指南 2.3.7：元数据

- 名称、副标题和关键词不含价格词（「免费」等）、其他 App 的名称或无关的热门词。
  关键词不重复使用其他品牌名（例如其他远程桌面产品的名称）。
- 商店文本里不提具体的第三方组网或 VPN 产品名。网站部署在中国大陆，网站文本同样
  只说「你自己组建的虚拟局域网」。

## 13. 回到前台时读取剪贴板

- 现在的行为：只有已连接 Mac（会话已认证）时，手机回到前台才检查系统剪贴板；
  剪贴板有新的文本（`changeCount` 变了）就读取并发给 Mac。没有连接 Mac 时，
  `syncLocalClipboardToMacIfNeeded` 直接返回，不读文本，也不读 `hasStrings`
  和计数（`ios/StreamCore/KoalaSessionClient+Clipboard.swift`，测试
  `testClipboardIsNeverReadWithoutAnAuthenticatedSession`）。「粘贴手机剪贴板到 Mac」
  按钮和外接键盘 ⌘V 在没有连接 Mac 时同样不读剪贴板。
- 为什么这样做：iOS 16 起，App 在没有用户粘贴操作时读取剪贴板，系统会弹出「允许
  粘贴」提示。审核员没有连接 Mac 就切回 App 时，不会再看到这个提示。
- 已连接时仍可能出现这个提示，这是把手机上复制的文字同步到 Mac 的代价。隐私政策
  写明了这一点；用户可以在系统设置里把 Koala 的「从其他 App 粘贴」改成「允许」。
- 提示出现期间 App 照常运行：所有读取剪贴板的入口（回到前台、粘贴按钮、外接键盘
  ⌘V、首页「粘贴」配对串）都在主线程以外读取，同一时间只读一次
  （`testClipboardReadWaitingForPastePermissionKeepsMainActorRunningAndSendsTextAfterAllow`）。
  用户点「不允许粘贴」后，剪贴板没有再变化就不再读取，提示不会反复出现
  （`testDeclinedPastePermissionIsNotAskedAgainUntilTheClipboardChanges`）。用户回答之前
  连接断开或重新建立，读到的文字不发给 Mac，App 提示没有发出
  （`testClipboardTextReadWhileTheSessionReconnectsIsDiscardedWithNoticeAndSyncedOnNextReturn`）。

## 14. 首个版本的「此版本的新增内容」

ASC 对 App 的第一个版本不显示「此版本的新增内容」（What's New）字段。
`appstore/metadata/*/release_notes.txt` 先保留「首个版本」，上传首个版本时不要上传
这个文件（见 `appstore/README.md`），从 1.0.1 起再按版本改写。
