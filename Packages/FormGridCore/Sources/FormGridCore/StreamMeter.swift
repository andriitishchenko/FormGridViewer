/// Loss, frame rate and jitter of one incoming stream (FR-4).
public struct StreamMeter: Sendable {
    public private(set) var received = 0
    public private(set) var dropped = 0
    public private(set) var jitterNs: Double = 0
    private var lastIndex: UInt64?
    private var lastTransit: Int64?
    private var arrivals: [Int64] = []

    public init() {}

    public mutating func add(index: UInt64, hubNs: Int64, arrivalNs: Int64) {
        received += 1
        // Limited, because a faulty camera may send any number.
        if let lastIndex, index > lastIndex { dropped = min(dropped + Int(min(index - lastIndex - 1, 1_000_000_000)), 1_000_000_000) }
        lastIndex = index
        // Interarrival jitter as defined by RFC 3550.
        let transit = arrivalNs - hubNs
        if let lastTransit { jitterNs += (Double(abs(transit - lastTransit)) - jitterNs) / 16 }
        lastTransit = transit
        arrivals.append(arrivalNs)
        arrivals.removeAll { $0 <= arrivalNs - 1_000_000_000 }
    }

    /// A reconnect starts a new frame count, which is not a loss.
    public mutating func streamRestarted() {
        lastIndex = nil
        lastTransit = nil
    }

    public func fps(now: Int64) -> Int { arrivals.count { $0 > now - 1_000_000_000 } }
}
