import Foundation

/// `shot.json` describes one take: a moment recorded by every camera. Written once when the take is saved and never changed afterwards.
public struct ShotManifest: Codable, Equatable, Sendable {
    public struct Camera: Codable, Equatable, Sendable {
        public var camID: String
        /// Name given by the operator, for example "Side". Missing without one and in takes of version 1.
        public var name: String?
        public var deviceName: String
        public var file: String
        public var width: Int
        public var height: Int
        /// Always "up": the camera rotates pixels before encoding.
        public var orientation: String
        /// Hub time of the first frame, which is time zero of the video file.
        public var firstFrameNs: Int64
        /// Camera clock minus hub clock when the shot was saved.
        public var clockOffsetNs: Int64?
        public var clockRoundTripNs: Int64?

        public init(camID: String, name: String? = nil, deviceName: String, file: String, width: Int, height: Int,
                    orientation: String = "up", firstFrameNs: Int64, clockOffsetNs: Int64?, clockRoundTripNs: Int64?) {
            self.camID = camID
            self.name = name
            self.deviceName = deviceName
            self.file = file
            self.width = width
            self.height = height
            self.orientation = orientation
            self.firstFrameNs = firstFrameNs
            self.clockOffsetNs = clockOffsetNs
            self.clockRoundTripNs = clockRoundTripNs
        }

        enum CodingKeys: String, CodingKey {
            case camID = "cam_id", name, deviceName = "device_name", file, width, height, orientation
            case firstFrameNs = "first_frame_ns", clockOffsetNs = "clock_offset_ns"
            case clockRoundTripNs = "clock_round_trip_ns"
        }
    }

    public var version = 2
    public var createdAt: Date
    public var triggerNs: Int64
    public var preSeconds: Double
    public var postSeconds: Double
    public var cameras: [Camera]

    public init(createdAt: Date, triggerNs: Int64, preSeconds: Double, postSeconds: Double, cameras: [Camera]) {
        self.createdAt = createdAt
        self.triggerNs = triggerNs
        self.preSeconds = preSeconds
        self.postSeconds = postSeconds
        self.cameras = cameras
    }

    enum CodingKeys: String, CodingKey {
        case version, createdAt = "created_at", triggerNs = "trigger_ns"
        case preSeconds = "pre_seconds", postSeconds = "post_seconds", cameras
    }
}

/// One line of `frames.jsonl`.
public struct FrameRecord: Codable, Equatable, Sendable {
    public var camID: String
    public var index: UInt64
    public var ptsNs: Int64
    public var cameraPtsNs: Int64
    public var arrivalNs: Int64
    public var isKeyframe: Bool

    public init(camID: String, frame: EncodedFrame) {
        self.camID = camID
        index = frame.index
        ptsNs = frame.hubNs
        cameraPtsNs = frame.cameraPtsNs
        arrivalNs = frame.arrivalNs
        isKeyframe = frame.isKeyframe
    }

    enum CodingKeys: String, CodingKey {
        case camID = "cam_id", index, ptsNs = "pts_ns", cameraPtsNs = "camera_pts_ns"
        case arrivalNs = "arrival_ts_ns", isKeyframe = "keyframe"
    }
}

/// What the button for takes does.
public enum TakeMode: String, Codable, CaseIterable, Sendable {
    /// The first press begins a take, the second one ends it.
    case startStop
    /// One press saves some seconds before and after an action.
    case around
}

/// A take between two presses.
public enum TakeSpan {
    /// Two presses closer than this are one press of a remote that bounces.
    public static let shortestNs: Int64 = 300_000_000

    /// Returns nil when both presses mean the same moment, for example on a paused monitor. After jumping back on the
    /// monitor the second moment may be the earlier one.
    public static func between(_ first: Int64, _ second: Int64, longestNs: Int64) -> ClosedRange<Int64>? {
        let start = min(first, second), end = min(max(first, second), start + longestNs)
        return end - start >= shortestNs ? start...end : nil
    }
}

/// Which moment a trigger press refers to (FR-9).
public enum TriggerMode: String, Codable, CaseIterable, Sendable {
    /// The action the athlete sees on the delayed monitor right now.
    case onScreen
    /// An action finished a moment ago, corrected by the time it takes to reach the button.
    case justNow

    public func triggerTime(now: Int64, onScreen: Int64, reactionNs: Int64) -> Int64 {
        switch self {
        case .onScreen: onScreen
        case .justNow: now - reactionNs
        }
    }
}

/// Shift the operator applies to one camera (FR-13).
public struct CameraAlignment: Codable, Equatable, Sendable {
    public var frameOffset: Int
    public var msOffset: Double

    public init(frameOffset: Int = 0, msOffset: Double = 0) {
        self.frameOffset = frameOffset
        self.msOffset = msOffset
    }

    enum CodingKeys: String, CodingKey { case frameOffset = "frame_offset", msOffset = "ms_offset" }
}

/// Frame times of one saved camera, relative to the trigger.
public struct CameraTrack: Equatable, Sendable {
    public var camID: String
    public var timesNs: [Int64]

    /// Returns nil when there are no frames.
    public init?(camID: String, timesNs: [Int64]) {
        guard !timesNs.isEmpty else { return nil }
        self.camID = camID
        self.timesNs = timesNs
    }

    /// Frame shown at shot time `time`. A positive offset shows a later moment of this camera.
    public func frameIndex(at time: Int64, alignment: CameraAlignment = CameraAlignment()) -> Int {
        let target = time + Int64(alignment.msOffset * 1_000_000)
        let next = timesNs.firstIndex { $0 > target } ?? timesNs.count
        let nearest: Int
        if next == 0 {
            nearest = 0
        } else if next == timesNs.count {
            nearest = next - 1
        } else {
            nearest = target - timesNs[next - 1] <= timesNs[next] - target ? next - 1 : next
        }
        return min(max(nearest + alignment.frameOffset, 0), timesNs.count - 1)
    }

    /// Shot times at which this camera has its own frame to show. Outside of them it would stand still.
    public func span(alignment: CameraAlignment) -> ClosedRange<Int64> {
        let last = timesNs.count - 1
        let shift = Int64(alignment.msOffset * 1_000_000)
        let start = timesNs[min(max(-alignment.frameOffset, 0), last)] - shift
        let end = timesNs[max(last - max(alignment.frameOffset, 0), 0)] - shift
        return start...max(start, end)
    }

    /// Shot time that puts this camera `count` frames away from the one shown at `time`.
    public func time(steppingFrom time: Int64, by count: Int, alignment: CameraAlignment) -> Int64 {
        let unshifted = CameraAlignment(msOffset: alignment.msOffset)
        let index = min(max(frameIndex(at: time, alignment: unshifted) + count, 0), timesNs.count - 1)
        return timesNs[index] - Int64(alignment.msOffset * 1_000_000)
    }

    /// Position in the video file that shows frame `index`. Aims at the middle of the frame, so rounding
    /// cannot select its neighbour.
    public func fileTimeNs(ofFrame index: Int) -> Int64 {
        let next = index + 1 < timesNs.count ? timesNs[index + 1] : timesNs[index] + 8_000_000
        return timesNs[index] - timesNs[0] + (next - timesNs[index]) / 2
    }
}
