import Foundation
import KoalaShared

/// A random identifier of this installation of the app, sent to the Mac with the authentication response from
/// protocol 11 (`AuthenticationResponseWithInitialDisplaySourcePayload.installationIdentifier`). The Mac
/// compares it to decide whether a new session comes from another device, which it then reports to the
/// phone it replaces with `sessionTakenOver`, or from this phone connecting again or over another path.
///
/// It is a random UUID kept in `UserDefaults` under `Koala.InstallationIdentifier.v1`, not derived from the
/// hardware or from any Apple identifier, and it is deleted with the app. Only the Macs this phone
/// authenticates with receive it; it is not shown and not in the diagnostics.
enum PhoneInstallationIdentifier {
    static let defaultsKey = "Koala.InstallationIdentifier.v1"

    /// Returns the stored identifier, creating and storing one the first time. A stored value that cannot be
    /// read as a UUID is kept, as for any failed read, and this launch uses an identifier of its own instead.
    /// That is enough for the Mac: the identifier only has to stay the same while the app runs, because the
    /// sessions of an earlier launch are already closed.
    static func loadOrCreate(in defaults: UserDefaults) -> Data {
        guard let stored = defaults.object(forKey: defaultsKey) else {
            let uuid = UUID()
            defaults.set(uuid.uuidString, forKey: defaultsKey)
            return bytes(of: uuid)
        }
        if let text = stored as? String, let uuid = UUID(uuidString: text) {
            return bytes(of: uuid)
        }
        return bytes(of: UUID())
    }

    static func bytes(of uuid: UUID) -> Data {
        let data = withUnsafeBytes(of: uuid.uuid) { Data($0) }
        assert(data.count == ProtocolConstants.installationIdentifierByteCount)
        return data
    }
}
