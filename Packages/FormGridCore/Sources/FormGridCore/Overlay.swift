import Foundation

/// A point in pixels of the source video, origin at the top left.
public struct PixelPoint: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public func distance(to other: PixelPoint) -> Double { hypot(other.x - x, other.y - y) }

    /// To the nearest place between the two ends.
    func distance(toLineFrom start: PixelPoint, to end: PixelPoint) -> Double {
        let across = end.x - start.x, down = end.y - start.y, square = across * across + down * down
        guard square > 0 else { return distance(to: start) }
        let part = min(max(((x - start.x) * across + (y - start.y) * down) / square, 0), 1)
        return distance(to: PixelPoint(x: start.x + part * across, y: start.y + part * down))
    }
}

public struct Calibration: Codable, Equatable, Sendable {
    public var start: PixelPoint
    public var end: PixelPoint
    public var lengthCm: Double

    public init(start: PixelPoint, end: PixelPoint, lengthCm: Double) {
        self.start = start
        self.end = end
        self.lengthCm = lengthCm
    }

    public var pixelsPerCm: Double? {
        let pixels = start.distance(to: end)
        return lengthCm > 0 && pixels > 0 ? pixels / lengthCm : nil
    }

    enum CodingKeys: String, CodingKey { case start, end, lengthCm = "length_cm" }
}

public struct OverlayItem: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case line, angle, marker, horizontal, vertical

        public var pointCount: Int {
            switch self {
            case .line: 2
            case .angle: 3
            case .marker, .horizontal, .vertical: 1
            }
        }
    }

    public var id: UUID
    public var kind: Kind
    /// For an angle the second point is the vertex.
    public var points: [PixelPoint]

    public init(id: UUID = UUID(), kind: Kind, points: [PixelPoint]) {
        self.id = id
        self.kind = kind
        self.points = points
    }

    /// Whether `point` is closer than `reach` to one of the points or to what is drawn between them.
    public func isNear(_ point: PixelPoint, reach: Double) -> Bool {
        guard points.count == kind.pointCount else { return false }
        if points.contains(where: { $0.distance(to: point) < reach }) { return true }
        return switch kind {
        case .horizontal: abs(points[0].y - point.y) < reach
        case .vertical: abs(points[0].x - point.x) < reach
        case .line, .angle: zip(points, points.dropFirst()).contains { point.distance(toLineFrom: $0, to: $1) < reach }
        case .marker: false
        }
    }

    public struct Measurement: Equatable, Sendable {
        public var value: Double
        public var unit: String
    }

    public func measurements(calibration: Calibration?) -> [Measurement] {
        guard points.count == kind.pointCount else { return [] }
        switch kind {
        case .line:
            let pixels = points[0].distance(to: points[1])
            let length = calibration?.pixelsPerCm.map { Measurement(value: pixels / $0, unit: "cm") }
                ?? Measurement(value: pixels, unit: "px")
            return [length, Measurement(value: tiltDegrees, unit: "deg")]
        case .angle:
            return angleDegrees.map { [Measurement(value: $0, unit: "deg")] } ?? []
        case .marker, .horizontal, .vertical:
            return []
        }
    }

    /// Tilt from the horizon, -90…90. Positive when the right end is higher.
    private var tiltDegrees: Double {
        let (left, right) = points[0].x <= points[1].x ? (points[0], points[1]) : (points[1], points[0])
        return atan2(left.y - right.y, right.x - left.x) * 180 / .pi
    }

    private var angleDegrees: Double? {
        let first = (x: points[0].x - points[1].x, y: points[0].y - points[1].y)
        let second = (x: points[2].x - points[1].x, y: points[2].y - points[1].y)
        guard hypot(first.x, first.y) > 0, hypot(second.x, second.y) > 0 else { return nil }
        let cross = first.x * second.y - first.y * second.x
        let dot = first.x * second.x + first.y * second.y
        return abs(atan2(cross, dot)) * 180 / .pi
    }
}

public struct CameraOverlay: Codable, Equatable, Sendable {
    public var alignment: CameraAlignment
    public var calibration: Calibration?
    public var items: [OverlayItem]

    public init(alignment: CameraAlignment = CameraAlignment(), calibration: Calibration? = nil, items: [OverlayItem] = []) {
        self.alignment = alignment
        self.calibration = calibration
        self.items = items
    }

    /// The drawing that a click means: one with a point there, else one that passes there. Of several the newest.
    public func item(at point: PixelPoint, reach: Double) -> OverlayItem? {
        items.last { $0.points.contains { $0.distance(to: point) < reach } } ?? items.last { $0.isNear(point, reach: reach) }
    }
}

/// `overlays.json`.
public struct OverlayDocument: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version = OverlayDocument.currentVersion
    public var cameras: [String: CameraOverlay]

    public init(cameras: [String: CameraOverlay] = [:]) { self.cameras = cameras }

    public func csv() -> String {
        var rows = ["cam_id,item_id,kind,value,unit,points_px"]
        func number(_ value: Double) -> String {
            String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        for (camID, overlay) in cameras.sorted(by: { $0.key < $1.key }) {
            for item in overlay.items {
                let points = item.points.map { "\(number($0.x)) \(number($0.y))" }.joined(separator: ";")
                let prefix = "\(camID),\(item.id.uuidString),\(item.kind.rawValue)"
                let values = item.measurements(calibration: overlay.calibration)
                if values.isEmpty { rows.append("\(prefix),,,\(points)") }
                for value in values { rows.append("\(prefix),\(number(value.value)),\(value.unit),\(points)") }
            }
        }
        return rows.joined(separator: "\n") + "\n"
    }
}
