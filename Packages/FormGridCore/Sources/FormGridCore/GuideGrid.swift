import CoreGraphics

/// Reference lines over a picture. Cells are square and the grid is centred, so one line always marks the exact
/// vertical middle and one the horizontal middle.
public enum GuideGrid: String, CaseIterable, Sendable {
    case off, large, medium, small

    /// Cells along the shorter side of the picture. Always even, so the middle falls on a line.
    private var cells: Int {
        switch self {
        case .off: 0
        case .large: 4
        case .medium: 8
        case .small: 16
        }
    }

    /// Distances of the lines from the left and top edges, without the edges themselves.
    public func lines(in size: CGSize) -> (vertical: [Double], horizontal: [Double]) {
        guard self != .off, size.width > 0, size.height > 0 else { return ([], []) }
        let step = min(size.width, size.height) / Double(cells)
        func positions(_ length: Double) -> [Double] {
            // The small margin keeps rounding from adding a line on the edge.
            let count = Int((length / 2 / step - 0.001).rounded(.down))
            return (-count...count).map { length / 2 + Double($0) * step }
        }
        return (positions(size.width), positions(size.height))
    }
}
