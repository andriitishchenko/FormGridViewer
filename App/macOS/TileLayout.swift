import FormGridCore
import SwiftUI

/// Grid for camera pictures, each in its own shape. Tiles keep their identity when the grid changes, so video is not
/// interrupted.
struct TileLayout: Layout {
    var spacing = 4.0
    /// A single tile gets the whole area, for a picture that can be enlarged beyond its own shape.
    var fillsWhenAlone = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        if fillsWhenAlone, subviews.count == 1 {
            return subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
        let frames = TileGrid.frames(aspects: subviews.map { $0[PictureAspect.self] }, in: bounds, spacing: spacing)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: frame.origin, proposal: ProposedViewSize(frame.size))
        }
    }
}

private struct PictureAspect: LayoutValueKey {
    static let defaultValue = 16.0 / 9
}

extension View {
    /// The shape of the picture in a tile of `TileLayout`. Without a picture yet it is wide.
    func pictureAspect(_ size: CGSize) -> some View {
        layoutValue(key: PictureAspect.self, value: size.width > 0 && size.height > 0 ? size.width / size.height : PictureAspect.defaultValue)
    }
}
