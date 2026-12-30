import AVFoundation
import FormGridCore

/// Plays every camera's buffer on the monitor with the same delay.
///
/// Each layer follows a timebase set to `now - delay`, so the system shows frames of all cameras by their
/// capture time. This works on its own queue: a busy interface does not disturb the monitor.
public final class DelayedPlayer: @unchecked Sendable {
    private final class Output {
        let channel: CameraChannel
        let renderer: AVSampleBufferVideoRenderer
        let timebase: CMTimebase
        var epoch: Int?
        /// Hub time of the last frame given to the layer.
        var lastNs = Int64.min
        var format: VideoFormat?
        var description: CMFormatDescription?

        init(channel: CameraChannel, renderer: AVSampleBufferVideoRenderer, timebase: CMTimebase) {
            self.channel = channel
            self.renderer = renderer
            self.timebase = timebase
        }
    }

    private let channels: [CameraChannel]
    private let queue = DispatchQueue(label: "formgrid.monitor", qos: .userInteractive)
    private let timer: DispatchSourceTimer
    private let lock = NSLock()
    private var timeline: ReplayTimeline
    private var outputs: [ObjectIdentifier: Output] = [:]
    /// Frames are handed over ahead of time, so short hiccups do not show.
    private let lookaheadNs: Int64 = 400_000_000

    public init(channels: [CameraChannel], delayNs: Int64) {
        self.channels = channels
        timeline = ReplayTimeline(delayNs: delayNs)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
    }

    deinit { timer.cancel() }

    /// Moment on the monitor, on the hub's clock.
    public var onScreenNs: Int64 { lock.withLock { timeline.position(now: HostClock.nowNs).time } }
    public var mode: ReplayTimeline.Mode {
        lock.withLock {
            _ = timeline.position(now: HostClock.nowNs)
            return timeline.mode
        }
    }

    /// The largest gap between the frames shown for the same moment.
    public var skewNs: Int64 {
        let time = onScreenNs
        // A camera that stopped a while ago shows its last frame and would hide how well the others match.
        let shown = channels.filter { $0.snapshot().isOnline }.compactMap { $0.nearestTime(to: time) }
            .filter { abs(time - $0) < 1_000_000_000 }
        guard let first = shown.min(), let last = shown.max() else { return 0 }
        return last - first
    }

    public func setDelay(_ ns: Int64) { change { $0.setDelay(ns) } }
    public func pause() { change { $0.pause(now: HostClock.nowNs) } }
    public func restart() { change { $0.restart(now: HostClock.nowNs) } }
    public func goLive() { change { $0.goLive() } }

    private func change(_ body: (inout ReplayTimeline) -> Void) {
        lock.withLock {
            body(&timeline)
            pin()
        }
    }

    func channel(_ camID: String) -> CameraChannel? { channels.first { $0.camID == camID } }

    @MainActor public func attach(_ layer: AVSampleBufferDisplayLayer, camID: String) {
        guard let channel = channel(camID) else { return }
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        guard let timebase else { return }
        layer.controlTimebase = timebase
        let id = ObjectIdentifier(layer)
        nonisolated(unsafe) let output = Output(channel: channel, renderer: layer.sampleBufferRenderer, timebase: timebase)
        queue.async { self.outputs[id] = output }
    }

    @MainActor public func detach(_ layer: AVSampleBufferDisplayLayer) {
        let id = ObjectIdentifier(layer)
        queue.async { self.outputs[id] = nil }
    }

    /// Call with the lock held. Otherwise a tick could put back the range from before a pause.
    private func pin() {
        let range = timeline.pinnedRange
        channels.forEach { $0.pin(range) }
    }

    private func tick() {
        let now = HostClock.nowNs
        let position = lock.withLock {
            let position = timeline.position(now: now)
            pin()
            return position
        }
        for output in outputs.values { feed(output, position, now: now) }
    }

    private func feed(_ output: Output, _ position: ReplayTimeline.Position, now: Int64) {
        let renderer = output.renderer
        if output.epoch != position.epoch || renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            output.epoch = position.epoch
            renderer.flush()
            CMTimebaseSetRateAndAnchorTime(output.timebase, rate: position.isRunning ? 1 : 0,
                                           anchorTime: CMTime(ns: position.time), immediateSourceTime: CMTime(ns: now))
            output.lastNs = output.channel.decodingStart(for: position.time)
        }
        // Also while paused: the frame on screen may still be on its way from the phone.
        let end = position.isRunning ? position.time + lookaheadNs : position.time
        let frames = output.channel.frames(after: output.lastNs, through: end)
        let shown = frames.last { $0.hubNs <= position.time }?.hubNs
        for frame in frames {
            guard renderer.isReadyForMoreMediaData else { break }
            if frame.format != output.format {
                output.format = frame.format
                output.description = try? frame.format.makeDescription()
            }
            guard let description = output.description else { continue }
            // Frames before the current moment are only decoded.
            let display = frame.hubNs >= shown ?? .min
            guard let sample = try? frame.makeSampleBuffer(description: description, display: display) else { continue }
            renderer.enqueue(sample)
            output.lastNs = max(output.lastNs, frame.hubNs)
        }
    }
}
