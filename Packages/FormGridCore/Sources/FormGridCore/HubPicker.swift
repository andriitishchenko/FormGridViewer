/// Chooses which Mac to connect to when several are on the network. Only one of them knows the code, and that shows
/// only when connecting, so a Mac that refused is not tried again until every other one was.
public struct HubPicker<Endpoint: Hashable & Sendable>: Sendable {
    private var accepted: Endpoint?
    private var refused: Set<Endpoint> = []

    public init() {}

    /// Returns nil when every Mac found so far has refused.
    public func pick(from found: [Endpoint]) -> Endpoint? {
        if let accepted, found.contains(accepted) { return accepted }
        return found.first { !refused.contains($0) }
    }

    public mutating func accept(_ endpoint: Endpoint) {
        accepted = endpoint
        refused = []
    }

    public mutating func refuse(_ endpoint: Endpoint) {
        if accepted == endpoint { accepted = nil }
        refused.insert(endpoint)
    }

    /// Starts another round: the right Mac may have been busy or restarting.
    public mutating func forgetRefusals() { refused = [] }
}
