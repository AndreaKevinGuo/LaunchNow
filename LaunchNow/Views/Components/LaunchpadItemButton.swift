import AppKit
import SwiftUI

/// Ultra-lightweight, `Equatable` Launchpad icon tile preserving LaunchNow's signature Tahoe/Classic look.
///
/// Key v2.0 performance upgrades:
/// - Zero global Combine / NotificationCenter subscriptions across tiles.
/// - O(1) synchronous cache lookup with targeted `.task(id:)` off-main-thread rasterization on cache miss.
/// - Pure GPU circular dwell progress cue for 2-second spring-loaded folder opening.
struct LaunchpadItemButton: View {
    let item: LaunchpadItem
    let iconSize: CGFloat
    let labelWidth: CGFloat
    let isSelected: Bool
    let showAppNameBelowIcon: Bool
    var shouldAllowHover: Bool = true
    var externalScale: CGFloat? = nil
    var springHoverCueToken: UUID? = nil
    var springHoverDuration: TimeInterval = 1.65
    let onTap: () -> Void
    let onDoubleClick: (() -> Void)?

    @State private var isHovered = false
    @State private var lastTapTime = Date.distantPast
    private let doubleTapThreshold: TimeInterval = 0.28

    private var effectiveScale: CGFloat {
        if let s = externalScale { return s }
        if isSelected { return 1.2 }
        return (isHovered && shouldAllowHover) ? 1.2 : 1.0
    }

    init(
        item: LaunchpadItem,
        iconSize: CGFloat = 72,
        labelWidth: CGFloat = 80,
        isSelected: Bool = false,
        showAppNameBelowIcon: Bool = true,
        shouldAllowHover: Bool = true,
        externalScale: CGFloat? = nil,
        springHoverCueToken: UUID? = nil,
        springHoverDuration: TimeInterval = 1.65,
        onTap: @escaping () -> Void,
        onDoubleClick: (() -> Void)? = nil
    ) {
        self.item = item
        self.iconSize = iconSize
        self.labelWidth = labelWidth
        self.isSelected = isSelected
        self.showAppNameBelowIcon = showAppNameBelowIcon
        self.shouldAllowHover = shouldAllowHover
        self.externalScale = externalScale
        self.springHoverCueToken = springHoverCueToken
        self.springHoverDuration = springHoverDuration
        self.onTap = onTap
        self.onDoubleClick = onDoubleClick
    }

    var body: some View {
        Button(action: handleTap) {
            VStack(spacing: 8) {
                iconGraphic
                    .overlay {
                        if let token = springHoverCueToken {
                            SpringHoverRingView(
                                iconSize: iconSize,
                                duration: springHoverDuration
                            )
                            .id(token)
                        }
                    }
                    .contentShape(Rectangle())
                    .scaleEffect(effectiveScale)
                    .animation(LNAnimations.hover, value: effectiveScale)

                if showAppNameBelowIcon {
                    Text(item.name)
                        .font(.default)
                        .lineLimit(1, reservesSpace: true)
                        .multilineTextAlignment(.center)
                        .truncationMode(.tail)
                        .frame(width: labelWidth)
                        .foregroundStyle(.primary)
                }
            }
        }
        .buttonStyle(LaunchpadTileButtonStyle())
        .padding(8)
        .accessibilityLabel(Text(item.name))
        .onHover { hovering in
            if shouldAllowHover && !InteractionFlags.isPagingActive {
                if isHovered != hovering { isHovered = hovering }
            } else if isHovered {
                isHovered = false
            }
        }
        .onChange(of: shouldAllowHover) { _, allowed in
            if !allowed, isHovered {
                isHovered = false
            }
        }
    }

    @ViewBuilder
    private var iconGraphic: some View {
        switch item {
        case .app(let app):
            AppIconImageView(appPath: app.url.path, iconSize: iconSize)

        case .folder(let folder):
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

                FolderIconImageView(folder: folder, iconSize: iconSize)
                    .equatable()
            }

        case .empty:
            Color.clear
                .frame(width: iconSize, height: iconSize)
        }
    }

    private func handleTap() {
        let now = Date()
        let delta = now.timeIntervalSince(lastTapTime)
        if delta <= doubleTapThreshold, let onDoubleClick {
            onDoubleClick()
        } else {
            onTap()
        }
        lastTapTime = now
    }
}

// MARK: - Non-Dimming Tile ButtonStyle

/// Preserves native Button accessibility semantics without AppKit/SwiftUI `.plain` press-dimming
/// that can remain stuck when an AppKit drag monitor intercepts mouseUp after mouseDown.
private struct LaunchpadTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

// MARK: - Subtle GPU-Animated 2s Spring-Loaded Hover Ring

private struct SpringHoverRingView: View {
    let iconSize: CGFloat
    let duration: TimeInterval

    @State private var progress: CGFloat = 0

    var body: some View {
        let ringSize = iconSize * 0.94
        let cornerRadius = iconSize * 0.23
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(Color.primary.opacity(0.18), lineWidth: 2.5)
                .frame(width: ringSize, height: ringSize)

            RoundedRectangle(cornerRadius: cornerRadius)
                .trim(from: 0, to: progress)
                .stroke(Color.accentColor.opacity(0.9), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .frame(width: ringSize, height: ringSize)
        }
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.linear(duration: duration)) {
                progress = 1.0
            }
        }
    }
}

// MARK: - Zero-Broadcast Async Icon Subviews

private struct AppIconImageView: View {
    let appPath: String
    let iconSize: CGFloat

    @State private var loadedImage: NSImage? = nil
    @State private var loadedPath: String = ""

    var body: some View {
        let cached = IconCacheService.shared.cachedIcon(for: appPath)
        let retained = (loadedPath == appPath) ? loadedImage : nil
        let image = cached ?? retained

        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
            } else {
                Color.clear
            }
        }
        .frame(width: iconSize, height: iconSize)
        .task(id: appPath) {
            // Always retain a strong reference on the mounted tile so macOS NSCache eviction
            // under memory pressure can NEVER turn a visible icon into blank empty space!
            if let existing = IconCacheService.shared.cachedIcon(for: appPath) {
                if loadedPath != appPath || loadedImage !== existing {
                    loadedImage = existing
                    loadedPath = appPath
                }
                return
            }
            if let rendered = await IconCacheService.shared.loadIconAsync(for: appPath, queuePriority: .veryHigh) {
                loadedImage = rendered
                loadedPath = appPath
                return
            }
            // One brief retry before falling back directly to NSWorkspace in case IconServices blinked.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            if let retried = await IconCacheService.shared.loadIconAsync(for: appPath, queuePriority: .veryHigh) {
                loadedImage = retried
                loadedPath = appPath
            } else if loadedPath != appPath {
                let fallback = NSWorkspace.shared.icon(forFile: appPath)
                if fallback.size.width > 0 {
                    loadedImage = fallback
                    loadedPath = appPath
                }
            }
        }
    }
}

private struct FolderIconImageView: View, Equatable {
    let folder: FolderInfo
    let iconSize: CGFloat
    let cacheKey: String
    let contentSignature: String

    @State private var loadedImage: NSImage? = nil
    @State private var loadedKey: String = ""
    @State private var loadedContentSignature: String = ""
    @State private var loadedFolderID: String = ""

    init(folder: FolderInfo, iconSize: CGFloat) {
        self.folder = folder
        self.iconSize = iconSize
        self.cacheKey = IconCacheService.shared.folderCacheKey(for: folder, side: iconSize)
        self.contentSignature = "\(folder.id):\(folder.previewAppPaths.joined(separator: "|"))"
    }

    /// Explicit `Equatable` comparing `cacheKey` (which encodes the first 4 app paths + size + generation)
    /// instead of `FolderInfo.==` (which only compares `id` and would cause SwiftUI to skip re-rendering
    /// whenever apps are added, removed, or reordered inside a folder!).
    static func == (lhs: FolderIconImageView, rhs: FolderIconImageView) -> Bool {
        lhs.cacheKey == rhs.cacheKey && lhs.iconSize == rhs.iconSize
    }

    var body: some View {
        let cached = IconCacheService.shared.cachedFolderIcon(for: folder, side: iconSize)
        let sameSizeRetained = (loadedKey == cacheKey) ? loadedImage : nil
        let anySizeFallback = (loadedContentSignature == contentSignature ? loadedImage : nil)
            ?? IconCacheService.shared.fallbackCachedFolderIcon(for: folder)
        // Keep the folder's previous image briefly (~1–2ms) while rendering the updated thumbnail
        // so content updates swap cleanly with zero blank flash.
        let interimPrevious = (loadedFolderID == folder.id) ? loadedImage : nil
        let image = cached ?? sameSizeRetained ?? anySizeFallback ?? interimPrevious

        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
            } else {
                Color.clear
            }
        }
        .frame(width: iconSize, height: iconSize)
        .task(id: cacheKey) {
            if let existing = IconCacheService.shared.cachedFolderIcon(for: folder, side: iconSize) {
                if loadedKey != cacheKey || loadedImage !== existing {
                    loadedImage = existing
                    loadedKey = cacheKey
                    loadedContentSignature = contentSignature
                    loadedFolderID = folder.id
                }
                return
            }
            if let rendered = await IconCacheService.shared.loadFolderIconAsync(for: folder, side: iconSize, queuePriority: .veryHigh) {
                loadedImage = rendered
                loadedKey = cacheKey
                loadedContentSignature = contentSignature
                loadedFolderID = folder.id
            }
        }
    }
}

// MARK: - Equatable Optimization (excludes action closures)

extension LaunchpadItemButton: Equatable {
    static func == (lhs: LaunchpadItemButton, rhs: LaunchpadItemButton) -> Bool {
        lhs.item.isVisuallyEquivalent(to: rhs.item) &&
        lhs.iconSize == rhs.iconSize &&
        lhs.labelWidth == rhs.labelWidth &&
        lhs.isSelected == rhs.isSelected &&
        lhs.showAppNameBelowIcon == rhs.showAppNameBelowIcon &&
        lhs.shouldAllowHover == rhs.shouldAllowHover &&
        lhs.externalScale == rhs.externalScale &&
        lhs.springHoverCueToken == rhs.springHoverCueToken
    }
}
