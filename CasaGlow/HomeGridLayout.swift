//
//  HomeGridLayout.swift
//  CasaGlow
//
//  Created by Alex Morgan on 01/12/2025.
//

import SwiftUI
// MARK: - Grid Row Span Support

public extension View {
    /// Backwards-compatible alias for `gridRowSpan(_:)`.
    func homeGridRowSpan(_ span: Int) -> some View {
        self.gridRowSpan(span)
    }
}
// A layout value key used by HomeGridLayout to know how many rows a subview spans.
public struct GridRowSpanKey: LayoutValueKey {
    public static let defaultValue: Int = 1
}

public extension LayoutSubview {
    // Convenience accessor when reading from a LayoutSubview inside HomeGridLayout
    var gridRowSpan: Int { self[GridRowSpanKey.self] }
}

public extension View {
    /// Declare how many rows this view should span inside HomeGridLayout.
    /// Defaults to 1 if not set.
    func gridRowSpan(_ rows: Int) -> some View {
        self.layoutValue(key: GridRowSpanKey.self, value: max(1, rows))
    }
}

public struct HomeGridLayout: Layout {
    public struct Cache {
        fileprivate var width: CGFloat = -1
        fileprivate var spans: [Int] = []
        fileprivate var itemHeights: [CGFloat] = []
        fileprivate var positions: [(Int, Int)] = []
        fileprivate var rowCount = 0
        fileprivate var baseRowHeight: CGFloat = 0
        fileprivate var configuredRowHeight: CGFloat?
        fileprivate var configuredColumns = 0
        fileprivate var configuredSpacing: CGFloat = -1

        fileprivate mutating func invalidate() {
            width = -1
            spans.removeAll(keepingCapacity: true)
            itemHeights.removeAll(keepingCapacity: true)
            positions.removeAll(keepingCapacity: true)
            rowCount = 0
            baseRowHeight = 0
            configuredRowHeight = nil
            configuredColumns = 0
            configuredSpacing = -1
        }
    }

    public var columns: Int = 2
    public var spacing: CGFloat = 16
    public var rowHeight: CGFloat?

    public init(
        columns: Int = 2,
        spacing: CGFloat = 16,
        rowHeight: CGFloat? = nil
    ) {
        self.columns = columns
        self.spacing = spacing
        self.rowHeight = rowHeight
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        // A fixed-height grid's geometry depends only on width, spans, and
        // layout configuration, all checked in `prepareCache`. A light-state
        // update changes tile content but none of those inputs, so retaining
        // the cache avoids solving the entire zone again on the first tap.
        // Generic, content-sized users still invalidate for fresh measurement.
        if rowHeight == nil {
            cache.invalidate()
        }
    }

    public func sizeThatFits(proposal: ProposedViewSize,
                             subviews: Subviews,
                             cache: inout Cache) -> CGSize {

        let width = proposal.width ?? 0
        let columnCount = max(columns, 1)
        guard columnCount > 0, width > 0 else {
            return CGSize(width: width, height: 0)
        }

        let columnWidth = (width - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)

        prepareCache(
            width: width,
            columnWidth: columnWidth,
            columns: columnCount,
            subviews: subviews,
            cache: &cache
        )

        let totalHeight: CGFloat
        if cache.rowCount == 0 || cache.baseRowHeight == 0 {
            totalHeight = 0
        } else {
            totalHeight =
                CGFloat(cache.rowCount) * cache.baseRowHeight +
                CGFloat(max(0, cache.rowCount - 1)) * spacing
        }

        return CGSize(width: width, height: totalHeight)
    }

    public func placeSubviews(in bounds: CGRect,
                              proposal: ProposedViewSize,
                              subviews: Subviews,
                              cache: inout Cache) {

        let width = bounds.width
        let columnCount = max(columns, 1)
        guard columnCount > 0, width > 0 else { return }

        let columnWidth = (width - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)

        prepareCache(
            width: width,
            columnWidth: columnWidth,
            columns: columnCount,
            subviews: subviews,
            cache: &cache
        )

        for (index, subview) in subviews.enumerated() {
            guard index < cache.positions.count else { continue }
            let (col, row) = cache.positions[index]

            let x = bounds.minX + CGFloat(col) * (columnWidth + spacing)
            let y = bounds.minY + CGFloat(row) * (cache.baseRowHeight + spacing)

            let height = cache.itemHeights[index]
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: columnWidth, height: height)
            )
        }
    }

    /// `sizeThatFits` and `placeSubviews` are called back-to-back for the
    /// same layout pass. Previously both performed a complete SwiftUI
    /// measurement of every tile. Reuse that work while still invalidating
    /// whenever width, item count, or row spans change.
    private func prepareCache(
        width: CGFloat,
        columnWidth: CGFloat,
        columns: Int,
        subviews: Subviews,
        cache: inout Cache
    ) {
        var currentSpans: [Int] = []
        currentSpans.reserveCapacity(subviews.count)
        for subview in subviews {
            currentSpans.append(subview.gridRowSpan)
        }

        guard cache.width != width
                || cache.spans != currentSpans
                || cache.configuredRowHeight != rowHeight
                || cache.configuredColumns != columns
                || cache.configuredSpacing != spacing else {
            return
        }

        let itemHeights: [CGFloat]
        let baseRowHeight: CGFloat
        if let rowHeight, rowHeight > 0 {
            // Production dashboard tiles have an explicit fixed height. Use
            // that contract directly instead of asking SwiftUI to recursively
            // measure every tile before each changed-span layout pass.
            baseRowHeight = rowHeight
            itemHeights = currentSpans.map { span in
                let rows = max(1, span)
                return CGFloat(rows) * rowHeight
                    + CGFloat(max(0, rows - 1)) * spacing
            }
        } else {
            var measuredHeights: [CGFloat] = []
            measuredHeights.reserveCapacity(subviews.count)
            for subview in subviews {
                measuredHeights.append(
                    subview.sizeThatFits(
                        ProposedViewSize(width: columnWidth, height: nil)
                    ).height
                )
            }
            itemHeights = measuredHeights

            let oneRowHeights = zip(measuredHeights, currentSpans)
                .filter { $0.1 == 1 }
                .map { $0.0 }
            if let average = oneRowHeights.average {
                baseRowHeight = average
            } else if let minimumHeight = measuredHeights.min(),
                      let minimumSpan = currentSpans.min(),
                      minimumSpan > 0 {
                baseRowHeight = minimumHeight / CGFloat(minimumSpan)
            } else {
                baseRowHeight = 0
            }
        }

        let layout = computePositions(spans: currentSpans, columns: columns)
        cache.width = width
        cache.spans = currentSpans
        cache.itemHeights = itemHeights
        cache.positions = layout.positions
        cache.rowCount = layout.rowCount
        cache.baseRowHeight = baseRowHeight
        cache.configuredRowHeight = rowHeight
        cache.configuredColumns = columns
        cache.configuredSpacing = spacing
    }

    // MARK: - Slot solver

    // Computes where each item goes (column, row), plus total row count.
    private func computePositions(spans: [Int], columns: Int)
        -> (positions: [(Int, Int)], rowCount: Int)
    {
        struct Slot: Hashable { let col: Int; let row: Int }
        var occupied = Set<Slot>()
        var positions: [(Int, Int)] = Array(repeating: (0, 0), count: spans.count)
        var maxRowUsed = 0

        for i in 0..<spans.count {
            let span = max(1, spans[i])

            var placed = false
            var row = 0

            while !placed {
                for col in 0..<columns {
                    var fits = true
                    for r in row..<(row + span) {
                        if occupied.contains(Slot(col: col, row: r)) {
                            fits = false
                            break
                        }
                    }
                    if fits {
                        positions[i] = (col, row)
                        for r in row..<(row + span) {
                            occupied.insert(Slot(col: col, row: r))
                        }
                        maxRowUsed = max(maxRowUsed, row + span)
                        placed = true
                        break
                    }
                }
                if !placed {
                    row += 1
                }
            }
        }

        return (positions, maxRowUsed)
    }
}

public extension Array where Element == CGFloat {
    var average: CGFloat? {
        guard !isEmpty else { return nil }
        let sum = reduce(0, +)
        return sum / CGFloat(count)
    }
}
