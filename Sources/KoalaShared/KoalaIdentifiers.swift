import Foundation

/// Neutral identifiers shared by the Mac and iOS code. Queue labels, thread names,
/// pasteboard names and log subsystems do not carry a personal bundle prefix; log
/// records still use the running bundle's identifier so they stay grouped with the app.
public enum KoalaIdentifiers {
    /// Neutral prefix for dispatch queue labels, thread names and private pasteboard names.
    public static let queueLabelPrefix = "koala"

    /// Fallback log subsystem when the running executable has no bundle identifier.
    public static let fallbackLogSubsystem = "koala"

    /// Builds a queue label such as `koala.relaypump` from a suffix.
    public static func queueLabel(_ suffix: String) -> String {
        "\(queueLabelPrefix).\(suffix)"
    }

    /// Log subsystem for a given bundle identifier: the identifier itself when present
    /// and non-empty, otherwise `koala`.
    public static func logSubsystem(bundleIdentifier: String?) -> String {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            return fallbackLogSubsystem
        }
        return bundleIdentifier
    }

    /// Log subsystem of the running process. Inside an app bundle this equals the
    /// bundle identifier; command-line tools without a bundle fall back to `koala`.
    public static var logSubsystem: String {
        logSubsystem(bundleIdentifier: Bundle.main.bundleIdentifier)
    }
}
