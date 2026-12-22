import CoreVideo
import Foundation
import XCTest
import KoalaShared
@testable import Koala

/// A decoder that decodes nothing and records, for every `invalidate()` call, whether it ran on the
/// main thread and on which dispatch queue. `frameToDeliverDuringInvalidate`, when set, is handed
/// to `onDecodedFrame` inside `invalidate()`, the way VideoToolbox can still deliver a frame that
/// was decoding while its session is torn down.
///
/// With `requiresParameterSets`, `decode` behaves like `HardwareVideoDecoder` before its first
/// parameter sets: it throws `VideoCodecError.missingFormatDescription` until
/// `updateParameterSets` has been called once, and decodes nothing after that.
final class InvalidationRecordingVideoDecoder: SessionVideoDecoding {
    struct Invalidation: Equatable {
        let isMainThread: Bool
        let queueLabel: String
    }

    var onDecodedFrame: ((CVPixelBuffer, VideoFramePayload, UInt32, UInt64) -> Void)?
    var onDecompressionSessionCreated: (() -> Void)?

    private let lock = NSLock()
    private let requiresParameterSets: Bool
    private var storedInvalidations: [Invalidation] = []
    private var storedFrameToDeliverDuringInvalidate: (CVPixelBuffer, VideoFramePayload)?
    private var storedParameterSetUpdateCount = 0
    private var storedDecodedFrameSequenceNumbers: [UInt64] = []
    private var storedRejectedFrameSequenceNumbers: [UInt64] = []

    init(requiresParameterSets: Bool = false) {
        self.requiresParameterSets = requiresParameterSets
    }

    var invalidations: [Invalidation] {
        lock.lock()
        defer { lock.unlock() }
        return storedInvalidations
    }

    var parameterSetUpdateCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedParameterSetUpdateCount
    }

    /// Sequence numbers of the frames `decode` accepted, in order.
    var decodedFrameSequenceNumbers: [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return storedDecodedFrameSequenceNumbers
    }

    /// Sequence numbers of the frames `decode` rejected for missing parameter sets, in order.
    var rejectedFrameSequenceNumbers: [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return storedRejectedFrameSequenceNumbers
    }

    func deliverDuringInvalidate(_ pixelBuffer: CVPixelBuffer, frame: VideoFramePayload) {
        lock.lock()
        storedFrameToDeliverDuringInvalidate = (pixelBuffer, frame)
        lock.unlock()
    }

    func updateParameterSets(_ parameterSets: VideoParameterSetsPayload) throws {
        lock.lock()
        storedParameterSetUpdateCount += 1
        lock.unlock()
    }

    func decode(_ frame: VideoFramePayload) throws -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if requiresParameterSets && storedParameterSetUpdateCount == 0 {
            storedRejectedFrameSequenceNumbers.append(frame.frameSequenceNumber)
            throw VideoCodecError.missingFormatDescription
        }
        storedDecodedFrameSequenceNumbers.append(frame.frameSequenceNumber)
        return nil
    }

    func invalidate() {
        let invalidation = Invalidation(
            isMainThread: Thread.isMainThread,
            queueLabel: String(cString: __dispatch_queue_get_label(nil))
        )
        lock.lock()
        storedInvalidations.append(invalidation)
        let pending = storedFrameToDeliverDuringInvalidate
        storedFrameToDeliverDuringInvalidate = nil
        lock.unlock()
        if let (pixelBuffer, frame) = pending {
            onDecodedFrame?(pixelBuffer, frame, 0, DispatchTime.now().uptimeNanoseconds)
        }
    }
}

/// The `videoDecoderFactory` for `KoalaSessionClient`: keeps every decoder the client creates, in
/// order. The client creates its first decoder in `init` and one more in each `replaceDecoder`, so
/// the last one is always the current decoder.
final class InvalidationRecordingDecoderFactory {
    private let lock = NSLock()
    private let decodersRequireParameterSets: Bool
    private var storedDecoders: [InvalidationRecordingVideoDecoder] = []

    /// `decodersRequireParameterSets` makes every decoder reject frames until its first parameter
    /// sets, as `HardwareVideoDecoder` does.
    init(decodersRequireParameterSets: Bool = false) {
        self.decodersRequireParameterSets = decodersRequireParameterSets
    }

    var decoders: [InvalidationRecordingVideoDecoder] {
        lock.lock()
        defer { lock.unlock() }
        return storedDecoders
    }

    func makeDecoder() -> SessionVideoDecoding {
        let decoder = InvalidationRecordingVideoDecoder(requiresParameterSets: decodersRequireParameterSets)
        lock.lock()
        storedDecoders.append(decoder)
        lock.unlock()
        return decoder
    }
}

/// Waits for the invalidations already queued, then checks that every decoder the client replaced
/// was invalidated exactly once, not on the main thread but on the client's invalidation queue, and
/// that the current decoder was not invalidated.
@MainActor
func assertReplacedDecodersInvalidatedOffMainThread(
    _ factory: InvalidationRecordingDecoderFactory,
    client: KoalaSessionClient,
    minimumReplacedCount: Int,
    context: String,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    await client.waitForDecoderInvalidationsForTesting()
    let decoders = factory.decoders
    guard let current = decoders.last else {
        return XCTFail("\(context)：会话没有创建解码器", file: file, line: line)
    }
    let replaced = decoders.dropLast()
    XCTAssertGreaterThanOrEqual(
        replaced.count,
        minimumReplacedCount,
        "\(context)：换下来的解码器数量不对",
        file: file,
        line: line
    )
    let expected = InvalidationRecordingVideoDecoder.Invalidation(
        isMainThread: false,
        queueLabel: client.decoderInvalidationQueue.label
    )
    for (index, decoder) in replaced.enumerated() {
        XCTAssertEqual(
            decoder.invalidations,
            [expected],
            "\(context)：第 \(index + 1) 个换下来的解码器必须在作废队列上作废一次，不得在主线程作废",
            file: file,
            line: line
        )
    }
    XCTAssertEqual(current.invalidations, [], "\(context)：当前解码器不得被作废", file: file, line: line)
}
