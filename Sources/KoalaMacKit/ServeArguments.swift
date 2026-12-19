import Foundation
import KoalaShared

public struct MacServerOptions: Equatable {
    public enum ServeArgumentsParseResult: Equatable {
        case options(MacServerOptions)
        case help
    }

    public enum ServeArgumentsParseError: Error, LocalizedError, Equatable {
        case missingValue(String)
        case invalidValue(flag: String, value: String)
        case invalidRelayConfig(String)
        case unknownArgument(String)

        public var errorDescription: String? {
            switch self {
            case .missingValue(let flag):
                return "参数 \(flag) 缺少数值"
            case .invalidValue(let flag, let value):
                return "参数 \(flag) 的值无效：\(value)"
            case .invalidRelayConfig(let detail):
                return "参数 --relay-config 无效：\(detail)"
            case .unknownArgument(let arg):
                return "未知 serve 参数：\(arg)"
            }
        }
    }

    public var port: UInt16
    public var allowLAN: Bool
    public var enableUSB: Bool
    public var usbDevicePort: UInt16
    public var enableTestWindow: Bool
    /// Optional minimum content width (in points) enforced on the built-in `--test-window` NSWindow.
    public var testWindowMinimumWidth: Double?
    public var testLogPath: String
    /// Whether `--test-log` was explicitly enabled on the command line (controls `[RATE_ADAPT]` logging).
    public var enableTestLog: Bool
    /// When set, every input event received from the phone is logged here (no typed text content).
    public var inputLogPath: String?
    public var pairingOutputPath: String?
    public var dataDirectoryPath: String?
    public var preferredCodec: VideoCodecKind
    public var relayConfigPath: String?
    public var relayConfiguration: RelayConfiguration?
    public var enableAudio: Bool
    public var enableFiles: Bool
    public var filesDirectoryPath: String?
    public var printsPairingToConsole: Bool

    public init(
        port: UInt16 = ProtocolConstants.defaultServerPort,
        allowLAN: Bool = false,
        enableUSB: Bool = false,
        usbDevicePort: UInt16 = ProtocolConstants.defaultUSBDevicePort,
        enableTestWindow: Bool = false,
        testWindowMinimumWidth: Double? = nil,
        testLogPath: String = "/tmp/koala-evidence/test-window-events.log",
        enableTestLog: Bool = false,
        inputLogPath: String? = nil,
        pairingOutputPath: String? = nil,
        dataDirectoryPath: String? = nil,
        preferredCodec: VideoCodecKind = .hevc,
        relayConfigPath: String? = nil,
        relayConfiguration: RelayConfiguration? = nil,
        enableAudio: Bool = true,
        enableFiles: Bool = true,
        filesDirectoryPath: String? = nil,
        printsPairingToConsole: Bool = true
    ) {
        self.port = port
        self.allowLAN = allowLAN
        self.enableUSB = enableUSB
        self.usbDevicePort = usbDevicePort
        self.enableTestWindow = enableTestWindow
        self.testWindowMinimumWidth = testWindowMinimumWidth
        self.testLogPath = testLogPath
        self.enableTestLog = enableTestLog
        self.inputLogPath = inputLogPath
        self.pairingOutputPath = pairingOutputPath
        self.dataDirectoryPath = dataDirectoryPath
        self.preferredCodec = preferredCodec
        self.relayConfigPath = relayConfigPath
        self.relayConfiguration = relayConfiguration
        self.enableAudio = enableAudio
        self.enableFiles = enableFiles
        self.filesDirectoryPath = filesDirectoryPath
        self.printsPairingToConsole = printsPairingToConsole
    }

    public static func parseServeArguments(_ args: [String]) throws -> ServeArgumentsParseResult {
        var options = MacServerOptions()
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--port":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--port") }
                guard let port = UInt16(args[index]) else {
                    throw ServeArgumentsParseError.invalidValue(flag: "--port", value: args[index])
                }
                options.port = port
            case "--lan":
                options.allowLAN = true
            case "--usb":
                options.enableUSB = true
            case "--no-audio":
                options.enableAudio = false
            case "--no-files":
                options.enableFiles = false
            case "--files-dir":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--files-dir") }
                options.filesDirectoryPath = args[index]
            case "--usb-port":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--usb-port") }
                guard let port = UInt16(args[index]) else {
                    throw ServeArgumentsParseError.invalidValue(flag: "--usb-port", value: args[index])
                }
                options.usbDevicePort = port
            case "--test-window":
                options.enableTestWindow = true
            case "--test-window-min-width":
                index += 1
                guard index < args.count else {
                    throw ServeArgumentsParseError.missingValue("--test-window-min-width")
                }
                let raw = args[index]
                guard let width = Double(raw), width.isFinite, width > 0 else {
                    throw ServeArgumentsParseError.invalidValue(flag: "--test-window-min-width", value: raw)
                }
                options.testWindowMinimumWidth = width
            case "--test-log":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--test-log") }
                options.testLogPath = args[index]
                options.enableTestLog = true
            case "--input-log":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--input-log") }
                options.inputLogPath = args[index]
            case "--pairing-out":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--pairing-out") }
                options.pairingOutputPath = args[index]
            case "--data-dir":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--data-dir") }
                options.dataDirectoryPath = args[index]
            case "--codec":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--codec") }
                options.preferredCodec = (args[index].lowercased() == "h264") ? .h264 : .hevc
            case "--relay-config":
                index += 1
                guard index < args.count else { throw ServeArgumentsParseError.missingValue("--relay-config") }
                let configPath = args[index]
                do {
                    let loaded = try RelayConfiguration.loadFromJSONFile(at: URL(fileURLWithPath: configPath))
                    options.relayConfigPath = configPath
                    options.relayConfiguration = loaded
                } catch {
                    throw ServeArgumentsParseError.invalidRelayConfig(error.localizedDescription)
                }
            case "-h", "--help":
                return .help
            default:
                throw ServeArgumentsParseError.unknownArgument(arg)
            }
            index += 1
        }
        return .options(options)
    }
}
