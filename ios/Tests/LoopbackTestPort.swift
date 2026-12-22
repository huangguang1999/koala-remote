import Darwin
import Foundation
import KoalaShared

/// Returns a loopback port that is free now and lies below the range the kernel hands out for
/// port-0 binds and outgoing connections (`net.inet.ip.portrange.first`, 49152 by default).
///
/// A port found by binding port 0 and closing the socket comes from that range, so another
/// process's connection can take it before the test binds or connects to it. The simulator uses
/// the Mac's network stack, so suites running on the Mac at the same time compete for the same
/// ports. A port below the range is taken only by a process that binds that exact number. The
/// Koala default ports are skipped, and the function throws when it finds no free port instead
/// of returning a fixed one.
///
/// The Mac tests have the same function, `allocateFreeLoopbackTestPort` in
/// `Tests/KoalaMacTests/KoalaMacAppSupportTests.swift`. This test target is built by Xcode from
/// `project.yml` and the Mac test targets by SwiftPM from `Package.swift`; one shared file would
/// need a test-support target in both, so each side keeps a copy. Change them together.
func allocateFreeLoopbackTestPort() throws -> UInt16 {
    var automaticRangeFirst: Int32 = 49_152
    var size = MemoryLayout<Int32>.size
    if sysctlbyname("net.inet.ip.portrange.first", &automaticRangeFirst, &size, nil, 0) != 0 {
        automaticRangeFirst = 49_152
    }
    let upper = Int(automaticRangeFirst)
    let lower = max(1_025, upper - 20_000)
    let reserved: Set<UInt16> = [ProtocolConstants.defaultServerPort, ProtocolConstants.defaultUSBDevicePort]
    if lower < upper {
        for _ in 0..<64 {
            let port = UInt16(Int.random(in: lower..<upper))
            if !reserved.contains(port), try canBindLoopbackTestPort(port) {
                return port
            }
        }
    }
    throw NSError(
        domain: "LoopbackTestPort",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "未能在 \(lower)..<\(upper) 中找到空闲的测试回环端口"]
    )
}

private func canBindLoopbackTestPort(_ port: UInt16) throws -> Bool {
    let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard sock >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { close(sock) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bindResult = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return bindResult == 0
}
