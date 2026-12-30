import Foundation
import CoreGraphics

/// Geometry used by the custom menu fallback. It deliberately works on complete
/// rows only: a viewport never advertises a partial next row at rest.
struct ChatMenuGeometryPolicy {
    struct Row: Equatable {
        let height: CGFloat
        let group: Int
        init(height: CGFloat, group: Int) {
            self.height = max(0, height)
            self.group = group
        }
    }

    static func completePrefixHeight(rows: [Row], availableHeight: CGFloat,
                                    topInset: CGFloat = 0, bottomInset: CGFloat = 0,
                                    separator: CGFloat = 0) -> (count: Int, height: CGFloat) {
        let budget = max(0, availableHeight - max(0, topInset) - max(0, bottomInset))
        var used: CGFloat = 0
        var count = 0
        var previousGroup: Int?
        for row in rows {
            let divider = previousGroup.map { $0 == row.group ? 0 : max(0, separator) } ?? 0
            let next = used + divider + row.height
            guard next <= budget + 0.0001 else { break }
            used = next
            count += 1
            previousGroup = row.group
        }
        return (count, used + max(0, topInset) + max(0, bottomInset))
    }

    /// Resting offset aligned to a row boundary; end position always exposes the
    /// final row in full when content is taller than the viewport.
    static func snappedOffset(offset: CGFloat, viewport: CGFloat, content: CGFloat,
                             rowBoundaries: [CGFloat]) -> CGFloat {
        let maxOffset = max(0, content - viewport)
        let clamped = min(max(0, offset), maxOffset)
        guard !rowBoundaries.isEmpty else { return clamped }
        // Include the true content end even when the caller's measured row
        // boundaries stop at the last row's origin. This keeps the final row
        // fully reachable instead of snapping one row short.
        let candidates = rowBoundaries + [maxOffset]
        let nearest = candidates.min { abs($0 - clamped) < abs($1 - clamped) } ?? 0
        return min(max(0, nearest), maxOffset)
    }
}
