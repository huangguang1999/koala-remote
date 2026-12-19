import Foundation
import AppKit
import CoreGraphics
import CoreImage

/// 使用 CoreImage `CIQRCodeGenerator`（纠错级别 M）渲染无插值、四周留白的清晰配对二维码图像。
/// 注意：只负责内存图像生成，绝不打印、不写日志、不接触剪贴板。
public enum PairingQRCodeImageRenderer {
    /// 生成像素边缘清晰（不插值）且四周带充足白色静区的二维码 `CGImage`。
    /// - Parameters:
    ///   - content: 配对串文本（非空）。
    ///   - moduleScale: 每个二维码模块的放大像素倍数（至少为 2，默认 8）。
    ///   - extraQuietZoneModules: 在 `CIQRCodeGenerator` 自带 1 模块静区之外额外补充的白色边框模块数（默认 3，合计 4 模块标准静区）。
    public static func renderCGImage(
        for content: String,
        moduleScale: Int = 8,
        extraQuietZoneModules: Int = 3
    ) -> CGImage? {
        guard !content.isEmpty else { return nil }
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(content.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }

        let extent = outputImage.extent.integral
        let rawWidth = Int(extent.width)
        let rawHeight = Int(extent.height)
        guard rawWidth > 0, rawHeight > 0, rawWidth <= 512, rawHeight <= 512 else {
            return nil
        }

        let ciContext = CIContext(options: [.useSoftwareRenderer: true])
        guard let rawCGImage = ciContext.createCGImage(outputImage, from: extent) else {
            return nil
        }

        let scale = max(2, moduleScale)
        let extraBorder = max(1, extraQuietZoneModules)
        let totalModulesWidth = rawWidth + extraBorder * 2
        let totalModulesHeight = rawHeight + extraBorder * 2
        let canvasWidth = totalModulesWidth * scale
        let canvasHeight = totalModulesHeight * scale

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let bitmapContext = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: canvasWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        bitmapContext.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        bitmapContext.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))
        bitmapContext.interpolationQuality = .none

        let qrRect = CGRect(
            x: extraBorder * scale,
            y: extraBorder * scale,
            width: rawWidth * scale,
            height: rawHeight * scale
        )
        bitmapContext.draw(rawCGImage, in: qrRect)

        return bitmapContext.makeImage()
    }

    /// 生成指定点尺寸的 `NSImage` 二维码。
    public static func renderNSImage(
        for content: String,
        pointSize: CGFloat = 220,
        moduleScale: Int = 8,
        extraQuietZoneModules: Int = 3
    ) -> NSImage? {
        guard let cgImage = renderCGImage(
            for: content,
            moduleScale: moduleScale,
            extraQuietZoneModules: extraQuietZoneModules
        ) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: pointSize, height: pointSize))
    }
}
