import AppKit
import FormGridAgent
import FormGridCore
import FormGridMedia
import ImageIO
import UniformTypeIdentifiers

/// Does what agents ask for (`AgentTool`), with the same models as the windows: the user sees all of it.
@MainActor
final class AgentHost {
    /// Only the user can turn this on. An app with a folder of its own holds nothing of the user.
    static let settingKey = "allowsAgents"
    private static var isAllowed: Bool { AppHome.test != nil || AppHome.defaults.bool(forKey: settingKey) }

    private let stand: StandModel
    private let review: ReviewModel
    private var listener: ControlSocket.Listener?

    init(stand: StandModel, review: ReviewModel) {
        self.stand = stand
        self.review = review
    }

    func listen() {
        do {
            listener = try ControlSocket.Listener(at: AppHome.agentSocket) { [weak self] tool, arguments in
                await self?.answer(tool, arguments) ?? ToolResult(text: "FormGrid is closing", isError: true)
            }
        } catch { NSLog("Agents: %@", error.localizedDescription) }
    }

    private func answer(_ name: String, _ arguments: JSONValue) async -> ToolResult {
        do {
            guard Self.isAllowed else {
                throw AgentError("The user has not allowed agents. Ask the user to turn on Settings → Agents → Allow agents to control FormGrid.")
            }
            guard let tool = AgentTool.named(name) else { throw AgentError("No such tool") }
            // Again: whoever wrote to the socket may be another version, or no agent at all.
            try tool.check(arguments)
            return try await run(name, arguments)
        } catch { return ToolResult(text: error.localizedDescription, isError: true) }
    }

    private func run(_ name: String, _ arguments: JSONValue) async throws -> ToolResult {
        switch name {
        case "get_state": return json(state)
        case "change_settings":
            changeSettings(arguments)
            return json(settings)
        case "show": return try show(arguments)
        case "get_pairing": return json(pairing)
        case "change_camera": return try changeCamera(arguments)
        case "remove_camera":
            let camID = try known(arguments)
            guard stand.cameras.first(where: { $0.camID == camID })?.isOnline != true else { throw AgentError("\(camID) is online: only an offline camera can be removed") }
            guard !stand.isBusy else { throw AgentError("Not during a take") }
            stand.forget(camID)
            return ToolResult(text: "Removed")
        case "reload_browser_cameras":
            stand.reloadBrowsers()
            return ToolResult(text: "The pages are loading again")
        case "replay":
            switch arguments["action"]?.string {
            case "pause": if !stand.isPaused { stand.togglePause() }
            case "resume": if stand.isPaused { stand.togglePause() }
            case "replay": stand.restart()
            default: stand.goLive()
            }
            return json(["mode": .string(Self.name(stand.mode))])
        case "view_live":
            let camID = arguments["camera"]?.string ?? "", player = stand.player
            guard let picture = try await Task.detached(operation: { try player.picture(camID: camID) }).value else {
                throw AgentError("\(camID) has nothing to show yet. After it connects, its picture appears when the delay has passed.")
            }
            return try Self.picture(picture, ["camera": .string(camID)])
        case "start_take": return try await startTake()
        case "stop_take": return try await stopTake()
        case "list_takes":
            let takes = try ShotFolder.list(in: stand.shotsFolder), shown = takes.prefix(arguments["limit"]?.int ?? 50)
            return json(["count": .int(takes.count), "takes": .array(shown.map { .string($0.name) })])
        case "get_take": return json(try describe(folder(arguments)))
        case "trash_takes":
            let names = Set(arguments["takes"]?.array?.compactMap(\.string) ?? [])
            let folders = try ShotFolder.list(in: stand.shotsFolder).filter { names.contains($0.name) }
            if let missing = names.subtracting(folders.map(\.name)).min() { throw AgentError("No take “\(missing)”. Nothing was moved.") }
            review.trash(Set(folders), root: stand.shotsFolder)
            try throwReviewError()
            return ToolResult(text: "Moved to the Trash: \(folders.map(\.name).joined(separator: ", "))")
        case "review": return try control(arguments)
        case "view_take_frame": return try await viewFrame(arguments)
        case "add_drawing": return try addDrawing(arguments)
        case "move_drawing", "delete_drawing": return try changeDrawing(name, arguments)
        case "calibrate":
            let camera = try camera(arguments), points = Self.points(arguments)
            guard points.count == 2, points[0] != points[1] else { throw AgentError("“points” must be the 2 different ends of the object") }
            try inPicture(points, camera)
            review.edit(camera.id) { $0.calibration = Calibration(start: points[0], end: points[1], lengthCm: arguments["length_cm"]?.double ?? 0) }
            try throwReviewError()
            return json(describe(camera))
        case "align":
            let camera = try camera(arguments)
            review.activeCamID = camera.id
            var alignment = review.overlay(camera.id).alignment
            if let frames = arguments["frame_offset"]?.int { alignment.frameOffset = frames }
            if let ms = arguments["ms_offset"]?.double { alignment.msOffset = ms }
            review.setAlignment(alignment)
            try throwReviewError()
            return json(describe(camera))
        case "export": return try await export(arguments)
        case "start_test_cameras":
            let height = arguments["height"]?.string.flatMap(Int.init) ?? 720
            try stand.startTestCameras(count: arguments["count"]?.int ?? 1, height: height, fps: Double(arguments["fps"]?.int ?? 60))
            // They count as soon as their video arrives, which get_state shows.
            for _ in 0..<50 where stand.testCamIDs.count < stand.testCameras.count { try await Task.sleep(for: .milliseconds(100)) }
            return json(["test_cameras": .array(stand.testCamIDs.map { .string($0) })])
        case "stop_test_cameras":
            guard !stand.isBusy else { throw AgentError("Not during a take") }
            await stand.stopTestCameras()
            return ToolResult(text: "Stopped")
        default: throw AgentError("No such tool")
        }
    }

    // MARK: Live side

    private var state: JSONValue {
        .compact([
            "version": .string(Updates.installed),
            "screen": .string(Self.screens.first { $0.value == stand.screen }?.key ?? ""),
            "mode": .string(Self.name(stand.mode)),
            "camera_shown": .string(stand.focus ?? "all"),
            "cameras": .array(stand.cameras.filter { stand.knownCamIDs.contains($0.camID) }.map(describe)),
            "test_cameras": .array(stand.testCamIDs.map { .string($0) }),
            "largest_offset_between_cameras_ms": .number(stand.skewMs),
            "recording_seconds": stand.recording.map { .number(Date().timeIntervalSince($0.pressed)) },
            "takes_being_saved": .int(stand.pendingShots),
            "message": stand.message.map { .string($0) },
            "network_error": stand.networkError.map { .string($0) },
            "free_bytes": stand.freeBytes.map { .int(Int($0)) },
            "folder": .string(AppHome.media.path),
            "settings": settings
        ])
    }

    private var settings: JSONValue {
        [
            "delay_seconds": .number(stand.delaySeconds), "guides": .string(stand.guides.rawValue),
            "take_mode": .string(stand.takeMode.rawValue), "trigger_mode": .string(stand.triggerMode.rawValue),
            "longest_seconds": .number(stand.longestSeconds), "reaction_seconds": .number(stand.reactionSeconds),
            "seconds_before": .number(stand.preSeconds), "seconds_after": .number(stand.postSeconds),
            "lock_cameras": .bool(stand.locksCameras), "allow_browser_cameras": .bool(stand.allowsBrowsers),
            "picture": .string(stand.picture.rawValue)
        ]
    }

    private func changeSettings(_ arguments: JSONValue) {
        if let value = arguments["delay_seconds"]?.double { stand.delaySeconds = value }
        if let value = arguments["guides"]?.string.flatMap(GuideGrid.init) { stand.guides = value }
        if let value = arguments["take_mode"]?.string.flatMap(TakeMode.init) { stand.takeMode = value }
        if let value = arguments["trigger_mode"]?.string.flatMap(TriggerMode.init) { stand.triggerMode = value }
        if let value = arguments["longest_seconds"]?.double { stand.longestSeconds = value }
        if let value = arguments["reaction_seconds"]?.double { stand.reactionSeconds = value }
        if let value = arguments["seconds_before"]?.double { stand.preSeconds = value }
        if let value = arguments["seconds_after"]?.double { stand.postSeconds = value }
        if let value = arguments["lock_cameras"]?.bool { stand.locksCameras = value }
        if let value = arguments["allow_browser_cameras"]?.bool { stand.allowsBrowsers = value }
        if let value = arguments["picture"]?.string.flatMap(PictureMode.init) { stand.picture = value }
    }

    private func describe(_ camera: CameraChannel.Snapshot) -> JSONValue {
        .compact([
            "camera": .string(camera.camID), "title": .string(stand.title(camera.camID)),
            "device": stand.deviceName(camera.camID).map { .string($0) },
            "online": .bool(camera.isOnline), "fps": .int(camera.fps), "width": .int(camera.width), "height": .int(camera.height),
            "issues": .array(CameraIssue.all(of: camera, shouldLock: stand.locksCameras).map { .string("\($0.title): \($0.help)") }),
            "buffer_ms": .int(camera.bufferMs), "lost_frames": .int(camera.dropped + camera.status.captureDropped),
            "jitter_ms": .number(camera.jitterMs), "locked": .bool(camera.status.isLocked),
            "battery": camera.status.battery.map { .number($0) },
            "zoom": .number(stand.zoom(camera.camID)),
            "zoom_range": camera.status.zoom?.range.map { [.number($0.lowerBound), .number($0.upperBound)] }
        ])
    }

    private static let screens: [String: MainView.Screen] = ["setup": .setup, "live_view": .monitor, "record_analysis": .review]

    private static func name(_ mode: ReplayTimeline.Mode) -> String {
        switch mode {
        case .live: "delayed"
        case .paused: "paused"
        case .replay: "replay"
        }
    }

    private func show(_ arguments: JSONValue) throws -> ToolResult {
        if let screen = arguments["screen"]?.string.flatMap({ Self.screens[$0] }) { stand.screen = screen }
        if let camera = arguments["camera"]?.string {
            guard camera == "all" || stand.knownCamIDs.contains(camera) else { throw AgentError("No camera has the place \(camera)") }
            stand.focus = camera == "all" ? nil : camera
        }
        guard let windows = stand.windows else { throw AgentError("The window of FormGrid is not open yet. Try again.") }
        NSApp.activate()
        windows.openMain()
        if let isWanted = arguments["second_screen"]?.bool { isWanted ? windows.openMonitor() : windows.closeMonitor() }
        return ToolResult(text: "Shown")
    }

    private var pairing: JSONValue {
        var web: JSONValue = "off: turn on allow_browser_cameras"
        switch stand.webState {
        case .running(let address): web = ["page": .string(address.page.absoluteString), "page_with_code": .string(address.invitation.absoluteString)]
        case .failed(let error): web = .string("failed: \(error)")
        case .stopped: if stand.allowsBrowsers { web = "starting" }
        }
        return ["code": .string(stand.code.formatted), "browser": web]
    }

    private func known(_ arguments: JSONValue) throws -> String {
        let camID = arguments["camera"]?.string ?? ""
        guard stand.knownCamIDs.contains(camID) else { throw AgentError("No camera has the place \(camID)") }
        return camID
    }

    private func changeCamera(_ arguments: JSONValue) throws -> ToolResult {
        let camID = try known(arguments)
        if let zoom = arguments["zoom"]?.double {
            guard let range = stand.cameras.first(where: { $0.camID == camID })?.status.zoom?.range else { throw AgentError("\(camID) cannot zoom") }
            guard range.contains(zoom) else { throw AgentError("The zoom of \(camID) goes from \(range.lowerBound) to \(range.upperBound)") }
            guard !stand.isBusy else { throw AgentError("The zoom cannot change during a take") }
            stand.setZoom(zoom, camID)
        }
        if let name = arguments["name"]?.string { stand.rename(camID, to: name) }
        return json(["camera": .string(camID), "title": .string(stand.title(camID)), "zoom": .number(stand.zoom(camID))])
    }

    // MARK: Takes

    private func startTake() async throws -> ToolResult {
        guard stand.recording == nil else { throw AgentError("A take is being recorded already") }
        let saving = stand.startOrStop()
        if stand.recording != nil { return ToolResult(text: "Recording. It ends by itself after \(stand.longestSeconds.formatted()) s.") }
        return try await saved(saving)
    }

    private func stopTake() async throws -> ToolResult {
        guard let recording = stand.recording else { throw AgentError("No take is being recorded") }
        // Right after the start a take cannot end yet.
        while stand.recording?.id == recording.id {
            let saving = stand.startOrStop()
            if stand.recording?.id != recording.id { return try await saved(saving) }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw AgentError("The take has ended already. list_takes shows whether it was saved.")
    }

    /// Waits for exactly this take: others may start or be saved at the same time.
    private func saved(_ saving: Task<StandModel.SavedTake, any Error>?) async throws -> ToolResult {
        guard let saving else { throw AgentError(stand.message ?? "The take was not saved") }
        let take = try await saving.value
        return json(["take": .string(take.shot.name), "message": .string(take.message)])
    }

    private func folder(_ arguments: JSONValue) throws -> ShotFolder {
        let name = arguments["take"]?.string ?? ""
        guard let folder = try ShotFolder.list(in: stand.shotsFolder).first(where: { $0.name == name }) else {
            throw AgentError("No take “\(name)”. list_takes has the names.")
        }
        return folder
    }

    /// Opens a take in Record Analysis, which reads and writes everything about it.
    private func open(_ folder: ShotFolder) throws {
        review.open(folder)
        try throwReviewError()
        guard review.shot == folder else { throw AgentError("The take could not be opened") }
    }

    /// An agent gets the error; the user need not close an alert about it.
    private func throwReviewError() throws {
        guard let error = review.error else { return }
        review.error = nil
        throw AgentError(error)
    }

    private func camera(_ arguments: JSONValue) throws -> ReviewModel.Camera {
        try open(folder(arguments))
        guard let camera = review.cameras.first(where: { $0.id == arguments["camera"]?.string }) else {
            throw AgentError("The take has no such camera. It has: \(review.cameras.map(\.id).joined(separator: ", "))")
        }
        return camera
    }

    private func describe(_ folder: ShotFolder) throws -> JSONValue {
        try open(folder)
        let manifest = try folder.manifest(), range = review.range
        return [
            "take": .string(folder.name), "created_at": .string(manifest.createdAt.ISO8601Format()),
            "start_ms": .number(Double(range.lowerBound) / 1_000_000), "end_ms": .number(Double(range.upperBound) / 1_000_000),
            "cameras": .array(review.cameras.map(describe))
        ]
    }

    private func describe(_ camera: ReviewModel.Camera) -> JSONValue {
        let overlay = review.overlay(camera.id)
        return .compact([
            "camera": .string(camera.id), "title": .string(camera.title), "device": .string(camera.info.deviceName),
            "width": .int(camera.info.width), "height": .int(camera.info.height), "frames": .int(camera.track.timesNs.count),
            "frame_offset": .int(overlay.alignment.frameOffset), "ms_offset": .number(overlay.alignment.msOffset),
            "calibration": overlay.calibration.map { ["points": Self.json([$0.start, $0.end]), "length_cm": .number($0.lengthCm)] },
            "drawings": .array(overlay.items.map { Self.json($0, overlay.calibration) })
        ])
    }

    private func control(_ arguments: JSONValue) throws -> ToolResult {
        if arguments["take"] != nil { try open(folder(arguments)) } else { review.reload(root: stand.shotsFolder) }
        guard let shot = review.shot else { throw AgentError("There is no take to open") }
        if let camID = arguments["camera"]?.string {
            guard review.cameras.contains(where: { $0.id == camID }) else { throw AgentError("The take has no \(camID)") }
            review.activeCamID = camID
        }
        stand.screen = .review
        if let value = arguments["only_active"]?.bool { review.showsOnlyActive = value }
        if let speed = arguments["speed"]?.string { review.rate = 1 / (Float(speed.split(separator: "/").last ?? "1") ?? 1) }
        if let ms = arguments["time_ms"]?.double {
            review.pause()
            review.show(Int64(ms * 1_000_000))
        }
        if let count = arguments["step_frames"]?.int { review.step(count) }
        if let plays = arguments["play"]?.bool { plays ? review.play() : review.pause() }
        try throwReviewError()
        return json(.compact([
            "take": .string(shot.name), "time_ms": .number(Double(review.time) / 1_000_000), "playing": .bool(review.isPlaying),
            "active_camera": review.activeCamID.map { .string($0) },
            "frames": .object(Dictionary(uniqueKeysWithValues: review.cameras.map { ($0.id, .int(review.frameNumber($0))) }))
        ]))
    }

    /// The frame that belongs to a time of the take, with the offset of the camera.
    private func frame(_ camera: ReviewModel.Camera, _ arguments: JSONValue) -> Int {
        let time = arguments["time_ms"]?.double.map { Int64($0 * 1_000_000) } ?? 0
        return camera.track.frameIndex(at: time, alignment: review.overlay(camera.id).alignment)
    }

    private func viewFrame(_ arguments: JSONValue) async throws -> ToolResult {
        let camera = try camera(arguments)
        let index = arguments["frame"]?.int.map { $0 - 1 } ?? frame(camera, arguments)
        guard camera.track.timesNs.indices.contains(index) else { throw AgentError("\(camera.id) has \(camera.track.timesNs.count) frames") }
        let overlay = arguments["drawings"]?.bool == false ? CameraOverlay() : review.overlay(camera.id)
        let raw = try await ShotExporter.frame(of: camera.movie, atNs: camera.track.fileTimeNs(ofFrame: index))
        let image = try OverlayRenderer.image(overlay, size: CGSize(width: raw.width, height: raw.height), background: raw)
        return try Self.picture(image, ["camera": .string(camera.id), "frame": .int(index + 1),
                                        "own_time_ms": .number(Double(camera.track.timesNs[index]) / 1_000_000)])
    }

    private func inPicture(_ points: [PixelPoint], _ camera: ReviewModel.Camera) throws {
        guard points.allSatisfy({ (0...camera.size.width).contains($0.x) && (0...camera.size.height).contains($0.y) }) else {
            throw AgentError("A point is outside of the picture, which is \(camera.info.width)×\(camera.info.height)")
        }
    }

    private func addDrawing(_ arguments: JSONValue) throws -> ToolResult {
        let camera = try camera(arguments), points = Self.points(arguments)
        guard let kind = arguments["kind"]?.string.flatMap(OverlayItem.Kind.init) else { throw AgentError("Unknown kind") }
        guard points.count == kind.pointCount else { throw AgentError("\(kind.rawValue) needs \(kind.pointCount) point(s)") }
        try inPicture(points, camera)
        let item = OverlayItem(kind: kind, points: points)
        review.edit(camera.id) { $0.items.append(item) }
        try throwReviewError()
        return json(Self.json(item, review.overlay(camera.id).calibration))
    }

    private func changeDrawing(_ name: String, _ arguments: JSONValue) throws -> ToolResult {
        try open(folder(arguments))
        guard let id = arguments["id"]?.string.flatMap(UUID.init(uuidString:)),
              let camera = review.cameras.first(where: { review.overlay($0.id).items.contains { $0.id == id } }),
              var item = review.overlay(camera.id).items.first(where: { $0.id == id }) else { throw AgentError("The take has no such drawing") }
        if name == "delete_drawing" {
            review.edit(camera.id) { $0.items.removeAll { $0.id == id } }
            if review.selectedItem == id { review.selectedItem = nil }
            try throwReviewError()
            return ToolResult(text: "Deleted")
        }
        item.points = Self.points(arguments)
        guard item.points.count == item.kind.pointCount else { throw AgentError("\(item.kind.rawValue) needs \(item.kind.pointCount) point(s)") }
        try inPicture(item.points, camera)
        review.edit(camera.id) { overlay in
            if let index = overlay.items.firstIndex(where: { $0.id == id }) { overlay.items[index] = item }
        }
        try throwReviewError()
        return json(Self.json(item, review.overlay(camera.id).calibration))
    }

    private func export(_ arguments: JSONValue) async throws -> ToolResult {
        let path = NSString(string: arguments["path"]?.string ?? "").expandingTildeInPath, url = URL(filePath: path)
        guard path.hasPrefix("/") else { throw AgentError("“path” must be absolute") }
        guard !FileManager.default.fileExists(atPath: path) else { throw AgentError("\(path) exists already; choose another name") }
        let what = arguments["what"]?.string
        // Finished first: a failed export must not leave half a file. The suffix tells the video exporter the format.
        let draft = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).\(url.pathExtension)")
        defer { try? FileManager.default.removeItem(at: draft) }
        if what == "measurements" {
            try open(folder(arguments))
            try Data(review.overlays.csv().utf8).write(to: draft)
        } else {
            guard arguments["camera"] != nil else { throw AgentError("“camera” is needed for a \(what ?? "")") }
            let camera = try camera(arguments), overlay = review.overlay(camera.id)
            if what == "frame" {
                let position = camera.track.fileTimeNs(ofFrame: frame(camera, arguments))
                try await ShotExporter.exportStill(movie: camera.movie, atNs: position, overlay: overlay, to: draft)
            } else {
                try await ShotExporter.exportVideo(movie: camera.movie, overlay: overlay, to: draft)
            }
        }
        // Fails when somebody else has made the file meanwhile.
        try FileManager.default.moveItem(at: draft, to: url)
        return ToolResult(text: "Written: \(path)")
    }

    // MARK: Formats

    private func json(_ value: JSONValue) -> ToolResult { ToolResult(text: value.text) }

    private static func points(_ arguments: JSONValue) -> [PixelPoint] {
        arguments["points"]?.array?.compactMap { point in
            guard let x = point["x"]?.double, let y = point["y"]?.double else { return nil }
            return PixelPoint(x: x, y: y)
        } ?? []
    }

    private static func json(_ points: [PixelPoint]) -> JSONValue { .array(points.map { ["x": .number($0.x), "y": .number($0.y)] }) }

    private static func json(_ item: OverlayItem, _ calibration: Calibration?) -> JSONValue {
        ["id": .string(item.id.uuidString), "kind": .string(item.kind.rawValue), "points": json(item.points),
         "measurements": .array(item.measurements(calibration: calibration).map { ["value": .number($0.value), "unit": .string($0.unit)] })]
    }

    /// At most 1280 pixels long: enough to see, and it does not flood the agent.
    private static func picture(_ image: CGImage, _ details: [String: JSONValue]) throws -> ToolResult {
        let scale = min(1, 1280 / Double(max(image.width, image.height)))
        let data = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw AgentError("The picture could not be made") }
        CGImageDestinationAddImage(file, image, [kCGImageDestinationLossyCompressionQuality: 0.8, kCGImageDestinationImageMaxPixelSize: 1280] as CFDictionary)
        guard CGImageDestinationFinalize(file) else { throw AgentError("The picture could not be made") }
        var details = details
        details["width"] = .int(image.width)
        details["height"] = .int(image.height)
        details["scale_of_this_picture"] = .number(scale)
        return ToolResult(text: JSONValue.object(details).text, jpeg: data as Data)
    }
}
