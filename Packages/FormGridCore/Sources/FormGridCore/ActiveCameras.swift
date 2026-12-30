/// Cameras that have something to show in the delayed picture.
///
/// A camera that stops stays until its last seconds have been shown. A short break in the network
/// therefore does not rearrange the pictures.
public struct ActiveCameras: Sendable {
    private var lastSeen: [String: Int64] = [:]

    public init() {}

    public var camIDs: Set<String> { Set(lastSeen.keys) }

    /// - Parameters:
    ///   - sending: cameras whose video arrives now.
    ///   - keepNs: how long a camera stays after its video stopped.
    ///   - isHeld: the picture is paused or replayed, so nothing may disappear from it.
    public mutating func update(sending: some Sequence<String>, nowNs: Int64, keepNs: Int64, isHeld: Bool) {
        for camID in sending { lastSeen[camID] = nowNs }
        if !isHeld { lastSeen = lastSeen.filter { nowNs - $0.value <= keepNs } }
    }

    public mutating func remove(_ camID: String) { lastSeen[camID] = nil }
}
