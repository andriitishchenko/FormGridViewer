/// Estimates how far a camera's clock is ahead of the hub's clock, NTP style.
///
/// Replies can wait behind video in the send queue, for many seconds when the network is overloaded, which skews a
/// measurement by up to half of its round trip. So the best sample counts, also when it is minutes old: clocks drift apart
/// by far less than a crowded network can lie.
public struct ClockEstimator: Sendable {
    private struct Sample {
        var offset: Int64
        var roundTrip: Int64
        var time: Int64

        /// The largest possible error, with 20 millionths of drift, more than phones and Macs really have.
        func error(now: Int64) -> Int64 { roundTrip / 2 + max(now - time, 0) / 50_000 }
    }

    private var samples: [Sample] = []
    private let capacity = 30
    private let required = 5
    private var received = 0
    /// Small corrections are spread out so that frame times stay smooth.
    private let maxStepNs: Int64 = 500_000
    private let jumpThresholdNs: Int64 = 50_000_000

    /// Camera clock minus hub clock. `nil` until enough samples have arrived.
    public private(set) var offsetNs: Int64?
    /// Round trip of the sample in use, and of the newest one. The difference shows how crowded the way is.
    public private(set) var bestRoundTripNs: Int64?
    public private(set) var lastRoundTripNs: Int64?

    public init() {}

    /// Far more than any clock shows, and calculations with it do not overflow.
    private static let sane = -Int64.max / 4...Int64.max / 4

    public mutating func add(hubSent: Int64, cameraReceived: Int64, cameraSent: Int64, hubReceived: Int64) {
        guard [hubSent, cameraReceived, cameraSent, hubReceived].allSatisfy(Self.sane.contains) else { return }
        let roundTrip = (hubReceived - hubSent) - (cameraSent - cameraReceived)
        guard roundTrip >= 0 else { return }
        received += 1
        lastRoundTripNs = roundTrip
        samples.append(Sample(
            offset: ((cameraReceived - hubSent) + (cameraSent - hubReceived)) / 2,
            roundTrip: roundTrip, time: hubReceived
        ))
        samples.sort { $0.error(now: hubReceived) < $1.error(now: hubReceived) }
        if samples.count > capacity { samples.removeLast() }
        bestRoundTripNs = samples[0].roundTrip
        guard received >= required else { return }

        let best = samples[0].offset
        guard let current = offsetNs else { offsetNs = best; return }
        let error = best - current
        offsetNs = abs(error) > jumpThresholdNs ? best : current + min(max(error, -maxStepNs), maxStepNs)
    }

    public func hubTime(forCameraTime time: Int64) -> Int64? {
        guard Self.sane.contains(time) else { return nil }
        return offsetNs.map { time - $0 }
    }
}
