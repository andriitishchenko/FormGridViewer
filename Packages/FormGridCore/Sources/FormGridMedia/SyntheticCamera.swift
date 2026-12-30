import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation

/// Draws a test picture instead of a real camera: the capture time and a square that crosses the picture once
/// per second. Cameras that are in sync show the same picture.
public final class SyntheticCamera: @unchecked Sendable {
    private let queue = DispatchQueue(label: "formgrid.synthetic")
    private let timer: DispatchSourceTimer
    private var pool: CVPixelBufferPool?

    public init(width: Int, height: Int, fps: Double,
                onFrame: @escaping @Sendable (CVPixelBuffer, Int64) -> Void) {
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let attributes: [CFString: Any] = [
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        timer.schedule(deadline: .now(), repeating: 1 / fps, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let pool = self?.pool else { return }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { return }
            let now = HostClock.nowNs
            Self.draw(timeNs: now, into: buffer)
            onFrame(buffer, now)
        }
        timer.resume()
    }

    public func stop() { timer.cancel() }

    private static func draw(timeNs: Int64, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CGFloat(CVPixelBufferGetWidth(buffer))
        let height = CGFloat(CVPixelBufferGetHeight(buffer))
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: Int(width), height: Int(height), bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let phase = CGFloat(timeNs % 1_000_000_000) / 1_000_000_000
        let side = height / 8
        context.setFillColor(CGColor(red: 1, green: 0.7, blue: 0, alpha: 1))
        context.fill(CGRect(x: phase * (width - side), y: height / 4, width: side, height: side))
        let text = String(format: "%.3f", Double(timeNs / 1_000_000 % 1_000_000) / 1000)
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, height / 8, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ]))
        context.textPosition = CGPoint(x: width / 10, y: height * 0.6)
        CTLineDraw(line, context)
    }
}
