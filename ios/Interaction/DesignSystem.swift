import SwiftUI
import UIKit

/// Centralized brand strings and asset identifiers so renaming the app updates headers and panels in one place.
public enum AppBrand {
    public static let displayName: String = "Koala"
    public static let markImageName: String = "KoalaMark"
    public static let settingsTitle: String = String(localized: "Koala 设置")
    public static let connectButtonTitle: String = String(localized: "连接 Mac")
    public static let connectButtonAccessibilityLabel: String = String(localized: "连接 Mac")
}

/// Exact sRGB color token that can be converted to both `UIColor` and SwiftUI `Color` and asserted in unit tests.
public struct RGBAColorToken: Equatable, Sendable {
    public let red: CGFloat
    public let green: CGFloat
    public let blue: CGFloat
    public let alpha: CGFloat

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public init(hex: UInt32, alpha: CGFloat = 1.0) {
        self.red = CGFloat((hex >> 16) & 0xFF) / 255.0
        self.green = CGFloat((hex >> 8) & 0xFF) / 255.0
        self.blue = CGFloat(hex & 0xFF) / 255.0
        self.alpha = alpha
    }

    public var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    public var color: Color {
        Color(uiColor: uiColor)
    }
}

/// Complete light or dark color palette following the Magpie visual language.
public struct DesignPalette: Equatable, Sendable {
    public let pageBackground: RGBAColorToken
    public let cardBackground: RGBAColorToken
    public let border: RGBAColorToken
    public let primaryText: RGBAColorToken
    public let secondaryText: RGBAColorToken
    public let tertiaryText: RGBAColorToken
    public let accent: RGBAColorToken
    public let accentForeground: RGBAColorToken
    public let relayPathIndicator: RGBAColorToken
    public let subtleFill: RGBAColorToken
    public let success: RGBAColorToken
    public let warning: RGBAColorToken
    public let danger: RGBAColorToken
    public let floatingSurface: RGBAColorToken
    public let toggleTint: RGBAColorToken
    public let cardShadow: RGBAColorToken
    public let floatingShadow: RGBAColorToken
}

/// Single source of truth for Koala iOS visual tokens (Magpie-inspired light & dark system).
public enum DesignSystem {
    public static let light = DesignPalette(
        pageBackground: RGBAColorToken(hex: 0xF4F4F6),
        cardBackground: RGBAColorToken(hex: 0xFFFFFF),
        border: RGBAColorToken(hex: 0xE3E3E8),
        primaryText: RGBAColorToken(hex: 0x1C1C21),
        secondaryText: RGBAColorToken(hex: 0x4B4B53),
        tertiaryText: RGBAColorToken(hex: 0x6E6E73),
        accent: RGBAColorToken(hex: 0x2F6B5A),
        accentForeground: RGBAColorToken(hex: 0xFFFFFF),
        relayPathIndicator: RGBAColorToken(hex: 0x4F46E5),
        subtleFill: RGBAColorToken(red: 0, green: 0, blue: 0, alpha: 0.05),
        success: RGBAColorToken(hex: 0x34C759),
        warning: RGBAColorToken(hex: 0xFF9500),
        danger: RGBAColorToken(hex: 0xD70015),
        floatingSurface: RGBAColorToken(red: 1, green: 1, blue: 1, alpha: 0.82),
        toggleTint: RGBAColorToken(hex: 0x2F6B5A),
        cardShadow: RGBAColorToken(red: 0, green: 0, blue: 0, alpha: 0.04),
        floatingShadow: RGBAColorToken(red: 0, green: 0, blue: 0, alpha: 0.14)
    )

    public static let dark = DesignPalette(
        pageBackground: RGBAColorToken(hex: 0x1A1A1E),
        cardBackground: RGBAColorToken(hex: 0x232327),
        border: RGBAColorToken(hex: 0x333339),
        primaryText: RGBAColorToken(hex: 0xEDEDF1),
        secondaryText: RGBAColorToken(hex: 0xB9B9C1),
        tertiaryText: RGBAColorToken(hex: 0x98989D),
        accent: RGBAColorToken(hex: 0x8CC7B2),
        accentForeground: RGBAColorToken(hex: 0x0E2A22),
        relayPathIndicator: RGBAColorToken(hex: 0xA5B4FC),
        subtleFill: RGBAColorToken(red: 1, green: 1, blue: 1, alpha: 0.07),
        success: RGBAColorToken(hex: 0x34C759),
        warning: RGBAColorToken(hex: 0xFF9F0A),
        danger: RGBAColorToken(hex: 0xFF453A),
        floatingSurface: RGBAColorToken(red: 40.0 / 255.0, green: 40.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.82),
        toggleTint: RGBAColorToken(hex: 0x3D8A71),
        cardShadow: RGBAColorToken(red: 0, green: 0, blue: 0, alpha: 0.04),
        floatingShadow: RGBAColorToken(red: 0, green: 0, blue: 0, alpha: 0.14)
    )

    public static func palette(for colorScheme: ColorScheme) -> DesignPalette {
        colorScheme == .dark ? dark : light
    }

    public enum Colors {
        public static func dynamicUIColor(_ keyPath: KeyPath<DesignPalette, RGBAColorToken>) -> UIColor {
            UIColor { traits in
                let token = (traits.userInterfaceStyle == .dark ? DesignSystem.dark : DesignSystem.light)[keyPath: keyPath]
                return token.uiColor
            }
        }

        public static func dynamicColor(_ keyPath: KeyPath<DesignPalette, RGBAColorToken>) -> Color {
            Color(uiColor: dynamicUIColor(keyPath))
        }

        public static let pageBackground = dynamicColor(\.pageBackground)
        public static let cardBackground = dynamicColor(\.cardBackground)
        public static let border = dynamicColor(\.border)
        public static let primaryText = dynamicColor(\.primaryText)
        public static let secondaryText = dynamicColor(\.secondaryText)
        public static let tertiaryText = dynamicColor(\.tertiaryText)
        public static let accent = dynamicColor(\.accent)
        public static let accentForeground = dynamicColor(\.accentForeground)
        public static let relayPathIndicator = dynamicColor(\.relayPathIndicator)
        public static let subtleFill = dynamicColor(\.subtleFill)
        public static let success = dynamicColor(\.success)
        public static let warning = dynamicColor(\.warning)
        public static let danger = dynamicColor(\.danger)
        public static let floatingSurface = dynamicColor(\.floatingSurface)
        public static let toggleTint = dynamicColor(\.toggleTint)
        public static let cardShadow = dynamicColor(\.cardShadow)
        public static let floatingShadow = dynamicColor(\.floatingShadow)
        /// Video canvas surround remains pure black in the stream view.
        public static let streamCanvasBlack = Color.black
    }

    public enum Radius {
        public static let card: CGFloat = 12
        public static let control: CGFloat = 8
        public static let tag: CGFloat = 5
        public static let segmentedTrack: CGFloat = 9
        public static let segmentedItem: CGFloat = 7
    }

    public enum Border {
        public static let width: CGFloat = 1
    }

    public enum Shadow {
        public static let cardX: CGFloat = 0
        public static let cardY: CGFloat = 1
        public static let cardBlur: CGFloat = 2

        public static let floatingX: CGFloat = 0
        public static let floatingY: CGFloat = 8
        /// CSS `0 8px 28px` maps cleanly to SwiftUI shadow radius `14`.
        public static let floatingRadius: CGFloat = 14
    }

    public enum Typography {
        public static let pageTitle = Font.system(size: 22, weight: .semibold)
        public static let sectionTitle = Font.system(size: 13, weight: .semibold)
        public static let body = Font.system(size: 14, weight: .regular)
        public static let bodyMedium = Font.system(size: 14, weight: .medium)
        public static let bodySemibold = Font.system(size: 14, weight: .semibold)
        public static let bodyLarge = Font.system(size: 15, weight: .medium)
        public static let segmented = Font.system(size: 13, weight: .medium)
        public static let caption = Font.system(size: 12, weight: .regular)
        public static let captionMedium = Font.system(size: 12, weight: .medium)
        public static let tag = Font.system(size: 11, weight: .medium)
    }
}

// MARK: - Surface & Input Modifiers

public struct KoalaCardModifier: ViewModifier {
    public var padding: CGFloat

    public init(padding: CGFloat = 14) {
        self.padding = padding
    }

    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignSystem.Colors.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.Radius.card, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.border, lineWidth: DesignSystem.Border.width)
            )
            .shadow(
                color: DesignSystem.Colors.cardShadow,
                radius: DesignSystem.Shadow.cardBlur,
                x: DesignSystem.Shadow.cardX,
                y: DesignSystem.Shadow.cardY
            )
    }
}

public struct KoalaInputFieldModifier: ViewModifier {
    public func body(content: Content) -> some View {
        content
            .font(DesignSystem.Typography.body)
            .foregroundStyle(DesignSystem.Colors.primaryText)
            .tint(DesignSystem.Colors.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(DesignSystem.Colors.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.border, lineWidth: DesignSystem.Border.width)
            )
    }
}

public struct KoalaFloatingSurfaceModifier: ViewModifier {
    public var cornerRadius: CGFloat

    public init(cornerRadius: CGFloat = DesignSystem.Radius.card) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial)
                    DesignSystem.Colors.floatingSurface
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.border, lineWidth: DesignSystem.Border.width)
            )
            .shadow(
                color: DesignSystem.Colors.floatingShadow,
                radius: DesignSystem.Shadow.floatingRadius,
                x: DesignSystem.Shadow.floatingX,
                y: DesignSystem.Shadow.floatingY
            )
    }
}

public extension View {
    func koalaCard(padding: CGFloat = 14) -> some View {
        modifier(KoalaCardModifier(padding: padding))
    }

    func koalaInputField() -> some View {
        modifier(KoalaInputFieldModifier())
    }

    func koalaFloatingSurface(cornerRadius: CGFloat = DesignSystem.Radius.card) -> some View {
        modifier(KoalaFloatingSurfaceModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - Button & Toggle Styles

public struct KoalaPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    public var compact: Bool

    public init(compact: Bool = false) {
        self.compact = compact
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(compact ? DesignSystem.Typography.captionMedium.weight(.semibold) : DesignSystem.Typography.bodySemibold)
            .foregroundStyle(DesignSystem.Colors.accentForeground)
            .padding(.horizontal, compact ? 11 : 14)
            .padding(.vertical, compact ? 6 : 10)
            .background(DesignSystem.Colors.accent)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous))
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.85 : 1.0))
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

public struct KoalaSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    public var compact: Bool

    public init(compact: Bool = false) {
        self.compact = compact
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(compact ? DesignSystem.Typography.captionMedium : DesignSystem.Typography.bodyMedium)
            .foregroundStyle(DesignSystem.Colors.primaryText)
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 6 : 9)
            .background(
                ZStack {
                    DesignSystem.Colors.cardBackground
                    if configuration.isPressed {
                        DesignSystem.Colors.subtleFill
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.border, lineWidth: DesignSystem.Border.width)
            )
            .shadow(
                color: DesignSystem.Colors.cardShadow,
                radius: DesignSystem.Shadow.cardBlur,
                x: DesignSystem.Shadow.cardX,
                y: DesignSystem.Shadow.cardY
            )
            .opacity(isEnabled ? 1.0 : 0.45)
    }
}

public struct KoalaDangerButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    public var compact: Bool

    public init(compact: Bool = false) {
        self.compact = compact
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(compact ? DesignSystem.Typography.captionMedium : DesignSystem.Typography.bodySemibold)
            .foregroundStyle(DesignSystem.Colors.danger)
            .padding(.horizontal, compact ? 10 : 14)
            .padding(.vertical, compact ? 6 : 10)
            .background(
                ZStack {
                    DesignSystem.Colors.cardBackground
                    if configuration.isPressed {
                        DesignSystem.Colors.danger.opacity(0.08)
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.danger.opacity(0.35), lineWidth: DesignSystem.Border.width)
            )
            .opacity(isEnabled ? 1.0 : 0.45)
    }
}

public extension View {
    /// 使用浅色和深色各自的桉叶绿着色原生 Toggle，并保留系统 Switch 的无障碍语义。
    func koalaToggleTint() -> some View {
        tint(DesignSystem.Colors.toggleTint)
    }
}

// MARK: - Reusable Components

public enum KoalaTagTone {
    case neutral
    case success
    case warning
    case danger
    case accent

    var foreground: Color {
        switch self {
        case .neutral: return DesignSystem.Colors.secondaryText
        case .success: return DesignSystem.Colors.success
        case .warning: return DesignSystem.Colors.warning
        case .danger: return DesignSystem.Colors.danger
        case .accent: return DesignSystem.Colors.accent
        }
    }

    var background: Color {
        switch self {
        case .neutral: return DesignSystem.Colors.subtleFill
        case .success: return DesignSystem.Colors.success.opacity(0.12)
        case .warning: return DesignSystem.Colors.warning.opacity(0.14)
        case .danger: return DesignSystem.Colors.danger.opacity(0.11)
        case .accent: return DesignSystem.Colors.accent.opacity(0.12)
        }
    }
}

/// Shape cue for a status, so success, warning and failure are not told apart by color alone.
///
/// Passing a symbol to `KoalaStatusDot` or `KoalaStatusTag` draws the glyph in place of the round dot
/// and gives VoiceOver a status word. The parameter defaults to `nil`; without it both components
/// render and expose accessibility exactly as they did before the parameter existed.
public enum KoalaStatusSymbol: Equatable, Sendable {
    case success
    case warning
    case danger

    /// SF Symbol drawn instead of the filled circle.
    public var systemImageName: String {
        switch self {
        case .success: return "checkmark"
        case .warning: return "exclamationmark"
        case .danger: return "xmark"
        }
    }

    /// Status word read by VoiceOver for the glyph. The text beside the glyph still names the specific state.
    public var accessibilityLabel: LocalizedStringResource {
        switch self {
        case .success: return "成功"
        case .warning: return "警告"
        case .danger: return "错误"
        }
    }
}

public struct KoalaStatusDot: View {
    public let color: Color
    public var size: CGFloat
    /// `nil` (the default) draws the plain filled circle with no accessibility element, as before.
    public var symbol: KoalaStatusSymbol?

    public init(color: Color, size: CGFloat = 7, symbol: KoalaStatusSymbol? = nil) {
        self.color = color
        self.size = size
        self.symbol = symbol
    }

    public var body: some View {
        if let symbol {
            Image(systemName: symbol.systemImageName)
                .font(.system(size: size * 1.25, weight: .heavy))
                .foregroundStyle(color)
                .frame(width: size, height: size)
                .accessibilityLabel(Text(symbol.accessibilityLabel))
                // The checkmark glyph otherwise gets the selected trait, which a status is not.
                .accessibilityRemoveTraits(.isSelected)
        } else {
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
    }
}

public struct KoalaStatusTag: View {
    public let text: Text
    public let tone: KoalaTagTone
    public let showDot: Bool
    /// `nil` (the default) keeps the original look and a single text accessibility element.
    /// With a symbol, the glyph replaces the dot (shown whether or not `showDot` is set) and
    /// VoiceOver reads the status word followed by the tag text.
    public let symbol: KoalaStatusSymbol?

    public init(
        _ key: LocalizedStringKey,
        tone: KoalaTagTone = .neutral,
        showDot: Bool = false,
        symbol: KoalaStatusSymbol? = nil
    ) {
        self.text = Text(key)
        self.tone = tone
        self.showDot = showDot
        self.symbol = symbol
    }

    /// 运行时拼出的动态文字（路径名、显示名等），原样显示，不做本地化查找。
    public init(
        verbatim text: String,
        tone: KoalaTagTone = .neutral,
        showDot: Bool = false,
        symbol: KoalaStatusSymbol? = nil
    ) {
        self.text = Text(verbatim: text)
        self.tone = tone
        self.showDot = showDot
        self.symbol = symbol
    }

    public var body: some View {
        if let symbol {
            HStack(spacing: 5) {
                KoalaStatusDot(color: tone.foreground, size: 7, symbol: symbol)
                text
                    .font(DesignSystem.Typography.tag)
                    .monospacedDigit()
                    .foregroundStyle(tone.foreground)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tone.background)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.tag, style: .continuous))
            .accessibilityElement(children: .combine)
        } else {
            HStack(spacing: 5) {
                if showDot {
                    KoalaStatusDot(color: tone.foreground, size: 6)
                }
                text
                    .font(DesignSystem.Typography.tag)
                    .monospacedDigit()
                    .foregroundStyle(tone.foreground)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tone.background)
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.tag, style: .continuous))
        }
    }
}

public struct KoalaSectionHeader: View {
    public let title: Text
    public let badge: String?

    public init(_ key: LocalizedStringKey, badge: String? = nil) {
        self.title = Text(key)
        self.badge = badge
    }

    /// 运行时拼出的动态标题，原样显示，不做本地化查找。
    public init(verbatim title: String, badge: String? = nil) {
        self.title = Text(verbatim: title)
        self.badge = badge
    }

    public var body: some View {
        HStack(spacing: 8) {
            title
                .font(DesignSystem.Typography.sectionTitle)
                .foregroundStyle(DesignSystem.Colors.primaryText)
            if let badge {
                KoalaStatusTag(verbatim: badge, tone: .neutral)
            }
            Spacer(minLength: 0)
        }
    }
}

public struct KoalaEmptyStateView: View {
    public let text: Text

    public init(_ key: LocalizedStringKey) {
        self.text = Text(key)
    }

    /// 运行时拼出的动态文字，原样显示，不做本地化查找。
    public init(verbatim text: String) {
        self.text = Text(verbatim: text)
    }

    public var body: some View {
        text
            .font(DesignSystem.Typography.caption)
            .foregroundStyle(DesignSystem.Colors.tertiaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 22)
            .background(DesignSystem.Colors.cardBackground.opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.Radius.card, style: .continuous)
                    .stroke(
                        DesignSystem.Colors.border,
                        style: StrokeStyle(lineWidth: DesignSystem.Border.width, dash: [4, 4])
                    )
            )
    }
}

public struct KoalaDivider: View {
    public init() {}

    public var body: some View {
        Rectangle()
            .fill(DesignSystem.Colors.border)
            .frame(height: DesignSystem.Border.width)
    }
}

/// Reusable Magpie-style segmented selector: subtle track fill with an elevated card pill for the selected option.
public struct KoalaSegmentedControl<Option: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    public let options: [Option]
    @Binding public var selection: Option
    /// The segment title, looked up in the String Catalog in the view's locale.
    public let title: (Option) -> LocalizedStringResource

    public init(
        options: [Option],
        selection: Binding<Option>,
        title: @escaping (Option) -> LocalizedStringResource
    ) {
        self.options = options
        self._selection = selection
        self.title = title
    }

    public func isSelected(_ option: Option) -> Bool {
        selection == option
    }

    public var selectedIndex: Int? {
        options.firstIndex(of: selection)
    }

    public func select(_ option: Option) {
        guard options.contains(option), selection != option else { return }
        selection = option
    }

    private var trackBackground: Color {
        colorScheme == .dark ? DesignSystem.Colors.pageBackground : DesignSystem.Colors.subtleFill
    }

    private var selectedPillBackground: Color {
        colorScheme == .dark ? DesignSystem.Colors.border : DesignSystem.Colors.cardBackground
    }

    public var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.self) { option in
                let selected = isSelected(option)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        select(option)
                    }
                } label: {
                    Text(title(option))
                        .font(DesignSystem.Typography.segmented)
                        .foregroundStyle(selected ? DesignSystem.Colors.primaryText : DesignSystem.Colors.tertiaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .background(
                            Group {
                                if selected {
                                    RoundedRectangle(cornerRadius: DesignSystem.Radius.segmentedItem, style: .continuous)
                                        .fill(selectedPillBackground)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DesignSystem.Radius.segmentedItem, style: .continuous)
                                                .strokeBorder(
                                                    colorScheme == .dark
                                                        ? DesignSystem.Colors.subtleFill
                                                        : DesignSystem.Colors.border.opacity(0.65),
                                                    lineWidth: 0.75
                                                )
                                        )
                                        .shadow(
                                            color: DesignSystem.Colors.cardShadow,
                                            radius: DesignSystem.Shadow.cardBlur,
                                            x: DesignSystem.Shadow.cardX,
                                            y: DesignSystem.Shadow.cardY
                                        )
                                } else {
                                    Color.clear
                                }
                            }
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(3)
        .background(trackBackground)
        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.segmentedTrack, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.Radius.segmentedTrack, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? DesignSystem.Colors.border.opacity(0.75) : Color.clear,
                    lineWidth: 0.75
                )
        )
    }
}
