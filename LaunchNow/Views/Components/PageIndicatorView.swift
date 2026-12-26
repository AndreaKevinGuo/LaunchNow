import SwiftUI

/// Interactive page indicator dots preserving the clean LaunchNow style with subtle hover polish.
/// Observes `PageIndicatorCoordinator` directly so immediate dot feedback on swipe release
/// never triggers a `LaunchpadView` body re-evaluation.
struct PageIndicatorView: View {
    let pageCount: Int
    let currentPage: Int
    @ObservedObject var indicatorCoordinator: PageIndicatorCoordinator
    let isDimmed: Bool
    let onSelectPage: (Int) -> Void

    @State private var hoveredPage: Int? = nil

    var body: some View {
        let displayedPage = indicatorCoordinator.pendingTargetPage ?? currentPage

        if pageCount > 1 {
            HStack(spacing: 8) {
                ForEach(0..<pageCount, id: \.self) { index in
                    let isActive = displayedPage == index
                    let isHovered = hoveredPage == index

                    Circle()
                        .fill(isActive ? Color.gray : Color.gray.opacity(isHovered ? 0.6 : 0.3))
                        .frame(width: 8, height: 8)
                        .scaleEffect(isActive ? 1.1 : (isHovered ? 1.15 : 1.0))
                        .animation(LNAnimations.hover, value: isActive)
                        .animation(LNAnimations.hover, value: isHovered)
                        .padding(3)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            hoveredPage = hovering ? index : (hoveredPage == index ? nil : hoveredPage)
                        }
                        .onTapGesture {
                            onSelectPage(index)
                        }
                        .accessibilityLabel(Text("\(index + 1) / \(pageCount)"))
                }
            }
            .opacity(isDimmed ? 0.1 : 1)
            .allowsHitTesting(!isDimmed)
        }
    }
}
