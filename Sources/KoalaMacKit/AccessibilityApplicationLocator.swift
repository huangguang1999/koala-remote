import Foundation
import Darwin

internal enum AccessibilityApplicationLocator {
    static func applicationName(
        startingProcessIdentifier: pid_t = getpid(),
        parentProcessIdentifierProvider: (pid_t) -> pid_t? = { parentProcessIdentifier(of: $0) },
        executablePathProvider: (pid_t) -> String? = { executablePath(of: $0) }
    ) -> String? {
        var currentIdentifier: pid_t? = startingProcessIdentifier
        var visitedIdentifiers: Set<pid_t> = []
        for _ in 0..<32 {
            guard let processIdentifier = currentIdentifier,
                  processIdentifier > 0,
                  visitedIdentifiers.insert(processIdentifier).inserted else {
                break
            }
            if let path = executablePathProvider(processIdentifier),
               let name = applicationName(fromExecutablePath: path) {
                return name
            }
            currentIdentifier = parentProcessIdentifierProvider(processIdentifier)
        }
        return nil
    }

    private static func applicationName(fromExecutablePath path: String) -> String? {
        let components = URL(fileURLWithPath: path).pathComponents
        guard let bundleComponent = components.last(where: { $0.hasSuffix(".app") && $0.count > 4 }) else {
            return nil
        }
        return String(bundleComponent.dropLast(4))
    }

    private static func parentProcessIdentifier(of processIdentifier: pid_t) -> pid_t? {
        var information = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processIdentifier]
        guard sysctl(&mib, UInt32(mib.count), &information, &size, nil, 0) == 0 else {
            return nil
        }
        let parentIdentifier = information.kp_eproc.e_ppid
        return parentIdentifier > 0 ? parentIdentifier : nil
    }

    private static func executablePath(of processIdentifier: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = proc_pidpath(processIdentifier, &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { pointer in
            guard let baseAddress = pointer.baseAddress else { return nil }
            return String(cString: baseAddress)
        }
    }
}
