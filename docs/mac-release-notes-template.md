# Mac app release notes template

This is the text of a GitHub release for Koala.app (tag `mac-v<version>`).
`scripts/release-koala-mac-app.sh` copies everything below the marker line
into `release-notes.md` in its output directory and fills in:

| Placeholder | Value |
| --- | --- |
| `{{VERSION}}` | `MARKETING_VERSION` of the `KoalaMac` target in `project.yml` |
| `{{BUILD_NUMBER}}` | The build number (`CFBundleVersion`), the build time as YYYYMMDDHHMM |
| `{{MINIMUM_MACOS}}` | The `deploymentTarget` of the `KoalaMac` target |
| `{{DMG_NAME}}`, `{{ZIP_NAME}}` | The file names of the DMG and the ZIP |
| `{{SHA256SUMS}}` | The content of `SHA256SUMS`, on a line of its own |

Before publishing, replace the "What's new" items in both languages with the
user-visible entries of `CHANGELOG.md` for this version, and delete the
comment. The rest stays as generated. The section about permissions has to
stay in every release: macOS ties Screen Recording and Accessibility to the
app's signature, so anyone who used a copy signed another way has to grant
them again. The notes never name a person, a Team ID or a bundle ID.

<!-- release notes start -->
<!-- Fill in "What's new" from CHANGELOG.md in both languages, then delete this comment. -->

Koala for Mac {{VERSION}} (build {{BUILD_NUMBER}}). It runs in the menu bar
and lets the Koala iPhone app view and control this Mac.

## What's new

- …

## Install

1. Download `{{DMG_NAME}}`. `{{ZIP_NAME}}` holds the same app.
2. Open the DMG and drag Koala to the Applications folder. Koala has to be in
   Applications for "Open at Login" to work.
3. Open Koala from Applications. It adds an icon to the menu bar and opens its
   setup window.
4. Grant Screen Recording and Accessibility when the setup window asks. Since
   macOS 27, System Settings calls Accessibility "Device Control and Data
   Access". Koala starts its server as soon as both are granted, then shows a
   QR code to scan with the iPhone app.

Requires macOS {{MINIMUM_MACOS}} or later on a Mac with Apple silicon. The app is
signed with a Developer ID and notarized by Apple.

## Coming from a copy you built yourself

macOS ties Screen Recording and Accessibility to the signature of the app. If
you used a Koala.app you built or signed yourself, those two permissions do
not carry over to this release, even if System Settings still shows Koala as
allowed. Open System Settings > Privacy & Security, select Koala under Screen
Recording and under Accessibility (Device Control and Data Access since
macOS 27), remove it with the minus button, then open Koala again and grant
both. You do this once; later releases signed the same way keep the
permissions.

Pairing is not affected: the pairing key stays in
`~/Library/Application Support/Koala/`, so phones that were paired with this
Mac stay paired.

## Check the download

From the folder you downloaded to:

```
shasum -a 256 -c SHA256SUMS --ignore-missing
spctl --assess --type execute --verbose=2 /Applications/Koala.app
```

The second command should print `source=Notarized Developer ID`.

```
{{SHA256SUMS}}
```

## 简体中文

Koala for Mac {{VERSION}}（构建号 {{BUILD_NUMBER}}）。它运行在菜单栏，让 iPhone
上的 Koala 查看和控制这台 Mac。

### 新内容

- …

### 安装

1. 下载 `{{DMG_NAME}}`；`{{ZIP_NAME}}` 里是同一个 App。
2. 打开 DMG，把 Koala 拖进「应用程序」文件夹。放在「应用程序」里，「开机时自动打开」才会生效。
3. 从「应用程序」打开 Koala。菜单栏会出现它的图标，同时弹出设置窗口。
4. 按设置窗口的提示授予「屏幕录制」和「辅助功能」（macOS 27 起叫「设备控制和数据访问」）权限。两项都授予后 Koala 自动启动服务，并显示供 iPhone App 扫描的二维码。

需要 macOS {{MINIMUM_MACOS}} 或更高版本、搭载 Apple 芯片的 Mac。App 使用 Developer ID
签名，并已通过 Apple 公证。

### 之前用过自己构建的版本

macOS 把「屏幕录制」和「辅助功能」权限绑定在 App 的签名上。如果你之前用的是自己构建或自己签名的
Koala.app，这两项权限不会延续到这个版本，即使「系统设置」里 Koala 仍显示为已允许。请打开「系统设置 >
隐私与安全性」，分别在「屏幕录制」和「辅助功能」（macOS 27 起叫「设备控制和数据访问」）里选中 Koala，
点减号移除，然后重新打开 Koala 再授予一次。只需要做这一次，以后用同样方式签名的版本会保留权限。

配对不受影响：配对密钥保存在 `~/Library/Application Support/Koala/`，已经配对的手机不用重新配对。

### 校验下载的文件

在下载目录里运行上面「Check the download」中的两条命令；第二条应输出
`source=Notarized Developer ID`。
