import CoreGraphics
import CoreText
import FormGridCore
import Foundation

/// Draws the overlay layer. The screen, still export and video export all use this code, so they look the same.
public enum OverlayRenderer {
    private static let itemColor = CGColor(red: 0.2, green: 0.95, blue: 0.5, alpha: 1)
    private static let selectedColor = CGColor(red: 1, green: 0.8, blue: 0.1, alpha: 1)
    private static let calibrationColor = CGColor(red: 0.3, green: 0.75, blue: 1, alpha: 1)

    /// Draws in pixels of the source video with the origin at the top left. The caller sets up that space.
    /// `unit` is the size of one screen point in those pixels.
    public static func draw(_ overlay: CameraOverlay, size: CGSize, unit: CGFloat, selected: UUID? = nil,
                            in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineWidth(2 * unit)
        context.setLineCap(.round)
        if let calibration = overlay.calibration {
            let start = CGPoint(calibration.start), end = CGPoint(calibration.end)
            context.setStrokeColor(calibrationColor)
            context.setLineDash(phase: 0, lengths: [6 * unit, 4 * unit])
            context.strokeLineSegments(between: [start, end])
            context.setLineDash(phase: 0, lengths: [])
            label("\(text(calibration.lengthCm)) cm", at: middle(start, end), unit: unit, in: context)
        }
        for item in overlay.items {
            let color = item.id == selected ? selectedColor : itemColor
            context.setStrokeColor(color)
            context.setFillColor(color)
            draw(item, calibration: overlay.calibration, size: size, unit: unit, in: context)
        }
    }

    private static func draw(_ item: OverlayItem, calibration: Calibration?, size: CGSize, unit: CGFloat,
                             in context: CGContext) {
        let points = item.points.map(CGPoint.init)
        guard points.count == item.kind.pointCount else { return }
        let labels = item.measurements(calibration: calibration).map { "\(text($0.value)) \(unitName($0.unit))" }
        switch item.kind {
        case .line:
            context.strokeLineSegments(between: points)
            label(labels.joined(separator: " · "), at: middle(points[0], points[1]), unit: unit, in: context)
        case .angle:
            context.strokeLineSegments(between: [points[1], points[0], points[1], points[2]])
            label(labels.joined(), at: points[1], unit: unit, in: context)
        case .marker:
            context.strokeEllipse(in: CGRect(center: points[0], radius: 8 * unit))
        case .horizontal:
            context.strokeLineSegments(between: [CGPoint(x: 0, y: points[0].y), CGPoint(x: size.width, y: points[0].y)])
        case .vertical:
            context.strokeLineSegments(between: [CGPoint(x: points[0].x, y: 0), CGPoint(x: points[0].x, y: size.height)])
        }
        for point in points { context.fillEllipse(in: CGRect(center: point, radius: 3 * unit)) }
    }

    private static func label(_ string: String, at point: CGPoint, unit: CGFloat, in context: CGContext) {
        guard !string.isEmpty else { return }
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 14 * unit, nil)!
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ]))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let origin = CGPoint(x: point.x + 10 * unit, y: point.y - 10 * unit)
        context.saveGState()
        context.setFillColor(CGColor(gray: 0, alpha: 0.6))
        context.fill(CGRect(x: origin.x - 4 * unit, y: origin.y - 15 * unit, width: width + 8 * unit, height: 20 * unit))
        // Text would be upside down in a space with the origin at the top.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = origin
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func text(_ value: Double) -> String { String(format: "%.1f", value) }
    private static func unitName(_ unit: String) -> String { ["deg": "°", "cm": "cm", "px": "px"][unit] ?? unit }
    private static func middle(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }

    /// A transparent picture of the overlay, or the overlay on top of `background`.
    public static func image(_ overlay: CameraOverlay, size: CGSize, background: CGImage? = nil) throws -> CGImage {
        guard let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw MediaError("No memory for the image") }
        if let background { context.draw(background, in: CGRect(origin: .zero, size: size)) }
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        draw(overlay, size: size, unit: max(size.width, size.height) / 1000, in: context)
        guard let image = context.makeImage() else { throw MediaError("Image could not be created") }
        return image
    }
}

private extension CGPoint {
    init(_ point: PixelPoint) { self.init(x: point.x, y: point.y) }
}

private extension CGRect {
    init(center: CGPoint, radius: CGFloat) {
        self.init(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
    }
}
