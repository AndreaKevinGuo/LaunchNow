import CoreGraphics
import Foundation
import SwiftUI

/// Immutable layout configuration shared by grid rendering, drag math, and keyboard navigation.
nonisolated struct GridConfig: Equatable, Sendable {
    let isFullscreen: Bool

    init(isFullscreen: Bool = false) {
        self.isFullscreen = isFullscreen
    }

    var columns: Int { 7 }
    var rows: Int { 5 }
    var itemsPerPage: Int { columns * rows }

    let pageSpacing: CGFloat = 100
    let rowSpacing: CGFloat = 16
    let columnSpacing: CGFloat = 24

    struct PageNavigation: Equatable, Sendable {
        let edgeFlipMargin: CGFloat = 18
        let autoFlipInterval: TimeInterval = 0.45
    }

    let pageNavigation = PageNavigation()

    var horizontalPaddingRatio: CGFloat { isFullscreen ? 0.05 : 0 }
    var topPaddingRatio: CGFloat { isFullscreen ? 0.05 : 0 }
    var bottomPaddingRatio: CGFloat { isFullscreen ? 0.1 : 0 }

    @MainActor
    var gridItems: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: columnSpacing), count: columns)
    }
}

/// Exact computed cell metrics for a given container size and icon scale.
nonisolated struct GridMetrics: Equatable, Sendable {
    let containerSize: CGSize
    let columnWidth: CGFloat
    let appHeight: CGFloat
    let iconSize: CGFloat
    let labelWidth: CGFloat
    let effectivePageWidth: CGFloat
    let verticalTopInset: CGFloat

    static let zero = GridMetrics(
        containerSize: .zero,
        columnWidth: 0,
        appHeight: 0,
        iconSize: 0,
        labelWidth: 0,
        effectivePageWidth: 0,
        verticalTopInset: 0
    )

    static func compute(
        containerSize: CGSize,
        outerSize: CGSize,
        config: GridConfig,
        iconScale: Double
    ) -> GridMetrics {
        let topInset = config.isFullscreen ? outerSize.height * config.topPaddingRatio : 0
        let bottomInset = config.isFullscreen ? outerSize.height * config.bottomPaddingRatio : 0

        let availableWidth = max(0, containerSize.width)
        let availableHeight = max(0, containerSize.height - (topInset + bottomInset))

        let totalRowSpacing = config.rowSpacing * CGFloat(max(0, config.rows - 1))
        let appHeight = max(56, (availableHeight - totalRowSpacing) / CGFloat(max(1, config.rows)))

        let totalColumnSpacing = config.columnSpacing * CGFloat(max(0, config.columns - 1))
        let columnWidth = max(40, (availableWidth - totalColumnSpacing) / CGFloat(max(1, config.columns)))

        let clampedScale = CGFloat(max(0.3, min(iconScale, 1.6)))
        let iconSize = min(columnWidth, appHeight) * clampedScale

        return GridMetrics(
            containerSize: containerSize,
            columnWidth: columnWidth,
            appHeight: appHeight,
            iconSize: iconSize,
            labelWidth: columnWidth * 0.9,
            effectivePageWidth: containerSize.width + config.pageSpacing,
            verticalTopInset: topInset
        )
    }
}
