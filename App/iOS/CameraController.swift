@preconcurrency import AVFoundation
import FormGridCore
import FormGridMedia
import UIKit

/// What the encoder has made since the last report.
struct StreamInfo: Equatable, Sendable {
    var width = 0
    var height = 0
    var codec: VideoFormat.Codec?
    var bytes = 0
}

/// Captures video, encodes it and hands frames to the link. Chooses the best format this phone supports.
final class CameraController: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()
    private(set) var device: AVCaptureDevice?
    private let queue = DispatchQueue(label: "formgrid.capture", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private let codeReader = AVCaptureMetadataOutput()
    private var isScanning = false
    private let onCode: @Sendable (PairingCode) -> Void
    private let link: CameraLink
    private var encoder: VideoEncoder?
    /// The best this phone can do, and what the Mac wants.
    private var fps = 60.0
    private var target: StreamTarget?
    private var skippedBusy = 0
    private var index: UInt64 = 0
    private var framesInSecond = 0
    private var captureDropped = 0
    private var isLocked = false
    private var wantsLock = false
    private var startedAt = DispatchTime.now()
    private var stream = StreamInfo()
    @MainActor private var rotation: AVCaptureDevice.RotationCoordinator?
    @MainActor private var rotationChange: NSKeyValueObservation?
    private var pressure: NSKeyValueObservation?
    #if targetEnvironment(simulator)
    private var synthetic: SyntheticCamera?
    #endif

    /// `onCode` runs on an internal queue, once per `setScanning(true)`.
    init(link: CameraLink, onCode: @escaping @Sendable (PairingCode) -> Void) {
        self.link = link
        self.onCode = onCode
        super.init()
    }

    func start() async throws {
        #if targetEnvironment(simulator)
        synthetic = SyntheticCamera(width: 540, height: 960, fps: 30) { [weak self] buffer, pts in
            guard let self else { return }
            nonisolated(unsafe) let buffer = buffer
            // Waiting here keeps frames from piling up, like the real capture output does.
            queue.sync { self.process(buffer, ptsNs: pts) }
        }
        #else
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw CameraError.noAccess }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.configure()
                    self.session.startRunning()
                    self.startedAt = .now()
                    done.resume()
                } catch {
                    done.resume(throwing: error)
                }
            }
        }
        #endif
    }

    private func configure() throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CameraError.noCamera
        }
        self.device = device
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        // Without this the session would override the chosen format.
        session.sessionPreset = .inputPriority
        let input = try AVCaptureDeviceInput(device: device)
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddInput(input), session.canAddOutput(output) else { throw CameraError.noCamera }
        session.addInput(input)
        session.addOutput(output)
        // Without the reader the code can still be typed.
        if session.canAddOutput(codeReader) {
            session.addOutput(codeReader)
            codeReader.setMetadataObjectsDelegate(self, queue: queue)
            applyScanning()
        }

        guard let (format, rate) = Self.bestFormat(of: device) else { throw CameraError.noCamera }
        fps = rate
        try device.lockForConfiguration()
        device.activeFormat = format
        let duration = CMTime(value: 1, timescale: CMTimeScale(rate))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        if format.isVideoHDRSupported {
            device.automaticallyAdjustsVideoHDREnabled = false
            device.isVideoHDREnabled = false
        }
        device.unlockForConfiguration()
        // Stabilization moves the picture, which would spoil calibration.
        output.connection(with: .video)?.preferredVideoStabilizationMode = .off

        pressure = device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
            guard let self else { return }
            queue.async { self.adapt() }
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            queue.async { self.session.startRunning() }
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            self.rotation = coordinator
            self.rotationChange = coordinator.observe(
                \.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]
            ) { [weak self] coordinator, _ in
                self?.setRotation(coordinator.videoRotationAngleForHorizonLevelCapture)
            }
        }
    }

    /// Prefers 1080p at 60 fps, then the closest thing the camera offers.
    private static func bestFormat(of device: AVCaptureDevice) -> (AVCaptureDevice.Format, Double)? {
        func score(_ format: AVCaptureDevice.Format) -> (Double, Int, Int) {
            let size = format.formatDescription.dimensions
            let rate = min(format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0, 60)
            // 8-bit video-range or full-range pixels go straight into both codecs.
            let subtype = format.formatDescription.mediaSubType.rawValue
            let is8Bit = subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            return (rate, -abs(Int(size.width * size.height) - 1920 * 1080), is8Bit ? 1 : 0)
        }
        let wide = device.formats.filter {
            let size = $0.formatDescription.dimensions
            return size.width * 9 == size.height * 16 && size.width <= 1920
        }
        return (wide.isEmpty ? device.formats : wide)
            .max { score($0) < score($1) }
            .map { ($0, score($0).0) }
    }

    /// Turns the picture upright when the phone is mounted or turned.
    private func setRotation(_ angle: CGFloat) {
        queue.async { [self] in
            guard let connection = output.connection(with: .video) else { return }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        }
    }

    /// Fixes exposure, focus and white balance at their current values, or releases them.
    func setLocked(_ locked: Bool) {
        queue.async { [self] in
            wantsLock = locked
            // A camera that has just started needs a moment to find the right exposure.
            queue.asyncAfter(deadline: locked ? max(.now(), startedAt + 1.5) : .now()) { self.applyLock() }
        }
    }

    private func applyLock() {
        let locked = wantsLock
        do {
            #if targetEnvironment(simulator)
            isLocked = locked
            #else
            guard let device, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let focus: AVCaptureDevice.FocusMode = locked ? .locked : .continuousAutoFocus
            let exposure: AVCaptureDevice.ExposureMode = locked ? .locked : .continuousAutoExposure
            let balance: AVCaptureDevice.WhiteBalanceMode = locked ? .locked : .continuousAutoWhiteBalance
            if device.isFocusModeSupported(focus) { device.focusMode = focus }
            if device.isExposureModeSupported(exposure) { device.exposureMode = exposure }
            if device.isWhiteBalanceModeSupported(balance) { device.whiteBalanceMode = balance }
            isLocked = locked
            #endif
        }
    }

    /// The camera has one lens, so more zoom means a smaller part of its picture.
    private var zoom: CameraZoom? {
        device.map {
            CameraZoom(factor: $0.videoZoomFactor, min: $0.minAvailableVideoZoomFactor,
                       max: min($0.maxAvailableVideoZoomFactor, CameraZoom.highest))
        }
    }

    func setZoom(_ factor: Double) {
        queue.async { [self] in
            guard let device, let wanted = zoom?.nearest(to: factor), wanted != device.videoZoomFactor,
                  (try? device.lockForConfiguration()) != nil else { return }
            device.videoZoomFactor = wanted
            device.unlockForConfiguration()
        }
    }

    /// Looks for the Mac's QR code in the camera picture.
    func setScanning(_ scanning: Bool) {
        queue.async { [self] in
            isScanning = scanning
            applyScanning()
        }
    }

    private func applyScanning() {
        let canRead = codeReader.availableMetadataObjectTypes.contains(.qr)
        codeReader.metadataObjectTypes = isScanning && canRead ? [.qr] : []
    }

    /// The Mac knows the network and all cameras, so it decides. The size stays.
    func setStream(_ target: StreamTarget) {
        queue.async { [self] in
            self.target = target
            encoder?.set(bitrate: target.bitrate)
            adapt()
        }
    }

    func requestKeyframe() { queue.async { self.encoder?.requestKeyframe() } }

    /// Call once per second.
    func takeReport() async -> (CameraStatus, StreamInfo) {
        await withCheckedContinuation { done in
            queue.async { [self] in
                let status = CameraStatus(
                    captureFPS: Double(framesInSecond), captureDropped: captureDropped, isLocked: isLocked,
                    thermalState: ProcessInfo.processInfo.thermalState.rawValue,
                    load: CameraLoad(height: encoder.map { min($0.width, $0.height) }, fps: fps, skippedBusy: skippedBusy),
                    zoom: zoom)
                done.resume(returning: (status, stream))
                framesInSecond = 0
                stream.bytes = 0
            }
        }
    }

    /// The phone protects itself at once, whatever the Mac wants.
    private func adapt() {
        guard let device else { return }
        let level = device.systemPressureState.level
        let limit = level == .serious || level == .critical ? 30 : 60
        let rate = min(fps, Double(min(target?.fps ?? 60, limit)))
        let duration = CMTime(value: 1, timescale: CMTimeScale(rate))
        guard device.activeVideoMinFrameDuration != duration, (try? device.lockForConfiguration()) != nil else { return }
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
    }

    private func count(_ format: VideoFormat, bytes: Int) {
        stream.width = format.width
        stream.height = format.height
        stream.codec = format.codec
        stream.bytes += bytes
    }

    private func process(_ pixels: CVPixelBuffer, ptsNs: Int64) {
        index += 1
        framesInSecond += 1
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let isBroken = encoder?.isBroken ?? false
        if isBroken || encoder?.width != width || encoder?.height != height {
            // The old encoder's last frames must leave before the first ones of the new size.
            if !isBroken { encoder?.finish() }
            encoder = try? VideoEncoder(width: width, height: height, fps: fps, bitrate: target?.bitrate) { [weak self, link] format, frame in
                link.send(frame, format: format)
                self?.queue.async { [weak self] in self?.count(format, bytes: frame.data.count) }
            }
        }
        if let encoder, !encoder.encode(pixels, index: index, ptsNs: ptsNs), !encoder.isBroken { skippedBusy += 1 }
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = sample.imageBuffer else { return }
        var time = sample.presentationTimeStamp
        // Clock replies use the host clock, so frames must too.
        if let clock = session.synchronizationClock {
            time = CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock())
        }
        process(pixels, ptsNs: time.ns)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        captureDropped += 1
    }
}

extension CameraController: AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard isScanning, let code = objects.lazy
            .compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue })
            .compactMap(PairingCode.init(qrText:)).first else { return }
        isScanning = false
        applyScanning()
        onCode(code)
    }
}

enum CameraError: LocalizedError {
    case noAccess, noCamera

    var errorDescription: String? {
        switch self {
        case .noAccess: "No camera access. Allow it in Settings."
        case .noCamera: "No suitable camera found."
        }
    }
}
