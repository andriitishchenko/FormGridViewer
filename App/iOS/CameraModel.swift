import FormGridCore
import FormGridMedia
import SwiftUI

@MainActor @Observable
final class CameraModel {
    private(set) var state: CameraLink.State = .idle
    private(set) var status = CameraStatus()
    private(set) var stream = StreamInfo()
    private(set) var error: String?
    private(set) var controller: CameraController!
    private(set) var isScanning = false
    var codeText = UserDefaults.standard.string(forKey: "code") ?? ""
    @ObservationIgnored private var link: CameraLink!

    init() {
        let defaults = UserDefaults.standard
        // The backup of another iPhone brings its ID along, and two phones with one ID would push each other out.
        let phone = UIDevice.current.identifierForVendor?.uuidString, storedPhone = defaults.string(forKey: "vendorID")
        let isCopy = phone != nil && storedPhone != nil && phone != storedPhone
        let deviceID = (isCopy ? nil : defaults.string(forKey: "deviceID")) ?? UUID().uuidString
        defaults.set(deviceID, forKey: "deviceID")
        if let phone { defaults.set(phone, forKey: "vendorID") }
        link = CameraLink(deviceID: deviceID, name: UIDevice.current.name) { [weak self] state in
            Task { @MainActor in self?.changed(to: state) }
        } onCommand: { [weak self] command in
            Task { @MainActor in self?.handle(command) }
        }
        controller = CameraController(link: link) { [weak self] code in
            Task { @MainActor in self?.scanned(code) }
        }
        // A new phone starts by looking for the QR code.
        setScanning(code == nil)
    }

    var isConnected: Bool { if case .connected = state { true } else { false } }
    var code: PairingCode? { PairingCode(codeText) }

    func run() async {
        // A locked phone cannot use the camera.
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        do { try await controller.start() } catch { self.error = error.localizedDescription }
        if code != nil { connect() }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            (status, stream) = await controller.takeReport()
            // Negative when unknown.
            let device = UIDevice.current
            if device.batteryLevel >= 0 {
                status.battery = Double(device.batteryLevel)
                status.isCharging = device.batteryState != .unplugged
            }
            link.send(status)
        }
    }

    func connect() {
        guard let code else { return }
        setScanning(false)
        UserDefaults.standard.set(code.value, forKey: "code")
        link.start(code: code)
    }

    func setScanning(_ scanning: Bool) {
        isScanning = scanning
        controller.setScanning(scanning)
    }

    private func scanned(_ code: PairingCode) {
        guard isScanning else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        codeText = code.formatted
        connect()
    }

    private func changed(to state: CameraLink.State) {
        self.state = state
        if isConnected, isScanning { setScanning(false) }
    }

    private func handle(_ command: CameraCommand) {
        switch command {
        case .sendKeyframe: controller.requestKeyframe()
        case .setLocked(let locked): controller.setLocked(locked)
        case .setStream(let target): controller.setStream(target)
        case .setZoom(let factor): controller.setZoom(factor)
        case .reload, .reject: break
        }
    }
}
