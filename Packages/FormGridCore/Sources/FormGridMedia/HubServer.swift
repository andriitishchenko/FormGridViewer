import FormGridCore
import Foundation
import Network

/// The Mac's side: accepts cameras and gives each one a permanent place (`cam_1`…`cam_5`).
public final class HubServer: @unchecked Sendable {
    public static let cameraCount = 5
    private static let stalledSeconds = 20.0

    public let channels: [CameraChannel]
    private let queue = DispatchQueue(label: "formgrid.hub", qos: .userInitiated)
    private let name: String
    private let code: PairingCode
    private let onTrigger: @Sendable () -> Void
    private let onOwnersChanged: @Sendable ([String?]) -> Void
    private let onListenerState: @Sendable (NWListener.State) -> Void
    /// Device that owns each place, so a phone returns to its own `cam_id`.
    private var owners: [String?]
    private var sessions: [ObjectIdentifier: Session] = [:]
    private var listener: NWListener?
    private var isStopped = false
    private var settings: CameraSettings
    private var planner = StreamPlanner()
    /// Wanted zoom by device. A phone that is missing here gets 1.
    private var zooms: [String: Double]
    /// Takes that are being recorded.
    private var takes: Set<UUID> = []

    private final class Session: @unchecked Sendable {
        var link: (any MessageLink)?
        var isBrowser = false
        var slot: Int?
        var deviceID = ""
        /// When the questions about the clock were sent that have no answer yet.
        var unanswered: [Int64] = []
        var pinger: DispatchSourceTimer?
        var lastHeard = DispatchTime.now()
        var clockReady = false
        /// Set once the first frame has come.
        var lastFrame: DispatchTime?
        /// Set once the camera has told what zoom it can do, and got the wanted one.
        var canZoom = false
    }

    /// `owners` restores the places from the previous launch. Callbacks arrive on internal queues.
    public init(name: String, code: PairingCode, owners: [String?] = [], bufferSeconds: Double = 32,
                settings: CameraSettings = CameraSettings(), zooms: [String: Double] = [:],
                onTrigger: @escaping @Sendable () -> Void = {},
                onOwnersChanged: @escaping @Sendable ([String?]) -> Void = { _ in },
                onListenerState: @escaping @Sendable (NWListener.State) -> Void = { _ in }) {
        self.name = name
        self.code = code
        self.owners = (0..<Self.cameraCount).map { $0 < owners.count ? owners[$0] : nil }
        self.settings = settings
        self.zooms = zooms
        self.onTrigger = onTrigger
        self.onOwnersChanged = onOwnersChanged
        self.onListenerState = onListenerState
        channels = (1...Self.cameraCount).map {
            CameraChannel(camID: "cam_\($0)", bufferNs: Int64(bufferSeconds * 1_000_000_000))
        }
    }

    /// `advertise: false` keeps the hub invisible on the network, for tests.
    public func start(advertise: Bool = true) throws { try queue.sync { try listen(advertise: advertise) } }

    private func listen(advertise: Bool) throws {
        let listener = try NWListener(using: code.makeParameters())
        if advertise { listener.service = NWListener.Service(name: name, type: PairingCode.serviceType) }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { [weak self, onListenerState] state in
            onListenerState(state)
            // A failed listener never recovers by itself, for example after the network was switched.
            guard case .failed = state, let self else { return }
            retryListening(advertise: advertise)
        }
        self.listener?.cancel()
        self.listener = listener
        listener.start(queue: queue)
    }

    private func retryListening(advertise: Bool) {
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !isStopped else { return }
            do { try listen(advertise: advertise) } catch { retryListening(advertise: advertise) }
        }
    }

    /// Do not read this from a callback of the hub: it waits for the hub's queue.
    public var port: NWEndpoint.Port? { queue.sync { listener?.port } }

    public func stop() {
        queue.async { [self] in
            isStopped = true
            listener?.cancel()
            sessions.values.forEach { end($0) }
        }
    }

    /// Every camera gets the settings now, and again whenever it connects. Another picture waits for the end of a take,
    /// because a browser has to open its camera again for it.
    public func apply(_ settings: CameraSettings) {
        queue.async { [self] in
            guard settings != self.settings else { return }
            self.settings = settings
            if takes.isEmpty { planner.forgetBrowsers(without: settings.picture) }
            sessions.values.filter { $0.slot != nil }.forEach(sendSettings)
        }
    }

    /// The zoom belongs to the phone: it gets it now, and again whenever it connects.
    public func setZoom(_ factor: Double, camID: String) {
        queue.async { [self] in
            guard let slot = channels.firstIndex(where: { $0.camID == camID }), let owner = owners[slot],
                  zooms[owner] != factor else { return }
            zooms[owner] = factor
            sessions.values.filter { $0.slot == slot && $0.canZoom }.forEach { $0.link?.send(.command(.setZoom(factor))) }
        }
    }

    /// Until `endTake` the buffers keep everything from `start` on, and the streams stay as they are: opening a camera again
    /// would leave a hole in the take.
    public func beginTake(from start: Int64) -> UUID {
        let id = UUID()
        channels.forEach { $0.beginTake(id, from: start) }
        queue.async { [self] in takes.insert(id) }
        return id
    }

    public func endTake(_ id: UUID) {
        channels.forEach { $0.endTake(id) }
        queue.async { [self] in
            takes.remove(id)
            guard takes.isEmpty else { return }
            planner.forgetBrowsers(without: settings.picture)
            sessions.values.filter { $0.isBrowser && $0.slot != nil && planner.target(of: $0.deviceID) == nil }.forEach(sendSettings)
        }
    }

    /// Frees the place of a camera that will not come back. Does nothing while it is connected or a take is being recorded.
    public func forget(camID: String) {
        queue.async { [self] in
            guard let slot = channels.firstIndex(where: { $0.camID == camID }), let owner = owners[slot], takes.isEmpty,
                  !sessions.values.contains(where: { $0.slot == slot }) else { return }
            owners[slot] = nil
            planner.forget(owner)
            zooms[owner] = nil
            channels[slot].forget()
            onOwnersChanged(owners)
        }
    }

    /// Loads the page of every browser camera again.
    public func reloadBrowsers() {
        queue.async { [self] in
            sessions.values.filter { $0.isBrowser && $0.slot != nil }.forEach { $0.link?.send(.command(.reload)) }
        }
    }

    private func sendSettings(to session: Session) {
        session.link?.send(.command(.setLocked(settings.isLocked)))
        guard let slot = session.slot else { return }
        if session.isBrowser, planner.target(of: session.deviceID) == nil {
            _ = planner.connect(session.deviceID, picture: settings.picture, now: HostClock.nowNs)
        }
        if session.isBrowser || channels[slot].snapshot().target != nil { sendTarget(to: session) }
    }

    private func sendTarget(to session: Session) {
        guard let slot = session.slot, let target = planner.target(of: session.deviceID) else { return }
        channels[slot].set(target: target, limit: planner.limit(of: session.deviceID))
        session.link?.send(.command(.setStream(target)))
    }

    /// Once per second for every camera: is the network, the phone or its encoder overloaded?
    private func tune(_ session: Session, now: Int64) {
        guard let slot = session.slot, session.clockReady else { return }
        let channel = channels[slot]
        guard let sample = channel.sample(unansweredNs: session.unanswered.first.map { now - $0 } ?? 0) else { return }
        guard planner.target(of: session.deviceID) != nil, channel.snapshot().target != nil else {
            // An app that can be adjusted.
            _ = planner.connect(session.deviceID, picture: session.isBrowser ? settings.picture : nil, now: now)
            return sendTarget(to: session)
        }
        let others = sessions.values.filter { $0 !== session && $0.slot != nil }
        let changed = planner.advise(session.deviceID, sample, others: others.map(\.deviceID), now: now,
                                     isHeld: !takes.isEmpty, isLocked: settings.isLocked)
        ([session] + others).filter { changed.contains($0.deviceID) }.forEach(sendTarget)
    }

    private func accept(_ connection: NWConnection) {
        let session = Session()
        sessions[ObjectIdentifier(session)] = session
        session.link = MessageConnection(connection, queue: queue) {
        } onMessage: { [weak self, weak session] message in
            guard let self, let session else { return }
            handle(message, session, now: HostClock.nowNs)
        } onClose: { [weak self, weak session] _ in
            if let session { self?.remove(session) }
        }
        startPinging(session)
    }

    /// What a browser connection tells the hub. Both can be called from any queue and keep their order.
    struct Browser: Sendable {
        let receive: @Sendable (WireMessage) -> Void
        let closed: @Sendable () -> Void
    }

    /// Takes in a camera that has already proved that it knows the code.
    func join(_ link: any MessageLink, hello: Hello) -> Browser {
        let session = Session()
        session.link = link
        session.isBrowser = true
        queue.async { [self] in
            guard !isStopped else { return link.close() }
            sessions[ObjectIdentifier(session)] = session
            startPinging(session)
            register(hello, session)
        }
        return Browser { [weak self] message in
            // Taken before the queue: waiting there must not count as network time.
            let now = HostClock.nowNs
            self?.queue.async { [weak self] in
                guard let self, self.sessions[ObjectIdentifier(session)] != nil else { return }
                self.handle(message, session, now: now)
            }
        } closed: { [weak self] in
            self?.queue.async { [weak self] in self?.remove(session) }
        }
    }

    /// Closes the connection and frees its place at once, even if the link takes a moment to close.
    private func end(_ session: Session) {
        session.link?.close()
        remove(session)
    }

    private func remove(_ session: Session) {
        guard sessions.removeValue(forKey: ObjectIdentifier(session)) != nil else { return }
        session.pinger?.cancel()
        if let slot = session.slot { channels[slot].detach() }
    }

    /// Quick pings settle the clock right after connecting; later one per second is enough.
    private func startPinging(_ session: Session) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        var tick = 0
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self, weak session] in
            guard let session else { return }
            tick += 1
            if session.lastHeard + 4 < .now() { self?.end(session); return }
            // The page answers but its camera has stopped, and nobody stands next to the phone. A page that has never
            // sent a picture is left alone: loading it again would not help.
            if session.isBrowser, let last = session.lastFrame, last + Self.stalledSeconds < .now() {
                session.lastFrame = nil
                session.link?.send(.command(.reload))
            }
            if session.slot != nil, !session.clockReady || tick % 10 == 0 {
                let now = HostClock.nowNs
                session.unanswered.append(now)
                session.link?.send(.ping(hubSentNs: now))
            }
            if tick % 10 == 5 { self?.tune(session, now: HostClock.nowNs) }
        }
        timer.resume()
        session.pinger = timer
    }

    private func handle(_ message: WireMessage, _ session: Session, now: Int64) {
        session.lastHeard = .now()
        if case .hello(let hello) = message { return register(hello, session) }
        guard let slot = session.slot else { return }
        let channel = channels[slot]
        switch message {
        case .format(let format):
            guard 1...16_384 ~= format.width, 1...16_384 ~= format.height else { return }
            channel.set(format: format)
        case .frame(let frame):
            session.lastFrame = .now()
            channel.add(frame, arrivalNs: now)
        case .status(var status):
            // It goes to a file every second, so its size is limited.
            status.diagnostics = status.diagnostics.map { facts in
                Dictionary(uniqueKeysWithValues: facts.sorted { $0.key < $1.key }.prefix(30)
                    .filter { $0.key.count <= 40 }.map { ($0.key, String($0.value.prefix(200))) })
            }
            // Calculations with these numbers must not overflow, whatever a camera sends.
            func limited(_ value: Int) -> Int { min(max(value, 0), 1_000_000_000) }
            status.captureDropped = limited(status.captureDropped)
            if let load = status.load {
                status.load?.skippedBusy = limited(load.skippedBusy)
                status.load?.skippedNetwork = limited(load.skippedNetwork)
            }
            channel.set(status: status)
            if status.zoom?.range == nil {
                session.canZoom = false
            } else if !session.canZoom {
                session.canZoom = true
                session.link?.send(.command(.setZoom(zooms[session.deviceID] ?? 1)))
            }
        case .trigger: onTrigger()
        case .pong(let sent, let received, let replied):
            // Only an answer to a question tells the time.
            guard session.unanswered.contains(sent) else { return }
            session.unanswered.removeAll { $0 <= sent }
            if channel.addClockSample(hubSent: sent, cameraReceived: received, cameraSent: replied, hubReceived: now) {
                session.clockReady = true
                // Frames that came before the clock was known were skipped.
                session.link?.send(.command(.sendKeyframe))
            }
        case .hello, .ping, .command: break
        }
    }

    private func register(_ hello: Hello, _ session: Session) {
        guard session.slot == nil else { return }
        // The name goes to the session log every second.
        var hello = hello
        hello.name = String(hello.name.prefix(64))
        hello.deviceID = String(hello.deviceID.prefix(128))
        func reject(_ reason: String) {
            session.link?.send(.command(.reject(reason: reason)))
            session.link?.closeAfterSending()
        }
        guard hello.version == Hello.currentVersion else {
            return reject("Update the app: iPhone and Mac versions differ")
        }
        let busy = Set(sessions.values.filter { $0 !== session }.compactMap(\.slot))
        let slot: Int
        if let own = owners.firstIndex(of: hello.deviceID) {
            // The phone is back before the old connection timed out.
            if let old = sessions.values.first(where: { $0.slot == own }) {
                if old.isBrowser {
                    // Otherwise two tabs of one browser would push each other out forever.
                    old.link?.send(.command(.reject(reason: "This camera was opened in another tab")))
                    old.link?.closeAfterSending()
                    remove(old)
                } else {
                    end(old)
                }
            }
            slot = own
        } else if let free = owners.firstIndex(of: nil)
                    ?? owners.indices.first(where: { !busy.contains($0) && !channels[$0].hasVideoOfTake }) {
            slot = free
        } else if busy.count < Self.cameraCount {
            // The video of a camera that has left belongs to a take. The new one tries again by itself until it is saved.
            return end(session)
        } else {
            return reject("\(Self.cameraCount) cameras are already connected")
        }
        let isNewOwner = owners[slot] != hello.deviceID
        if isNewOwner {
            owners[slot] = hello.deviceID
            onOwnersChanged(owners)
        }
        session.slot = slot
        session.deviceID = hello.deviceID
        channels[slot].attach(name: hello.name, isNewOwner: isNewOwner)
        if session.isBrowser { _ = planner.connect(hello.deviceID, picture: settings.picture, now: HostClock.nowNs) }
        sendSettings(to: session)
    }
}
