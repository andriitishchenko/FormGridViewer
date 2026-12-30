import AVFoundation
import FormGridCore
import FormGridMedia
import SwiftUI

struct ReviewView: View {
    @Bindable var model: ReviewModel
    let root: URL
    let lastShot: ShotFolder?
    @State private var selection: Set<ShotFolder> = []
    /// Takes waiting for the answer to "Move to the Trash?".
    @State private var condemned: Set<ShotFolder> = []
    @AppStorage("showsTakes", store: AppHome.defaults) private var showsTakes = true

    var body: some View {
        HSplitView {
            if showsTakes { takes }
            if model.cameras.isEmpty {
                ContentUnavailableView("Select a Take", systemImage: "film.stack")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    tools.padding(10)
                    TileLayout(fillsWhenAlone: true) {
                        ForEach(model.shownCameras) { ReviewTile(model: model, camera: $0).pictureAspect($0.size) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black)
                    transport.padding(12)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(showsTakes ? "Hide Takes" : "Show Takes", systemImage: "sidebar.left") { showsTakes.toggle() }
                    .keyboardShortcut("s", modifiers: [.command, .control])
                    .help(showsTakes ? "Hide the list of takes (⌃⌘S)" : "Show the list of takes (⌃⌘S)")
            }
        }
        .onAppear {
            model.isOnScreen = true
            model.reload(root: root)
            model.watchKeys()
            // The window gives the text cursor to the length field, which would swallow Space and arrows.
            DispatchQueue.main.async(execute: model.releaseTextField)
        }
        .onDisappear {
            model.isOnScreen = false
            model.pause()
        }
        .onChange(of: selection) {
            if selection.count == 1 { model.open(selection.first) }
        }
        .onChange(of: model.shot, initial: true) { selection = model.shot.map { [$0] } ?? [] }
        .confirmationDialog(condemned.count == 1 ? "Move \(condemned.first?.name ?? "") to the Trash?"
                                : "Move \(condemned.count == model.shots.count ? "all " : "")\(condemned.count) takes to the Trash?",
                            isPresented: Binding(get: { !condemned.isEmpty }, set: { if !$0 { condemned = [] } })) {
            Button("Move to Trash", role: .destructive) { model.trash(condemned, root: root) }
        } message: {
            Text("Video from all cameras and the drawings of a take are removed together.")
        }
        // The list keeps selected takes that are gone.
        .onChange(of: model.shots) { selection.formIntersection(model.shots) }
        .onChange(of: lastShot) { model.reload(root: root) }
        .alert("Error", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("Close") {}
        } message: {
            Text(model.error ?? "")
        }
    }

    private var takes: some View {
        List(model.shots, id: \.self, selection: $selection) { shot in
            HStack {
                Text(shot.name).monospacedDigit()
                Spacer(minLength: 4)
                Button("Move \(shot.name) to Trash…", systemImage: "trash") { condemned = [shot] }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Move this take to the Trash")
            }
        }
        // The menu key for the selected takes, without a button of its own.
        .background {
            Button("Move Selected Takes to Trash…") { condemned = selection }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(selection.isEmpty)
                .hidden()
        }
        .contextMenu(forSelectionType: ShotFolder.self) { shots in
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(shots.map(\.url)) }
                .disabled(shots.isEmpty)
            Button("Move to Trash…") { condemned = shots }.disabled(shots.isEmpty)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button("Move All to Trash…", systemImage: "trash") { condemned = Set(model.shots) }
                .disabled(model.shots.isEmpty)
                .frame(maxWidth: .infinity)
                .padding(10)
                .background(.bar)
        }
        .frame(minWidth: 215, idealWidth: 230, maxWidth: 320)
        .overlay {
            if model.shots.isEmpty {
                ContentUnavailableView("No Takes", systemImage: "film", description: Text("Press Start Take while a camera is connected."))
            }
        }
    }

    private var transport: some View {
        VStack(spacing: 10) {
            HStack {
                Button("Previous Frame", systemImage: "backward.frame.fill") { model.step(-1) }
                Button(model.isPlaying ? "Pause" : "Play", systemImage: model.isPlaying ? "pause.fill" : "play.fill",
                       action: model.togglePlay)
                Button("Next Frame", systemImage: "forward.frame.fill") { model.step(1) }
                Slider(value: Binding(get: { Double(model.time) }, set: { model.pause(); model.show(Int64($0)) }),
                       in: Double(model.range.lowerBound)...Double(max(model.range.upperBound, model.range.lowerBound + 1)))
                    .accessibilityLabel("Take time")
                Text("\(Double(model.time) / 1_000_000_000, format: .number.precision(.fractionLength(3)).sign(strategy: .always())) s")
                    .monospacedDigit().frame(width: 80, alignment: .trailing)
                Picker("Speed", selection: $model.rate) {
                    Text("1×").tag(Float(1))
                    Text("½×").tag(Float(0.5))
                    Text("¼×").tag(Float(0.25))
                    Text("⅛×").tag(Float(0.125))
                    Text("1/16×").tag(Float(0.0625))
                }
                .labelsHidden().fixedSize()
            }
            .labelStyle(.iconOnly)
            if let active = model.active {
                let alignment = model.overlay(active.id).alignment
                HStack(spacing: 20) {
                    Text("Offset \(active.title)").bold()
                    Stepper(value: Binding(get: { alignment.frameOffset }, set: {
                        model.setAlignment(CameraAlignment(frameOffset: $0, msOffset: alignment.msOffset))
                    })) {
                        Text("\(alignment.frameOffset, format: .number.sign(strategy: .always(includingZero: false))) fr")
                            .monospacedDigit()
                    }
                    Stepper(value: Binding(get: { alignment.msOffset }, set: {
                        model.setAlignment(CameraAlignment(frameOffset: alignment.frameOffset, msOffset: $0))
                    }), step: 1) {
                        Text("\(alignment.msOffset, format: .number.sign(strategy: .always(includingZero: false))) ms")
                            .monospacedDigit()
                    }
                    Spacer()
                    LabeledContent("Reference length, cm") {
                        TextField("cm", value: Binding(get: {
                            model.overlay(active.id).calibration?.lengthCm ?? model.calibrationLengthCm
                        }, set: model.setCalibrationLength), format: .number)
                            .labelsHidden().frame(width: 70)
                    }
                }
            }
            Text(hint).font(.callout)
            Text("Angles and lengths are only correct in the calibration plane, with the camera perpendicular to it.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var tools: some View {
        HStack(spacing: 12) {
            // Names leave when the window is too narrow for them; the icons stay.
            ViewThatFits(in: .horizontal) {
                toolButtons.labelStyle(.titleAndIcon)
                toolButtons.labelStyle(.iconOnly)
            }
            .layoutPriority(1)
            Button("Delete", systemImage: "trash", action: model.deleteSelected)
                .labelStyle(.iconOnly).help("Delete the selected line, angle or marker")
                .disabled(model.selectedItem == nil)
            Spacer(minLength: 0)
            if model.cameras.count > 1 {
                Toggle("Active Camera Only", isOn: $model.showsOnlyActive).toggleStyle(.checkbox).fixedSize()
            }
            Menu("Export", systemImage: "square.and.arrow.up") {
                Button("Active Camera Frame (PNG)", action: model.exportStill)
                Button("Active Camera Video (MOV)", action: model.exportVideo)
                Button("Measurements (CSV)", action: model.exportCSV)
            }
            .fixedSize()
            .disabled(model.isExporting)
        }
    }

    private var toolButtons: some View {
        HStack(spacing: 4) {
            ForEach(ReviewModel.Tool.all, id: \.self) { tool in
                Toggle(isOn: Binding(get: { model.tool == tool }, set: { _ in model.tool = tool })) {
                    Label(tool.title, systemImage: tool.icon)
                }
                .help(tool.title)
            }
        }
        .toggleStyle(.button)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tool")
    }

    private var hint: String {
        switch model.tool {
        case .select: "← → step one frame, Space plays. Click a line to select it, drag its ends to move it. Pinch to zoom, drag to move around."
        case .calibrate: "Click both ends of an object of known length, then type its length."
        case .item(.angle): "Click the end of one side, the vertex, then the end of the other side."
        case .item(.line): "Click both ends of the line."
        case .item: "Click the picture to place it."
        }
    }
}

private extension ReviewModel.Tool {
    static let all: [Self] = [.select, .calibrate, .item(.line), .item(.angle), .item(.marker), .item(.horizontal), .item(.vertical)]

    var title: String {
        switch self {
        case .select: "Select"
        case .calibrate: "Calibrate"
        case .item(.line): "Line"
        case .item(.angle): "Angle"
        case .item(.marker): "Marker"
        case .item(.horizontal): "Horizontal"
        case .item(.vertical): "Vertical"
        }
    }

    var icon: String {
        switch self {
        case .select: "cursorarrow"
        case .calibrate: "ruler"
        case .item(.line): "line.diagonal"
        case .item(.angle): "angle"
        case .item(.marker): "smallcircle.filled.circle"
        case .item(.horizontal): "arrow.left.and.right"
        case .item(.vertical): "arrow.up.and.down"
        }
    }
}

private struct ReviewTile: View {
    let model: ReviewModel
    let camera: ReviewModel.Camera
    @State private var dragged: ReviewModel.Handle?
    /// How far the picture has followed the pointer, or nil while it does not.
    @State private var panned: CGSize?

    var body: some View {
        GeometryReader { geometry in
            let picture = zoom.rect(picture: camera.size, area: geometry.size)
            let unit = camera.size.width / max(picture.width, 1)
            ZStack {
                PlayerLayerView(player: camera.player)
                    .frame(width: picture.width, height: picture.height)
                    .position(x: picture.midX, y: picture.midY)
                Canvas { context, _ in
                    context.withCGContext { context in
                        context.translateBy(x: picture.minX, y: picture.minY)
                        context.scaleBy(x: 1 / unit, y: 1 / unit)
                        context.clip(to: CGRect(origin: .zero, size: camera.size))
                        var overlay = model.overlay(camera.id)
                        if model.activeCamID == camera.id {
                            overlay.items += model.draft.map { OverlayItem(kind: .marker, points: [$0]) }
                        }
                        OverlayRenderer.draw(overlay, size: camera.size, unit: unit, selected: model.selectedItem, in: context)
                    }
                }
            }
            .clipped()
            .background {
                ScrollCatcher { move in
                    switch move {
                    case .magnify(let factor, let point): magnify(by: factor, at: point, area: geometry.size)
                    case .pan(let distance):
                        // The whole picture has nowhere to go.
                        guard zoom.scale > 1 else { return false }
                        pan(by: distance, area: geometry.size)
                    }
                    return true
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                guard model.tool == .select, let point = pixel(drag.location, picture, unit, clamp: true) else { return }
                if dragged == nil, zoom.scale > 1, panned != nil || hypot(drag.translation.width, drag.translation.height) > 4 {
                    let done = panned ?? .zero
                    pan(by: CGSize(width: drag.translation.width - done.width, height: drag.translation.height - done.height),
                        area: geometry.size)
                    panned = drag.translation
                    return
                }
                if dragged == nil, drag.translation == .zero, let start = pixel(drag.startLocation, picture, unit) {
                    dragged = model.handle(at: start, camID: camera.id, reach: 12 * unit)
                }
                if let dragged, drag.translation != .zero { model.move(dragged, to: point, camID: camera.id) }
            }.onEnded { drag in
                let wasMoved = panned != nil || dragged != nil && drag.translation != .zero
                dragged = nil
                panned = nil
                guard !wasMoved, let point = pixel(drag.location, picture, unit) else { return }
                model.click(point, camera: camera, reach: 12 * unit)
            })
            .overlay(alignment: .topLeading) {
                Text("\(camera.title) · frame \(model.frameNumber(camera))")
                    .monospacedDigit().foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: .capsule)
                    .padding(8)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomTrailing) { zoomButtons(area: geometry.size).padding(8) }
            .border(model.activeCamID == camera.id && model.cameras.count > 1 ? Color.accentColor : .clear, width: 2)
        }
    }

    private var zoom: PictureZoom { model.zooms[camera.id] ?? PictureZoom() }

    private func magnify(by factor: Double, at point: CGPoint, area: CGSize) {
        var zoom = zoom
        zoom.magnify(by: factor, at: point, picture: camera.size, area: area)
        model.zooms[camera.id] = zoom
    }

    private func pan(by distance: CGSize, area: CGSize) {
        var zoom = zoom
        zoom.pan(by: distance, picture: camera.size, area: area)
        model.zooms[camera.id] = zoom
    }

    private func zoomButtons(area: CGSize) -> some View {
        let isActive = model.activeCamID == camera.id
        let middle = CGPoint(x: area.width / 2, y: area.height / 2)
        return HStack(spacing: 8) {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") { magnify(by: 1 / 1.5, at: middle, area: area) }
                .keyboardShortcut(isActive ? KeyboardShortcut("-") : nil)
                .disabled(zoom.scale <= 1)
                .help("Zoom out (⌘−)")
            Button { model.zooms[camera.id] = nil } label: {
                Text("\(zoom.scale.formatted(.number.precision(.fractionLength(1))))×").monospacedDigit()
            }
            .keyboardShortcut(isActive ? KeyboardShortcut("0") : nil)
            .disabled(zoom.scale <= 1)
            .help("Show the whole picture (⌘0)")
            Button("Zoom In", systemImage: "plus.magnifyingglass") { magnify(by: 1.5, at: middle, area: area) }
                .keyboardShortcut(isActive ? KeyboardShortcut("=") : nil)
                .disabled(zoom.scale >= PictureZoom.highest)
                .help("Zoom in (⌘=)")
        }
        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(.black.opacity(0.6), in: .capsule)
    }

    private func pixel(_ location: CGPoint, _ picture: CGRect, _ unit: CGFloat, clamp: Bool = false) -> PixelPoint? {
        guard clamp || picture.contains(location) else { return nil }
        let x = min(max(location.x, picture.minX), picture.maxX)
        let y = min(max(location.y, picture.minY), picture.maxY)
        return PixelPoint(x: (x - picture.minX) * unit, y: (y - picture.minY) * unit)
    }
}

private struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
}
