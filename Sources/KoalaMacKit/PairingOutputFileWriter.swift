import Foundation
import Darwin

/// `--pairing-out` 写文件失败。错误描述只包含路径与系统原因，绝不包含配对串内容。
public enum PairingOutputFileError: Error, Equatable, LocalizedError, Sendable {
    case writeFailed(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .writeFailed(let path, let reason):
            return "无法写入配对输出文件 \(path)：\(reason)"
        }
    }
}

/// 把配对串写入 `--pairing-out` 指定的文件：
/// - 在目标文件所在目录创建权限为 0600 的临时文件并写入完整内容，再用 `rename` 原子替换目标文件；
/// - 目标文件已存在且权限更宽时，替换后的新文件仍是 0600；
/// - 目录不存在或写入失败时返回错误，不留下半成品文件，也不自动创建目录。
public enum PairingOutputFileWriter {
    public static func write(pairingURI: String, toPath path: String) throws {
        let fileManager = FileManager.default
        let targetURL = URL(fileURLWithPath: path)
        let directoryPath = (path as NSString).deletingLastPathComponent
        let directory = directoryPath.isEmpty ? "." : directoryPath
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PairingOutputFileError.writeFailed(path: path, reason: "目标目录不存在")
        }

        let data = Data(pairingURI.utf8)
        let tempPath = (directory as NSString).appendingPathComponent(
            ".\(targetURL.lastPathComponent).tmp.\(UUID().uuidString)"
        )
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw PairingOutputFileError.writeFailed(path: path, reason: "无法创建临时文件（\(String(cString: strerror(errno)))）")
        }

        var shouldUnlinkTemp = true
        var fdOpen = true
        defer {
            if fdOpen {
                _ = close(fd)
            }
            if shouldUnlinkTemp {
                _ = unlink(tempPath)
            }
        }

        guard fchmod(fd, S_IRUSR | S_IWUSR) == 0 else {
            throw PairingOutputFileError.writeFailed(path: path, reason: "无法设置文件权限（\(String(cString: strerror(errno)))）")
        }
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let pointer = baseAddress.advanced(by: totalWritten)
                let written = Darwin.write(fd, pointer, rawBuffer.count - totalWritten)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw PairingOutputFileError.writeFailed(path: path, reason: "写入失败（\(String(cString: strerror(errno)))）")
                }
                if written == 0 {
                    throw PairingOutputFileError.writeFailed(path: path, reason: "写入提前中断")
                }
                totalWritten += written
            }
        }
        _ = fsync(fd)
        guard close(fd) == 0 else {
            fdOpen = false
            throw PairingOutputFileError.writeFailed(path: path, reason: "关闭临时文件失败（\(String(cString: strerror(errno)))）")
        }
        fdOpen = false
        guard rename(tempPath, path) == 0 else {
            throw PairingOutputFileError.writeFailed(path: path, reason: "原子替换失败（\(String(cString: strerror(errno)))）")
        }
        shouldUnlinkTemp = false
        guard chmod(path, S_IRUSR | S_IWUSR) == 0 else {
            throw PairingOutputFileError.writeFailed(path: path, reason: "无法设置文件权限（\(String(cString: strerror(errno)))）")
        }
    }
}
