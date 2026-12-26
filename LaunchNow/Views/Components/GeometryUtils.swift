import CoreGraphics
import Foundation

/// Pure O(1) grid geometry utilities (cache-free, exact, thread-safe).
nonisolated enum GeometryUtils {

    static func cellOrigin(
        for indexInPage: Int,
        containerSize: CGSize,
        pageIndex: Int,
        columnWidth: CGFloat,
        appHeight: CGFloat,
        columns: Int,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        pageSpacing: CGFloat,
        currentPage: Int,
        gridPadding: CGFloat = 0,
        scrollOffsetY: CGFloat = 0
    ) -> CGPoint {
        let safeCols = max(1, columns)
        let row = indexInPage / safeCols
        let col = indexInPage % safeCols

        let x = gridPadding + CGFloat(col) * (columnWidth + columnSpacing)
        let y = gridPadding + CGFloat(row) * (appHeight + rowSpacing) - scrollOffsetY
        let effectivePageOffsetX = CGFloat(pageIndex - currentPage) * (containerSize.width + pageSpacing)
        return CGPoint(x: x + effectivePageOffsetX, y: y)
    }

    static func cellCenter(
        for indexInPage: Int,
        containerSize: CGSize,
        pageIndex: Int,
        columnWidth: CGFloat,
        appHeight: CGFloat,
        columns: Int,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        pageSpacing: CGFloat,
        currentPage: Int,
        gridPadding: CGFloat = 0,
        scrollOffsetY: CGFloat = 0
    ) -> CGPoint {
        let origin = cellOrigin(
            for: indexInPage,
            containerSize: containerSize,
            pageIndex: pageIndex,
            columnWidth: columnWidth,
            appHeight: appHeight,
            columns: columns,
            columnSpacing: columnSpacing,
            rowSpacing: rowSpacing,
            pageSpacing: pageSpacing,
            currentPage: currentPage,
            gridPadding: gridPadding,
            scrollOffsetY: scrollOffsetY
        )
        return CGPoint(x: origin.x + columnWidth / 2, y: origin.y + appHeight / 2)
    }

    static func indexAt(
        point: CGPoint,
        containerSize: CGSize,
        pageIndex: Int,
        columnWidth: CGFloat,
        appHeight: CGFloat,
        columns: Int,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        pageSpacing: CGFloat,
        currentPage: Int,
        itemsPerPage: Int,
        pageItemCount: Int? = nil,
        gridPadding: CGFloat = 0,
        scrollOffsetY: CGFloat = 0
    ) -> Int? {
        guard columns > 0, columnWidth + columnSpacing > 0, appHeight + rowSpacing > 0 else { return nil }

        let pageOffsetX = CGFloat(pageIndex - currentPage) * (containerSize.width + pageSpacing)
        let localX = point.x - pageOffsetX - gridPadding
        let localY = point.y - gridPadding + scrollOffsetY

        guard localX >= 0, localY >= 0 else { return nil }

        let col = Int((localX + columnSpacing / 2) / (columnWidth + columnSpacing))
        let row = Int((localY + rowSpacing / 2) / (appHeight + rowSpacing))

        guard col >= 0, col < columns, row >= 0 else { return nil }

        let offsetInPage = row * columns + col
        guard offsetInPage >= 0, offsetInPage < itemsPerPage else { return nil }

        if let pageItemCount {
            guard offsetInPage < pageItemCount else { return nil }
        }
        return offsetInPage
    }
}

nonisolated func arrowDelta(for keyCode: UInt16) -> (dx: Int, dy: Int)? {
    switch keyCode {
    case 123: return (-1, 0) // Left
    case 124: return (1, 0)  // Right
    case 126: return (0, -1) // Up
    case 125: return (0, 1)  // Down
    default: return nil
    }
}
