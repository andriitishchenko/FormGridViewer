import FormGridCore
import Foundation
import Network

/// The camera's side: finds the Mac, connects, reconnects by itself and sends video.
public final class CameraLink: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case searching
        case connecting(String)
        case connected(String)
        case rejected(String)
    }

    private let queue = DispatchQueue(label: "formgrid.camera-link")
    private let hello: Hello
    private let onState: @Sendable (State) -> Void
    private let onCommand: @Sendable (CameraCommand) -> Void

    private var code: PairingCode?
    private var fixedEndpoint: NWEndpoint?
    private var browser: NWBrowser?
    private var picker = HubPicker<NWEndpoint>()
    private var link: MessageConnection?
    private var retry: DispatchWorkItem?
    private var watchdog: DispatchSourceTimer?
    private var lastHeard = DispatchTime.now()
    private var isReady = false
    private var sentFormat: VideoFormat?
    private var needsKeyframe = true
    /// About two seconds of video at 60 fps. Real Wi-Fi stalls for more than half a second now and then; the monitor's
    /// delay hides that as long as the frames still arrive. Beyond this the network is too slow and frames are skipped.
    private let maxPendingSends = 120
    private var skippedNetwork = 0

    /// Callbacks arrive on an internal queue.
    public init(deviceID: String, name: String, onState: @escaping @Sendable (State) -> Void,
                onCommand: @escaping @Sendable (CameraCommand) -> Void) {
        hello = Hello(deviceID: deviceID, name: name)
        self.onState = onState
        self.onCommand = onCommand
    }

    /// Pass `endpoint` to skip the search.
    public func start(code: PairingCode, endpoint: NWEndpoint? = nil) {
        queue.async { [self] in
            stopOnQueue()
            self.code = code
            fixedEndpoint = endpoint
            picker = HubPicker()
            search()
        }
    }

    public func stop() {
        queue.async { [self] in
            stopOnQueue()
            onState(.idle)
        }
    }

    public func send(_ frame: WireFrame, format: VideoFormat) {
        queue.async { [self] in
            guard isReady, let link else { return }
            if link.pendingSends >= maxPendingSends { needsKeyframe = true }
            if needsKeyframe {
                guard frame.isKeyframe, link.pendingSends < maxPendingSends else { skippedNetwork += 1; return }
                needsKeyframe = false
            }
            if format != sentFormat {
                link.send(.format(format))
                sentFormat = format
            }
            link.send(.frame(frame))
        }
    }

    public func send(_ status: CameraStatus) {
        queue.async { [self] in
            var status = status
            status.load?.skippedNetwork = skippedNetwork
            if isReady { link?.send(.status(status)) }
        }
    }

    public func sendTrigger() {
        queue.async { [self] in if isReady { link?.send(.trigger) } }
    }

    private func stopOnQueue() {
        code = nil
        retry?.cancel()
        browser?.cancel()
        browser = nil
        watchdog?.cancel()
        link?.close()
        link = nil
        isReady = false
    }

    private func search() {
        guard code != nil else { return }
        if let fixedEndpoint { return connect(to: fixedEndpoint) }
        onState(.searching)
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: PairingCode.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser, link == nil, !results.isEmpty else { return }
            if choose(from: results) { return }
            // Every Mac found so far has refused. Another one may still show up; if not, try them again.
            queue.asyncAfter(deadline: .now() + 1) { [weak self, weak browser] in
                guard let self, let browser, self.browser === browser, link == nil else { return }
                picker.forgetRefusals()
                _ = choose(from: browser.browseResults)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            // A late report of a search that is already over must not start a second connection.
            guard let self, let browser, self.browser === browser, link == nil else { return }
            if case .failed = state { scheduleRetry() }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    private func choose(from results: Set<NWBrowser.Result>) -> Bool {
        guard let endpoint = picker.pick(from: results.map(\.endpoint)) else { return false }
        // The system often takes Wi-Fi although a cable is plugged in.
        let cable = results.first { $0.endpoint == endpoint }?.interfaces.first { $0.type == .wiredEthernet }
        // The search goes on until the connection is ready: without it a direct Wi-Fi connection hangs more often.
        connect(to: endpoint, cable: picker.triesCable(to: endpoint) ? cable : nil)
        return true
    }

    private func connect(to endpoint: NWEndpoint, cable: NWInterface? = nil) {
        guard let code else { return }
        let hubName: String, route: NWEndpoint
        if case .service(let name, let type, let domain, let interface) = endpoint {
            (hubName, route) = (name, .service(name: name, type: type, domain: domain, interface: cable ?? interface))
        } else {
            (hubName, route) = ("\(endpoint)", endpoint)
        }
        onState(.connecting(hubName))
        lastHeard = .now()
        let connection = NWConnection(to: route, using: code.makeParameters())
        if cable != nil {
            // The cable was pulled out: no need to wait for the watchdog.
            connection.viabilityUpdateHandler = { [weak self, weak connection] isViable in
                guard let self, let connection, !isViable, link?.connection === connection else { return }
                link?.close()
            }
        }
        link = MessageConnection(connection, queue: queue) { [weak self] in
            guard let self else { return }
            isReady = true
            browser?.cancel()
            browser = nil
            picker.accept(endpoint)
            sentFormat = nil
            needsKeyframe = true
            link?.send(.hello(hello))
            onState(.connected(hubName))
        } onMessage: { [weak self] in
            self?.handle($0)
        } onClose: { [weak self] _ in
            guard let self else { return }
            link = nil
            if !isReady { picker.refuse(endpoint, byCable: cable != nil) }
            isReady = false
            watchdog?.cancel()
            if self.code != nil { scheduleRetry() }
        }
        startWatchdog()
    }

    /// The Mac pings every second. Silence means the Wi-Fi is gone even if TCP has not noticed.
    /// A new connection is ready within two seconds or hangs, and then another attempt helps.
    private func startWatchdog() {
        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, lastHeard + (isReady ? 6 : 3) < .now() else { return }
            link?.close()
        }
        timer.resume()
        watchdog = timer
    }

    private func scheduleRetry() {
        browser?.cancel()
        browser = nil
        retry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.search() }
        retry = work
        queue.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func handle(_ message: WireMessage) {
        lastHeard = .now()
        switch message {
        case .ping(let sent):
            let now = HostClock.nowNs
            link?.send(.pong(hubSentNs: sent, cameraReceivedNs: now, cameraSentNs: HostClock.nowNs))
        case .command(.reject(let reason)):
            stopOnQueue()
            onState(.rejected(reason))
        case .command(let command):
            onCommand(command)
        default: break
        }
    }
}
