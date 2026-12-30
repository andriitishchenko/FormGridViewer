import CoreMedia
import FormGridCore
import VideoToolbox

/// Real-time encoder without frame reordering. Prefers HEVC and falls back to H.264.
/// Not thread safe: call it from one queue. `output` runs on a VideoToolbox queue, in order.
public final class VideoEncoder {
    public typealias Output = @Sendable (VideoFormat, WireFrame) -> Void

    private let session: VTCompressionSession
    private let output: Output
    public let width: Int
    public let height: Int
    private var forceKeyframe = true
    private let isHEVC: Bool
    private let pending = PendingCount()
    /// A slow phone must skip frames instead of falling further and further behind.
    private let maxPending = 6

    private final class PendingCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var movedNs = HostClock.nowNs
        var current: Int { lock.withLock { value } }
        /// Time since a frame has come out while others wait.
        var stalledNs: Int64 { lock.withLock { value > 0 ? HostClock.nowNs - movedNs : 0 } }
        func submit() {
            lock.withLock {
                if value == 0 { movedNs = HostClock.nowNs }
                value += 1
            }
        }
        /// Failures in a row.
        private var failures = 0
        var hasFailed: Bool { lock.withLock { failures >= 3 } }
        func finish(_ status: OSStatus) {
            lock.withLock {
                value -= 1
                movedNs = HostClock.nowNs
                failures = status == noErr ? 0 : failures + 1
            }
        }
    }

    /// The system takes the encoder away from an app that leaves the screen, and does not give it back.
    /// Such an encoder never works again: make a new one.
    public var isBroken: Bool { pending.hasFailed || pending.stalledNs > 1_000_000_000 }

    public init(width: Int, height: Int, fps: Double, bitrate: Int? = nil, output: @escaping Output) throws {
        self.width = width
        self.height = height
        self.output = output
        func create(_ codec: CMVideoCodecType) -> VTCompressionSession? {
            var session: VTCompressionSession?
            VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: codec,
                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            return session
        }
        let hevc = create(kCMVideoCodecType_HEVC)
        guard let session = hevc ?? create(kCMVideoCodecType_H264) else {
            throw MediaError("This device can't encode \(width)×\(height)")
        }
        self.session = session
        isHEVC = hevc != nil

        // 12 Mbit/s for 1080p60, scaled to the actual size and rate.
        let pixelRate = Double(width * height) * fps / Double(1920 * 1080 * 60)
        let bitrate = bitrate ?? Int(max(12_000_000 * pixelRate.squareRoot(), 2_000_000))
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            // Half a second between keyframes keeps delay changes and shot windows quick to decode.
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 0.5,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_AverageBitRate: Self.real(bitrate, isHEVC: isHEVC)
        ]
        let status = VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
        guard status == noErr else { throw MediaError("Encoder could not be set up", status: status) }
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    /// Does what the system does to an app that leaves the screen.
    func breakForTest() { VTCompressionSessionInvalidate(session) }

    deinit { VTCompressionSessionInvalidate(session) }

    /// H.264 needs about 1.5 times more for the same picture.
    private static func real(_ bitrate: Int, isHEVC: Bool) -> Int { isHEVC ? bitrate : bitrate * 3 / 2 }

    /// Takes effect with the next frames, without a break.
    public func set(bitrate: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: Self.real(bitrate, isHEVC: isHEVC) as CFNumber)
    }

    public func requestKeyframe() { forceKeyframe = true }

    /// Returns false when the frame was skipped because the encoder is busy or broken.
    @discardableResult
    public func encode(_ pixels: CVPixelBuffer, index: UInt64, ptsNs: Int64) -> Bool {
        guard pending.current < maxPending else { return false }
        pending.submit()
        let pending = pending
        let options = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let output = output
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixels, presentationTimeStamp: CMTime(ns: ptsNs), duration: .invalid,
            frameProperties: options, infoFlagsOut: nil
        ) { status, _, sample in
            defer { pending.finish(status) }
            guard status == noErr, let sample, let description = sample.formatDescription,
                  let format = try? VideoFormat(description: description),
                  let data = try? sample.dataBuffer?.dataBytes() else { return }
            let isKeyframe = !(sample.sampleAttachments.first?[.notSync] as? Bool ?? false)
            output(format, WireFrame(index: index, ptsNs: ptsNs, isKeyframe: isKeyframe, data: data))
        }
        guard status == noErr else {
            pending.finish(status)
            return false
        }
        forceKeyframe = false
        return true
    }

    /// Waits until every submitted frame has been delivered to `output`.
    public func finish() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }
}
