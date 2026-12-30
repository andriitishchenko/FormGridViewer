/// What one camera should send.
public struct StreamTarget: Codable, Equatable, Sendable {
    /// Length of the shorter side: 1080 or 720.
    public var height: Int
    public var fps: Int
    /// Bits per second.
    public var bitrate: Int
    /// What a browser should keep if its camera cannot give both. `nil` for the app on iPhone.
    public var picture: PictureMode?

    public init(height: Int, fps: Int, bitrate: Int, picture: PictureMode? = nil) {
        self.picture = picture
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
    }

    /// 12 Mbit/s for 1080p60. A smaller or slower picture needs less, but not in proportion.
    public init(height: Int, fps: Int, share: Double = 1, picture: PictureMode? = nil) {
        let pixelRate = Double(height * height * fps) / Double(1080 * 1080 * 60)
        self.init(height: height, fps: fps, bitrate: Int(12_000_000 * pixelRate.squareRoot() * share), picture: picture)
    }
}

/// What a camera reports about its work. Counters grow from the start of the camera.
public struct CameraLoad: Codable, Equatable, Sendable {
    /// What the camera really gives, which may be less than it was asked for.
    public var height: Int?
    public var fps: Double?
    /// Time a frame spends in the encoder, and being turned upright before it.
    public var encodeMs: Double?
    public var drawMs: Double?
    /// Frames left out because the encoder or the network had not kept up.
    public var skippedBusy: Int
    public var skippedNetwork: Int

    public init(height: Int? = nil, fps: Double? = nil, encodeMs: Double? = nil, drawMs: Double? = nil,
                skippedBusy: Int = 0, skippedNetwork: Int = 0) {
        self.height = height
        self.fps = fps
        self.encodeMs = encodeMs
        self.drawMs = drawMs
        self.skippedBusy = skippedBusy
        self.skippedNetwork = skippedNetwork
    }
}

/// What a camera went through during the last second.
public struct StreamSample: Sendable {
    public var load: CameraLoad
    /// Extra time that replies wait behind video, in nanoseconds.
    public var queueNs: Int64
    public var thermalState: Int
    public var captureDropped: Int

    /// How many shares to give at once. When the network carries far less than it is given, small steps would take too long
    /// and cost many frames.
    var urgency: Int { queueNs > 2_500_000_000 ? 3 : queueNs > second ? 2 : 1 }

    public init(load: CameraLoad, queueNs: Int64 = 0, thermalState: Int = 0, captureDropped: Int = 0) {
        self.load = load
        self.queueNs = queueNs
        self.thermalState = thermalState
        self.captureDropped = captureDropped
    }
}

/// Why a camera sends less than its best.
public enum StreamLimit: String, Codable, Sendable { case network, overload, heat, camera }

/// Chooses size, frame rate and bitrate for one camera from what happened during the last seconds.
///
/// It goes down quickly and up slowly. A slow network first costs bitrate, which changes without a break. A phone that is
/// overloaded or hot needs fewer pixels, and for that a browser opens its camera again, which costs a second of video.
struct StreamAdvisor: Sendable {
    enum Change: Equatable { case lowered(StreamLimit), raised, adopted }

    private struct Step: Equatable { var height: Int; var fps: Int }
    private static let shares = [1, 0.7, 0.5, 0.35]
    /// Time for a new setting to take effect and for old queues to drain.
    private static let settleNs = 6 * second
    /// Calm seconds before more bits. The planner adds longer pauses after the network has shown its limit.
    private static let shareWaitNs = 10 * second
    private static let longestWaitNs = 3600 * second

    let picture: PictureMode?
    private var steps: [Step]
    private var step = 0
    /// Half at first: nobody knows yet whether the network is a fast or an old one.
    private var share = 2
    /// The best step this camera is able to give.
    private var top = 0
    private var changedNs: Int64?
    private var calmSinceNs: Int64?
    private var isLimitedByCamera = false
    /// Calm time before more pixels. Grows after every attempt that failed.
    private var stepWaitNs = 300 * second
    private var raised: (time: Int64, step: Bool)?
    private var troubles: [StreamLimit?] = []
    private var last: StreamSample?
    /// Queues of the last seconds, to see whether they shrink.
    private var queues: [Int64] = []
    /// The queue at the moment this camera began to wait for another one.
    private var waitingQueueNs: Int64?
    private(set) var limit: StreamLimit?

    /// `nil` stands for the app on iPhone. It keeps its size, so only the frame rate can go down there.
    init(_ picture: PictureMode?) {
        self.picture = picture
        steps = switch picture {
        case nil: [Step(height: 1080, fps: 60), Step(height: 1080, fps: 30)]
        case .smooth: [Step(height: 1080, fps: 60), Step(height: 720, fps: 60), Step(height: 720, fps: 30)]
        case .sharp: [Step(height: 1080, fps: 60), Step(height: 1080, fps: 30), Step(height: 720, fps: 30)]
        }
    }

    var target: StreamTarget { StreamTarget(height: steps[step].height, fps: steps[step].fps, share: Self.shares[share], picture: picture) }

    /// The camera has connected anew: its counters may begin at zero, and it needs a moment.
    mutating func restart(now: Int64) {
        last = nil
        queues = []
        settle(now)
    }

    /// Another camera gives way first. This one waits for the result, but not if it gets worse meanwhile.
    mutating func waitForOthers(_ now: Int64, patienceNs: Int64) {
        changedNs = now
        calmSinceNs = nil
        waitingQueueNs = max(last?.queueNs ?? 0, patienceNs)
    }

    mutating func settle(_ now: Int64) {
        changedNs = now
        waitingQueueNs = nil
        troubles = []
        calmSinceNs = nil
    }

    /// Call once per second. Changes `target` when it returns something.
    mutating func advise(_ sample: StreamSample, now: Int64, mayRaise: Bool, isHeld: Bool, isLocked: Bool) -> Change? {
        let before = last
        last = sample
        queues.append(sample.queueNs)
        if queues.count > 4 { queues.removeFirst() }
        // After more bits there is no old queue to wait for, and too many must be taken back soon.
        let isMoreBits = raised.map { !$0.step && $0.time == changedNs } ?? false
        let trouble = trouble(sample, before)
        func remember() {
            troubles.append(trouble)
            if troubles.count > 4 { troubles.removeFirst() }
        }
        if let changedNs, now - changedNs < (isMoreBits ? second : Self.settleNs) {
            guard let waitingQueueNs else { return nil }
            remember()
            guard sample.queueNs > waitingQueueNs else { return nil }
        } else {
            remember()
        }
        waitingQueueNs = nil
        if trouble != nil { calmSinceNs = nil } else if calmSinceNs == nil { calmSinceNs = now }
        let old = target
        let change: Change
        if isHeld {
            // Only the bitrate changes without a break. Without that a take would lose frames on a network that got slow.
            guard troubles.filter({ $0 == .network }).count >= 3, giveWay(urgency: sample.urgency) else { return nil }
            limit = .network
            raised = nil
            change = .lowered(.network)
        } else if adoptLimit(of: sample.load) {
            change = .adopted
        } else if let cause = cause() {
            // A queue that shrinks is left from before the last change: what is sent now fits.
            if cause == .network, share == Self.shares.count - 1, queues.count == 4,
               Double(queues[3]) < Double(queues[0]) * 0.9 { return nil }
            lower(cause, now: now, urgency: sample.urgency)
            change = .lowered(cause)
        } else if mayRaise, let calmSinceNs, raise(calmNs: now - calmSinceNs, sample, now: now, isLocked: isLocked) {
            change = .raised
        } else {
            return nil
        }
        guard target != old else { return nil }
        settle(now)
        return change
    }

    /// One second of trouble happens on every network. Three of four are not a coincidence.
    private func cause() -> StreamLimit? {
        let causes: [StreamLimit] = [.heat, .overload, .network]
        return causes.first { cause in troubles.filter { $0 == cause }.count >= 3 }
    }

    private func trouble(_ sample: StreamSample, _ before: StreamSample?) -> StreamLimit? {
        // A smaller number means that the camera has started again.
        func growth(_ value: (StreamSample) -> Int) -> Int {
            guard let before else { return 0 }
            return value(sample) >= value(before) ? value(sample) - value(before) : value(sample)
        }
        if sample.thermalState >= 2 { return .heat }
        let frameMs = 1000 / Double(steps[step].fps)
        // An encoder may hold two frames. A longer queue only grows.
        if (sample.load.encodeMs ?? 0) > frameMs * 3 || (sample.load.drawMs ?? 0) > frameMs * 0.8
            || growth(\.load.skippedBusy) > 2 || growth(\.captureDropped) > 5 { return .overload }
        if sample.queueNs > 400_000_000 || growth(\.load.skippedNetwork) > 0 { return .network }
        return nil
    }

    /// A camera that cannot give something must not be asked for it again and again.
    private mutating func adoptLimit(of load: CameraLoad) -> Bool {
        guard let height = load.height, let fps = load.fps, height > 0, fps > 0 else { return false }
        func gives(_ step: Step) -> Bool { height >= step.height && fps >= Double(step.fps) * 0.8 }
        guard !gives(steps[step]) else { return false }
        if fps < 48, steps[step].fps == 60 {
            // Without 60 fps the size is all that is left to choose.
            let slow = [Step(height: 1080, fps: 30), Step(height: 720, fps: 30)]
            steps = steps.contains { $0.height == 720 } ? slow : [slow[0]]
            step = steps.firstIndex(where: gives) ?? steps.count - 1
        } else if let possible = steps.indices.first(where: { $0 > step && gives(steps[$0]) }) {
            step = possible
        } else {
            return false
        }
        top = step
        isLimitedByCamera = true
        if limit == nil { limit = .camera }
        return true
    }

    private mutating func lower(_ cause: StreamLimit, now: Int64, urgency: Int) {
        // The last raise was too much, so the next one has to wait longer.
        if let raised, raised.step, now - raised.time < 30 * second { stepWaitNs = min(stepWaitNs * 2, Self.longestWaitNs) }
        raised = nil
        limit = cause
        if cause == .network, giveWay(urgency: urgency) { return }
        // Fewer bits would hardly cool or relieve a phone, only spoil its picture.
        if step < steps.count - 1 { step += 1 }
    }

    /// Fewer bits for a network that is too slow. Returns false when there is nothing to give.
    private mutating func giveWay(urgency: Int) -> Bool {
        guard share < Self.shares.count - 1 else { return false }
        share = min(share + urgency, Self.shares.count - 1)
        return true
    }

    /// More than one second of the last ones was too much for the network.
    var isCrowded: Bool { troubles.filter { $0 == .network }.count >= 2 }

    /// Another camera on the same network needs room.
    mutating func makeRoom(now: Int64) -> Bool {
        guard giveWay(urgency: 1) else { return false }
        limit = .network
        raised = nil
        settle(now)
        return true
    }

    /// Takes back a raise that turned out to be too much for another camera.
    mutating func undoRaise(now: Int64, isHeld: Bool) -> Bool {
        guard let raised, !(isHeld && raised.step) else { return false }
        if raised.step {
            step = min(step + 1, steps.count - 1)
            stepWaitNs = min(stepWaitNs * 2, Self.longestWaitNs)
        } else {
            share = min(share + 1, Self.shares.count - 1)
        }
        self.raised = nil
        limit = .network
        settle(now)
        return true
    }

    private mutating func raise(calmNs: Int64, _ sample: StreamSample, now: Int64, isLocked: Bool) -> Bool {
        if share > 0 {
            guard calmNs >= Self.shareWaitNs else { return false }
            share -= 1
            raised = (now, false)
        } else {
            // A phone that is still warm would be hot again soon. Opening the camera again loses its exposure.
            guard step > top, calmNs >= stepWaitNs, !isLocked, sample.thermalState == 0 else { return false }
            step -= 1
            raised = (now, true)
        }
        if share == 0, step == top { limit = isLimitedByCamera ? .camera : nil }
        return true
    }
}

/// Sets the streams of all cameras together, because they share one network.
public struct StreamPlanner: Sendable {
    private var advisors: [String: StreamAdvisor] = [:]
    /// The last camera that was allowed more, and when.
    private var raised: (id: String, time: Int64)?
    private var crowdedNs: Int64?
    /// Pause before any camera gets more. Grows as long as every attempt is too much for the network.
    private var pauseNs = 60 * second

    public init() {}

    /// Returns what the camera should send from the start. `picture` is `nil` for the app on iPhone.
    public mutating func connect(_ id: String, picture: PictureMode?, now: Int64) -> StreamTarget {
        var advisor = advisors[id] ?? StreamAdvisor(picture)
        advisor.restart(now: now)
        advisors[id] = advisor
        return advisor.target
    }

    /// Forgets what was learned about a camera.
    public mutating func forget(_ id: String) { advisors[id] = nil }

    /// The user wants another picture from browsers. Also the ones that are away now must not come back with the old one.
    public mutating func forgetBrowsers(without picture: PictureMode) {
        advisors = advisors.filter { $0.value.picture == nil || $0.value.picture == picture }
    }

    public func target(of id: String) -> StreamTarget? { advisors[id]?.target }
    public func limit(of id: String) -> StreamLimit? { advisors[id]?.limit }

    /// Call once per second for every connected camera; `others` are the rest of them. Returns the cameras whose target has
    /// changed. While `isHeld`, for example because a take is being recorded, only the bitrate may go down. While `isLocked`,
    /// no camera is opened again only for a better picture.
    public mutating func advise(_ id: String, _ sample: StreamSample, others: [String], now: Int64,
                                isHeld: Bool = false, isLocked: Bool = false) -> [String] {
        guard let old = advisors[id] else { return [] }
        var advisor = old
        // One at a time: otherwise nobody could tell which one was too much.
        let mayRaise = now - (raised?.time ?? .min / 2) > 12 * second && now - (crowdedNs ?? .min / 2) > pauseNs
        let change = advisor.advise(sample, now: now, mayRaise: mayRaise, isHeld: isHeld, isLocked: isLocked)
        advisors[id] = advisor
        switch change {
        case nil: return []
        case .adopted, .lowered(.heat), .lowered(.overload), .lowered(.camera): return [id]
        case .raised:
            // What happened long ago, like a passing crowd, says nothing about now.
            if now - (crowdedNs ?? now) > 1800 * second { pauseNs = 60 * second }
            raised = (id, now)
            return [id]
        case .lowered(.network):
            crowdedNs = now
            let raiser = raised.flatMap { now - $0.time < 30 * second ? $0.id : nil }
            let isFresh = raised.map { now - $0.time < 8 * second } ?? false
            raised = nil
            if raiser != nil { pauseNs = min(pauseNs * 2, 1200 * second) }
            let isSevere = sample.urgency > 1
            // When a little less is enough, one camera is enough. The others wait for the result.
            defer {
                if isFresh {
                    // The raise is surely the cause and it is taken back. The rest was fine before it.
                    others.forEach { advisors[$0]?.waitForOthers(now, patienceNs: 2 * second) }
                } else if !isSevere {
                    others.forEach { advisors[$0]?.waitForOthers(now, patienceNs: second) }
                }
            }

            // When much is missing, taking a raise back is not enough: every camera gives what it can.
            if isFresh || !isSevere, let raiser, raiser != id, others.contains(raiser), advisors[raiser]?.undoRaise(now: now, isHeld: isHeld) == true {
                // Not this camera's fault: it keeps what it had.
                keep(old, id, now)
                return [raiser]
            }
            // If all suffer, the one that takes the most gives first. A phone that suffers alone just has a weak signal.
            let greedy = others.filter { advisors[$0]?.isCrowded == true }.max { bitrate($0) < bitrate($1) }
            if let greedy, !isSevere, Double(bitrate(greedy)) > Double(old.target.bitrate) * 1.3,
               advisors[greedy]?.makeRoom(now: now) == true {
                keep(old, id, now)
                return [greedy]
            }
            return [id]
        }
    }

    private func bitrate(_ id: String) -> Int { advisors[id]?.target.bitrate ?? 0 }

    private mutating func keep(_ old: StreamAdvisor, _ id: String, _ now: Int64) {
        advisors[id] = old
        advisors[id]?.waitForOthers(now, patienceNs: 2 * second)
    }
}

private let second: Int64 = 1_000_000_000
