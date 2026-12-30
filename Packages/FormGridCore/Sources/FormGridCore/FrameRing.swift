import Foundation

/// A compressed frame placed on the hub's timeline.
public struct EncodedFrame: Equatable, Sendable {
    public var index: UInt64
    /// Capture time on the hub's clock. This is what cameras are aligned by.
    public var hubNs: Int64
    /// Capture time on the camera's clock, as received.
    public var cameraPtsNs: Int64
    public var arrivalNs: Int64
    public var isKeyframe: Bool
    public var format: VideoFormat
    public var data: Data

    public init(index: UInt64, hubNs: Int64, cameraPtsNs: Int64, arrivalNs: Int64,
                isKeyframe: Bool, format: VideoFormat, data: Data) {
        self.index = index
        self.hubNs = hubNs
        self.cameraPtsNs = cameraPtsNs
        self.arrivalNs = arrivalNs
        self.isKeyframe = isKeyframe
        self.format = format
        self.data = data
    }
}

/// Keeps the last seconds of compressed video. Frames leave in whole groups that start with a keyframe,
/// so everything that stays can be decoded.
public struct FrameRing: Sendable {
    public let durationNs: Int64
    /// A range on screen (pause, replay) that must survive even when it gets old.
    public var pinned: ClosedRange<Int64>?
    /// Takes that are being recorded: nothing from the earliest of these times on may leave.
    public var takeStarts: [UUID: Int64] = [:]
    public private(set) var frames: [EncodedFrame] = []

    public init(durationNs: Int64) { self.durationNs = durationNs }

    /// Returns false for a frame that cannot be decoded because the ring has no keyframe before it.
    @discardableResult
    public mutating func append(_ frame: EncodedFrame) -> Bool {
        if frames.isEmpty && !frame.isKeyframe { return false }
        var frame = frame
        // A clock correction must never put a frame before the previous one.
        if let last = frames.last, frame.hubNs <= last.hubNs { frame.hubNs = last.hubNs + 1_000 }
        frames.append(frame)
        if frame.isKeyframe { trim(newest: frame.hubNs) }
        return true
    }

    /// Keeps `pinned` and `takeStarts`.
    public mutating func removeAll() { frames = [] }

    private mutating func trim(newest: Int64) {
        let horizon = min(newest - durationNs, takeStarts.values.min() ?? .max)
        guard let first = frames.first, first.hubNs < horizon else { return }
        let keys = frames.indices.filter { frames[$0].isKeyframe }
        var kept: [EncodedFrame] = []
        kept.reserveCapacity(frames.count)
        for (position, start) in keys.enumerated() {
            let end = position + 1 < keys.count ? keys[position + 1] : frames.count
            let from = frames[start].hubNs
            // The group is on screen until the next one begins.
            let until = end < frames.count ? frames[end].hubNs : Int64.max
            let isPinned = pinned.map { $0.overlaps(from...until) } ?? false
            if until > horizon || isPinned { kept.append(contentsOf: frames[start..<end]) }
        }
        frames = kept
    }

    public var bufferedNs: Int64 {
        guard let first = frames.first, let last = frames.last else { return 0 }
        return last.hubNs - first.hubNs
    }

    /// Position of the first frame later than `time`.
    private func firstIndex(after time: Int64) -> Int {
        var low = 0
        var high = frames.count
        while low < high {
            let middle = (low + high) / 2
            if frames[middle].hubNs <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    public func nearest(to time: Int64) -> EncodedFrame? {
        let next = firstIndex(after: time)
        guard next > 0 else { return frames.first }
        guard next < frames.count else { return frames.last }
        let before = frames[next - 1]
        return time - before.hubNs <= frames[next].hubNs - time ? before : frames[next]
    }

    public func frames(after time: Int64, through end: Int64) -> ArraySlice<EncodedFrame> {
        let start = firstIndex(after: time)
        return frames[start..<max(start, firstIndex(after: end))]
    }

    /// Frames covering `range`, extended back to the keyframe needed to decode the first of them.
    public func decodableFrames(in range: ClosedRange<Int64>) -> ArraySlice<EncodedFrame> {
        let end = firstIndex(after: range.upperBound)
        guard end > 0 else { return [] }
        let start = max(firstIndex(after: range.lowerBound) - 1, 0)
        let key = frames[...min(start, end - 1)].lastIndex(where: \.isKeyframe) ?? 0
        return frames[key..<end]
    }

    /// Where to start feeding a decoder that must show `time`: just before the keyframe it needs. The newest frames
    /// may not have arrived yet, so this is a place in the stream and not `time` itself.
    public func decodingStart(for time: Int64) -> Int64 {
        decodableFrames(in: time...time).first.map { $0.hubNs - 1 } ?? .min
    }
}
