import AppKit
import FormGridAgent
import FormGridCore
import FormGridMedia
import SwiftUI

/// State of the live side: cameras, delay and takes.
@MainActor @Observable
final class StandModel {
    private(set) var cameras: [CameraChannel.Snapshot] = []
    private(set) var skewMs = 0.0
    private(set) var mode: ReplayTimeline.Mode = .live
    private(set) var pendingShots = 0
    /// The take that is being recorded now, between two presses.
    private(set) var recording: Recording?
    struct Recording {
        let id: UUID
        let startNs: Int64
        let pressed: Date
        let longest: Double
        let autoStop: Task<Void, Never>
    }
    private(set) var message: String?
    private(set) var networkError: String?
    /// Free space on the disk for takes, rounded so that it does not change all the time.
    private(set) var freeBytes: Int64?
    /// Free space when there is too little of it for a training.
    var scarceBytes: Int64? { freeBytes.flatMap { $0 < 5_000_000_000 ? $0 : nil } }
    /// Which phone has which place, also after a restart.
    private var owners: [String?]
    /// Names given by the operator and names of the phones themselves, by phone.
    private var cameraNames: [String: String] { didSet { defaults.set(cameraNames, forKey: "cameraNames") } }
    private var deviceNames: [String: String] { didSet { defaults.set(deviceNames, forKey: "deviceNames") } }
    /// How close each phone films, by phone.
    private var zooms: [String: Double] { didSet { defaults.set(zooms, forKey: "zooms") } }
    /// Keeps the Mac and its screens awake.
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored static weak var current: StandModel?
    private(set) var lastShot: ShotFolder?
    /// The take named in `message`, if it was saved.
    private(set) var savedShot: ShotFolder?
    var screen = MainView.Screen.setup
    var focus: String?
    /// Reference lines over the delayed pictures.
    var guides: GuideGrid { didSet { defaults.set(guides.rawValue, forKey: "guides") } }

    var delaySeconds: Double {
        didSet {
            applyDelay()
            defaults.set(delaySeconds, forKey: "delay")
        }
    }
    /// Whoever sets the zoom has to see the result at once, not after the delay.
    var isAdjusting = false { didSet { if isAdjusting != oldValue { applyDelay() } } }
    private func applyDelay() { player.setDelay(Int64((isAdjusting ? min(delaySeconds, 0.5) : delaySeconds) * 1_000_000_000)) }
    var takeMode: TakeMode { didSet { defaults.set(takeMode.rawValue, forKey: "takeMode") } }
    static let longestRange = 5.0...60.0
    /// A take between two presses ends by itself after this time.
    var longestSeconds: Double { didSet { defaults.set(longestSeconds, forKey: "longestSeconds") } }
    var triggerMode: TriggerMode { didSet { defaults.set(triggerMode.rawValue, forKey: "triggerMode") } }
    /// Time between the action and pressing the button.
    var reactionSeconds: Double { didSet { defaults.set(reactionSeconds, forKey: "reaction") } }
    /// Length of a take around the action. Together with the longest delay it must fit in the buffer.
    static let windowRange = 1...Double(ReplayTimeline.maxTakeSideNs) / 1_000_000_000
    var preSeconds: Double { didSet { defaults.set(preSeconds, forKey: "preSeconds") } }
    var postSeconds: Double { didSet { defaults.set(postSeconds, forKey: "postSeconds") } }

    /// Fixed exposure, focus and white balance. Off at every start: the light may have changed since.
    var locksCameras = false { didSet { applySettings() } }
    var picture: PictureMode {
        didSet {
            defaults.set(picture.rawValue, forKey: "picture")
            applySettings()
        }
    }
    private func applySettings() { hub.apply(CameraSettings(isLocked: locksCameras, picture: picture)) }

    func reloadBrowsers() { hub.reloadBrowsers() }

    /// Lets browsers on the local network open the camera page. Off until asked for: it opens a port.
    var allowsBrowsers: Bool {
        didSet {
            guard allowsBrowsers != oldValue else { return }
            defaults.set(allowsBrowsers, forKey: "browsers")
            allowsBrowsers ? web?.start() : web?.stop()
        }
    }
    private(set) var webState: WebServer.State = .stopped
    private(set) var webImage: CGImage?

    /// What only the views can do, for agents.
    struct Windows {
        let openMain, openMonitor, closeMonitor: @MainActor () -> Void
    }
    @ObservationIgnored var windows: Windows?

    let code: PairingCode
    let codeImage: CGImage?
    let shotsFolder: URL
    @ObservationIgnored let player: DelayedPlayer
    @ObservationIgnored private let hub: HubServer
    @ObservationIgnored private var web: WebServer?
    @ObservationIgnored private var log: MetricsLog?
    @ObservationIgnored private let defaults = AppHome.defaults

    var camIDs: [String] { hub.channels.map(\.camID) }
    /// Places of the phones that are connected or were connected before.
    var knownCamIDs: [String] { zip(camIDs, owners).filter { $0.1 != nil }.map(\.0) }

    private func owner(_ camID: String) -> String? { camIDs.firstIndex(of: camID).flatMap { owners[$0] } }
    func name(_ camID: String) -> String? { owner(camID).flatMap { cameraNames[$0] } }
    func title(_ camID: String) -> String { CameraName.title(camID: camID, name: name(camID)) }
    func deviceName(_ camID: String) -> String? {
        cameras.first { $0.camID == camID }?.deviceName ?? owner(camID).flatMap { deviceNames[$0] }
    }

    /// The name belongs to the phone and comes back with it.
    func rename(_ camID: String, to text: String) {
        guard let owner = owner(camID) else { return }
        cameraNames[owner] = CameraName.clean(text)
    }

    func zoom(_ camID: String) -> Double { owner(camID).flatMap { zooms[$0] } ?? 1 }
    /// Not during a take: lengths are calibrated once for the whole take.
    func setZoom(_ factor: Double, _ camID: String) {
        guard let owner = owner(camID), !isBusy else { return }
        zooms[owner] = factor
        hub.setZoom(factor, camID: camID)
    }

    // MARK: Test cameras

    private(set) var testCameras: [TestCamera] = []
    /// Places of the test cameras that are connected.
    var testCamIDs: [String] {
        let ids = Set(testCameras.map(\.deviceID))
        return zip(camIDs, owners).filter { $0.1.map(ids.contains) ?? false }.map(\.0)
    }

    func startTestCameras(count: Int, height: Int, fps: Double) throws {
        let free = owners.count { $0 == nil }
        guard count <= free else { throw AgentError("Only \(free) of \(owners.count) places are free. Offline cameras can be removed.") }
        for _ in 0..<count {
            let used = Set(testCameras.map(\.number)), number = (1...).first { !used.contains($0) }!
            let camera = try TestCamera(number: number, width: height * 16 / 9, height: height, fps: fps)
            do { try camera.connect(to: hub, code: code) } catch {
                camera.stop()
                throw error
            }
            testCameras.append(camera)
        }
    }

    /// Their places become free again.
    func stopTestCameras() async {
        let places = testCamIDs
        testCameras.forEach { $0.stop() }
        testCameras = []
        for _ in 0..<50 where hub.channels.contains(where: { places.contains($0.camID) && $0.snapshot().isOnline }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        cameras = hub.channels.map { $0.snapshot() }
        places.forEach(forget)
    }

    func forget(_ camID: String) {
        guard let owner = owner(camID), cameras.first(where: { $0.camID == camID })?.isOnline != true, !isBusy else { return }
        cameraNames[owner] = nil
        deviceNames[owner] = nil
        zooms[owner] = nil
        if focus == camID { focus = nil }
        active.remove(camID)
        activeCamIDs.removeAll { $0 == camID }
        hub.forget(camID: camID)
    }

    var isPaused: Bool { if case .paused = mode { true } else { false } }
    /// Cameras whose video arrives, or stopped so recently that its end is still to be shown.
    private(set) var activeCamIDs: [String] = []
    @ObservationIgnored private var active = ActiveCameras()
    /// Cameras in Live View: the chosen one while it is active, otherwise every active camera.
    var shownCamIDs: [String] {
        if let focus, activeCamIDs.contains(focus) { return [focus] }
        return activeCamIDs
    }

    private func updateActive() {
        active.update(sending: cameras.filter { $0.isOnline && $0.fps > 0 }.map(\.camID), nowNs: HostClock.nowNs,
                      keepNs: Int64((delaySeconds + 2) * 1_000_000_000), isHeld: mode != .live)
        let now = camIDs.filter(active.camIDs.contains)
        if now != activeCamIDs { activeCamIDs = now }
    }

    init() {
        let defaults = AppHome.defaults
        let folder = AppHome.media
        shotsFolder = folder.appending(path: "Shots")
        code = defaults.string(forKey: "code").flatMap { PairingCode($0) } ?? .random()
        defaults.set(code.value, forKey: "code")
        codeImage = code.qrImage()
        let delay = defaults.object(forKey: "delay") as? Double ?? 5
        delaySeconds = delay
        takeMode = defaults.string(forKey: "takeMode").flatMap(TakeMode.init) ?? .startStop
        let longest = defaults.object(forKey: "longestSeconds") as? Double ?? 30
        longestSeconds = min(max(longest, Self.longestRange.lowerBound), Self.longestRange.upperBound)
        triggerMode = defaults.string(forKey: "triggerMode").flatMap(TriggerMode.init) ?? .justNow
        guides = defaults.string(forKey: "guides").flatMap(GuideGrid.init) ?? .off
        reactionSeconds = defaults.object(forKey: "reaction") as? Double ?? 2
        allowsBrowsers = defaults.bool(forKey: "browsers")
        let picture = defaults.string(forKey: "picture").flatMap(PictureMode.init) ?? .smooth
        self.picture = picture
        preSeconds = defaults.object(forKey: "preSeconds") as? Double ?? 4
        postSeconds = defaults.object(forKey: "postSeconds") as? Double ?? 2

        final class Owner: @unchecked Sendable { weak var model: StandModel? }
        let owner = Owner()
        let savedOwners = (defaults.stringArray(forKey: "owners") ?? [])
            // A test camera ends with the app that made it.
            .map { $0.isEmpty || TestCamera.isTestCamera(deviceID: $0) ? nil : $0 }
        owners = (0..<HubServer.cameraCount).map { $0 < savedOwners.count ? savedOwners[$0] : nil }
        cameraNames = defaults.dictionary(forKey: "cameraNames") as? [String: String] ?? [:]
        deviceNames = defaults.dictionary(forKey: "deviceNames") as? [String: String] ?? [:]
        let zooms = defaults.dictionary(forKey: "zooms") as? [String: Double] ?? [:]
        self.zooms = zooms
        hub = HubServer(
            name: Host.current().localizedName ?? "Mac", code: code, owners: savedOwners,
            settings: CameraSettings(picture: picture), zooms: zooms,
            onTrigger: { Task { @MainActor in owner.model?.trigger() } },
            onOwnersChanged: { owners in
                AppHome.defaults.set(owners.map { $0 ?? "" }, forKey: "owners")
                DispatchQueue.main.async { MainActor.assumeIsolated { owner.model?.owners = owners } }
            },
            onListenerState: { state in
                Task { @MainActor in
                    switch state {
                    case .failed(let error), .waiting(let error):
                        owner.model?.networkError = "Network unavailable: \(error.localizedDescription)"
                    case .ready: owner.model?.networkError = nil
                    default: break
                    }
                }
            })
        player = DelayedPlayer(channels: hub.channels, delayNs: Int64(delay * 1_000_000_000))
        cameras = hub.channels.map { $0.snapshot() }
        owner.model = self
        Self.current = self
        do { try hub.start() } catch { networkError = error.localizedDescription }
        do { log = try MetricsLog(folder: folder.appending(path: "Sessions")) } catch {
            message = "Session log could not be created: \(error.localizedDescription)"
        }
        startWeb()
        watchKeys()
        Task { await poll() }
    }

    private func startWeb() {
        guard let page = Bundle.main.url(forResource: "camera", withExtension: "html").flatMap({ try? Data(contentsOf: $0) })
        else { return webState = .failed("The camera page is missing in the app") }
        let folder = AppHome.support
        web = WebServer(page: page, folder: folder, code: code, hub: hub) { [weak self] state in
            Task { @MainActor in self?.webChanged(state) }
        }
        if allowsBrowsers { web?.start() }
    }

    private func webChanged(_ state: WebServer.State) {
        guard state != webState else { return }
        webState = state
        webImage = if case .running(let address) = state { QRCode.image(address.invitation.absoluteString) } else { nil }
    }

    private func poll() async {
        var tick = 0
        while true {
            try? await Task.sleep(for: .milliseconds(250))
            let current = player.mode
            if current != mode { mode = current }
            tick += 1
            if tick % 4 == 0 {
                let now = hub.channels.map { $0.snapshot() }
                if now != cameras { cameras = now }
                updateActive()
                for camera in now where camera.isOnline {
                    if let phone = owner(camera.camID), let name = camera.deviceName, deviceNames[phone] != name { deviceNames[phone] = name }
                }
                keepAwake(now.contains(where: \.isOnline))
                if tick % 40 == 4 { checkDisk() }
                let skew = player.skewNs
                skewMs = Double(skew) / 1_000_000
                try? log?.write(now, skewNs: skew)
            }
        }
    }

    /// Nobody touches the Mac during a training, but the monitor has to stay on and the buffers must fill.
    private func keepAwake(_ isNeeded: Bool) {
        if isNeeded, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled, .idleSystemSleepDisabled], reason: "Cameras are connected")
        } else if !isNeeded, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func checkDisk() {
        let free = ShotWriter.freeBytes(at: URL.moviesDirectory)
        // Whole gigabytes are enough while there are many.
        let step: Int64 = free.map { $0 < 10_000_000_000 } ?? false ? 100_000_000 : 1_000_000_000
        let rounded = free.map { $0 / step * step }
        if rounded != freeBytes { freeBytes = rounded }
    }

    /// Whether quitting now would lose a take.
    var isBusy: Bool { recording != nil || pendingShots > 0 }

    /// Ends and saves the take that is being recorded. A disk that hangs must not keep the app open forever.
    func finishTakes() async {
        let deadline = Date().addingTimeInterval(20)
        while isBusy, Date() < deadline {
            if let recording { finish(recording) }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    @ObservationIgnored private var presses = PressFilter()

    /// The button, a key, a remote or a phone.
    func trigger() {
        if presses.accepts(at: HostClock.nowNs) { startOrStop() }
    }

    struct SavedTake {
        let shot: ShotFolder
        let message: String
    }

    /// Returns the take that is being saved now, if this has led to one.
    @discardableResult func startOrStop() -> Task<SavedTake, any Error>? {
        if let recording { return finish(recording) }
        switch takeMode {
        case .startStop:
            begin()
            return nil
        case .around:
            let time = triggerMode.triggerTime(
                now: HostClock.nowNs, onScreen: player.onScreenNs, reactionNs: Int64(reactionSeconds * 1_000_000_000))
            let start = time - Int64(preSeconds * 1_000_000_000)
            return save(hub.beginTake(from: start), triggerNs: time, pre: preSeconds, post: postSeconds)
        }
    }

    /// The moment that a press means right now. Between two presses nothing is added for the way to the button.
    private var pressedNs: Int64 { triggerMode.triggerTime(now: HostClock.nowNs, onScreen: player.onScreenNs, reactionNs: 0) }

    private func begin() {
        guard hub.channels.contains(where: { $0.snapshot().isOnline }) else {
            savedShot = nil
            message = "Take not started: no camera is connected"
            NSSound.beep()
            return
        }
        dismissMessage()
        let start = pressedNs, longest = longestSeconds, id = hub.beginTake(from: start)
        recording = Recording(id: id, startNs: start, pressed: Date(), longest: longest, autoStop: Task {
            try? await Task.sleep(for: .seconds(longest))
            guard !Task.isCancelled, let recording, recording.id == id else { return }
            finish(recording)
        })
    }

    @discardableResult private func finish(_ recording: Recording) -> Task<SavedTake, any Error>? {
        // Too short to be a take.
        guard Date().timeIntervalSince(recording.pressed) * 1_000_000_000 >= Double(TakeSpan.shortestNs) else { return nil }
        recording.autoStop.cancel()
        self.recording = nil
        guard let span = TakeSpan.between(recording.startNs, pressedNs, longestNs: Int64(recording.longest * 1_000_000_000)) else {
            hub.endTake(recording.id)
            savedShot = nil
            message = "Take not saved: Live View showed the same moment at the start and at the end"
            NSSound.beep()
            return nil
        }
        return save(recording.id, triggerNs: span.lowerBound, pre: 0, post: Double(span.upperBound - span.lowerBound) / 1_000_000_000)
    }

    private func save(_ take: UUID, triggerNs: Int64, pre: Double, post: Double) -> Task<SavedTake, any Error> {
        let writer = ShotWriter(root: shotsFolder, preSeconds: pre, postSeconds: post)
        let names = Dictionary(uniqueKeysWithValues: camIDs.compactMap { camID in name(camID).map { (camID, $0) } })
        pendingShots += 1
        dismissMessage()
        return Task {
            defer {
                pendingShots -= 1
                hub.endTake(take)
            }
            do {
                let shot = try await writer.save(channels: hub.channels, triggerNs: triggerNs, names: names)
                lastShot = shot
                savedShot = shot
                // Say it now: later nobody can film the moment again.
                let saved = (try? shot.manifest().cameras.map(\.camID)) ?? []
                let missing = hub.channels.map { $0.snapshot() }.filter { $0.isOnline && !saved.contains($0.camID) }.map { title($0.camID) }
                let text = "Saved take \(shot.name)" + (missing.isEmpty ? "" : " without \(missing.joined(separator: ", "))")
                message = text
                if !missing.isEmpty { NSSound.beep() }
                Task {
                    try? await Task.sleep(for: .seconds(10))
                    if savedShot == shot { dismissMessage() }
                }
                return SavedTake(shot: shot, message: text)
            } catch {
                savedShot = nil
                let text = "Take not saved: \(error.localizedDescription)"
                message = text
                NSSound.beep()
                throw AgentError(text)
            }
        }
    }

    var takeButton: (title: String, icon: String) {
        if recording != nil { return ("Stop Take", "stop.circle.fill") }
        return takeMode == .startStop ? ("Start Take", "record.circle") : ("Save Take", "record.circle")
    }

    func dismissMessage() {
        message = nil
        savedShot = nil
    }

    func togglePause() {
        isPaused ? player.goLive() : player.pause()
        mode = player.mode
    }

    func restart() {
        player.restart()
        mode = player.mode
    }

    func goLive() {
        player.goLive()
        mode = player.mode
    }

    /// Bluetooth remotes act as keyboards and usually send Space, Return or Page Down.
    private func watchKeys() {
        let triggerKeys: Set<UInt16> = [49, 36, 121]
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, !event.isARepeat, triggerKeys.contains(event.keyCode),
                      event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                      let window = event.window, !(window.firstResponder is NSText),
                      // Not in dialogs or the settings, where Space presses a button.
                      window.identifier?.rawValue == WindowID.monitor.rawValue
                        || window.identifier?.rawValue == WindowID.main.rawValue && window.attachedSheet == nil && self.screen != .review
                else { return false }
                self.trigger()
                return true
            }
            return handled ? nil : event
        }
    }
}
