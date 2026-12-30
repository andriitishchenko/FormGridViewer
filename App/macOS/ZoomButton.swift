import FormGridCore
import SwiftUI

/// Shows how close a camera films and lets the operator change it.
struct ZoomButton: View {
    let model: StandModel
    let camID: String
    @State private var isOpen = false

    var body: some View {
        if let camera = model.cameras.first(where: { $0.camID == camID }), camera.isOnline, let range = camera.status.zoom?.range {
            Button { isOpen = true } label: {
                Label(Self.text(model.zoom(camID)), systemImage: "plus.magnifyingglass").monospacedDigit()
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: .capsule)
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy)
            .help(model.isBusy ? "The zoom stays as it is during a take" : "Zoom of \(model.title(camID))")
            .accessibilityLabel("Zoom of \(model.title(camID))")
            .popover(isPresented: $isOpen, arrowEdge: .top) {
                ZoomControl(model: model, camID: camID, range: range)
            }
        }
    }

    static func text(_ factor: Double) -> String { "\(factor.formatted(.number.precision(.fractionLength(1))))×" }
}

private struct ZoomControl: View {
    let model: StandModel
    let camID: String
    let range: ClosedRange<Double>

    var body: some View {
        let factor = Binding { min(max(model.zoom(camID), range.lowerBound), range.upperBound) }
            set: { model.setZoom(($0 * 10).rounded() / 10, camID) }
        // Twice as close is the same distance everywhere on the slider.
        let step = Binding { log2(factor.wrappedValue) } set: { factor.wrappedValue = exp2($0) }
        HStack {
            Slider(value: step, in: log2(range.lowerBound)...log2(range.upperBound)) { Text("Zoom") } minimumValueLabel: {
                Image(systemName: "minus.magnifyingglass")
            } maximumValueLabel: {
                Image(systemName: "plus.magnifyingglass")
            }
            .labelsHidden().frame(width: 260)
            Text(ZoomButton.text(factor.wrappedValue)).monospacedDigit().frame(width: 46, alignment: .trailing)
            Button("Reset") { factor.wrappedValue = 1 }.disabled(factor.wrappedValue == 1)
        }
        .padding(14)
        .disabled(model.isBusy)
        .onAppear { model.isAdjusting = true }
        .onDisappear { model.isAdjusting = false }
    }
}
