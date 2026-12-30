import AVFoundation
import FormGridCore
import FormGridMedia
import SwiftUI

/// The athlete's screen: delayed pictures of all cameras side by side.
struct MonitorView: View {
    let model: StandModel
    var hasControls = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if model.shownCamIDs.isEmpty {
                ContentUnavailableView("No Active Cameras", systemImage: "video.slash",
                                       description: Text("Check the phones in Setup, or add one there."))
            }
            TileLayout {
                ForEach(model.shownCamIDs, id: \.self) { camID in
                    DelayedLayerView(player: model.player, camID: camID)
                        .overlay { GuideLines(grid: model.guides, picture: pictureSize(camID)) }
                        .overlay(alignment: .bottomLeading) { badge(camID) }
                        .overlay(alignment: .bottomTrailing) {
                            if hasControls { ZoomButton(model: model, camID: camID).padding(10) }
                        }
                        .pictureAspect(pictureSize(camID))
                }
            }
            VStack {
                Text(stateText)
                    .font(.title2.bold().monospacedDigit())
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: .capsule)
                Spacer()
                if let recording = model.recording {
                    RecordingTime(recording: recording).font(.title2.bold())
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.red.opacity(0.8), in: .capsule)
                } else if model.pendingShots > 0 {
                    Label("Saving take", systemImage: "record.circle").font(.title2.bold())
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.red.opacity(0.8), in: .capsule)
                }
            }
            .padding()
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func pictureSize(_ camID: String) -> CGSize {
        let camera = model.cameras.first { $0.camID == camID }
        return CGSize(width: camera?.width ?? 0, height: camera?.height ?? 0)
    }

    private var stateText: String {
        switch model.mode {
        case .live where model.isAdjusting: "Almost live while zooming"
        case .live: "− \(model.delaySeconds.formatted(.number.precision(.fractionLength(1)))) s"
        case .paused: "Pause"
        case .replay: "Replay"
        }
    }

    private func badge(_ camID: String) -> some View {
        let camera = model.cameras.first { $0.camID == camID }
        let isOnline = camera?.isOnline == true && camera?.fps != 0
        let title = model.title(camID)
        return Text(isOnline ? title : camera?.isOnline == true ? "\(title) · no video" : "\(title) · offline")
            .lineLimit(1).minimumScaleFactor(0.6)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(isOnline ? .black.opacity(0.6) : .red.opacity(0.85), in: .capsule)
            .padding(10)
    }
}

/// Lines are drawn over the picture itself, not over the black bars around it.
private struct GuideLines: View {
    let grid: GuideGrid
    let picture: CGSize

    var body: some View {
        Canvas { context, size in
            guard grid != .off, picture.width > 0, picture.height > 0 else { return }
            let area = AVMakeRect(aspectRatio: picture, insideRect: CGRect(origin: .zero, size: size))
            let lines = grid.lines(in: area.size)
            var middle = Path(), rest = Path()
            func add(_ from: CGPoint, _ to: CGPoint, isMiddle: Bool) {
                let line = Path { $0.move(to: from); $0.addLine(to: to) }
                if isMiddle { middle.addPath(line) } else { rest.addPath(line) }
            }
            for (index, x) in lines.vertical.enumerated() {
                add(CGPoint(x: area.minX + x, y: area.minY), CGPoint(x: area.minX + x, y: area.maxY),
                    isMiddle: index == lines.vertical.count / 2)
            }
            for (index, y) in lines.horizontal.enumerated() {
                add(CGPoint(x: area.minX, y: area.minY + y), CGPoint(x: area.maxX, y: area.minY + y),
                    isMiddle: index == lines.horizontal.count / 2)
            }
            // The dark edge keeps the lines visible on a bright background.
            context.stroke(rest, with: .color(.black.opacity(0.35)), lineWidth: 2)
            context.stroke(middle, with: .color(.black.opacity(0.35)), lineWidth: 2.5)
            context.stroke(rest, with: .color(.white.opacity(0.55)), lineWidth: 0.5)
            context.stroke(middle, with: .color(.yellow.opacity(0.85)), lineWidth: 1)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct DelayedLayerView: NSViewRepresentable {
    let player: DelayedPlayer
    let camID: String

    final class LayerView: NSView {
        let display = AVSampleBufferDisplayLayer()
        var player: DelayedPlayer?

        override init(frame: NSRect) {
            super.init(frame: frame)
            display.videoGravity = .resizeAspect
            layer = display
            wantsLayer = true
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
    }

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.player = player
        player.attach(view.display, camID: camID)
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {}

    static func dismantleNSView(_ view: LayerView, coordinator: ()) { view.player?.detach(view.display) }
}
