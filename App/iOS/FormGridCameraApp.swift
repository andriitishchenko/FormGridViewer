import AVFoundation
import SwiftUI

@main
struct FormGridCameraApp: App {
    @State private var model = CameraModel()

    var body: some Scene {
        WindowGroup {
            CameraView(model: model).task { await model.run() }
        }
    }
}

struct CameraView: View {
    @Bindable var model: CameraModel
    @Environment(\.scenePhase) private var phase
    @State private var isDark = false
    @State private var touches = 0
    /// Brightness to return to.
    @State private var brightness: CGFloat?

    /// Nobody looks at a phone that works. The system stops the camera when the screen is really off, so black is all there is.
    private struct Rest: Equatable { var isAllowed: Bool; var touches: Int }
    private var rest: Rest { Rest(isAllowed: model.isConnected && model.error == nil && phase == .active, touches: touches) }

    var body: some View {
        // Not a group: that would give each of the two screens its own timer, and the dark one would end itself.
        ZStack {
            if isDark {
                Color.black.ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture { touches += 1 }
                    .accessibilityLabel("Screen is dimmed")
                    .accessibilityHint("Tap to show the status")
                    .accessibilityAddTraits(.isButton)
            } else {
                content
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(isDark)
        .persistentSystemOverlays(isDark ? .hidden : .automatic)
        .task(id: rest) {
            setDark(false)
            guard rest.isAllowed, (try? await Task.sleep(for: .seconds(10))) != nil else { return }
            setDark(true)
        }
    }

    private func setDark(_ dark: Bool) {
        isDark = dark
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        if dark {
            if brightness == nil { brightness = screen?.brightness }
            screen?.brightness = 0
        } else if let brightness {
            // Also on the way to another app, which must not stay dark.
            screen?.brightness = brightness
            self.brightness = nil
        }
    }

    private var content: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // Only for aiming at the QR code. Afterwards nobody looks at the phone, and drawing would heat it.
            if model.isScanning, !model.isConnected { CameraPreview(session: model.controller.session).ignoresSafeArea() }
            VStack(spacing: 12) {
                statusBar
                Spacer()
                if let error = model.error { Text(error).padding().background(.red, in: .rect(cornerRadius: 12)) }
                if !model.isConnected { pairing }
            }
            .padding()
        }
    }

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(stateText, systemImage: stateIcon).font(.headline)
            VStack(spacing: 4) {
                LabeledContent("Picture", value: model.stream.width == 0 ? "–" : "\(model.stream.width)×\(model.stream.height)")
                LabeledContent("Rate", value: "\(Int(model.status.captureFPS)) fps · \(model.status.captureDropped) dropped")
                LabeledContent("Speed", value: "\((Double(model.stream.bytes) * 8 / 1_000_000).formatted(.number.precision(.fractionLength(1)))) Mbit/s")
                LabeledContent("Codec", value: model.stream.codec.map { $0 == .hevc ? "HEVC" : "H.264" } ?? "–")
                LabeledContent("Exposure", value: model.status.isLocked ? "Locked" : "Automatic")
                if let zoom = model.status.zoom {
                    LabeledContent("Zoom", value: "\(zoom.factor.formatted(.number.precision(.fractionLength(1))))×")
                }
            }
            .font(.subheadline.monospacedDigit())
            if model.status.thermalState >= 2 {
                Label("iPhone is hot, frame rate reduced", systemImage: "thermometer.high").foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black.opacity(0.6), in: .rect(cornerRadius: 12))
    }

    private var pairing: some View {
        VStack(spacing: 12) {
            if model.isScanning {
                Label("Point the camera at the QR code on your Mac", systemImage: "qrcode.viewfinder").font(.headline)
            } else {
                Button("Scan QR Code", systemImage: "qrcode.viewfinder") { model.setScanning(true) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            Text("Or type the code").foregroundStyle(.secondary)
            TextField("ABCD-2345", text: $model.codeText)
                .font(.title2.monospaced())
                .multilineTextAlignment(.center)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .onSubmit(model.connect)
            Button("Connect", action: model.connect).buttonStyle(.bordered).disabled(model.code == nil)
        }
        .padding()
        .background(.black.opacity(0.75), in: .rect(cornerRadius: 16))
    }

    private var stateText: String {
        switch model.state {
        case .idle: "Not connected"
        case .searching: "Looking for a Mac on this network…"
        case .connecting(let name): "Connecting to \(name)… If it takes long, check the code"
        case .connected(let name): "Connected to \(name)"
        case .rejected(let reason): reason
        }
    }

    private var stateIcon: String {
        if case .connected = model.state { "checkmark.circle.fill" } else { "wifi.exclamationmark" }
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            let angle: CGFloat = switch window?.windowScene?.interfaceOrientation {
            case .landscapeRight: 0
            case .landscapeLeft: 180
            case .portraitUpsideDown: 270
            default: 90
            }
            if let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.preview.session = session
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) { view.setNeedsLayout() }
}
