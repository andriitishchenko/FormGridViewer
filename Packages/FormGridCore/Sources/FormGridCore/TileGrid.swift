import CoreGraphics

/// Arranges pictures of any shape in rows. All have the same height, so upright and wide ones can be compared.
public enum TileGrid {
    /// Frames in reading order, exactly as large as the pictures; the rows are centered.
    /// `aspects` are widths divided by heights.
    public static func frames(aspects: [Double], in bounds: CGRect, spacing: Double) -> [CGRect] {
        guard !aspects.isEmpty else { return [] }
        let aspects = aspects.map { $0.isFinite && $0 > 0 ? $0 : 16.0 / 9 }
        /// The height at which every row fits.
        func height(_ rows: [Range<Int>]) -> Double {
            var lowest = (Double(bounds.height) - spacing * Double(rows.count - 1)) / Double(rows.count)
            for row in rows {
                let room = Double(bounds.width) - spacing * Double(row.count - 1)
                lowest = min(lowest, room / aspects[row].reduce(0, +))
            }
            return max(lowest, 0)
        }
        // Every way to cut the list into rows: at most 16 for five cameras. Of equally good ones the first wins, and those
        // with fewer rows and more pictures at the top come first.
        let cuts = (0..<(1 << (aspects.count - 1))).map { (mask: Int) -> [Range<Int>] in
            var rows: [Range<Int>] = [], start = 0
            for index in 1..<max(aspects.count, 1) where mask & (1 << (index - 1)) != 0 {
                rows.append(start..<index)
                start = index
            }
            return rows + [start..<aspects.count]
        }.sorted { ($0.count, -$0[0].count) < ($1.count, -$1[0].count) }
        var best = cuts[0], bestHeight = height(best)
        for rows in cuts.dropFirst() where height(rows) > bestHeight + 0.5 { (best, bestHeight) = (rows, height(rows)) }

        let total = bestHeight * Double(best.count) + spacing * Double(best.count - 1)
        var y = bounds.midY - total / 2
        var frames: [CGRect] = []
        for row in best {
            let width = aspects[row].reduce(0, +) * bestHeight + spacing * Double(row.count - 1)
            var x = bounds.midX - width / 2
            for aspect in aspects[row] {
                frames.append(CGRect(x: x, y: y, width: aspect * bestHeight, height: bestHeight))
                x += aspect * bestHeight + spacing
            }
            y += bestHeight + spacing
        }
        return frames
    }
}
