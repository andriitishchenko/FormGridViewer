import FormGridCore
import Foundation

/// Everything the Mac knows about one camera place: its buffer, clock and health. Thread safe.
public final class CameraChannel: @unchecked Sendable {
    public struct Snapshot: Equatable, Sendable {
        public var camID: String
        public var deviceName: String?
        public var isOnline = false
        public var fps = 0
        public var bufferMs = 0
        public var dropped = 0
        public var jitterMs = 0.0
        public var clockOffsetNs: Int64?
        public var clockRoundTripNs: Int64?
        public var status = CameraStatus()
        public var width = 0
        public var height = 0
        /// What the Mac asked for, and why it is less than the best.
        public var target: StreamTarget?
        public var limit: StreamLimit?
        /// How long this camera's messages wait behind its video.
        public var queueMs = 0
    }

    public let camID: String
    private let lock = NSLock()
    private var ring: FrameRing
    private var clock = ClockEstimator()
    private var meter = StreamMeter()
    private var format: VideoFormat?
    private var status = CameraStatus()
    private var deviceName: String?
    private var isOnline = false
    private var awaitsKeyframe = true
    private var target: StreamTarget?
    private var limit: StreamLimit?
    private var queueNs: Int64 = 0

    init(camID: String, bufferNs: Int64) {
        self.camID = camID
        ring = FrameRing(durationNs: bufferNs)
    }

    /// `isNewOwner`: another phone has taken over the place, and the video of the one before must not look like its own.
    func attach(name: String, isNewOwner: Bool) {
        lock.withLock {
            if isNewOwner {
                ring.removeAll()
                meter = StreamMeter()
            }
            deviceName = name
            isOnline = true
            // The phone may have restarted, so its old clock offset is worthless.
            clock = ClockEstimator()
            format = nil
            status = CameraStatus()
            awaitsKeyframe = true
            target = nil
            limit = nil
            queueNs = 0
            meter.streamRestarted()
        }
    }

    /// Makes the place as empty as at the start.
    func forget() {
        lock.withLock {
            deviceName = nil
            isOnline = false
            ring = FrameRing(durationNs: ring.durationNs)
            clock = ClockEstimator()
            meter = StreamMeter()
            format = nil
            status = CameraStatus()
            target = nil
            limit = nil
            queueNs = 0
            awaitsKeyframe = true
        }
    }

    /// Whether a take that is being recorded needs video from this place.
    var hasVideoOfTake: Bool {
        lock.withLock {
            guard let start = ring.takeStarts.values.min(), let last = ring.frames.last else { return false }
            return last.hubNs >= start
        }
    }

    func detach() { lock.withLock { isOnline = false } }

    func set(format: VideoFormat) {
        lock.withLock {
            self.format = format
            awaitsKeyframe = true
        }
    }

    func set(status: CameraStatus) { lock.withLock { self.status = status } }

    func set(target: StreamTarget?, limit: StreamLimit?) {
        lock.withLock {
            self.target = target
            self.limit = limit
        }
    }

    /// What the planner needs, or nil while the camera has not told anything about its load. `unansweredNs` is the age of
    /// the oldest question without an answer: on a crowded network answers may take many seconds.
    func sample(unansweredNs: Int64) -> StreamSample? {
        lock.withLock {
            queueNs = max(unansweredNs, (clock.lastRoundTripNs ?? 0) - (clock.bestRoundTripNs ?? 0))
            guard let load = status.load else { return nil }
            return StreamSample(load: load, queueNs: queueNs, thermalState: status.thermalState, captureDropped: status.captureDropped)
        }
    }

    /// Returns true when the clock has just become known.
    func addClockSample(hubSent: Int64, cameraReceived: Int64, cameraSent: Int64, hubReceived: Int64) -> Bool {
        lock.withLock {
            let wasKnown = clock.offsetNs != nil
            clock.add(hubSent: hubSent, cameraReceived: cameraReceived, cameraSent: cameraSent, hubReceived: hubReceived)
            return !wasKnown && clock.offsetNs != nil
        }
    }

    /// No frame is this far from the moment it arrives, unless its camera sends wrong times.
    private static let farthestNs: Int64 = 60_000_000_000

    func add(_ frame: WireFrame, arrivalNs: Int64) {
        lock.withLock {
            guard let format, let hubNs = clock.hubTime(forCameraTime: frame.ptsNs),
                  (arrivalNs - Self.farthestNs...arrivalNs + Self.farthestNs).contains(hubNs) else { return }
            meter.add(index: frame.index, hubNs: hubNs, arrivalNs: arrivalNs)
            if awaitsKeyframe && !frame.isKeyframe { return }
            awaitsKeyframe = false
            ring.append(EncodedFrame(index: frame.index, hubNs: hubNs, cameraPtsNs: frame.ptsNs, arrivalNs: arrivalNs,
                                     isKeyframe: frame.isKeyframe, format: format, data: frame.data))
        }
    }

    /// Keeps everything from `start` on until `endTake`, however long the take gets.
    func beginTake(_ id: UUID, from start: Int64) { lock.withLock { ring.takeStarts[id] = start } }
    func endTake(_ id: UUID) { lock.withLock { ring.takeStarts[id] = nil } }

    func pin(_ range: ClosedRange<Int64>?) { lock.withLock { ring.pinned = range } }

    func frames(after time: Int64, through end: Int64) -> [EncodedFrame] {
        lock.withLock { Array(ring.frames(after: time, through: end)) }
    }

    func decodingStart(for time: Int64) -> Int64 { lock.withLock { ring.decodingStart(for: time) } }

    func decodableFrames(in range: ClosedRange<Int64>) -> [EncodedFrame] {
        lock.withLock { Array(ring.decodableFrames(in: range)) }
    }

    /// True while a connected camera has not delivered video up to `time` yet.
    func newestNs(ifBefore time: Int64) -> Int64? {
        lock.withLock {
            let newest = ring.frames.last?.hubNs ?? .min
            return isOnline && newest < time ? newest : nil
        }
    }

    /// Nil while this camera has nothing to show for `time`, for example right after it connected.
    func nearestTime(to time: Int64) -> Int64? {
        lock.withLock {
            guard let first = ring.frames.first, first.hubNs <= time else { return nil }
            return ring.nearest(to: time)?.hubNs
        }
    }

    public func snapshot(now: Int64 = HostClock.nowNs) -> Snapshot {
        lock.withLock {
            Snapshot(
                camID: camID, deviceName: deviceName, isOnline: isOnline, fps: meter.fps(now: now),
                bufferMs: Int(ring.bufferedNs / 1_000_000), dropped: meter.dropped,
                jitterMs: meter.jitterNs / 1_000_000, clockOffsetNs: clock.offsetNs,
                clockRoundTripNs: clock.bestRoundTripNs, status: status,
                width: format?.width ?? 0, height: format?.height ?? 0, target: target, limit: limit,
                queueMs: Int(queueNs / 1_000_000))
        }
    }
}
