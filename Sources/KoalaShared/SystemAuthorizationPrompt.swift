import CoreGraphics
import Foundation

public extension ProtocolConstants {
    /// From protocol 10 the Mac tells the phone when a macOS authorization prompt appears on one of its
    /// displays, moves to another display or closes (`systemAuthorizationPrompt`).
    static let systemAuthorizationPromptMinimumProtocolVersion: UInt16 = 10
}

/// Mac → iPhone from protocol 10: a macOS authorization prompt (the password dialog of `SecurityAgent`,
/// "… wants to make changes. Enter your password to allow this.") is on screen, or no longer is.
///
/// The payload says only where the prompt is: the display source that shows it, in the form the phone uses
/// to select a display source, whether that display is the Mac's main display, and the prompt's frame in that
/// display's points with the origin at the display's top-left corner. It never carries the window title,
/// the text of the prompt or anything typed into it.
///
/// Wire format: `Bool` isPresent, the display source (`DisplaySourceTarget`: `UInt8` kind and `UInt32`
/// display identifier), `Bool` isOnMainDisplay, then x, y, width and height as `Double`. For a closed prompt
/// the Mac sends the virtual display, `false` and a zero frame, and the phone ignores those fields.
public struct SystemAuthorizationPromptPayload: Equatable, Sendable {
    public var isPresent: Bool
    public var displaySource: DisplaySourceTarget
    public var isOnMainDisplay: Bool
    public var frameInDisplay: CGRect

    /// No authorization prompt is on screen.
    public static let closed = SystemAuthorizationPromptPayload(
        isPresent: false,
        displaySource: .virtualDisplay,
        isOnMainDisplay: false,
        frameInDisplay: .zero
    )

    /// A prompt is on screen on `displaySource`, at `frameInDisplay` in that display's points.
    public static func present(
        on displaySource: DisplaySourceTarget,
        isOnMainDisplay: Bool,
        frameInDisplay: CGRect
    ) -> SystemAuthorizationPromptPayload {
        SystemAuthorizationPromptPayload(
            isPresent: true,
            displaySource: displaySource,
            isOnMainDisplay: isOnMainDisplay,
            frameInDisplay: frameInDisplay
        )
    }

    private init(
        isPresent: Bool,
        displaySource: DisplaySourceTarget,
        isOnMainDisplay: Bool,
        frameInDisplay: CGRect
    ) {
        self.isPresent = isPresent
        self.displaySource = displaySource
        self.isOnMainDisplay = isOnMainDisplay
        self.frameInDisplay = frameInDisplay
    }

    func encode(into encoder: inout BinaryEncoder) {
        encoder.writeBool(isPresent)
        displaySource.encode(into: &encoder)
        encoder.writeBool(isOnMainDisplay)
        encoder.writeDouble(Double(frameInDisplay.origin.x))
        encoder.writeDouble(Double(frameInDisplay.origin.y))
        encoder.writeDouble(Double(frameInDisplay.size.width))
        encoder.writeDouble(Double(frameInDisplay.size.height))
    }

    static func decode(from decoder: inout BinaryDecoder) throws -> Self {
        let isPresent = try decoder.readBool()
        let displaySource = try DisplaySourceTarget.decode(from: &decoder)
        let isOnMainDisplay = try decoder.readBool()
        let x = try decoder.readDouble()
        let y = try decoder.readDouble()
        let width = try decoder.readDouble()
        let height = try decoder.readDouble()
        guard isPresent else { return .closed }
        let limit = Double(ProtocolConstants.maximumDisplaySourceDimension)
        for (field, value) in [
            ("systemAuthorizationPrompt.x", x),
            ("systemAuthorizationPrompt.y", y),
            ("systemAuthorizationPrompt.width", width),
            ("systemAuthorizationPrompt.height", height)
        ] {
            guard value.isFinite, abs(value) <= limit else {
                throw BinaryCodecError.invalidValue(field: field)
            }
        }
        guard width > 0, height > 0 else {
            throw BinaryCodecError.invalidValue(field: "systemAuthorizationPrompt.size")
        }
        return .present(
            on: displaySource,
            isOnMainDisplay: isOnMainDisplay,
            frameInDisplay: CGRect(x: x, y: y, width: width, height: height)
        )
    }
}
