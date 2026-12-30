import CoreImage
import CoreImage.CIFilterBuiltins

/// The pairing code as a QR code: the Mac shows it, the iPhone app reads it.
extension PairingCode {
    private static let qrPrefix = "FORMGRID:"

    public init?(qrText: String) {
        guard qrText.hasPrefix(Self.qrPrefix) else { return nil }
        self.init(String(qrText.dropFirst(Self.qrPrefix.count)))
    }

    public func qrImage() -> CGImage? { QRCode.image(Self.qrPrefix + value) }
}

public enum QRCode {
    /// One pixel per module. Scale it up without smoothing and keep a light margin around it.
    public static func image(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        return filter.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }
    }
}
