import AppKit
import SwiftUI

/// Isolated overlay layer observing `DragOverlayController` directly so 120Hz cursor updates
/// never trigger re-evaluation of the underlying Launchpad or Folder grid!
struct DragOverlayLayer: View {
    @ObservedObject var controller: DragOverlayController
    let iconSize: CGFloat
    let labelWidth: CGFloat
    let appHeight: CGFloat
    let showAppNameBelowIcon: Bool
    var showLockBadgeWhenOptionHeld: Bool = true

    var body: some View {
        if let item = controller.item {
            DragPreviewItem(
                item: item,
                iconSize: iconSize,
                labelWidth: labelWidth,
                appHeight: appHeight,
                showAppNameBelowIcon: showAppNameBelowIcon,
                scale: controller.scale,
                showLockBadge: showLockBadgeWhenOptionHeld && controller.isOptionLockMode
            )
            .position(x: controller.position.x, y: controller.position.y)
            .opacity(controller.opacity)
            .zIndex(100)
            .allowsHitTesting(false)
        }
    }
}

/// Exact geometry-matched floating drag preview so landing at `cellCenter` with `scale == 1.0`
/// aligns sub-pixel-for-pixel with the real `LaunchpadItemButton` underneath!
struct DragPreviewItem: View, Equatable {
    let item: LaunchpadItem
    let iconSize: CGFloat
    let labelWidth: CGFloat
    let appHeight: CGFloat
    var showAppNameBelowIcon: Bool = true
    var scale: CGFloat = 1.18
    var showLockBadge: Bool = false

    static func == (lhs: DragPreviewItem, rhs: DragPreviewItem) -> Bool {
        lhs.item.isVisuallyEquivalent(to: rhs.item) &&
        lhs.iconSize == rhs.iconSize &&
        lhs.labelWidth == rhs.labelWidth &&
        lhs.appHeight == rhs.appHeight &&
        lhs.showAppNameBelowIcon == rhs.showAppNameBelowIcon &&
        lhs.scale == rhs.scale &&
        lhs.showLockBadge == rhs.showLockBadge
    }

    var body: some View {
        switch item {
        case .app(let app):
            VStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    Image(nsImage: IconCacheService.shared.icon(for: app.url.path))
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .frame(width: iconSize, height: iconSize)
                        .shadow(color: .black.opacity(scale > 1.02 ? 0.22 : 0), radius: 8, y: 5)

                    if showLockBadge {
                        lockBadge
                    }
                }
                .scaleEffect(scale)

                if showAppNameBelowIcon {
                    Text(app.name)
                        .font(.default)
                        .lineLimit(1, reservesSpace: true)
                        .multilineTextAlignment(.center)
                        .truncationMode(.tail)
                        .frame(width: labelWidth)
                        .foregroundStyle(.primary)
                }
            }
            .padding(8)
            .frame(height: appHeight)

        case .folder(let folder):
            VStack(spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        RoundedRectangle(cornerRadius: iconSize * 0.2)
                            .foregroundStyle(Color.clear)
                            .frame(width: iconSize * 0.8, height: iconSize * 0.8)
                            .glassEffect(.clear, in: RoundedRectangle(cornerRadius: iconSize * 0.2))
                            .shadow(radius: 4)
                            .overlay(
                                RoundedRectangle(cornerRadius: iconSize * 0.2)
                                    .stroke(Color.foundary.opacity(0.5), lineWidth: 2)
                            )
                        Image(nsImage: IconCacheService.shared.folderIcon(for: folder, side: iconSize))
                            .resizable()
                            .interpolation(.high)
                            .antialiased(true)
                            .frame(width: iconSize, height: iconSize)
                    }

                    if showLockBadge {
                        lockBadge
                    }
                }
                .scaleEffect(scale)

                if showAppNameBelowIcon {
                    Text(folder.name)
                        .font(.default)
                        .lineLimit(1, reservesSpace: true)
                        .multilineTextAlignment(.center)
                        .truncationMode(.tail)
                        .frame(width: labelWidth)
                        .foregroundStyle(.primary)
                }
            }
            .padding(8)
            .frame(height: appHeight)

        case .empty:
            EmptyView()
        }
    }

    private var lockBadge: some View {
        Image(systemName: "lock.fill")
            .font(.system(size: max(10, iconSize * 0.16), weight: .semibold))
            .foregroundStyle(.primary)
            .padding(4)
            .background(.ultraThinMaterial, in: Circle())
            .shadow(radius: 2)
            .offset(x: 4, y: -4)
    }
}
