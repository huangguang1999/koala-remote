import Foundation
import KoalaShared

/// Names of shared KoalaShared values as the phone shows them, from the String Catalog. The
/// `displayTitle` properties in KoalaShared stay in Chinese because the Mac writes them into its logs and
/// the `koala-mac` output.
///
/// The connection path title is a `String` because it is put into other texts. The segment titles are
/// `LocalizedStringResource`, which SwiftUI looks up in the view's locale.
extension SessionConnectionPath {
    var localizedTitle: String {
        switch self {
        case .usb:
            return "USB"
        case .lan:
            return String(localized: "局域网")
        case .relay:
            return String(localized: "中继")
        }
    }
}

extension DisplaySizeTier {
    /// Segment title in the display size picker.
    var localizedTitle: LocalizedStringResource {
        switch self {
        case .largeText:
            return "大字"
        case .standard:
            return "标准"
        case .moreSpace:
            return "更多空间"
        }
    }
}

extension VideoQualityPreset {
    /// Segment title in the video quality picker.
    var localizedTitle: LocalizedStringResource {
        switch self {
        case .automatic:
            return "自动"
        case .crispText:
            return "文字更清晰"
        case .dataSaver:
            return "省流量"
        }
    }
}
