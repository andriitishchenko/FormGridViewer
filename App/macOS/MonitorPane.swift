import AppKit
import FormGridCore
import SwiftUI

/// The delayed picture with its controls, inside the operator's window.
struct MonitorPane: View {
    @Bindable var model: StandModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            MonitorView(model: model, hasControls: true)
            VStack(spacing: 10) {
                HStack {
                    Button(model.isPaused ? "Resume" : "Pause", systemImage: model.isPaused ? "play.fill" : "pause.fill",
                           action: model.togglePause)
                    Button("Replay Last 6 s", systemImage: "gobackward", action: model.restart)
                    Button("Back to Delay", systemImage: "forward.end.fill", action: model.goLive)
                        .disabled(model.mode == .live)
                    Spacer(minLength: 20)
                    Text("Delay")
                    Slider(value: $model.delaySeconds, in: 0...15, step: 0.5) { Text("Delay") }
                        .labelsHidden().frame(maxWidth: 320)
                    Text("\(model.delaySeconds, format: .number.precision(.fractionLength(1))) s")
                        .monospacedDigit().frame(width: 50, alignment: .trailing)
                }
                HStack(spacing: 20) {
                    Picker("Cameras", selection: $model.focus) {
                        Text("All").tag(String?.none)
                        ForEach(model.activeCamIDs, id: \.self) { Text(model.title($0)).tag(String?.some($0)) }
                        // The choice stays and works again when this camera is back.
                        if let focus = model.focus, !model.activeCamIDs.contains(focus) {
                            Text("\(model.title(focus)) (offline)").tag(String?.some(focus))
                        }
                    }
                    .fixedSize()
                    Picker("Grid lines", selection: $model.guides) {
                        ForEach(GuideGrid.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    .pickerStyle(.segmented).fixedSize()
                    if model.delaySeconds < 1 {
                        Text("Below 1 s, Wi-Fi pauses can cause stutter.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open on Second Screen", systemImage: "rectangle.on.rectangle", action: { Self.openMonitor(openWindow) })
                        .help("Opens the picture without controls: full screen on a second display, or as a window")
                }
            }
            .padding(12)
            .background(.bar)
        }
    }

    static func openMonitor(_ openWindow: OpenWindowAction) {
        let current = NSApp.keyWindow?.screen
        openWindow(id: WindowID.monitor.rawValue)
        DispatchQueue.main.async {
            guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == WindowID.monitor.rawValue }),
                  !window.styleMask.contains(.fullScreen),
                  let other = NSScreen.screens.first(where: { $0 != current }), current != nil else { return }
            window.setFrame(other.visibleFrame, display: true)
            window.toggleFullScreen(nil)
        }
    }
}
