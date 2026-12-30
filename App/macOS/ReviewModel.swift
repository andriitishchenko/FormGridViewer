import AppKit
import AVFoundation
import FormGridCore
import FormGridMedia
import SwiftUI
import UniformTypeIdentifiers

/// State of the review screen: one opened shot, its position, alignment and overlays.
@MainActor @Observable
final class ReviewModel {
    struct Camera: Identifiable {
        let info: ShotManifest.Camera
        let track: CameraTrack
        let movie: URL
        let player: AVPlayer
        var id: String { info.camID }
        var title: String { CameraName.title(camID: info.camID, name: info.name) }
        var size: CGSize { CGSize(width: info.width, height: info.height) }
    }

    enum Tool: Hashable {
        case select, calibrate, item(OverlayItem.Kind)

        var pointCount: Int {
            switch self {
            case .select: 0
            case .calibrate: 2
            case .item(let kind): kind.pointCount
            }
        }
    }

    private(set) var shots: [ShotFolder] = []
    private(set) var shot: ShotFolder?
    private(set) var cameras: [Camera] = []
    /// Shot time in nanoseconds, zero at the trigger.
    private(set) var time: Int64 = 0
    private(set) var isPlaying = false
    private(set) var isExporting = false
    var error: String?
    /// The camera that frame steps, offsets and tools refer to.
    var activeCamID: String?
    var showsOnlyActive = false
    /// The enlarged part of each camera's picture. Only for looking: exports show the whole picture.
    var zooms: [String: PictureZoom] = [:]
    var tool: Tool = .select { didSet { draft = [] } }
    var rate: Float = 1 { didSet { if isPlaying { pause(); play() } } }
    /// Points already placed with the current tool.
    private(set) var draft: [PixelPoint] = []
    var selectedItem: UUID?
    private(set) var overlays = OverlayDocument()
    var calibrationLengthCm = 70.0

    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private var keyMonitor: Any?
    /// Keys belong to the review only while it is on screen.
    @ObservationIgnored var isOnScreen = false

    var active: Camera? { cameras.first { $0.id == activeCamID } }
    var shownCameras: [Camera] { showsOnlyActive ? cameras.filter { $0.id == activeCamID } : cameras }

    /// The time around the trigger that was asked for.
    @ObservationIgnored private var window: ClosedRange<Int64> = 0...0

    /// Also the parts that a camera has missed, because it came late or left early: it stands still there.
    var range: ClosedRange<Int64> { CameraTrack.range(of: cameras.map(span), window: window) }

    private func span(_ camera: Camera) -> ClosedRange<Int64> { camera.track.span(alignment: overlay(camera.id).alignment) }

    func overlay(_ camID: String) -> CameraOverlay { overlays.cameras[camID] ?? CameraOverlay() }

    // MARK: Opening

    func reload(root: URL) {
        do { shots = try ShotFolder.list(in: root) } catch { self.error = error.localizedDescription }
        if shot == nil, let first = shots.first { open(first) }
    }

    func open(_ folder: ShotFolder?) {
        guard let folder, folder != shot else { return }
        pause()
        do {
            let manifest = try folder.manifest()
            let tracks = Dictionary(uniqueKeysWithValues: try folder.tracks(manifest: manifest).map { ($0.camID, $0) })
            let overlays = try folder.overlays()
            guard overlays.version <= OverlayDocument.currentVersion else {
                error = "The overlays of \(folder.name) were made by a newer app version."
                return
            }
            cameras = manifest.cameras.compactMap { info in
                guard let track = tracks[info.camID] else { return nil }
                let movie = folder.url.appending(path: info.file)
                let player = AVPlayer(url: movie)
                player.automaticallyWaitsToMinimizeStalling = false
                player.actionAtItemEnd = .pause
                return Camera(info: info, track: track, movie: movie, player: player)
            }
            func ns(_ seconds: Double) -> Int64 { Int64(min(max(seconds, 0), 3600) * 1_000_000_000) }
            window = -ns(manifest.preSeconds)...ns(manifest.postSeconds)
            shot = folder
            zooms = [:]
            self.overlays = overlays
            activeCamID = cameras.first?.id
            selectedItem = nil
            draft = []
            show(0)
        } catch {
            self.error = "Can't open take \(folder.name): \(error.localizedDescription)"
        }
    }

    /// Takes go to the Trash, so a mistake can be undone in Finder.
    func trash(_ folders: Set<ShotFolder>, root: URL) {
        if let shot, folders.contains(shot) {
            pause()
            cameras = []
            overlays = OverlayDocument()
            activeCamID = nil
            selectedItem = nil
            draft = []
            self.shot = nil
        }
        var failure: String?
        for folder in folders {
            do { try FileManager.default.trashItem(at: folder.url, resultingItemURL: nil) } catch {
                failure = "Can't move \(folder.name) to the Trash: \(error.localizedDescription)"
            }
        }
        reload(root: root)
        if let failure { error = failure }
    }

    // MARK: Keyboard

    /// Arrows step frames, Space plays, Delete removes the selected overlay. SwiftUI focus is not used here:
    /// moving it between video views overflows the stack (seen on macOS 27).
    func watchKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isOnScreen, event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                      let window = event.window, window.identifier?.rawValue == WindowID.main.rawValue,
                      window.attachedSheet == nil, !(window.firstResponder is NSText) else { return false }
                switch event.keyCode {
                case 123: self.step(-1)
                case 124: self.step(1)
                case 49: if !event.isARepeat { self.togglePlay() }
                case 51, 117: self.deleteSelected()
                default: return false
                }
                return true
            }
            return handled ? nil : event
        }
    }

    func releaseTextField() {
        NSApp.windows.first { $0.identifier?.rawValue == WindowID.main.rawValue }?.makeFirstResponder(nil)
    }

    // MARK: Position

    func show(_ newTime: Int64) {
        time = min(max(newTime, range.lowerBound), range.upperBound)
        for camera in cameras { seek(camera) }
    }

    private func frame(_ camera: Camera) -> Int {
        camera.track.frameIndex(at: time, alignment: overlay(camera.id).alignment)
    }

    func frameNumber(_ camera: Camera) -> Int { frame(camera) + 1 }

    private func seek(_ camera: Camera) {
        camera.player.seek(to: CMTime(value: camera.track.fileTimeNs(ofFrame: frame(camera)), timescale: 1_000_000_000),
                           toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func step(_ count: Int) {
        pause()
        guard let active else { return }
        let next = active.track.time(steppingFrom: time, by: count, alignment: overlay(active.id).alignment)
        // Where this camera has nothing more, its nearest frame may lie in the other direction.
        if count > 0 ? next > time : next < time { show(next) }
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard !cameras.isEmpty, !isPlaying else { return }
        if time >= range.upperBound - 20_000_000 { time = range.lowerBound }
        isPlaying = true
        let start = time
        let rate = rate
        playback = Task {
            // Every player begins at the same host time, so the cameras run together.
            for camera in cameras {
                // Prerolling a player that is still loading raises an exception.
                while camera.player.status == .unknown, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
                guard !Task.isCancelled else { return }
                if camera.player.status == .readyToPlay { _ = await camera.player.preroll(atRate: rate) }
            }
            guard !Task.isCancelled else { return }
            let hostStart = HostClock.nowNs + 100_000_000
            // A camera that has nothing yet waits for its first frame, and one that has ended stays at its last.
            var waiting = cameras.filter { span($0).upperBound > start }
            @MainActor func startCameras() {
                waiting.removeAll { camera in
                    let begin = max(span(camera).lowerBound, start)
                    let host = hostStart + Int64(Double(begin - start) / Double(rate))
                    guard host - HostClock.nowNs <= 100_000_000 else { return false }
                    let index = camera.track.frameIndex(at: begin, alignment: overlay(camera.id).alignment)
                    camera.player.setRate(rate, time: CMTime(value: camera.track.fileTimeNs(ofFrame: index), timescale: 1_000_000_000),
                                          atHostTime: CMTime(value: host, timescale: 1_000_000_000))
                    return true
                }
            }
            startCameras()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled else { return }
                startCameras()
                let elapsed = max(HostClock.nowNs - hostStart, 0)
                time = min(start + Int64(Double(elapsed) * Double(rate)), range.upperBound)
                if time >= range.upperBound { return pause() }
            }
        }
    }

    func pause() {
        guard isPlaying else { return }
        isPlaying = false
        playback?.cancel()
        cameras.forEach { $0.player.pause() }
        show(time)
    }

    // MARK: Editing

    func edit(_ camID: String, _ change: (inout CameraOverlay) -> Void) {
        guard let shot else { return }
        var overlay = overlay(camID)
        change(&overlay)
        overlays.cameras[camID] = overlay
        do { try shot.save(overlays: overlays) } catch {
            self.error = "Overlays not saved: \(error.localizedDescription)"
        }
    }

    func setAlignment(_ alignment: CameraAlignment) {
        guard let active else { return }
        pause()
        edit(active.id) { $0.alignment = alignment }
        // The common part has changed with the offset.
        show(time)
    }

    func click(_ point: PixelPoint, camera: Camera, reach: Double) {
        // First, because this stores the typed length, which belongs to the camera active until now.
        releaseTextField()
        // Points of one line cannot lie in the pictures of two cameras.
        if activeCamID != camera.id { draft = [] }
        activeCamID = camera.id
        guard tool != .select else {
            selectedItem = overlay(camera.id).items.last { item in
                item.points.contains { $0.distance(to: point) < reach } || item.isLine(near: point, reach: reach)
            }?.id
            return
        }
        draft.append(point)
        guard draft.count == tool.pointCount else { return }
        let points = draft
        switch tool {
        case .select: break
        case .calibrate:
            edit(camera.id) { $0.calibration = Calibration(start: points[0], end: points[1], lengthCm: calibrationLengthCm) }
        case .item(let kind):
            let item = OverlayItem(kind: kind, points: points)
            edit(camera.id) { $0.items.append(item) }
            selectedItem = item.id
        }
        tool = .select
    }

    /// A point that can be dragged.
    enum Handle: Equatable {
        case item(UUID, Int)
        case calibrationStart, calibrationEnd
    }

    func handle(at point: PixelPoint, camID: String, reach: Double) -> Handle? {
        let overlay = overlay(camID)
        for item in overlay.items.reversed() {
            if let index = item.points.firstIndex(where: { $0.distance(to: point) < reach }) { return .item(item.id, index) }
        }
        if let calibration = overlay.calibration {
            if calibration.start.distance(to: point) < reach { return .calibrationStart }
            if calibration.end.distance(to: point) < reach { return .calibrationEnd }
        }
        return nil
    }

    func move(_ handle: Handle, to point: PixelPoint, camID: String) {
        edit(camID) { overlay in
            switch handle {
            case .item(let id, let index):
                guard let position = overlay.items.firstIndex(where: { $0.id == id }) else { return }
                overlay.items[position].points[index] = point
            case .calibrationStart: overlay.calibration?.start = point
            case .calibrationEnd: overlay.calibration?.end = point
            }
        }
    }

    func setCalibrationLength(_ length: Double) {
        guard length > 0 else { return }
        calibrationLengthCm = length
        if let active, overlay(active.id).calibration != nil {
            edit(active.id) { $0.calibration?.lengthCm = length }
        }
    }

    func deleteSelected() {
        guard let selectedItem, let camera = cameras.first(where: { overlay($0.id).items.contains { $0.id == selectedItem } })
        else { return }
        edit(camera.id) { $0.items.removeAll { $0.id == selectedItem } }
        self.selectedItem = nil
    }

    // MARK: Export

    func exportStill() {
        guard let shot, let active else { return }
        let index = frame(active)
        let position = active.track.fileTimeNs(ofFrame: index)
        let overlay = overlay(active.id)
        export(name: "\(shot.name)_\(active.id)_\(index + 1).png", type: .png) { url in
            try await ShotExporter.exportStill(movie: active.movie, atNs: position, overlay: overlay, to: url)
        }
    }

    func exportVideo() {
        guard let shot, let active else { return }
        let overlay = overlay(active.id)
        let movie = active.movie
        export(name: "\(shot.name)_\(active.id).mov", type: .quickTimeMovie) { url in
            try await ShotExporter.exportVideo(movie: movie, overlay: overlay, to: url)
        }
    }

    func exportCSV() {
        guard let shot else { return }
        let text = overlays.csv()
        export(name: "\(shot.name).csv", type: .commaSeparatedText) { url in
            try Data(text.utf8).write(to: url)
        }
    }

    private func export(name: String, type: UTType, _ work: @escaping @Sendable (URL) async throws -> Void) {
        pause()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isExporting = true
        Task {
            defer { isExporting = false }
            // Write next to the target first: a failed export must not destroy the file being replaced.
            let draft = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).\(url.pathExtension)")
            do {
                try await work(draft)
                _ = try FileManager.default.replaceItemAt(url, withItemAt: draft)
            } catch {
                try? FileManager.default.removeItem(at: draft)
                self.error = "Export failed: \(error.localizedDescription)"
            }
        }
    }
}

private extension OverlayItem {
    func isLine(near point: PixelPoint, reach: Double) -> Bool {
        switch kind {
        case .horizontal: abs(points[0].y - point.y) < reach
        case .vertical: abs(points[0].x - point.x) < reach
        case .line, .angle, .marker: false
        }
    }
}
