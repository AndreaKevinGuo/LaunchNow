import AppKit
import SwiftUI

private enum FolderVisualSlot: Identifiable, Equatable {
    case app(AppInfo)
    case placeholder(String)

    var id: String {
        switch self {
        case .app(let app):
            return "app_\(app.id)"
        case .placeholder(let token):
            return "placeholder_\(token)"
        }
    }
}

private struct IndexedFolderSlot: Identifiable {
    let slot: FolderVisualSlot
    let appIndex: Int?
    var id: String { slot.id }
}

struct FolderView: View {
    @ObservedObject var appStore: AppStore
    @Binding var folder: FolderInfo
    var preferredIconSize: CGFloat? = nil
    var startInRenameMode: Bool = false

    let onClose: () -> Void
    let onLaunchApp: (AppInfo) -> Void

    @State private var folderName: String = ""
    @State private var isEditingName = false
    @FocusState private var isTextFieldFocused: Bool

    // Keyboard navigation
    @State private var selectedIndex: Int? = nil
    @State private var isKeyboardNavigationActive: Bool = false
    @State private var keyMonitor: Any?

    // Isolated 120fps drag preview (`@State` avoids subscribing FolderView.body to 120Hz position changes!)
    @State private var dragOverlay = DragOverlayController()
    @State private var draggingApp: AppInfo? = nil
    @State private var settlingAppID: String? = nil
    @State private var isExternalDropIntoFolder: Bool = false
    @State private var hasExternalDragEnteredFolderBounds: Bool = false
    @State private var externalDropStartPoint: CGPoint = .zero
    @State private var externalDropEntryUptime: TimeInterval = 0
    @State private var isSettlingDrop: Bool = false
    @State private var pendingDropIndex: Int? = nil
    @State private var dragSourceApps: [AppInfo]? = nil
    @State private var scrollOffsetY: CGFloat = 0
    @State private var hasHandedOffDrag: Bool = false

    // AppKit mouse monitors for drag reorder, spring-loaded drop-in, and drag-out handoff
    @State private var folderDragEventMonitor: Any? = nil
    @State private var globalMouseUpMonitor: Any? = nil
    @State private var folderDragMouseDownApp: AppInfo? = nil
    @State private var folderDragMouseDownLocation: CGPoint = .zero
    @State private var folderGridOriginInWindow: CGPoint = .zero
    @State private var folderCurrentContainerSize: CGSize = .zero
    @State private var folderCurrentColumnWidth: CGFloat = 0
    @State private var folderCurrentAppHeight: CGFloat = 0
    @State private var folderCurrentIconSize: CGFloat = 0
    @State private var folderClipView: NSClipView? = nil

    private let spacing: CGFloat = 30
    private let columnsCount: Int = 6
    private let gridPadding: CGFloat = 16
    private let titlePadding: CGFloat = 16
    private let autoScrollZoneSize: CGFloat = 44
    private let autoScrollStep: CGFloat = 8
    private let dragActivationDistance: CGFloat = 6.0
    private let externalEntryGracePeriod: TimeInterval = 0.28

    /// O(N) precomputed visual slots (supports both internal reorder AND spring-loaded external drop-in!).
    private var indexedSlots: [IndexedFolderSlot] {
        let sourceApps = dragSourceApps ?? folder.apps
        let rawSlots: [FolderVisualSlot]

        if let dragging = draggingApp {
            if isExternalDropIntoFolder {
                // External app hovering inside folder: keep existing folder apps and open a live gap!
                var slots = sourceApps.map(FolderVisualSlot.app)
                let insertIdx = min(max(0, pendingDropIndex ?? slots.count), slots.count)
                slots.insert(.placeholder(dragging.id), at: insertIdx)
                rawSlots = slots
            } else if let pending = pendingDropIndex {
                var slots = sourceApps.map(FolderVisualSlot.app)
                if let from = slots.firstIndex(where: {
                    if case .app(let app) = $0 { return app == dragging }
                    return false
                }) {
                    slots.remove(at: from)
                    let clamped = min(max(0, pending), slots.count)
                    slots.insert(.placeholder(dragging.id), at: clamped)
                }
                rawSlots = slots
            } else {
                rawSlots = sourceApps.map(FolderVisualSlot.app)
            }
        } else {
            rawSlots = sourceApps.map(FolderVisualSlot.app)
        }

        var result: [IndexedFolderSlot] = []
        result.reserveCapacity(rawSlots.count)
        var runningAppIndex = 0
        for slot in rawSlots {
            if case .app = slot {
                result.append(IndexedFolderSlot(slot: slot, appIndex: runningAppIndex))
                runningAppIndex += 1
            } else {
                result.append(IndexedFolderSlot(slot: slot, appIndex: nil))
            }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            folderTitleSection

            GeometryReader { geo in
                appGridSection(geometry: geo)
            }
        }
        .padding(.horizontal)
        .background {
            Color.clear
                .background(.ultraThinMaterial.opacity(appStore.materialOpacity), in: RoundedRectangle(cornerRadius: 30))
                .shadow(radius: 15)
            Color.clear
                .glassEffect(.clear, in: RoundedRectangle(cornerRadius: 30))
        }
        .contentShape(RoundedRectangle(cornerRadius: 30))
        .onTapGesture {
            if isEditingName {
                finishEditing()
            }
        }
        .onAppear {
            folderName = folder.name
            setupKeyHandlers()
            setupInitialSelection()
            setupFolderDragMonitor()
            cacheFolderClipView()

            if startInRenameMode {
                DispatchQueue.main.async {
                    startEditing()
                }
            } else if appStore.openFolderActivatedByKeyboard {
                isKeyboardNavigationActive = true
                setSelectionToStart()
                appStore.openFolderActivatedByKeyboard = false
            } else {
                isKeyboardNavigationActive = false
            }

            // Pick up spring-loaded drag-in if opened by hovering an app for 2s over a folder or app!
            if appStore.handoffIntoFolderDraggingApp != nil {
                DispatchQueue.main.async {
                    beginSpringLoadedIncomingDragIfNeeded()
                }
            }
        }
        .onChange(of: isTextFieldFocused) { _, focused in
            if !focused && isEditingName {
                finishEditing()
            }
        }
        .onChange(of: folder.apps) { _, _ in
            clampSelection()
        }
        .onChange(of: folder.name) { _, newName in
            if !isEditingName {
                folderName = newName
            }
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
            if let monitor = folderDragEventMonitor {
                NSEvent.removeMonitor(monitor)
                folderDragEventMonitor = nil
            }
            if let monitor = globalMouseUpMonitor {
                NSEvent.removeMonitor(monitor)
                globalMouseUpMonitor = nil
            }
            appStore.isFolderNameEditing = false
            appStore.cancelSpringCreatedFolderIfNeeded(folderID: folder.id)
        }
    }

    // MARK: - Title Section

    @ViewBuilder
    private var folderTitleSection: some View {
        HStack {
            Spacer()
            if isEditingName {
                TextField(NSLocalizedString("FolderName", comment: "Folder Name"), text: $folderName)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.center)
                    .font(.title)
                    .foregroundStyle(.primary)
                    .focused($isTextFieldFocused)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.primary.opacity(0.08))
                    )
                    .padding(.vertical, 10)
                    .frame(maxWidth: 360)
                    .onSubmit {
                        finishEditing()
                    }
            } else {
                Text(folder.name)
                    .font(.title)
                    .foregroundStyle(.primary)
                    .padding()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        startEditing()
                    }
                    .help(NSLocalizedString("DoubleClickRename", comment: "Double-click to rename"))
            }
            Spacer()
        }
        .padding(.horizontal, titlePadding)
    }

    // MARK: - App Grid Section (Zero Scroll PreferenceKey Thrashing!)

    @ViewBuilder
    private func appGridSection(geometry geo: GeometryProxy) -> some View {
        let computedIconBase = min(
            computeColumnWidth(containerWidth: geo.size.width, columns: columnsCount),
            computeAppHeight(containerHeight: geo.size.height, columns: columnsCount)
        ) * 0.75
        let iconSize: CGFloat = preferredIconSize ?? (computedIconBase * CGFloat(max(0.3, min(appStore.iconScale, 1.6))))
        let recomputedColumnWidth = computeColumnWidth(containerWidth: geo.size.width, columns: columnsCount)
        let recomputedAppHeight = computeAppHeight(containerHeight: geo.size.height, columns: columnsCount)
        let columnWidth = max(recomputedColumnWidth, iconSize)
        let minCellHeight: CGFloat = appStore.showAppNameBelowIcon ? (iconSize + 40) : (iconSize + 20)
        let appHeight = max(recomputedAppHeight, minCellHeight)
        let labelWidth: CGFloat = columnWidth * 0.9
        let slots = indexedSlots

        ZStack(alignment: .topLeading) {
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columnsCount),
                    spacing: spacing
                ) {
                    ForEach(slots) { entry in
                        if case .app(let app) = entry.slot {
                            appDraggable(
                                app: app,
                                appHeight: appHeight,
                                iconSize: iconSize,
                                labelWidth: labelWidth,
                                isSelected: isKeyboardNavigationActive && entry.appIndex == selectedIndex
                            )
                        } else {
                            Rectangle()
                                .fill(Color.clear)
                                .frame(height: appHeight)
                        }
                    }
                }
                .padding(gridPadding)
                .animation(draggingApp != nil ? LNAnimations.layout : nil, value: pendingDropIndex)
                .animation(draggingApp == nil && !isSettlingDrop ? LNAnimations.layout : nil, value: folder.apps)
            }
            .scrollIndicators(.hidden)
            .disabled(isEditingName)

            DragOverlayLayer(
                controller: dragOverlay,
                iconSize: iconSize,
                labelWidth: labelWidth,
                appHeight: appHeight,
                showAppNameBelowIcon: appStore.showAppNameBelowIcon,
                showLockBadgeWhenOptionHeld: false
            )
        }
        .coordinateSpace(name: "folderGrid")
        .overlay(
            GeometryReader { proxy in
                let origin = proxy.frame(in: .global).origin
                Color.clear
                    .onAppear {
                        updateGridGeometry(origin: origin, size: geo.size, colWidth: columnWidth, appHeight: appHeight, iconSize: iconSize)
                    }
                    .onChange(of: geo.size) { _, newSize in
                        folderCurrentContainerSize = newSize
                    }
                    .onChange(of: origin) { _, newOrigin in
                        folderGridOriginInWindow = newOrigin
                        if appStore.handoffIntoFolderDraggingApp != nil {
                            beginSpringLoadedIncomingDragIfNeeded()
                        }
                    }
                    .onChange(of: columnWidth) { _, newVal in folderCurrentColumnWidth = newVal }
                    .onChange(of: appHeight) { _, newVal in folderCurrentAppHeight = newVal }
                    .onChange(of: iconSize) { _, newVal in folderCurrentIconSize = newVal }
            }
        )
    }

    private func updateGridGeometry(origin: CGPoint, size: CGSize, colWidth: CGFloat, appHeight: CGFloat, iconSize: CGFloat) {
        folderGridOriginInWindow = origin
        folderCurrentContainerSize = size
        folderCurrentColumnWidth = colWidth
        folderCurrentAppHeight = appHeight
        folderCurrentIconSize = iconSize
        if appStore.handoffIntoFolderDraggingApp != nil {
            beginSpringLoadedIncomingDragIfNeeded()
        }
    }

    // MARK: - Title Editing Helpers

    private func startEditing() {
        isEditingName = true
        folderName = folder.name
        isTextFieldFocused = true
        appStore.isFolderNameEditing = true
    }

    private func finishEditing() {
        guard isEditingName else { return }
        isEditingName = false
        isTextFieldFocused = false
        appStore.isFolderNameEditing = false
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if trimmed != folder.name {
                appStore.renameFolder(folder, newName: trimmed)
            }
        } else {
            folderName = folder.name
        }
    }

    private func cancelEditing() {
        isEditingName = false
        isTextFieldFocused = false
        appStore.isFolderNameEditing = false
        folderName = folder.name
    }

    // MARK: - Tile Builder (Stable Structural Identity — Zero Rebuild on Drag Start/End!)

    @ViewBuilder
    private func appDraggable(
        app: AppInfo,
        appHeight: CGFloat,
        iconSize: CGFloat,
        labelWidth: CGFloat,
        isSelected: Bool
    ) -> some View {
        let isHiddenTile = (settlingAppID == app.id) || (draggingApp == app && !isExternalDropIntoFolder)

        LaunchpadItemButton(
            item: .app(app),
            iconSize: iconSize,
            labelWidth: labelWidth,
            isSelected: isSelected,
            showAppNameBelowIcon: appStore.showAppNameBelowIcon,
            shouldAllowHover: draggingApp == nil && !isSettlingDrop,
            onTap: {
                if draggingApp == nil && !isSettlingDrop && !isEditingName {
                    onLaunchApp(app)
                }
            }
        )
        .equatable()
        .frame(height: appHeight)
        .id(app.id)
        .opacity(isHiddenTile ? 0 : 1)
        .allowsHitTesting(!isHiddenTile)
        .contextMenu {
            Button {
                onLaunchApp(app)
            } label: {
                Label(NSLocalizedString("OpenApp", comment: "Open"), systemImage: "arrow.up.forward.app")
            }

            Button {
                AppDelegate.shared?.requestHideWindow {
                    NSWorkspace.shared.activateFileViewerSelecting([app.url])
                }
            } label: {
                Label(NSLocalizedString("ShowInFinder", comment: "Show in Finder"), systemImage: "finder")
            }

            Divider()

            Button {
                appStore.removeAppFromFolder(app, folder: folder, isHandoffDrag: false)
            } label: {
                Label(NSLocalizedString("RemoveFromFolder", comment: "Remove from Folder"), systemImage: "folder.badge.minus")
            }

            Button(role: .destructive) {
                appStore.setAppHidden(true, app: app)
            } label: {
                Label(NSLocalizedString("HideApp", comment: "Hide App"), systemImage: "eye.slash")
            }
        }
    }

    // MARK: - Layout Calculations

    private func computeAppHeight(containerHeight: CGFloat, columns: Int) -> CGFloat {
        let count = max(1, folder.apps.count + (isExternalDropIntoFolder ? 1 : 0))
        let maxRows = max(1, Int(ceil(Double(count) / Double(max(columns, 1)))))
        let totalRowSpacing = spacing * CGFloat(max(0, maxRows - 1))
        let height = (containerHeight - totalRowSpacing) / CGFloat(maxRows)
        return max(60, min(120, height))
    }

    private func computeColumnWidth(containerWidth: CGFloat, columns: Int) -> CGFloat {
        let cols = max(columns, 1)
        let totalColumnSpacing = spacing * CGFloat(max(0, cols - 1))
        let width = (containerWidth - totalColumnSpacing) / CGFloat(cols)
        return max(50, width)
    }

    // MARK: - Spring-Loaded Incoming Drag Handoff (LaunchpadView -> FolderView)

    private func beginSpringLoadedIncomingDragIfNeeded() {
        guard draggingApp == nil, let incomingApp = appStore.handoffIntoFolderDraggingApp else { return }
        guard folderCurrentContainerSize.width > 0 else { return }

        // Safety guard: if the user released the mouse button in the exact frame while the folder
        // was opening, commit the drop directly into the folder instead of starting a stuck drag!
        guard (NSEvent.pressedMouseButtons & 1) != 0 else {
            appStore.handoffIntoFolderDraggingApp = nil
            appStore.handoffDragScreenLocation = nil
            appStore.addAppToFolder(incomingApp, folder: folder, animated: true)
            return
        }

        let screenPoint = appStore.handoffDragScreenLocation ?? NSEvent.mouseLocation
        let localPoint = convertScreenToFolderGrid(screenPoint)
        let startedInside = localPoint.x >= 0 && localPoint.y >= 0 &&
            localPoint.x <= folderCurrentContainerSize.width &&
            localPoint.y <= folderCurrentContainerSize.height

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            draggingApp = incomingApp
            isExternalDropIntoFolder = true
            hasExternalDragEnteredFolderBounds = startedInside
            externalDropStartPoint = localPoint
            externalDropEntryUptime = ProcessInfo.processInfo.systemUptime
            dragSourceApps = folder.apps
            pendingDropIndex = folder.apps.count
            isSettlingDrop = false
            hasHandedOffDrag = false
            // Keep preview glued 1:1 to true cursor position — zero jump!
            dragOverlay.begin(item: .app(incomingApp), at: localPoint)
        }
        isKeyboardNavigationActive = false

        appStore.handoffIntoFolderDraggingApp = nil
        appStore.handoffDragScreenLocation = nil
    }

    // MARK: - AppKit Drag Handling

    private func setupFolderDragMonitor() {
        if let existing = folderDragEventMonitor { NSEvent.removeMonitor(existing) }
        folderDragEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
            switch event.type {
            case .leftMouseDown:
                guard !isEditingName, draggingApp == nil, !isSettlingDrop else { return event }
                refreshScrollOffset()
                let localPoint = convertWindowToFolderGrid(event.locationInWindow)
                if let idx = indexAt(point: localPoint, columnWidth: folderCurrentColumnWidth, appHeight: folderCurrentAppHeight),
                   folder.apps.indices.contains(idx) {
                    folderDragMouseDownApp = folder.apps[idx]
                    folderDragMouseDownLocation = localPoint
                }
                return event

            case .leftMouseDragged:
                guard !isEditingName else { return event }
                refreshScrollOffset()
                let localPoint = convertWindowToFolderGrid(event.locationInWindow)

                if let dragging = draggingApp {
                    dragOverlay.updatePosition(localPoint)
                    performAutoScrollIfNeeded(at: localPoint)

                    // Track entry into folder bounds for corner-triggered spring-loaded folders so moving
                    // from a screen-edge icon into the centered folder never accidentally cancels!
                    let isInsideStrict = localPoint.x >= 0 && localPoint.y >= 0 &&
                        localPoint.x <= folderCurrentContainerSize.width &&
                        localPoint.y <= folderCurrentContainerSize.height
                    if isExternalDropIntoFolder && isInsideStrict && !hasExternalDragEnteredFolderBounds {
                        hasExternalDragEnteredFolderBounds = true
                    }

                    let outsideMargin: CGFloat = isExternalDropIntoFolder ? 28 : 14
                    let isOutside = localPoint.x < -outsideMargin || localPoint.y < -outsideMargin ||
                                    localPoint.x > folderCurrentContainerSize.width + outsideMargin ||
                                    localPoint.y > folderCurrentContainerSize.height + outsideMargin
                    let pastGrace = !isExternalDropIntoFolder ||
                        (ProcessInfo.processInfo.systemUptime - externalDropEntryUptime) >= externalEntryGracePeriod

                    let movedFarAwayOutside = isExternalDropIntoFolder && !hasExternalDragEnteredFolderBounds && isOutside &&
                        hypot(localPoint.x - externalDropStartPoint.x, localPoint.y - externalDropStartPoint.y) > 140 &&
                        !isMovingTowardFolderCenter(from: externalDropStartPoint, to: localPoint)

                    let shouldEject: Bool = isExternalDropIntoFolder
                        ? ((hasExternalDragEnteredFolderBounds && isOutside && pastGrace) || movedFarAwayOutside)
                        : isOutside

                    if shouldEject && !hasHandedOffDrag {
                        handoffDragBackToMainGrid(dragging: dragging, eventWindowPoint: event.locationInWindow)
                        return nil
                    }

                    refreshScrollOffset()
                    let maxDropSlot = isExternalDropIntoFolder
                        ? (dragSourceApps ?? folder.apps).count
                        : max(0, (dragSourceApps ?? folder.apps).count - 1)
                    let newPending: Int?
                    if let hoveringIndex = indexAt(
                        point: localPoint,
                        columnWidth: folderCurrentColumnWidth,
                        appHeight: folderCurrentAppHeight,
                        allowAppendSlot: isExternalDropIntoFolder
                    ) {
                        newPending = min(max(0, hoveringIndex), maxDropSlot)
                    } else if isExternalDropIntoFolder {
                        newPending = maxDropSlot
                    } else {
                        newPending = nil
                    }
                    if pendingDropIndex != newPending {
                        pendingDropIndex = newPending
                    }
                    return nil
                }

                if let candidate = folderDragMouseDownApp {
                    let dist = hypot(localPoint.x - folderDragMouseDownLocation.x, localPoint.y - folderDragMouseDownLocation.y)
                    if dist >= dragActivationDistance {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            draggingApp = candidate
                            isExternalDropIntoFolder = false
                            dragSourceApps = folder.apps
                            isSettlingDrop = false
                            hasHandedOffDrag = false
                            dragOverlay.begin(item: .app(candidate), at: localPoint)
                        }
                        isKeyboardNavigationActive = false
                        folderDragMouseDownApp = nil
                        return nil
                    }
                }
                return event

            case .leftMouseUp:
                folderDragMouseDownApp = nil
                guard !isEditingName, draggingApp != nil else { return event }
                finalizeFolderDrop()
                return nil

            default:
                return event
            }
        }

        if let existing = globalMouseUpMonitor { NSEvent.removeMonitor(existing) }
        globalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { _ in
            Task { @MainActor in
                if draggingApp != nil {
                    finalizeFolderDrop()
                }
            }
        }
    }

    private func isMovingTowardFolderCenter(from start: CGPoint, to current: CGPoint) -> Bool {
        let center = CGPoint(x: folderCurrentContainerSize.width / 2, y: folderCurrentContainerSize.height / 2)
        let startDist = hypot(center.x - start.x, center.y - start.y)
        let currentDist = hypot(center.x - current.x, center.y - current.y)
        return currentDist < startDist
    }

    private func handoffDragBackToMainGrid(dragging: AppInfo, eventWindowPoint: CGPoint) {
        hasHandedOffDrag = true
        pendingDropIndex = nil

        let screenPoint: CGPoint
        if let window = NSApp.keyWindow {
            screenPoint = window.convertPoint(toScreen: eventWindowPoint)
        } else {
            screenPoint = NSEvent.mouseLocation
        }
        appStore.handoffDragScreenLocation = screenPoint

        if isExternalDropIntoFolder {
            // App was never committed into folder yet; dissolve temporary spring folder if needed
            // and hand the app directly back to LaunchpadView!
            appStore.cancelSpringCreatedFolderIfNeeded(folderID: folder.id)
            appStore.handoffDraggingApp = dragging
        } else {
            appStore.removeAppFromFolder(dragging, folder: folder, isHandoffDrag: true)
        }

        dragOverlay.reset()
        draggingApp = nil
        isExternalDropIntoFolder = false
        dragSourceApps = nil
        onClose()
    }

    private func finalizeFolderDrop() {
        guard !isSettlingDrop, let dragging = draggingApp else { return }
        isSettlingDrop = true

        if hasHandedOffDrag {
            hasHandedOffDrag = false
            finishFolderOverlayLandingImmediately()
            return
        }

        let sourceApps = dragSourceApps ?? folder.apps
        let wasExternal = isExternalDropIntoFolder
        let dropPending = pendingDropIndex

        if wasExternal {
            let targetIndex = min(max(0, dropPending ?? sourceApps.count), sourceApps.count)
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                settlingAppID = dragging.id
                draggingApp = nil
                isExternalDropIntoFolder = false
                dragSourceApps = nil
                pendingDropIndex = nil
                appStore.addAppToFolder(dragging, folder: folder, insertAt: targetIndex, animated: false)
            }
            let landedIndex = folder.apps.firstIndex(of: dragging) ?? targetIndex
            let targetCenter = cellCenter(for: landedIndex, columnWidth: folderCurrentColumnWidth, appHeight: folderCurrentAppHeight)
            animateFolderOverlayLanding(to: targetCenter)
            return
        }

        if let finalIndex = dropPending, let from = sourceApps.firstIndex(of: dragging) {
            var reordered = sourceApps
            reordered.remove(at: from)
            let clamped = min(max(0, finalIndex), reordered.count)
            reordered.insert(dragging, at: clamped)

            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                settlingAppID = dragging.id
                draggingApp = nil
                isExternalDropIntoFolder = false
                dragSourceApps = nil
                pendingDropIndex = nil
                appStore.reorderAppsInsideFolder(reordered, in: folder, animated: false)
            }

            let landedIndex = reordered.firstIndex(of: dragging) ?? clamped
            let targetCenter = cellCenter(for: landedIndex, columnWidth: folderCurrentColumnWidth, appHeight: folderCurrentAppHeight)
            animateFolderOverlayLanding(to: targetCenter)
        } else {
            let originIdx = sourceApps.firstIndex(of: dragging)
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                settlingAppID = dragging.id
                draggingApp = nil
                isExternalDropIntoFolder = false
                dragSourceApps = nil
                pendingDropIndex = nil
            }
            if let originIdx {
                let targetCenter = cellCenter(for: originIdx, columnWidth: folderCurrentColumnWidth, appHeight: folderCurrentAppHeight)
                animateFolderOverlayLanding(to: targetCenter)
            } else {
                finishFolderOverlayLandingImmediately()
            }
        }
    }

    private func animateFolderOverlayLanding(to targetCenter: CGPoint) {
        let animation: Animation = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .linear(duration: 0.01)
            : .spring(response: 0.24, dampingFraction: 0.88)

        withAnimation(animation, completionCriteria: .logicallyComplete) {
            dragOverlay.position = targetCenter
            dragOverlay.scale = 1.0
            dragOverlay.opacity = 1.0
        } completion: {
            finishFolderOverlayLandingImmediately()
        }
    }

    private func finishFolderOverlayLandingImmediately() {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            draggingApp = nil
            settlingAppID = nil
            isExternalDropIntoFolder = false
            dragSourceApps = nil
            pendingDropIndex = nil
            isSettlingDrop = false
            dragOverlay.reset()
        }
    }

    private func performAutoScrollIfNeeded(at localPoint: CGPoint) {
        let topZone = autoScrollZoneSize
        let bottomZone = folderCurrentContainerSize.height - autoScrollZoneSize
        guard localPoint.y >= 0, localPoint.y <= folderCurrentContainerSize.height,
              localPoint.y < topZone || localPoint.y > bottomZone else { return }

        guard let clipView = folderClipView ?? findFolderClipView(in: NSApp.keyWindow?.contentView) else { return }
        if folderClipView == nil { folderClipView = clipView }

        let direction: CGFloat = localPoint.y < topZone ? -1 : 1
        let appCount = (dragSourceApps ?? folder.apps).count + (isExternalDropIntoFolder ? 1 : 0)
        let totalRows = max(1, (appCount + columnsCount - 1) / columnsCount)
        let contentHeight = gridPadding * 2 + CGFloat(totalRows) * folderCurrentAppHeight + CGFloat(max(0, totalRows - 1)) * spacing
        let maxScrollOffset = max(0, contentHeight - folderCurrentContainerSize.height)
        guard maxScrollOffset > 0 else { return }

        var newOrigin = clipView.bounds.origin
        newOrigin.y = max(0, min(maxScrollOffset, newOrigin.y + direction * autoScrollStep))
        if newOrigin.y != clipView.bounds.origin.y {
            clipView.bounds.origin = newOrigin
            scrollOffsetY = newOrigin.y
        }
    }

    private func convertScreenToFolderGrid(_ screenPoint: CGPoint) -> CGPoint {
        guard let window = NSApp.keyWindow else { return .zero }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        return convertWindowToFolderGrid(windowPoint)
    }

    private func convertWindowToFolderGrid(_ windowPoint: CGPoint) -> CGPoint {
        guard let window = NSApp.keyWindow else { return .zero }
        let windowHeight = window.contentView?.bounds.height ?? window.frame.size.height
        let yFromTop = windowHeight - windowPoint.y
        return CGPoint(
            x: windowPoint.x - folderGridOriginInWindow.x,
            y: yFromTop - folderGridOriginInWindow.y
        )
    }

    private func refreshScrollOffset() {
        guard let clipView = folderClipView ?? findFolderClipView(in: NSApp.keyWindow?.contentView) else { return }
        if folderClipView == nil { folderClipView = clipView }
        scrollOffsetY = clipView.bounds.origin.y
    }

    private func cacheFolderClipView() {
        DispatchQueue.main.async {
            self.folderClipView = self.findFolderClipView(in: NSApp.keyWindow?.contentView)
        }
    }

    private func findFolderClipView(in view: NSView?) -> NSClipView? {
        guard let view else { return nil }
        if let scrollView = view as? NSScrollView {
            return scrollView.contentView
        }
        for subview in view.subviews {
            if let found = findFolderClipView(in: subview) {
                return found
            }
        }
        return nil
    }

    // MARK: - Internal Grid Geometry

    private func cellOrigin(for index: Int, columnWidth: CGFloat, appHeight: CGFloat) -> CGPoint {
        let row = index / columnsCount
        let col = index % columnsCount
        let x = gridPadding + CGFloat(col) * (columnWidth + spacing)
        let y = gridPadding + CGFloat(row) * (appHeight + spacing)
        return CGPoint(x: x, y: y - scrollOffsetY)
    }

    private func cellCenter(for index: Int, columnWidth: CGFloat, appHeight: CGFloat) -> CGPoint {
        let origin = cellOrigin(for: index, columnWidth: columnWidth, appHeight: appHeight)
        return CGPoint(x: origin.x + columnWidth / 2, y: origin.y + appHeight / 2)
    }

    private func indexAt(
        point: CGPoint,
        columnWidth: CGFloat,
        appHeight: CGFloat,
        allowAppendSlot: Bool = false
    ) -> Int? {
        guard columnWidth + spacing > 0, appHeight + spacing > 0 else { return nil }
        let contentX = point.x - gridPadding
        let contentY = point.y - gridPadding + scrollOffsetY
        guard contentX >= 0, contentY >= 0 else { return nil }

        let col = Int((contentX + spacing / 2) / (columnWidth + spacing))
        let row = Int((contentY + spacing / 2) / (appHeight + spacing))
        guard col >= 0, col < columnsCount, row >= 0 else { return nil }

        let index = row * columnsCount + col
        let baseCount = (dragSourceApps ?? folder.apps).count
        let upper = allowAppendSlot ? baseCount : max(0, baseCount - 1)
        if baseCount == 0 && !allowAppendSlot { return nil }
        return min(max(index, 0), upper)
    }

    // MARK: - Keyboard Navigation

    private func setupKeyHandlers() {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handleKeyEvent(event)
        }
    }

    private func setupInitialSelection() {
        if selectedIndex == nil, folder.apps.indices.first != nil {
            selectedIndex = 0
        }
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        if isEditingName || isTextFieldFocused {
            if event.keyCode == 53 {
                cancelEditing()
                return nil
            }
            return event
        }

        if event.keyCode == 53 {
            onClose()
            return nil
        }

        if event.keyCode == 36 {
            if !isKeyboardNavigationActive {
                isKeyboardNavigationActive = true
                setSelectionToStart()
                return nil
            }
            if let idx = selectedIndex, folder.apps.indices.contains(idx) {
                onLaunchApp(folder.apps[idx])
                return nil
            }
            return event
        }

        if event.keyCode == 48 {
            if !isKeyboardNavigationActive {
                isKeyboardNavigationActive = true
                setSelectionToStart()
                return nil
            }
            return event
        }

        if event.keyCode == 125 {
            if !isKeyboardNavigationActive {
                isKeyboardNavigationActive = true
                setSelectionToStart()
                return nil
            }
            moveSelection(dx: 0, dy: 1)
            return nil
        }

        if let (dx, dy) = arrowDelta(for: event.keyCode) {
            guard isKeyboardNavigationActive else { return event }
            moveSelection(dx: dx, dy: dy)
            return nil
        }

        return event
    }

    private func moveSelection(dx: Int, dy: Int) {
        guard let current = selectedIndex else { return }
        let newIndex = dy == 0 ? current + dx : current + dy * columnsCount
        guard folder.apps.indices.contains(newIndex) else { return }
        selectedIndex = newIndex
    }

    private func setSelectionToStart() {
        selectedIndex = folder.apps.indices.first
    }

    private func clampSelection() {
        let count = folder.apps.count
        if count == 0 {
            selectedIndex = nil
            return
        }
        if let idx = selectedIndex {
            selectedIndex = min(max(0, idx), count - 1)
        } else {
            selectedIndex = 0
        }
    }
}
