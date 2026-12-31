/// Chooses which Mac to connect to when several are on the network. Only one of them knows the code, and that shows
/// only when connecting, so a Mac that refused is not tried again until every other one was.
public struct HubPicker<Endpoint: Hashable & Sendable>: Sendable {
    private var accepted: Endpoint?
    private var refused: Set<Endpoint> = []
    /// Macs that did not answer over the cable. They are tried without it before they count as refused.
    private var cableRefused: Set<Endpoint> = []

    public init() {}

    /// Returns nil when every Mac found so far has refused.
    public func pick(from found: [Endpoint]) -> Endpoint? {
        if let accepted, found.contains(accepted) { return accepted }
        return found.first { !refused.contains($0) }
    }

    public func triesCable(to endpoint: Endpoint) -> Bool { !cableRefused.contains(endpoint) }

    public mutating func accept(_ endpoint: Endpoint) {
        accepted = endpoint
        forgetRefusals()
    }

    public mutating func refuse(_ endpoint: Endpoint, byCable: Bool = false) {
        if byCable {
            cableRefused.insert(endpoint)
            return
        }
        if accepted == endpoint { accepted = nil }
        refused.insert(endpoint)
    }

    /// Starts another round: the right Mac may have been busy or restarting.
    public mutating func forgetRefusals() {
        refused = []
        cableRefused = []
    }
}
