import FormGridCore
import FormGridMedia
import SwiftUI

/// Preparation for a training: are all cameras ready? Everything that is needed once is behind `Add Camera`, everything
/// that rarely changes is in the settings.
///
/// The grouped form leaks a little memory on every update of its body (seen on macOS 27), so values that change
/// all the time are read only inside the small views below, never here.
struct SetupView: View {
    @Bindable var model: StandModel
    @State private var isAdding = false

    var body: some View {
        Form {
            Section { ReadyStatus(model: model) }
            Section {
                if model.knownCamIDs.isEmpty {
                    ContentUnavailableView {
                        Label("No Cameras Yet", systemImage: "iphone.gen3")
                    } description: {
                        Text("A phone becomes a camera with the FormGrid app or in its browser.")
                    } actions: {
                        Button("Add Camera…") { isAdding = true }.buttonStyle(.borderedProminent)
                    }
                } else {
                    ForEach(model.knownCamIDs, id: \.self) { CameraRow(model: model, camID: $0) }
                    Toggle("Lock exposure, focus and white balance", isOn: $model.locksCameras)
                }
            } header: {
                HStack {
                    Text("Cameras")
                    Spacer()
                    if !model.knownCamIDs.isEmpty {
                        Button("Add Camera…", systemImage: "plus") { isAdding = true }
                    }
                }
            }
            Section("Take") {
                LabeledContent {
                    SettingsLink { Text("Settings…") }
                } label: {
                    Text(takeSummary)
                    Text("Space, Return or Page Down does the same as the button, for all cameras.")
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $isAdding) { AddCameraView(model: model) }
    }

    private var takeSummary: String {
        switch model.takeMode {
        case .startStop: "The button starts and stops a take, up to \(model.longestSeconds.formatted()) s"
        case .around: "The button saves \(model.preSeconds.formatted()) s before and \(model.postSeconds.formatted()) s after an action"
        }
    }
}

/// The answer to "can we start?" in one line.
private struct ReadyStatus: View {
    let model: StandModel

    var body: some View {
        let known = model.cameras.filter { model.knownCamIDs.contains($0.camID) }
        let ready = known.count { $0.isOnline && $0.fps > 0 }
        HStack(spacing: 14) {
            Image(systemName: ready > 0 && ready == known.count ? "checkmark.circle.fill" : "circle.dashed")
                .font(.largeTitle)
                .foregroundStyle(ready > 0 && ready == known.count ? .green : ready > 0 ? .orange : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(known.isEmpty ? "Add a camera to begin" : "\(ready) of \(known.count) \(known.count == 1 ? "camera" : "cameras") ready")
                    .font(.title2.bold())
                if let free = model.freeBytes, model.scarceBytes == nil {
                    Text("\(free.formatted(.byteCount(style: .file))) free for takes").foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Open Live View", systemImage: "play.rectangle") { model.screen = .monitor }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(ready == 0)
        }
        .padding(.vertical, 4)
        if let free = model.scarceBytes {
            Label("Only \(free.formatted(.byteCount(style: .file))) free on this Mac. A minute from five cameras takes up to 450 MB.",
                  systemImage: "externaldrive.badge.exclamationmark")
                .foregroundStyle(.orange)
        }
        if let error = model.networkError {
            Label(error, systemImage: "wifi.slash").foregroundStyle(.red)
        }
    }
}
