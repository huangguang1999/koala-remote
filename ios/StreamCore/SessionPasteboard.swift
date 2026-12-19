import UIKit

protocol SessionPasteboard: AnyObject {
    var changeCount: Int { get }
    var hasStrings: Bool { get }
    var string: String? { get set }
}

extension UIPasteboard: SessionPasteboard {}
