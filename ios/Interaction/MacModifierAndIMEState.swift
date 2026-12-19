import Foundation
import KoalaShared

/// Manages one-shot sticky Mac modifier keys (⌃, ⌥, ⇧, ⌘) for the floating iOS shortcut bar.
/// Tapping a modifier arms it for the next key press or pointer click, then automatically releases it.
public struct OneShotModifierBarState: Equatable, Sendable {
    public private(set) var armedModifiers: InputModifierFlags = []

    public init() {}

    public var hasArmedModifiers: Bool {
        !armedModifiers.isEmpty
    }

    public func isArmed(_ flag: InputModifierFlags) -> Bool {
        armedModifiers.contains(flag)
    }

    public mutating func toggle(_ flag: InputModifierFlags) {
        if armedModifiers.contains(flag) {
            armedModifiers.remove(flag)
        } else {
            armedModifiers.insert(flag)
        }
    }

    public mutating func clear() {
        armedModifiers = []
    }

    /// Returns currently armed modifiers and resets all one-shot locks.
    public mutating func consumeArmedModifiers() -> InputModifierFlags {
        let current = armedModifiers
        armedModifiers = []
        return current
    }
}

/// Action emitted by `CommittedTextIMETracker` after inspecting `UITextInput` state.
public enum CommittedTextIMEAction: Equatable, Sendable {
    /// IME is still composing marked text (e.g. uncommitted Chinese Pinyin "suishenping"); send nothing.
    case ignoreMarkedComposition
    /// No effective text change occurred (e.g. resetting to sentinel).
    case noAction
    /// User pressed Backspace while field was empty.
    case backspace
    /// User pressed Return/Enter.
    case returnKey(precedingText: String?)
    /// Single ASCII character typed while one-shot Command/Control/Option modifier was armed.
    case modifiedCharacter(character: String, modifiers: InputModifierFlags)
    /// Confirmed committed Unicode text (e.g. Chinese characters "手机屏" or dictated sentence).
    case committedText(String)
}

/// Pure, testable Chinese IME & dictation text filter ensuring intermediate Pinyin (`markedTextRange != nil`)
/// is NEVER sent as plain text to Mac, while committed characters, dictation, Return, Backspace, and
/// one-shot Mac shortcuts (`⌘`/`⌃`/`⌥` + initial single ASCII letter/digit) work reliably.
public struct CommittedTextIMETracker: Sendable {
    /// Single zero-width space sentinel kept in the hidden `UITextView` when idle so software Backspace is always detectable.
    public static let sentinelString = "\u{200B}"

    public init() {}

    /// Returns `true` when `modifiers` includes a Mac shortcut modifier (`⌘`, `⌃`, or `⌥`).
    /// Shift-only (`⇧`) does not qualify so normal IME composition is unaffected.
    public static func hasShortcutModifier(_ modifiers: InputModifierFlags) -> Bool {
        !modifiers.intersection([.command, .control, .option]).isEmpty
    }

    /// Returns `true` when `text` is a single ASCII letter (`A-Z`, `a-z`) or digit (`0-9`).
    public static func isShortcutEligibleASCIIAlphanumeric(_ text: String) -> Bool {
        guard text.count == 1,
              text.unicodeScalars.count == 1,
              let scalar = text.unicodeScalars.first else {
            return false
        }
        let value = scalar.value
        return (value >= 0x41 && value <= 0x5A)
            || (value >= 0x61 && value <= 0x7A)
            || (value >= 0x30 && value <= 0x39)
    }

    /// Evaluates the current `UITextView` text, `hasMarkedText` flag, currently armed modifiers, and whether
    /// an IME composition was already in progress before this edit.
    /// Returns the action to send to Mac and whether the caller should reset the `UITextView` back to `sentinelString`.
    public func processTextChange(
        currentText: String,
        hasMarkedText: Bool,
        armedModifiers: InputModifierFlags = [],
        wasInMarkedComposition: Bool = false,
        consumeArmedModifiers: () -> InputModifierFlags
    ) -> (action: CommittedTextIMEAction, shouldResetToSentinel: Bool) {
        if hasMarkedText {
            let payload = currentText.replacingOccurrences(of: Self.sentinelString, with: "")
            // Exception: when ⌘/⌃/⌥ is armed (Shift-only excluded) and IME just started composing
            // with a single ASCII letter or digit, cancel composition and emit the Mac shortcut immediately.
            if !wasInMarkedComposition,
               Self.hasShortcutModifier(armedModifiers),
               Self.isShortcutEligibleASCIIAlphanumeric(payload) {
                let consumed = consumeArmedModifiers()
                let effectiveModifiers = Self.hasShortcutModifier(consumed) ? consumed : armedModifiers
                return (.modifiedCharacter(character: payload.lowercased(), modifiers: effectiveModifiers), true)
            }
            // Otherwise never emit anything while Chinese Pinyin or multi-stage IME composition is active.
            return (.ignoreMarkedComposition, false)
        }

        if currentText == Self.sentinelString {
            return (.noAction, false)
        }

        // Sentinel deleted -> user tapped Backspace on software keyboard
        if currentText.isEmpty {
            return (.backspace, true)
        }

        let payload = currentText.replacingOccurrences(of: Self.sentinelString, with: "")
        if payload.isEmpty {
            return (.noAction, true)
        }

        if payload == "\n" || payload == "\r" {
            return (.returnKey(precedingText: nil), true)
        }

        if payload.hasSuffix("\n") {
            let prefix = String(payload.dropLast())
            return (.returnKey(precedingText: prefix.isEmpty ? nil : prefix), true)
        }

        let modifiers = consumeArmedModifiers()
        if Self.hasShortcutModifier(modifiers),
           payload.count == 1,
           let scalar = payload.unicodeScalars.first,
           scalar.isASCII {
            return (.modifiedCharacter(character: payload.lowercased(), modifiers: modifiers), true)
        }

        if modifiers.contains(.shift), payload.count == 1 {
            return (.committedText(payload.uppercased()), true)
        }

        return (.committedText(payload), true)
    }
}
