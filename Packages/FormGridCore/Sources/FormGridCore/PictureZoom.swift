import CoreGraphics

/// Which part of a recorded picture is on screen. Independent of the size of the area, which may change at any time.
public struct PictureZoom: Equatable, Sendable {
    public static let highest = 12.0

    /// 1 shows the whole picture.
    public private(set) var scale = 1.0
    /// The point of the picture in the middle of the area, from 0 to 1.
    private var center = CGPoint(x: 0.5, y: 0.5)

    public init() {}

    /// Where the whole picture lies, partly outside the area when it is enlarged.
    public func rect(picture: CGSize, area: CGSize) -> CGRect {
        guard picture.width > 0, picture.height > 0, area.width > 0, area.height > 0 else { return .zero }
        let fit = min(area.width / picture.width, area.height / picture.height) * scale
        let size = CGSize(width: picture.width * fit, height: picture.height * fit)
        // No empty space at an edge while there is picture left to fill it.
        func origin(_ center: Double, _ length: Double, _ room: Double) -> Double {
            length <= room ? (room - length) / 2 : min(max(room / 2 - center * length, room - length), 0)
        }
        return CGRect(origin: CGPoint(x: origin(center.x, size.width, area.width), y: origin(center.y, size.height, area.height)),
                      size: size)
    }

    /// Enlarges by `factor` and keeps what is under `point` where it is, as far as the edges allow.
    public mutating func magnify(by factor: Double, at point: CGPoint, picture: CGSize, area: CGSize) {
        let old = rect(picture: picture, area: area)
        guard old.width > 0, factor.isFinite, factor > 0 else { return }
        scale = min(max(scale * factor, 1), Self.highest)
        let new = rect(picture: picture, area: area)
        place(CGPoint(x: point.x - (point.x - old.minX) / old.width * new.width,
                      y: point.y - (point.y - old.minY) / old.height * new.height), picture: picture, area: area)
    }

    public mutating func pan(by distance: CGSize, picture: CGSize, area: CGSize) {
        let old = rect(picture: picture, area: area)
        guard old.width > 0 else { return }
        place(CGPoint(x: old.minX + distance.width, y: old.minY + distance.height), picture: picture, area: area)
    }

    private mutating func place(_ origin: CGPoint, picture: CGSize, area: CGSize) {
        let size = rect(picture: picture, area: area).size
        func center(_ origin: Double, _ length: Double, _ room: Double) -> Double {
            length <= room ? 0.5 : (room / 2 - min(max(origin, room - length), 0)) / length
        }
        self.center = CGPoint(x: center(origin.x, size.width, area.width), y: center(origin.y, size.height, area.height))
    }
}
