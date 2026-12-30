import FormGridCore
import FormGridMedia
import SwiftUI

/// Something that the operator should know about a camera.
struct CameraIssue: Identifiable {
    let title: String
    let icon: String
    let help: String
    /// Without this camera's picture nothing can be recorded from it.
    var isSevere = false
    var id: String { title }

    static func all(of camera: CameraChannel.Snapshot, shouldLock: Bool) -> [CameraIssue] {
        guard camera.isOnline else {
            return [CameraIssue(title: "Offline", icon: "wifi.slash", help: "Open the FormGrid app or the camera page on this phone. It connects by itself.", isSevere: true)]
        }
        var issues: [CameraIssue] = []
        if camera.fps == 0 {
            issues.append(CameraIssue(title: "No video", icon: "video.slash", help: "The phone is connected but sends no picture. A call or another app may be using its camera.", isSevere: true))
        }
        if let battery = camera.status.battery, battery <= 0.3, camera.status.isCharging == false {
            issues.append(CameraIssue(title: "Battery \(battery.formatted(.percent.precision(.fractionLength(0))))", icon: "battery.25percent", help: "This phone is not charging."))
        }
        if camera.status.thermalState >= 2 {
            issues.append(CameraIssue(title: "Hot", icon: "thermometer.high", help: "Shade or cool this phone. The Mac reduces its picture meanwhile."))
        }
        switch camera.limit {
        case .network: issues.append(CameraIssue(title: "Slow network", icon: "wifi.exclamationmark", help: "The Mac has reduced this camera's picture and tries more again when the network is calm."))
        case .overload: issues.append(CameraIssue(title: "Phone is busy", icon: "arrow.down.circle", help: "This phone could not keep up, so the Mac has reduced its picture."))
        case .heat where camera.status.thermalState < 2: issues.append(CameraIssue(title: "Reduced to cool down", icon: "arrow.down.circle", help: "This phone was hot, so the Mac has reduced its picture."))
        // The best this camera can do is no trouble.
        case .heat, .camera, nil: break
        }
        if shouldLock, !camera.status.isLocked {
            issues.append(CameraIssue(title: "Not locked", icon: "lock.open", help: "This camera has not locked its exposure. Many browsers cannot do that."))
        }
        return issues
    }
}

/// One camera in the setup: its name, whether it is ready, and everything else behind the info button.
struct CameraRow: View {
    let model: StandModel
    let camID: String
    @State private var showsDetails = false

    var body: some View {
        if let camera = model.cameras.first(where: { $0.camID == camID }) {
            let issues = CameraIssue.all(of: camera, shouldLock: model.locksCameras)
            HStack(spacing: 10) {
                Circle().fill(color(camera, issues))
                    .frame(width: 10, height: 10).accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(model.title(camID))
                    if let device = model.deviceName(camID) { Text(device).font(.callout).foregroundStyle(.secondary) }
                }
                Spacer()
                if issues.isEmpty { Text("Ready").foregroundStyle(.secondary) }
                ForEach(issues) { issue in
                    Label(issue.title, systemImage: issue.icon)
                        .foregroundStyle(!camera.isOnline ? Color.secondary : issue.isSevere ? Color.red : .orange)
                        .help(issue.help)
                }
                if camera.isOnline, camera.status.isLocked {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary).help("Exposure is locked")
                        .accessibilityLabel("Exposure is locked")
                }
                Button("Name and Details", systemImage: "info.circle") { showsDetails = true }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Name and details")
                    .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
                        CameraDetails(model: model, camera: camera, issues: issues) { showsDetails = false }
                    }
            }
        }
    }

    private func color(_ camera: CameraChannel.Snapshot, _ issues: [CameraIssue]) -> Color {
        if !camera.isOnline { return .secondary.opacity(0.5) }
        if issues.contains(where: \.isSevere) { return .red }
        return issues.isEmpty ? .green : .orange
    }
}

private struct CameraDetails: View {
    let model: StandModel
    let camera: CameraChannel.Snapshot
    let issues: [CameraIssue]
    let close: () -> Void
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Name", text: $name, prompt: Text(CameraName.title(camID: camera.camID, name: nil)))
                .textFieldStyle(.roundedBorder)
                .onSubmit(close)
                .onAppear { name = model.name(camera.camID) ?? "" }
                .onChange(of: name) { model.rename(camera.camID, to: name) }
            ForEach(issues) { issue in
                Label {
                    VStack(alignment: .leading) {
                        Text(issue.title).bold()
                        Text(issue.help).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    Image(systemName: issue.icon)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                row("File name", "\(camera.camID).mov")
                if camera.isOnline {
                    row("Picture", "\(camera.width)×\(camera.height), \(camera.fps) fps" + (camera.limit == .camera ? " (camera limit)" : ""))
                    if let target = camera.target { row("Speed", "up to \(number(Double(target.bitrate) / 1_000_000)) Mbit/s") }
                    if let zoom = camera.status.zoom { row("Zoom", "\(number(zoom.factor))×") }
                    row("Lost frames", "\(camera.dropped + camera.status.captureDropped)")
                    row("Jitter", "\(number(camera.jitterMs)) ms")
                    if let battery = camera.status.battery {
                        row("Battery", battery.formatted(.percent.precision(.fractionLength(0))) + (camera.status.isCharging == true ? ", charging" : ""))
                    }
                }
                row("Buffer", "\(camera.bufferMs / 1000) s")
                row("Offset between cameras", "\(number(model.skewMs)) ms")
            }
            .monospacedDigit()
            if !camera.isOnline {
                Button("Remove Camera", role: .destructive) {
                    close()
                    model.forget(camera.camID)
                }
                .disabled(model.isBusy)
                .help("Takes that are already saved keep its video. The phone can be added again.")
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(1))) }
}
