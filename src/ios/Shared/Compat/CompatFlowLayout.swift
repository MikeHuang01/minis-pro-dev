//
//  CompatFlowLayout.swift
//  Minis
//
//  Wrapping flow container used by the chat input bar's attachment chips and by
//  the image / file tiles drawn above a sent message bubble.
//
//  [T-flow-align] The container has to do two things:
//
//  1. Wrap instead of scroll. Chips and tiles are fixed size, so a row has to
//     break onto as many lines as the available width needs.
//  2. Honour `alignment`. A horizontal `ScrollView` always fills the width it
//     is handed and pins its content to the leading edge, so a `.trailing`
//     container inside the user-message VStack drew its tiles at the far LEFT
//     of the row — the image and the bubble looked like they sat side by side
//     instead of the image sitting above the bubble it belongs to.
//
//  Both need per-subview measurement, which the iOS 16 `Layout` protocol
//  provides; every shipping target is iOS 16+.
//

import SwiftUI

/// Alignment used by `CompatFlowLayout`.
///
/// Deliberately its own type: SwiftUI's `HorizontalAlignment` is an opaque
/// value, and every call site spells the alignment inline (`.trailing`), so
/// swapping the type costs nothing and keeps the comparison inside the layout
/// on plain `switch` terms.
enum CompatFlowAlignment {
    case leading
    case center
    case trailing
}

/// Wrapping flow container backed by the iOS 16 `Layout` protocol.
struct CompatFlowLayout<Content: View>: View {
    var hSpacing: CGFloat = 8
    var vSpacing: CGFloat = 8
    var alignment: CompatFlowAlignment = .leading

    private let content: () -> Content

    init(hSpacing: CGFloat = 8,
         vSpacing: CGFloat = 8,
         alignment: CompatFlowAlignment = .leading,
         @ViewBuilder content: @escaping () -> Content) {
        self.hSpacing = hSpacing
        self.vSpacing = vSpacing
        self.alignment = alignment
        self.content = content
    }

    var body: some View {
        CompatFlowLayoutCore(hSpacing: hSpacing,
                             vSpacing: vSpacing,
                             alignment: alignment) {
            content()
        }
    }
}

private struct CompatFlowLayoutCore: Layout {
    var hSpacing: CGFloat
    var vSpacing: CGFloat
    var alignment: CompatFlowAlignment

    private struct Row {
        var range: Range<Int>
        var width: CGFloat
        var height: CGFloat
    }

    /// Greedy line breaking: keep appending subviews until the next one would
    /// push the row past `width`, then start a new row. A single subview wider
    /// than the row keeps its own row (and is clipped by the caller), so the
    /// packer can never loop forever.
    private func rows(fitting width: CGFloat, subviews: Subviews) -> [Row] {
        let limit = width.isFinite && width > 0 ? width : .greatestFiniteMagnitude
        var result: [Row] = []
        var start = subviews.startIndex
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0

        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let projected = rowWidth == 0 ? size.width : rowWidth + hSpacing + size.width
            if rowWidth > 0, projected > limit {
                result.append(Row(range: start..<index, width: rowWidth, height: rowHeight))
                start = index
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth = projected
                rowHeight = max(rowHeight, size.height)
            }
        }
        if start < subviews.endIndex {
            result.append(Row(range: start..<subviews.endIndex, width: rowWidth, height: rowHeight))
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let laidOut = rows(fitting: proposal.width ?? .infinity, subviews: subviews)
        let contentWidth = laidOut.map(\.width).max() ?? 0
        let contentHeight = laidOut.map(\.height).reduce(0, +)
            + vSpacing * CGFloat(max(0, laidOut.count - 1))
        // Report the proposed width when the parent gave one: a trailing
        // container then spans its row and can push the tiles to the right
        // edge, instead of shrinking to the content and being right-aligned by
        // an outer VStack.
        return CGSize(width: proposal.width ?? contentWidth, height: contentHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let laidOut = rows(fitting: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in laidOut {
            var x: CGFloat
            switch alignment {
            case .trailing:
                x = bounds.maxX - row.width
            case .center:
                x = bounds.minX + max(0, (bounds.width - row.width) / 2)
            case .leading:
                x = bounds.minX
            }
            for index in row.range {
                let size = subviews[index].sizeThatFits(.unspecified)
                let dy = max(0, (row.height - size.height) / 2)
                subviews[index].place(at: CGPoint(x: x, y: y + dy),
                                      anchor: .topLeading,
                                      proposal: ProposedViewSize(size))
                x += size.width + hSpacing
            }
            y += row.height + vSpacing
        }
    }
}
