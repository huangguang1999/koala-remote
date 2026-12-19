import SwiftUI
import UIKit
import XCTest
@testable import Koala

/// Accessibility guard for `ios/Interaction/DesignSystem.swift`.
///
/// The contrast test recomputes every combination in the contrast audit of `docs/design-system.md`
/// with the WCAG 2.x relative-luminance formula. Colors are read the way the app draws them: each
/// SwiftUI color is turned into a `UIColor` and resolved with
/// `resolvedColor(with: UITraitCollection(userInterfaceStyle:))` for light and dark mode. A translucent
/// color is composited over the opaque card or page background it sits on before the ratio is taken.
///
/// The test is a ratchet. It fails when
/// - a combination is below its requirement and is not listed in `knownFailures`, or
/// - a combination listed in `knownFailures` now meets its requirement, so the audit in
///   `docs/design-system.md` and the list are updated together and the list can only shrink, or
/// - an entry in `knownFailures` no longer matches any combination.
///
/// The full table of computed ratios is printed to the test log and attached to the test result;
/// use it when updating the audit tables in `docs/design-system.md`.
@MainActor
final class DesignSystemAccessibilityTests: XCTestCase {

    // MARK: - Known failures

    /// Combinations that are below their requirement today, keyed by `Check.id`. They match
    /// "Failures to address later" in `docs/design-system.md`. Fixing them changes colors that users
    /// see every day, which is a separate decision; until then they are recorded here with the reason.
    private static let knownFailures: [String: String] = {
        var failures: [String: String] = [:]
        func add(_ ids: [String], reason: String) {
            for id in ids {
                failures[id] = reason
            }
        }
        add(
            [
                "`success` text on page [light]",
                "`success` text on card [light]",
                "`warning` text on page [light]",
                "`warning` text on card [light]",
                "Tag `success` text over card [light]",
                "Tag `success` text over page [light]",
                "Tag `warning` text over card [light]",
                "Tag `warning` text over page [light]"
            ],
            reason: "success (#34C759) and warning (#FF9500) are bright system tints; as text on near-white surfaces they reach only about 1.8:1 to 2.2:1."
        )
        add(
            [
                "Tag `danger` text over card [light]",
                "Tag `danger` text over page [light]",
                "Tag `danger` text over card [dark]"
            ],
            reason: "The 11% danger tint behind danger tag text lowers the ratio just below 4.5:1."
        )
        add(
            ["Segmented control unselected `tertiaryText` on track over page [light]"],
            reason: "The light track is black at 5%; over the page background it darkens the backdrop enough to drop tertiary text to about 4.1:1. Over a card it passes."
        )
        add(
            [
                "Status dot `success` on page [light]",
                "Status dot `success` on card [light]",
                "Status dot `warning` on page [light]",
                "Status dot `warning` on card [light]"
            ],
            reason: "As filled dots, success and warning are below the 3:1 minimum for meaningful graphics on light backgrounds."
        )
        return failures
    }()

    // MARK: - Tests

    func testContrastRatchetAgainstKnownFailures() {
        let checks = Self.allChecks()
        let ids = checks.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "Every contrast check needs a unique name")

        for check in checks {
            let isKnown = Self.knownFailures[check.id] != nil
            if !check.passes && !isKnown {
                XCTFail(
                    "New contrast failure: \(check.id): actual \(Self.format(check.ratio)):1, required \(Self.format(check.requirement.minimum)):1 (\(check.requirement.name)). Fix the color, or, if the user decides to accept it, add it to knownFailures and to docs/design-system.md."
                )
            } else if check.passes && isKnown {
                XCTFail(
                    "Known contrast failure now passes: \(check.id): actual \(Self.format(check.ratio)):1, required \(Self.format(check.requirement.minimum)):1 (\(check.requirement.name)). Remove it from knownFailures and update the audit in docs/design-system.md."
                )
            }
        }

        let staleEntries = Set(Self.knownFailures.keys).subtracting(ids).sorted()
        for entry in staleEntries {
            XCTFail("knownFailures entry does not match any contrast check: \(entry)")
        }

        let report = Self.markdownReport(for: checks)
        print(report)
        let attachment = XCTAttachment(string: report)
        attachment.name = "contrast-report.md"
        add(attachment)
    }

    /// The guard is only meaningful if colors resolve per mode, including the translucent tag tints.
    func testColorResolutionFollowsPaletteInBothModes() {
        let tokens: [(String, KeyPath<DesignPalette, RGBAColorToken>, Color)] = [
            ("pageBackground", \.pageBackground, DesignSystem.Colors.pageBackground),
            ("cardBackground", \.cardBackground, DesignSystem.Colors.cardBackground),
            ("border", \.border, DesignSystem.Colors.border),
            ("primaryText", \.primaryText, DesignSystem.Colors.primaryText),
            ("secondaryText", \.secondaryText, DesignSystem.Colors.secondaryText),
            ("tertiaryText", \.tertiaryText, DesignSystem.Colors.tertiaryText),
            ("accent", \.accent, DesignSystem.Colors.accent),
            ("accentForeground", \.accentForeground, DesignSystem.Colors.accentForeground),
            ("relayPathIndicator", \.relayPathIndicator, DesignSystem.Colors.relayPathIndicator),
            ("subtleFill", \.subtleFill, DesignSystem.Colors.subtleFill),
            ("success", \.success, DesignSystem.Colors.success),
            ("warning", \.warning, DesignSystem.Colors.warning),
            ("danger", \.danger, DesignSystem.Colors.danger),
            ("floatingSurface", \.floatingSurface, DesignSystem.Colors.floatingSurface)
        ]
        for mode in Mode.allCases {
            let palette = mode == .dark ? DesignSystem.dark : DesignSystem.light
            for (name, keyPath, color) in tokens {
                let resolved = Self.resolve(color, in: mode)
                let token = palette[keyPath: keyPath]
                XCTAssertEqual(resolved.red, Double(token.red), accuracy: 0.5 / 255, "\(name) red [\(mode.rawValue)]")
                XCTAssertEqual(resolved.green, Double(token.green), accuracy: 0.5 / 255, "\(name) green [\(mode.rawValue)]")
                XCTAssertEqual(resolved.blue, Double(token.blue), accuracy: 0.5 / 255, "\(name) blue [\(mode.rawValue)]")
                XCTAssertEqual(resolved.alpha, Double(token.alpha), accuracy: 0.5 / 255, "\(name) alpha [\(mode.rawValue)]")
            }

            for tone in [KoalaTagTone.success, .warning, .danger, .accent] {
                let foreground = Self.resolve(tone.foreground, in: mode)
                let background = Self.resolve(tone.background, in: mode)
                XCTAssertEqual(background.red, foreground.red, accuracy: 0.5 / 255, "\(tone) tint red [\(mode.rawValue)]")
                XCTAssertEqual(background.green, foreground.green, accuracy: 0.5 / 255, "\(tone) tint green [\(mode.rawValue)]")
                XCTAssertEqual(background.blue, foreground.blue, accuracy: 0.5 / 255, "\(tone) tint blue [\(mode.rawValue)]")
                XCTAssertGreaterThan(background.alpha, 0, "\(tone) tint is visible [\(mode.rawValue)]")
                XCTAssertLessThan(background.alpha, 1, "\(tone) tint is translucent [\(mode.rawValue)]")
            }
        }
        // danger differs between modes (#D70015 and #FF453A), so a resolver that ignored the mode would fail here.
        XCTAssertNotEqual(
            Self.resolve(KoalaTagTone.danger.background, in: .light).red,
            Self.resolve(KoalaTagTone.danger.background, in: .dark).red,
            accuracy: 1.0 / 255
        )
    }

    func testStatusComponentsDefaultToNoSymbol() {
        XCTAssertNil(KoalaStatusTag("连接失败").symbol)
        XCTAssertNil(KoalaStatusTag("连接失败", tone: .danger, showDot: true).symbol)
        XCTAssertNil(KoalaStatusTag(verbatim: "USB", tone: .success).symbol)
        XCTAssertNil(KoalaStatusDot(color: DesignSystem.Colors.success).symbol)
        XCTAssertNil(KoalaStatusDot(color: DesignSystem.Colors.danger, size: 5).symbol)
        XCTAssertEqual(KoalaStatusDot(color: DesignSystem.Colors.success).size, 7)
        XCTAssertEqual(KoalaStatusTag("连接失败", tone: .danger, symbol: .danger).symbol, .danger)
        XCTAssertEqual(KoalaStatusDot(color: DesignSystem.Colors.warning, symbol: .warning).symbol, .warning)
    }

    func testStatusSymbolsUseDistinctSystemGlyphsAndLabels() {
        let symbols: [KoalaStatusSymbol] = [.success, .warning, .danger]
        XCTAssertEqual(symbols.map(\.systemImageName), ["checkmark", "exclamationmark", "xmark"])
        for symbol in symbols {
            XCTAssertNotNil(UIImage(systemName: symbol.systemImageName), "SF Symbol \(symbol.systemImageName) exists")
            XCTAssertFalse(String(localized: symbol.accessibilityLabel).isEmpty, "\(symbol) has a VoiceOver label")
        }
        let labels = Set(symbols.map { String(localized: $0.accessibilityLabel) })
        XCTAssertEqual(labels.count, symbols.count, "Each status symbol is read differently")
    }

    // MARK: - Combinations

    private enum Mode: String, CaseIterable {
        case light
        case dark

        var traits: UITraitCollection {
            UITraitCollection(userInterfaceStyle: self == .dark ? .dark : .light)
        }
    }

    private enum Requirement {
        /// WCAG 1.4.3: body text and functional labels.
        case text
        /// WCAG 1.4.11: graphical objects that carry meaning, such as status dots.
        case graphic

        var minimum: Double {
            switch self {
            case .text: return 4.5
            case .graphic: return 3.0
            }
        }

        var name: String {
            switch self {
            case .text: return "text"
            case .graphic: return "non-text graphic"
            }
        }
    }

    private struct Check {
        let combination: String
        let mode: Mode
        let ratio: Double
        let requirement: Requirement

        var id: String { "\(combination) [\(mode.rawValue)]" }
        var passes: Bool { ratio >= requirement.minimum }
    }

    private struct RGBA {
        var red: Double
        var green: Double
        var blue: Double
        var alpha: Double
    }

    /// All combinations from the contrast audit in `docs/design-system.md`, in the order of its tables.
    private static func allChecks() -> [Check] {
        var checks: [Check] = []
        for mode in Mode.allCases {
            let page = resolve(DesignSystem.Colors.pageBackground, in: mode)
            let card = resolve(DesignSystem.Colors.cardBackground, in: mode)
            let backdrops: [(String, RGBA)] = [("page", page), ("card", card)]

            func add(_ combination: String, _ foreground: RGBA, on background: RGBA, _ requirement: Requirement = .text) {
                checks.append(Check(
                    combination: combination,
                    mode: mode,
                    ratio: contrastRatio(foreground, background),
                    requirement: requirement
                ))
            }

            // Text colors on page and card backgrounds.
            let textColors: [(String, Color)] = [
                ("primaryText", DesignSystem.Colors.primaryText),
                ("secondaryText", DesignSystem.Colors.secondaryText),
                ("tertiaryText", DesignSystem.Colors.tertiaryText),
                ("accent", DesignSystem.Colors.accent),
                ("relayPathIndicator", DesignSystem.Colors.relayPathIndicator),
                ("danger", DesignSystem.Colors.danger),
                ("success", DesignSystem.Colors.success),
                ("warning", DesignSystem.Colors.warning)
            ]
            for (name, color) in textColors {
                for (backdropName, backdrop) in backdrops {
                    add("`\(name)` text on \(backdropName)", resolve(color, in: mode), on: backdrop)
                }
            }
            add(
                "`accentForeground` text on `accent`",
                resolve(DesignSystem.Colors.accentForeground, in: mode),
                on: opaque(resolve(DesignSystem.Colors.accent, in: mode))
            )

            // Status tags: the tone foreground on the tone's translucent background (KoalaTagTone).
            let tones: [(String, KoalaTagTone)] = [
                ("neutral", .neutral), ("accent", .accent), ("danger", .danger), ("success", .success), ("warning", .warning)
            ]
            for (name, tone) in tones {
                for backdropName in ["card", "page"] {
                    let backdrop = backdropName == "card" ? card : page
                    add(
                        "Tag `\(name)` text over \(backdropName)",
                        resolve(tone.foreground, in: mode),
                        on: composite(resolve(tone.background, in: mode), over: backdrop)
                    )
                }
            }

            // Empty state: mirrors KoalaEmptyStateView, which draws cardBackground at 60% and sits on the page.
            add(
                "Empty state `tertiaryText` on 60% card over page",
                resolve(DesignSystem.Colors.tertiaryText, in: mode),
                on: composite(resolve(DesignSystem.Colors.cardBackground.opacity(0.6), in: mode), over: page)
            )

            // Segmented control: mirrors KoalaSegmentedControl.trackBackground and selectedPillBackground.
            let track = mode == .dark ? DesignSystem.Colors.pageBackground : DesignSystem.Colors.subtleFill
            for backdropName in ["card", "page"] {
                let backdrop = backdropName == "card" ? card : page
                add(
                    "Segmented control unselected `tertiaryText` on track over \(backdropName)",
                    resolve(DesignSystem.Colors.tertiaryText, in: mode),
                    on: composite(resolve(track, in: mode), over: backdrop)
                )
            }
            let pill = mode == .dark ? DesignSystem.Colors.border : DesignSystem.Colors.cardBackground
            add(
                "Segmented control selected `primaryText` on pill",
                resolve(DesignSystem.Colors.primaryText, in: mode),
                on: opaque(resolve(pill, in: mode))
            )

            // Floating surface: the translucent fill over the page. The `.ultraThinMaterial` under it is not
            // modelled; over video the real backdrop is the frame, see the note in docs/design-system.md.
            let floating = composite(resolve(DesignSystem.Colors.floatingSurface, in: mode), over: page)
            for (name, color) in [
                ("primaryText", DesignSystem.Colors.primaryText),
                ("secondaryText", DesignSystem.Colors.secondaryText),
                ("tertiaryText", DesignSystem.Colors.tertiaryText)
            ] {
                add("Floating surface over page: `\(name)`", resolve(color, in: mode), on: floating)
            }

            // Status dots are meaningful graphics (3:1). These are the colors call sites pass to KoalaStatusDot
            // and the tone colors KoalaStatusTag uses for its dot.
            let dotColors: [(String, Color)] = [
                ("success", DesignSystem.Colors.success),
                ("warning", DesignSystem.Colors.warning),
                ("danger", DesignSystem.Colors.danger),
                ("accent", DesignSystem.Colors.accent),
                ("relayPathIndicator", DesignSystem.Colors.relayPathIndicator),
                ("secondaryText", DesignSystem.Colors.secondaryText),
                ("tertiaryText", DesignSystem.Colors.tertiaryText)
            ]
            for (name, color) in dotColors {
                for (backdropName, backdrop) in backdrops {
                    add("Status dot `\(name)` on \(backdropName)", resolve(color, in: mode), on: backdrop, .graphic)
                }
            }
        }
        return checks
    }

    // MARK: - Color math

    /// Resolves a SwiftUI color to sRGB components for one interface style.
    private static func resolve(_ color: Color, in mode: Mode) -> RGBA {
        let resolved = UIColor(color).resolvedColor(with: mode.traits)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        let converted = resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        XCTAssertTrue(converted, "Color converts to RGB: \(color)")
        return RGBA(red: Double(red), green: Double(green), blue: Double(blue), alpha: Double(alpha))
    }

    /// Source-over compositing in gamma-encoded sRGB, which is how UIKit and SwiftUI blend layers.
    private static func composite(_ foreground: RGBA, over background: RGBA) -> RGBA {
        XCTAssertEqual(background.alpha, 1, accuracy: 0.001, "Composite onto an opaque backdrop")
        let alpha = foreground.alpha
        return RGBA(
            red: foreground.red * alpha + background.red * (1 - alpha),
            green: foreground.green * alpha + background.green * (1 - alpha),
            blue: foreground.blue * alpha + background.blue * (1 - alpha),
            alpha: 1
        )
    }

    private static func opaque(_ color: RGBA) -> RGBA {
        XCTAssertEqual(color.alpha, 1, accuracy: 0.001, "Expected an opaque color")
        return color
    }

    private static func relativeLuminance(_ color: RGBA) -> Double {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
    }

    private static func contrastRatio(_ foreground: RGBA, _ background: RGBA) -> Double {
        XCTAssertEqual(foreground.alpha, 1, accuracy: 0.001, "Foreground must be opaque or composited first")
        let first = relativeLuminance(foreground)
        let second = relativeLuminance(background)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    // MARK: - Report

    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private static func markdownReport(for checks: [Check]) -> String {
        var lines = [
            "| Combination | Light | Dark | Required |",
            "|---|---|---|---|"
        ]
        var seen = Set<String>()
        for check in checks where !seen.contains(check.combination) {
            seen.insert(check.combination)
            func cell(_ mode: Mode) -> String {
                guard let match = checks.first(where: { $0.combination == check.combination && $0.mode == mode }) else {
                    return "—"
                }
                let mark = match.passes ? "" : (knownFailures[match.id] != nil ? " (known)" : " (NEW)")
                return format(match.ratio) + mark
            }
            lines.append("| \(check.combination) | \(cell(.light)) | \(cell(.dark)) | \(format(check.requirement.minimum)) |")
        }
        return lines.joined(separator: "\n")
    }
}
