import CoreText
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
import KoalaShared
@testable import Koala

/// Renders design-system views to PNG so a reviewer can see how a change in `ios/Interaction` looks.
///
/// Each preview is drawn with `ImageRenderer` four times: light and dark mode, zh-Hans and en. Every PNG is
/// attached to the test result (`XCTAttachment`, kept on success); `.github/workflows/ui-preview.yml` exports
/// them with `xcrun xcresulttool export attachments`. When the environment variable `KOALA_PREVIEW_DIR` is
/// set, the PNGs are also written to that directory (with xcodebuild, pass it as
/// `TEST_RUNNER_KOALA_PREVIEW_DIR=<dir>`, which xcodebuild forwards to the test process).
///
/// This test produces images only. It asserts that each image exists, is not blank and has a sensible
/// size; it does not compare pixels with a reference.
///
/// Only pure SwiftUI views are rendered. `ImageRenderer` draws text, images, shapes and their compositions,
/// but shows a placeholder for views provided by UIKit, such as navigation containers, text fields,
/// switches and any `UIViewRepresentable` (a full `ConnectionHomeView` renders as one placeholder).
/// Materials such as `.ultraThinMaterial` and other system effects can also differ from a device. The full
/// screens are therefore not rendered here; the previews show the design-system components with the texts
/// the screens use. Text from the String Catalog (`LocalizedStringKey`) follows the preview language;
/// strings the app passes as plain `String`, such as the segment titles, stay as the app writes them.
/// All sample data is neutral: no Mac names, addresses or pairing strings.
@MainActor
final class UIPreviewSnapshotTests: XCTestCase {
    private static let canvasWidth: CGFloat = 390
    private static let renderScale: CGFloat = 2
    private static let languages = ["zh-Hans", "en"]
    private static let schemes: [(name: String, scheme: ColorScheme)] = [("light", .light), ("dark", .dark)]

    func testStatusTagsPreview() throws {
        try renderAllVariants(named: "status-tags") {
            VStack(alignment: .leading, spacing: 10) {
                componentCaption("KoalaStatusTag")
                HStack(spacing: 8) {
                    KoalaStatusTag("TLS 连接", tone: .accent)
                    KoalaStatusTag(verbatim: "2", tone: .neutral)
                    KoalaStatusTag("前台", tone: .success, showDot: true)
                }
                HStack(spacing: 8) {
                    KoalaStatusTag("连接中", tone: .warning, showDot: true)
                    KoalaStatusTag("重连中", tone: .warning, showDot: true)
                    KoalaStatusTag("重试中", tone: .warning, showDot: true)
                }
                HStack(spacing: 8) {
                    KoalaStatusTag("USB 就绪", tone: .success, showDot: true)
                    KoalaStatusTag("连接失败", tone: .danger, showDot: true)
                }
                KoalaDivider()
                componentCaption("KoalaStatusTag · symbol")
                HStack(spacing: 8) {
                    KoalaStatusTag("连接失败", tone: .danger, showDot: true, symbol: .danger)
                    KoalaStatusTag("重连中", tone: .warning, showDot: true, symbol: .warning)
                }
                HStack(spacing: 8) {
                    KoalaStatusTag("USB 就绪", tone: .success, showDot: true, symbol: .success)
                }
            }
            .koalaCard()
        }
    }

    func testStatusDotsPreview() throws {
        try renderAllVariants(named: "status-dots") {
            VStack(alignment: .leading, spacing: 10) {
                componentCaption("KoalaStatusDot")
                dotRow(DesignSystem.Colors.success, size: 7, "已在手机屏")
                dotRow(DesignSystem.Colors.tertiaryText, size: 6, "Mac 屏幕")
                dotRow(DesignSystem.Colors.warning, size: 7, "重连中")
                dotRow(DesignSystem.Colors.danger, size: 7, "连接失败")
                dotRow(DesignSystem.Colors.relayPathIndicator, size: 5.5, "跨网中继")
                KoalaDivider()
                componentCaption("KoalaStatusDot · symbol")
                dotRow(DesignSystem.Colors.success, size: 7, "已在手机屏", symbol: .success)
                dotRow(DesignSystem.Colors.warning, size: 7, "重连中", symbol: .warning)
                dotRow(DesignSystem.Colors.danger, size: 7, "连接失败", symbol: .danger)
            }
            .koalaCard()
        }
    }

    func testButtonsPreview() throws {
        try renderAllVariants(named: "buttons") {
            VStack(alignment: .leading, spacing: 12) {
                componentCaption("KoalaPrimaryButtonStyle · KoalaSecondaryButtonStyle · KoalaDangerButtonStyle")
                Button {} label: {
                    Text("连接 Mac")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(KoalaPrimaryButtonStyle())
                HStack(spacing: 10) {
                    Button {} label: {
                        Label("粘贴", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KoalaSecondaryButtonStyle())
                    Button {} label: {
                        Label("扫码配对", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(KoalaSecondaryButtonStyle())
                }
                Button {} label: {
                    Text("断开当前 Mac 连接")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(KoalaDangerButtonStyle())
                KoalaDivider()
                componentCaption("compact · disabled")
                HStack(spacing: 10) {
                    Button("重试") {}
                        .buttonStyle(KoalaPrimaryButtonStyle(compact: true))
                    Button("刷新") {}
                        .buttonStyle(KoalaSecondaryButtonStyle(compact: true))
                    Button {} label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(KoalaDangerButtonStyle(compact: true))
                    Button("解锁 Mac") {}
                        .buttonStyle(KoalaPrimaryButtonStyle(compact: true))
                        .disabled(true)
                }
            }
            .koalaCard()
        }
    }

    func testCardsAndEmptyStatesPreview() throws {
        try renderAllVariants(named: "cards") {
            VStack(alignment: .leading, spacing: 8) {
                KoalaSectionHeader("最近连接过的 Mac", badge: "2")
                VStack(alignment: .leading, spacing: 10) {
                    Text("仅手机比例虚拟屏生效，切回后应用")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    KoalaDivider()
                    Text("可在「文件」App › 我的 iPhone › Koala 中找到")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.tertiaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .koalaCard()
                KoalaSectionHeader("传输")
                KoalaEmptyStateView("暂无传输")
                KoalaEmptyStateView("Mac 的「发到手机」目录暂无文件")
            }
        }
    }

    func testSegmentedControlsPreview() throws {
        try renderAllVariants(named: "segmented") {
            VStack(alignment: .leading, spacing: 8) {
                KoalaSectionHeader("触控方式")
                KoalaSegmentedControl(
                    options: TouchInteractionMode.allCases,
                    selection: .constant(TouchInteractionMode.trackpad),
                    title: { $0.localizedTitle }
                )
                .koalaCard()
                KoalaSectionHeader("显示尺寸")
                KoalaSegmentedControl(
                    options: DisplaySizeTier.allCases,
                    selection: .constant(DisplaySizeTier.standard),
                    title: { $0.localizedTitle }
                )
                .koalaCard()
                KoalaSectionHeader("视频画质档位")
                KoalaSegmentedControl(
                    options: VideoQualityPreset.allCases,
                    selection: .constant(VideoQualityPreset.automatic),
                    title: { $0.localizedTitle }
                )
                .koalaCard()
            }
        }
    }

    // MARK: - Building blocks

    /// Component names are code identifiers, so they are shown verbatim in every language.
    private func componentCaption(_ name: String) -> some View {
        Text(verbatim: name)
            .font(DesignSystem.Typography.caption)
            .foregroundStyle(DesignSystem.Colors.tertiaryText)
    }

    /// Same arrangement as the status line under the page title in `ConnectionHomeView`.
    private func dotRow(
        _ color: Color,
        size: CGFloat,
        _ key: LocalizedStringKey,
        symbol: KoalaStatusSymbol? = nil
    ) -> some View {
        HStack(spacing: 6) {
            KoalaStatusDot(color: color, size: size, symbol: symbol)
            Text(key)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(DesignSystem.Colors.tertiaryText)
        }
    }

    // MARK: - Rendering

    private func renderAllVariants<Content: View>(
        named name: String,
        @ViewBuilder content: () -> Content
    ) throws {
        attachCJKFontWarningIfNeeded()
        let body = content()
        for language in Self.languages {
            for (schemeName, scheme) in Self.schemes {
                let fileName = "\(name)-\(language)-\(schemeName).png"
                let view = body
                    .padding(16)
                    .frame(width: Self.canvasWidth, alignment: .topLeading)
                    .background(DesignSystem.Colors.pageBackground)
                    .environment(\.colorScheme, scheme)
                    .environment(\.locale, Locale(identifier: language))
                let renderer = ImageRenderer(content: view)
                renderer.scale = Self.renderScale
                renderer.proposedSize = ProposedViewSize(width: Self.canvasWidth, height: nil)
                let image = try XCTUnwrap(renderer.uiImage, "\(fileName) rendered")
                try assertReasonable(image, fileName: fileName)

                let png = try XCTUnwrap(image.pngData(), "\(fileName) encodes as PNG")
                XCTAssertFalse(png.isEmpty, "\(fileName) PNG is not empty")
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: UTType.png.identifier)
                attachment.name = fileName
                attachment.lifetime = .keepAlways
                add(attachment)
                try writeToPreviewDirectoryIfRequested(png, fileName: fileName)
            }
        }
    }

    private func assertReasonable(_ image: UIImage, fileName: String) throws {
        XCTAssertEqual(image.size.width, Self.canvasWidth, accuracy: 0.5, "\(fileName) width")
        XCTAssertGreaterThan(image.size.height, 40, "\(fileName) height")
        XCTAssertLessThan(image.size.height, 2_000, "\(fileName) height")
        let cgImage = try XCTUnwrap(image.cgImage, "\(fileName) has bitmap data")
        XCTAssertTrue(hasMoreThanOneColor(cgImage), "\(fileName) is not blank")
    }

    /// A blank render is a single flat color; any drawn component adds at least a second one.
    private func hasMoreThanOneColor(_ image: CGImage) -> Bool {
        let width = image.width
        let height = image.height
        var pixels = [UInt32](repeating: 0, count: width * height)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, let first = pixels.first else { return false }
        return pixels.contains { $0 != first }
    }

    private func writeToPreviewDirectoryIfRequested(_ png: Data, fileName: String) throws {
        guard let path = ProcessInfo.processInfo.environment["KOALA_PREVIEW_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent(fileName))
    }

    /// Some simulator runtimes cannot load the system CJK font and draw Chinese as placeholder boxes.
    /// That is a property of the runtime, not of the views, so it is reported next to the images
    /// instead of failing the test.
    private func attachCJKFontWarningIfNeeded() {
        let systemFont = UIFont.systemFont(ofSize: 14) as CTFont
        let sample = "连接" as CFString
        let fallback = CTFontCreateForString(systemFont, sample, CFRange(location: 0, length: CFStringGetLength(sample)))
        var characters = Array("连接".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        guard !CTFontGetGlyphsForCharacters(fallback, &characters, &glyphs, characters.count) else { return }
        let message = "This simulator runtime has no usable glyphs for Chinese text (\(CTFontCopyPostScriptName(fallback))); Chinese in these previews is drawn as placeholder boxes. Use another simulator runtime to review zh-Hans text."
        print("warning: \(message)")
        let attachment = XCTAttachment(string: message)
        attachment.name = "preview-warning.txt"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
