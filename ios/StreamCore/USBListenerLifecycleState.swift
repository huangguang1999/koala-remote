import Foundation

enum USBListenerLifecycleState: Equatable {
    case idle
    case setup
    case ready
    case cancelling
    case failed
    case cancelled
}
