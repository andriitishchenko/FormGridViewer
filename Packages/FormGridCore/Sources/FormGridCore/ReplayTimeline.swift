/// Decides which moment the monitor shows: `now - delay`, a frozen moment, or a repeated fragment.
public struct ReplayTimeline: Sendable {
    public enum Mode: Equatable, Sendable {
        case live
        case paused(at: Int64)
        case replay(from: Int64, until: Int64, startedAt: Int64)
    }

    public struct Position: Equatable, Sendable {
        public var time: Int64
        public var isRunning: Bool
        /// Changes when playback jumps, so renderers know to start over.
        public var epoch: Int
    }

    public static let maxDelayNs: Int64 = 15_000_000_000
    /// The longest part of a take before or after its moment.
    public static let maxTakeSideNs: Int64 = 10_000_000_000
    public let replayLengthNs: Int64
    public private(set) var delayNs: Int64
    public private(set) var mode: Mode = .live
    private var epoch = 0

    public init(delayNs: Int64, replayLengthNs: Int64 = 6_000_000_000) {
        self.delayNs = min(max(delayNs, 0), Self.maxDelayNs)
        self.replayLengthNs = replayLengthNs
    }

    /// Moment on screen. A finished replay falls back to the live delay.
    public mutating func position(now: Int64) -> Position {
        if case .replay(let from, let until, let startedAt) = mode, from + (now - startedAt) >= until {
            mode = .live
            epoch += 1
        }
        switch mode {
        case .live: return Position(time: now - delayNs, isRunning: true, epoch: epoch)
        case .paused(let time): return Position(time: time, isRunning: false, epoch: epoch)
        case .replay(let from, _, let startedAt):
            return Position(time: from + (now - startedAt), isRunning: true, epoch: epoch)
        }
    }

    public mutating func setDelay(_ value: Int64) {
        let value = min(max(value, 0), Self.maxDelayNs)
        guard value != delayNs else { return }
        delayNs = value
        if mode == .live { epoch += 1 }
    }

    public mutating func pause(now: Int64) {
        if case .paused = mode { return }
        mode = .paused(at: position(now: now).time)
        epoch += 1
    }

    public mutating func goLive() {
        guard mode != .live else { return }
        mode = .live
        epoch += 1
    }

    /// Repeats the last seconds seen on the monitor. Pressing again repeats the same fragment.
    public mutating func restart(now: Int64) {
        let current = position(now: now).time
        if case .replay(let from, let until, _) = mode {
            mode = .replay(from: from, until: until, startedAt: now)
        } else {
            mode = .replay(from: current - replayLengthNs, until: current, startedAt: now)
        }
        epoch += 1
    }

    /// Frames that must stay in the buffer: the fragment itself and a full take around any moment of it.
    public var pinnedRange: ClosedRange<Int64>? {
        switch mode {
        case .live: nil
        case .paused(let time): (time - replayLengthNs - Self.maxTakeSideNs)...(time + Self.maxTakeSideNs)
        case .replay(let from, let until, _): (from - Self.maxTakeSideNs)...(until + Self.maxTakeSideNs)
        }
    }
}
