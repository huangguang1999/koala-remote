import Foundation
import AppKit
import KoalaShared
import KoalaMacKit

@main
struct KoalaMacMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let subcommand = arguments.first ?? "help"

        switch subcommand {
        case "serve":
            runServe(Array(arguments.dropFirst()))
        case "probe":
            runProbe(Array(arguments.dropFirst()))
        case "testpattern":
            runTestPatternStandalone(Array(arguments.dropFirst()))
        case "diagnose":
            let outDir = arguments.count > 1 ? arguments[1] : "/tmp/koala-evidence/mac-experiments"
            do {
                try MacEmpiricalDiagnostics.runAll(outputDirectoryPath: outDir)
            } catch {
                writeStderr("diagnose 失败：\(error.localizedDescription)\n")
                exit(1)
            }
        case "--version":
            print("koala-mac \(KoalaMacVersion.versionString)")
        case "-h", "--help", "help":
            printUsage()
        default:
            writeStderr("未知子命令：\(subcommand)\n\n")
            printUsage()
            exit(1)
        }
    }


    /// 写入 stderr 前统一脱敏：命令行参数解析错误、未知参数/子命令与 probe/serve 错误文本可能回显用户输入
    /// （例如误把配对串当作参数传入），stderr 直接落盘不过管道，因此必须在调用点先经 `LogRedaction.redact`。
    private static func writeStderr(_ message: String) {
        fputs(LogRedaction.redact(message), stderr)
    }

    private static func runServe(_ args: [String]) {
        let options: MacServerOptions
        do {
            switch try MacServerOptions.parseServeArguments(args) {
            case .options(let parsed):
                options = parsed
            case .help:
                printUsage()
                return
            }
        } catch {
            writeStderr("\(error.localizedDescription)\n")
            exit(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(options.enableTestWindow ? .regular : .accessory)

        let server = MacStreamServer(options: options)
        DispatchQueue.main.async {
            do {
                try server.start()
            } catch {
                writeStderr("启动 serve 失败：\(error.localizedDescription)\n")
                server.stopAndCleanup {
                    exit(1)
                }
            }
        }

        app.run()
    }

    private static func runProbe(_ args: [String]) {
        var options = ProbeOptions()
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--pairing":
                index += 1
                if index < args.count {
                    options.pairingStringOrFile = args[index]
                }
            case "--data-dir":
                index += 1
                if index < args.count {
                    options.dataDirectoryPath = args[index]
                }
            case "--host":
                index += 1
                if index < args.count {
                    options.hostOverride = args[index]
                }
            case "--port":
                index += 1
                if index < args.count, let port = UInt16(args[index]) {
                    options.portOverride = port
                }
            case "--tls":
                options.useTLSOverride = true
            case "--output-dir":
                index += 1
                if index < args.count {
                    options.outputDirectoryPath = args[index]
                }
            case "--test-log":
                index += 1
                if index < args.count {
                    options.testLogPath = args[index]
                }
            case "--frames":
                index += 1
                if index < args.count, let count = Int(args[index]) {
                    options.targetSamplePNGCount = max(1, count)
                }
            case "--unauthenticated":
                options.runUnauthenticatedCheck = true
            case "--landscape-check":
                options.simulateLandscapeCheck = true
            case "--send-desktop-swipe":
                index += 1
                guard index < args.count else {
                    writeStderr("参数 --send-desktop-swipe 缺少方向值（可选：previous-space、next-space、mission-control、app-expose）\n")
                    exit(1)
                }
                do {
                    options.desktopSwipeDirection = try ProbeOptions.parseDesktopSwipeDirection(args[index])
                } catch {
                    writeStderr("\(error.localizedDescription)\n")
                    exit(1)
                }
            case "--send-right-hold-menu":
                index += 1
                guard index < args.count else {
                    writeStderr("参数 --send-right-hold-menu 缺少参数值（格式应为 <按住毫秒>:<向下拖动点数>，例如 1000:0 或 600:45）\n")
                    exit(1)
                }
                do {
                    options.rightHoldMenuConfiguration = try ProbeOptions.parseRightHoldMenuConfiguration(args[index])
                } catch {
                    writeStderr("\(error.localizedDescription)\n")
                    exit(1)
                }
            case "-h", "--help":
                printUsage()
                return
            default:
                writeStderr("未知 probe 参数：\(arg)\n")
                exit(1)
            }
            index += 1
        }

        if options.desktopSwipeDirection != nil && options.rightHoldMenuConfiguration != nil {
            writeStderr("参数 --send-desktop-swipe 与 --send-right-hold-menu 不能同时使用\n")
            exit(1)
        }

        let client = ProbeClient(options: options)
        do {
            try client.run()
        } catch {
            writeStderr("probe 执行失败：\(error.localizedDescription)\n")
            exit(1)
        }
    }

    private static func runTestPatternStandalone(_ args: [String]) {
        // Convenience alias for `serve --test-window`
        runServe(["--test-window"] + args)
    }

    private static func printUsage() {
        print("""
        koala-mac — Koala Mac 服务端与压测工具

        用法：
          koala-mac --version            打印版本号
          koala-mac serve [选项]
            --port <端口>          监听端口（默认 47800；默认仅绑定 127.0.0.1）
            --lan                  监听局域网全部网卡并强制启用 TLS-PSK 加密 + Bonjour 广播
            --usb                  启用 usbmuxd 监听并自动连接 USB 插线的 iPhone (127.0.0.1:47801)
            --no-audio             完全关闭 Mac 到手机的系统声音采集
            --files-dir <目录>     文件收发根目录（默认 ~/Koala，含「收件箱」「发到手机」）
            --no-files             完全关闭文件传输
            --relay-config <文件>  启用自部署 WebSocket 中继（JSON 文件：{"url": "wss://relay.example.com/koala-relay", "token": "..."}）
            --codec <hevc|h264>    首选硬件编码格式（默认 hevc，不支持时自动回退 h264）
            --test-window          在虚拟显示器上打开自带验收测试窗口并记录输入日志
            --test-window-min-width <pt>
                                   设置测试窗口的最小宽度约束与初始最小宽度（不传则保持默认行为）
            --test-log <路径>      测试日志路径，启用后会记录测试窗口事件与 [RATE_ADAPT] 自适应速率变更（默认 /tmp/koala-evidence/test-window-events.log）
            --input-log <路径>     把手机发来的每个输入事件写入日志，排查手势用（不记录打字内容）
            --pairing-out <路径>   将配对串额外写入指定文件（供自动化测试读取）
            --data-dir <目录>      自定义密钥存储目录（默认 ~/Library/Application Support/Koala）

          koala-mac testpattern [选项]
            等价于 `serve --test-window`

          koala-mac probe [选项]
            --pairing <串或文件>   指定 koala:// 配对串或配对串文件路径
            --host <主机>          覆盖目标主机（默认 127.0.0.1）
            --port <端口>          覆盖目标端口（默认 47800）
            --tls                  强制启用 TLS-PSK 连接
            --output-dir <目录>    解码 PNG、静止清晰帧对比图与 JSON 报告输出目录
            --test-log <路径>      读取测试窗口布局坐标用于精确点击核验
            --frames <数量>        保存采样 PNG 帧数量（默认 5）
            --unauthenticated      安全自查模式：验证未配对/错密钥连接发输入会被拒绝
            --send-desktop-swipe <previous-space|next-space|mission-control|app-expose>
                                   认证并收到首帧视频后发送一次三指桌面滑动消息，等待 1.5 秒后干净断开
            --send-right-hold-menu <按住毫秒>:<向下拖动点数>
                                   在测试窗口「右键菜单测试区」中心执行右键按住、可选向下拖动、松开、等待观察与 Esc 清理流程（例如 1000:0 或 600:45）
        """)
    }
}
