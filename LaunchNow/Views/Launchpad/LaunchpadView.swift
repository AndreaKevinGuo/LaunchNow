import AppKit
import Combine
import SwiftUI

struct LaunchpadView: View {
    @ObservedObject var appStore: AppStore

    // Isolated high-frequency interaction coordinators:
    // Held via `@State` (NOT `@StateObject`!) so 120Hz `renderedOffset` / `dragOverlay.position`
    // mutations NEVER subscribe or invalidate `LaunchpadView.body` — ONLY the dedicated leaf
    // modifiers (`ScrollOffsetModifier`, `DragOverlayLayer`, `PageIndicatorView`) re-evaluate!
    @State private var scrollCoordinator = ScrollInteractionCoordinator()
    @State private var pageIndicatorCoordinator = PageIndicatorCoordinator()
    @State private var dragOverlay = DragOverlayController()
    @StateObject private var springHover = SpringHoverController()
    @State private var pageFlipCooldown = PageFlipCooldown()

    // Event & notification handles
    @State private var keyMonitor: Any?
    @State private var windowObserver: NSObjectProtocol?
    @State private var focusObserver: NSObjectProtocol?
    @State private var windowHiddenObserver: NSObjectProtocol?
    @State private var handoffEventMonitor: Any?
    @State private var dragEventMonitor: Any?
    @State private var globalMouseUpMonitor: Any?
    @State private var flagsMonitor: Any?

    // Drag & folder creation state
    @State private var draggingItem: LaunchpadItem? = nil
    @State private var settlingItemID: String? = nil
    @State private var isSettlingDrop: Bool = false
    @State private var pendingDropIndex: Int? = nil
    @State private var pendingReorderCandidateIndex: Int? = nil
    @State private var pendingReorderTask: Task<Void, Never>? = nil
    @State private var folderHoverCandidateIndex: Int? = nil
    @State private var folderHoverTargetFolder: FolderInfo? = nil
    @State private var activeFolderHoverItemID: String? = nil
    @State private var dragMouseDownItem: LaunchpadItem? = nil
    @State private var dragMouseDownLocation: CGPoint = .zero
    @State private var dragOriginalIndex: Int? = nil
    @State private var dragSourceItems: [LaunchpadItem]? = nil
    @State private var isHandoffDragging: Bool = false

    // Keyboard & focus state
    @State private var selectedIndex: Int? = nil
    @State private var isKeyboardNavigationActive: Bool = false
    @FocusState private var isSearchFieldFocused: Bool

    // Geometry snapshot (O(1) hit-testing)
    @State private var gridOriginInWindow: CGPoint = .zero
    @State private var gridMetrics: GridMetrics = .zero

    // Paging & swipe state (zero SwiftUI view-diffs during active swipe/settle!)
    @State private var mountedCenterPage: Int = 0
    @State private var wheelAccumulatedSinceFlip: CGFloat = 0
    @State private var wheelLastDirection: Int = 0
    @State private var wheelLastFlipUptime: TimeInterval = 0
    @State private var activeScrollSettleToken: UUID = UUID()
    @State private var isPotentialEmptySpacePan: Bool = false
    @State private var isPanningEmptySpace: Bool = false
    @State private var emptyPanStartPoint: CGPoint = .zero
    @State private var emptyPanLastX: CGFloat = 0
    @State private var lastEmptySpacePanEndUptime: TimeInterval = 0

    private let dragActivationDistance: CGFloat = 6.0
    private let reorderDwellDelay: TimeInterval = 0.18
    private let wheelFlipCooldown: TimeInterval = 0.14
    private let flickVelocityThreshold: CGFloat = 420

    private var isFolderOpen: Bool { appStore.openFolder != nil }

    private var config: GridConfig {
        GridConfig(isFullscreen: appStore.isFullscreenMode)
    }

    private var filteredItems: [LaunchpadItem] {
        appStore.filteredItems
    }

    private var visualItems: [LaunchpadItem] {
        let source = dragSourceItems ?? appStore.items
        guard let dragging = draggingItem else { return source }
        return LayoutEngine.visualItemsForDrag(
            sourceItems: source,
            dragging: dragging,
            pendingDropIndex: pendingDropIndex,
            itemsPerPage: config.itemsPerPage
        )
    }

    private var currentItems: [LaunchpadItem] {
        draggingItem != nil ? visualItems : filteredItems
    }

    private var pages: [[LaunchpadItem]] {
        LayoutEngine.paginate(currentItems, itemsPerPage: config.itemsPerPage)
    }

    var body: some View {
        GeometryReader { outerGeo in
            let topPad = config.isFullscreen ? outerGeo.size.height * config.topPaddingRatio : 0
            let bottomPad = config.isFullscreen ? outerGeo.size.height * config.bottomPaddingRatio : 0
            let horizontalPad = config.isFullscreen ? outerGeo.size.width * config.horizontalPaddingRatio : 0

            VStack {
                if config.isFullscreen {
                    Spacer().frame(height: topPad)
                }

                LaunchpadSearchBar(
                    searchText: $appStore.searchText,
                    isSetting: $appStore.isSetting,
                    isFolderOpen: isFolderOpen,
                    isSearchFieldFocused: $isSearchFieldFocused,
                    onClearSearch: {
                        appStore.searchText = ""
                        focusSearchFieldReliably()
                    },
                    settingsSheetContent: {
                        SettingsView(appStore: appStore)
                    }
                )
                .onChange(of: appStore.searchText) { _, newQuery in
                    handleSearchTextChanged(newQuery)
                }

                GeometryReader { gridGeo in
                    let metrics = GridMetrics.compute(
                        containerSize: gridGeo.size,
                        outerSize: outerGeo.size,
                        config: config,
                        iconScale: appStore.iconScale
                    )

                    if filteredItems.isEmpty && !appStore.searchText.isEmpty {
                        emptySearchState
                    } else {
                        gridStage(geo: gridGeo, metrics: metrics)
                    }
                }

                PageIndicatorView(
                    pageCount: pages.count,
                    currentPage: appStore.currentPage,
                    indicatorCoordinator: pageIndicatorCoordinator,
                    isDimmed: isFolderOpen,
                    onSelectPage: { index in
                        navigateToPage(index)
                    }
                )

                if config.isFullscreen {
                    Spacer().frame(height: bottomPad)
                }
            }
            .padding(.horizontal, horizontalPad)
            .onAppear {
                if appStore.referenceContentSize == .zero {
                    appStore.referenceContentSize = outerGeo.size
                }
            }
            .onChange(of: outerGeo.size) { _, newSize in
                if appStore.referenceContentSize == .zero {
                    appStore.referenceContentSize = newSize
                }
            }
        }
        .padding()
        .background {
            if appStore.isFullscreenMode {
                // Bleed the Liquid Glass layer slightly beyond the screen edges inside a clipped
                // container so `.glassEffect(.clear)` keeps its exact optical appearance while its
                // top/bottom/side specular bezel rim sits completely off-screen.
                GeometryReader { bgGeo in
                    let edgeBleed: CGFloat = 24
                    ZStack {
                        Color.clear
                            .background(.ultraThinMaterial.opacity(appStore.materialOpacity))
                        Color.clear
                            .glassEffect(.clear, in: Rectangle())
                    }
                    .frame(
                        width: bgGeo.size.width + edgeBleed * 2,
                        height: bgGeo.size.height + edgeBleed * 2
                    )
                    .position(x: bgGeo.size.width / 2, y: bgGeo.size.height / 2)
                }
                .ignoresSafeArea()
                .clipped()
            } else {
                ZStack {
                    Color.clear
                        .background(
                            .ultraThinMaterial.opacity(appStore.materialOpacity),
                            in: RoundedRectangle(cornerRadius: 30)
                        )
                    Color.clear
                        .glassEffect(
                            .clear,
                            in: RoundedRectangle(cornerRadius: 30)
                        )
                }
            }
        }
        .ignoresSafeArea()
        .overlay(overlayLayers)
        .onChange(of: appStore.layoutVersion) { _, _ in
            guard draggingItem == nil else { return }
            clampSelection()
            let maxPage = max(0, pages.count - 1)
            if appStore.currentPage > maxPage {
                appStore.currentPage = maxPage
            }
        }
        .onChange(of: appStore.items) { _, _ in
            guard draggingItem == nil else { return }
            clampSelection()
            let maxPage = max(0, pages.count - 1)
            if appStore.currentPage > maxPage {
                appStore.currentPage = maxPage
            }
        }
        .onChange(of: appStore.filteredItems) { _, newItems in
            if !appStore.searchText.isEmpty {
                selectedIndex = newItems.indices.first(where: { !newItems[$0].isEmpty })
                isKeyboardNavigationActive = selectedIndex != nil
            } else {
                clampSelection()
            }
        }
        .onChange(of: isSearchFieldFocused) { _, focused in
            if focused && appStore.searchText.isEmpty {
                isKeyboardNavigationActive = false
            }
        }
        .onAppear {
            setupMonitorsAndObservers()
            appStore.preloadVisibleIcons(folderIconSide: max(72, gridMetrics.iconSize))
        }
        .onDisappear {
            teardownMonitorsAndObservers()
        }
    }

    // MARK: - Subviews

    private var emptySearchState: some View {
        VStack(spacing: 20) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.placeholder)
            Text(NSLocalizedString("NoAppsFound", comment: "No apps found"))
                .font(.title)
                .foregroundStyle(.placeholder)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func gridStage(geo: GeometryProxy, metrics: GridMetrics) -> some View {
        let baseOffset = -CGFloat(appStore.currentPage) * metrics.effectivePageWidth

        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !isPanningEmptySpace,
                          (ProcessInfo.processInfo.systemUptime - lastEmptySpacePanEndUptime) > 0.15 else {
                        return
                    }
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    if appStore.isFullscreenMode,
                       appStore.openFolder == nil,
                       !appStore.isFolderNameEditing {
                        AppDelegate.shared?.requestHideWindow()
                    }
                }

            // ZERO-REBUILD 120Hz Paging Track:
            // - Applying `ScrollOffsetModifier` to the already-built HStack means trackpad swiping
            //   ONLY updates CALayer.position.x — ZERO tile/grid body re-evaluations per frame!
            // - `mountedCenterPage` stays fixed during active swipe/settle animations so new neighbor
            //   pages NEVER get constructed mid-animation; they mount quietly once settled!
            HStack(spacing: config.pageSpacing) {
                ForEach(pages.indices, id: \.self) { pageIndex in
                    let isMounted = abs(pageIndex - mountedCenterPage) <= 1 || pageIndex == appStore.currentPage
                    VStack(alignment: .leading, spacing: 0) {
                        if config.isFullscreen {
                            Spacer().frame(height: metrics.verticalTopInset)
                        }
                        if isMounted {
                            let pageItems = pages[pageIndex]
                            let pageSelection: Int? = {
                                guard !isFolderOpen, isKeyboardNavigationActive, let idx = selectedIndex else { return nil }
                                return (idx / config.itemsPerPage) == pageIndex ? (idx % config.itemsPerPage) : nil
                            }()
                            let pageFolderHoverLocal: Int? = {
                                guard appStore.isDragCreatingFolder, let idx = folderHoverCandidateIndex else { return nil }
                                return (idx / config.itemsPerPage) == pageIndex ? (idx % config.itemsPerPage) : nil
                            }()
                            let pageHasSpringTarget: String? = {
                                guard let targetID = springHover.activeCueTargetID,
                                      pageItems.contains(where: { $0.id == targetID }) else { return nil }
                                return targetID
                            }()

                            LaunchpadPageGrid(
                                pageIndex: pageIndex,
                                pageItems: pageItems,
                                config: config,
                                metrics: metrics,
                                showAppNameBelowIcon: appStore.showAppNameBelowIcon,
                                shouldAllowHover: draggingItem == nil && !isSettlingDrop,
                                selectedLocalOffset: pageSelection,
                                hiddenTileID: draggingItem?.id ?? settlingItemID,
                                isDragCreatingFolder: appStore.isDragCreatingFolder && (pageFolderHoverLocal != nil || pageItems.contains { $0.appInfoIfApp?.id == appStore.folderCreationTarget?.id }),
                                folderCreationTargetID: appStore.folderCreationTarget?.id,
                                folderHoverLocalOffset: pageFolderHoverLocal,
                                springHoverTargetID: pageHasSpringTarget,
                                springHoverToken: springHover.cueToken,
                                springHoverDuration: springHover.ringFillDuration,
                                animateLayout: settlingItemID == nil && appStore.searchText.isEmpty,
                                folders: appStore.folders,
                                onTapItem: { item in
                                    if draggingItem == nil { handleItemTap(item) }
                                },
                                onOpenApp: { app in launchApp(app) },
                                onMoveAppToFolder: { app, folder in appStore.addAppToFolder(app, folder: folder) },
                                onHideApp: { app in appStore.setAppHidden(true, app: app) },
                                onOpenFolder: { folder, startRename in
                                    openFolder(folder, startRename: startRename)
                                },
                                onDissolveFolder: { folder in appStore.dissolveFolder(folder) }
                            )
                            .equatable()
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .modifier(ScrollOffsetModifier(scrollCoordinator: scrollCoordinator, baseOffset: baseOffset))
            .opacity(isFolderOpen ? 0.1 : 1)
            .allowsHitTesting(!isFolderOpen)

            DragOverlayLayer(
                controller: dragOverlay,
                iconSize: metrics.iconSize,
                labelWidth: metrics.labelWidth,
                appHeight: metrics.appHeight,
                showAppNameBelowIcon: appStore.showAppNameBelowIcon
            )
        }
        .coordinateSpace(name: "grid")
        .onAppear {
            captureGridGeometry(geo, metrics: metrics)
        }
        .onChange(of: geo.size) { _, _ in
            captureGridGeometry(geo, metrics: metrics)
        }
        .onChange(of: metrics) { _, newMetrics in
            captureGridGeometry(geo, metrics: newMetrics)
        }
        .onChange(of: appStore.currentPage) { _, newPage in
            captureGridGeometry(geo, metrics: metrics)
            if !InteractionFlags.isPagingActive {
                mountedCenterPage = newPage
            }
            if draggingItem == nil {
                appStore.preloadVisibleIcons(folderIconSide: max(72, metrics.iconSize))
            }
        }
        .onChange(of: appStore.handoffDraggingApp) { _, _ in
            if appStore.openFolder == nil, appStore.handoffDraggingApp != nil {
                startHandoffDragIfNeeded(geo: geo, metrics: metrics)
            }
        }
        .onChange(of: appStore.openFolder) { _, newFolder in
            if newFolder == nil, appStore.handoffDraggingApp != nil {
                startHandoffDragIfNeeded(geo: geo, metrics: metrics)
            }
        }
    }

    @ViewBuilder
    private var overlayLayers: some View {
        ZStack {
            ScrollEventCatcher { deltaX, deltaY, phase, isMomentum, isPrecise in
                let pageWidth = max(1, gridMetrics.effectivePageWidth)
                handleScroll(
                    deltaX: deltaX,
                    deltaY: deltaY,
                    phase: phase,
                    isMomentum: isMomentum,
                    isPrecise: isPrecise,
                    pageWidth: pageWidth
                )
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Scrim behind open folder
            Color.black
                .opacity(isFolderOpen ? 0.1 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(isFolderOpen)
                .onTapGesture {
                    if !appStore.isFolderNameEditing {
                        closeOpenFolder()
                    }
                }

            // Pure GPU-composited folder open/close transition (zero Animatable body rebuilds!)
            if let openFolder = appStore.openFolder {
                GeometryReader { proxy in
                    let isScaled = !config.isFullscreen && appStore.referenceContentSize.width > 0
                    let folderScale: CGFloat = isScaled
                        ? min(proxy.size.width / appStore.referenceContentSize.width,
                              proxy.size.height / appStore.referenceContentSize.height, 1.0)
                        : 1.0
                    let targetWidth = max(100, proxy.size.width * 0.7)
                    let targetHeight = max(100, proxy.size.height * 0.7)
                    let folderID = openFolder.id
                    let shouldRename = appStore.openFolderShouldStartRename

                    let folderBinding = Binding<FolderInfo>(
                        get: {
                            appStore.folders.first(where: { $0.id == folderID }) ?? openFolder
                        },
                        set: { updated in
                            appStore.updateFolderSnapshot(updated)
                        }
                    )

                    FolderView(
                        appStore: appStore,
                        folder: folderBinding,
                        preferredIconSize: gridMetrics.iconSize > 0 ? gridMetrics.iconSize : nil,
                        startInRenameMode: shouldRename,
                        onClose: { closeOpenFolder() },
                        onLaunchApp: { app in launchApp(app) }
                    )
                    .frame(width: targetWidth * folderScale, height: targetHeight * folderScale)
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    .id("folder_\(folderID)")
                }
                .transition(.scale(scale: 0.86).combined(with: .opacity))
            }
        }
        .animation(LNAnimations.folder, value: isFolderOpen)
    }

    private func captureGridGeometry(_ geo: GeometryProxy, metrics: GridMetrics) {
        let origin = geo.frame(in: .global).origin
        if gridOriginInWindow != origin {
            gridOriginInWindow = origin
        }
        if gridMetrics != metrics {
            gridMetrics = metrics
        }
    }

    // MARK: - Actions & Folder Lifecycle

    private func launchApp(_ app: AppInfo) {
        AppDelegate.shared?.requestHideWindow {
            NSWorkspace.shared.open(app.url)
        }
    }

    private func openFolder(_ folder: FolderInfo, startRename: Bool) {
        withAnimation(LNAnimations.folder) {
            appStore.openFolderShouldStartRename = startRename
            appStore.openFolder = folder
        }
    }

    private func handleItemTap(_ item: LaunchpadItem) {
        guard draggingItem == nil else { return }
        switch item {
        case .app(let app):
            launchApp(app)
        case .folder(let folder):
            openFolder(folder, startRename: false)
        case .empty:
            break
        }
    }

    private func closeOpenFolder() {
        let closingFolder = appStore.openFolder
        withAnimation(LNAnimations.folder) {
            appStore.openFolder = nil
        }
        if let folder = closingFolder,
           appStore.handoffDraggingApp == nil,
           let idx = filteredItems.firstIndex(of: .folder(folder)) {
            isKeyboardNavigationActive = true
            selectedIndex = idx
            let targetPage = idx / config.itemsPerPage
            if targetPage != appStore.currentPage {
                appStore.currentPage = targetPage
            }
        }
        if appStore.handoffDraggingApp == nil {
            focusSearchFieldReliably()
        }
    }

    private func focusSearchFieldReliably() {
        guard !isFolderOpen, !appStore.isSetting else { return }
        // Reset first if SwiftUI held a stale `true` across window orderOut/orderFront cycles.
        if isSearchFieldFocused, !(NSApp.keyWindow?.firstResponder is NSTextView) {
            isSearchFieldFocused = false
            DispatchQueue.main.async {
                isSearchFieldFocused = true
            }
        } else {
            isSearchFieldFocused = true
        }
    }

    private func handleSearchTextChanged(_ newQuery: String) {
        guard !isFolderOpen else { return }
        appStore.currentPage = 0
        if newQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            isKeyboardNavigationActive = false
            selectedIndex = nil
        }
    }

    // MARK: - Monitors & Lifecycle Setup

    private func setupMonitorsAndObservers() {
        setupKeyHandlers()
        setupWindowObservers()
        setupDragMonitors()
        setupModifierFlagsMonitor()
        isKeyboardNavigationActive = false
        clampSelection()
    }

    private func teardownMonitorsAndObservers() {
        springHover.cancel()
        cancelPendingReorder()
        [keyMonitor, handoffEventMonitor, dragEventMonitor, globalMouseUpMonitor, flagsMonitor].forEach { monitor in
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
        [windowObserver, windowHiddenObserver, focusObserver].forEach { observer in
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        keyMonitor = nil
        handoffEventMonitor = nil
        dragEventMonitor = nil
        globalMouseUpMonitor = nil
        flagsMonitor = nil
        windowObserver = nil
        focusObserver = nil
        windowHiddenObserver = nil
    }

    private func setupWindowObservers() {
        if let observer = windowObserver { NotificationCenter.default.removeObserver(observer) }
        windowObserver = NotificationCenter.default.addObserver(forName: .launchpadWindowShown, object: nil, queue: .main) { _ in
            Task { @MainActor in
                isKeyboardNavigationActive = false
                selectedIndex = nil
                focusSearchFieldReliably()
                appStore.preloadVisibleIcons(folderIconSide: max(72, gridMetrics.iconSize))
            }
        }

        if let observer = focusObserver { NotificationCenter.default.removeObserver(observer) }
        focusObserver = NotificationCenter.default.addObserver(forName: .launchpadFocusSearchField, object: nil, queue: .main) { _ in
            Task { @MainActor in
                focusSearchFieldReliably()
            }
        }

        if let observer = windowHiddenObserver { NotificationCenter.default.removeObserver(observer) }
        windowHiddenObserver = NotificationCenter.default.addObserver(forName: .launchpadWindowHidden, object: nil, queue: .main) { _ in
            Task { @MainActor in
                springHover.cancel()
                isSearchFieldFocused = false
                selectedIndex = nil
                isKeyboardNavigationActive = false
                activeScrollSettleToken = UUID()
                isPotentialEmptySpacePan = false
                isPanningEmptySpace = false
                InteractionFlags.isPagingActive = false
                pageIndicatorCoordinator.setPending(nil)
                scrollCoordinator.resetAll()
                mountedCenterPage = 0
                if draggingItem != nil {
                    abortActiveDragCleanly()
                }
            }
        }
    }

    private func setupModifierFlagsMonitor() {
        if let existing = flagsMonitor { NSEvent.removeMonitor(existing) }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { event in
            let isOptionDown = event.modifierFlags.contains(.option)
            if appStore.isOptionFolderMode != isOptionDown {
                appStore.isOptionFolderMode = isOptionDown
            }
            if dragOverlay.isOptionLockMode != isOptionDown {
                dragOverlay.isOptionLockMode = isOptionDown
            }
            return event
        }
    }

    // MARK: - Drag & Handoff Monitors

    private func setupDragMonitors() {
        if let existing = dragEventMonitor { NSEvent.removeMonitor(existing) }
        dragEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
            guard !isHandoffDragging, !isFolderOpen, !appStore.isSetting else {
                return event
            }
            switch event.type {
            case .leftMouseDown:
                guard draggingItem == nil, !isSettlingDrop,
                      event.window == NSApp.keyWindow,
                      event.window?.attachedSheet == nil,
                      NSApp.modalWindow == nil else {
                    return event
                }
                isPotentialEmptySpacePan = false
                isPanningEmptySpace = false
                let localPoint = convertScreenToGrid(NSEvent.mouseLocation)
                if let idx = indexAt(point: localPoint, pageIndex: appStore.currentPage),
                   currentItems.indices.contains(idx),
                   !currentItems[idx].isEmpty,
                   isPointInsideCellVisualRect(localPoint, index: idx, pageIndex: appStore.currentPage) {
                    if appStore.searchText.isEmpty {
                        dragMouseDownItem = currentItems[idx]
                        dragMouseDownLocation = localPoint
                    }
                } else if pages.count > 1,
                          localPoint.y >= 0,
                          localPoint.y <= gridMetrics.containerSize.height,
                          (config.isFullscreen || (localPoint.x >= 0 && localPoint.x <= gridMetrics.containerSize.width)) {
                    // Empty grid slot, inter-icon gap, or (in fullscreen) empty side margin — eligible for click-drag paging.
                    // In windowed mode, stay inside `gridGeo` so outer window-resize borders are never intercepted.
                    isPotentialEmptySpacePan = true
                    emptyPanStartPoint = localPoint
                    emptyPanLastX = localPoint.x
                }
                return event

            case .leftMouseDragged:
                let localPoint = convertScreenToGrid(NSEvent.mouseLocation)
                if draggingItem != nil {
                    applyDragUpdate(at: localPoint)
                    return nil
                }
                if isPanningEmptySpace {
                    let deltaX = localPoint.x - emptyPanLastX
                    emptyPanLastX = localPoint.x
                    let pageWidth = max(1, gridMetrics.effectivePageWidth)
                    applyInteractivePageDelta(deltaX, pageWidth: pageWidth)
                    return nil
                }
                if let candidate = dragMouseDownItem, appStore.searchText.isEmpty {
                    let dist = hypot(localPoint.x - dragMouseDownLocation.x, localPoint.y - dragMouseDownLocation.y)
                    if dist >= dragActivationDistance {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            draggingItem = candidate
                            dragSourceItems = appStore.items
                            dragOverlay.begin(item: candidate, at: localPoint)
                            dragOverlay.isOptionLockMode = appStore.isOptionFolderMode
                        }
                        dragOriginalIndex = appStore.items.firstIndex(of: candidate)
                        isKeyboardNavigationActive = false
                        appStore.isDragCreatingFolder = false
                        appStore.folderCreationTarget = nil
                        dragMouseDownItem = nil
                        applyDragUpdate(at: localPoint)
                        return nil
                    }
                } else if isPotentialEmptySpacePan {
                    let dx = localPoint.x - emptyPanStartPoint.x
                    let dy = localPoint.y - emptyPanStartPoint.y
                    if hypot(dx, dy) >= dragActivationDistance {
                        if abs(dx) >= abs(dy) * 0.65 && pages.count > 1 {
                            let pageWidth = max(1, gridMetrics.effectivePageWidth)
                            isPanningEmptySpace = true
                            isPotentialEmptySpacePan = false
                            emptyPanLastX = localPoint.x
                            beginInteractivePagePan(pageWidth: pageWidth)
                            applyInteractivePageDelta(dx, pageWidth: pageWidth)
                            return nil
                        } else {
                            isPotentialEmptySpacePan = false
                        }
                    }
                }
                return event

            case .leftMouseUp:
                dragMouseDownItem = nil
                isPotentialEmptySpacePan = false
                if draggingItem != nil {
                    finalizeDragOperation()
                    return nil
                }
                if isPanningEmptySpace {
                    finishEmptySpacePan()
                    return nil
                }
                return event

            default:
                return event
            }
        }

        if let existing = globalMouseUpMonitor { NSEvent.removeMonitor(existing) }
        globalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { _ in
            Task { @MainActor in
                isPotentialEmptySpacePan = false
                if handoffEventMonitor != nil {
                    finalizeHandoffDrag()
                } else if draggingItem != nil {
                    finalizeDragOperation()
                } else if isPanningEmptySpace {
                    finishEmptySpacePan()
                }
            }
        }
    }

    private func startHandoffDragIfNeeded(geo: GeometryProxy, metrics: GridMetrics) {
        guard draggingItem == nil, let app = appStore.handoffDraggingApp else { return }
        captureGridGeometry(geo, metrics: metrics)
        resetDragPagingState()

        // Safety guard: if the mouse button was already released while closing the folder,
        // keep the extracted app cleanly on the grid without starting a stuck drag.
        guard (NSEvent.pressedMouseButtons & 1) != 0 else {
            appStore.handoffDraggingApp = nil
            appStore.handoffDragScreenLocation = nil
            appStore.finalizeGridCleanup()
            return
        }

        let screenPoint = appStore.handoffDragScreenLocation ?? NSEvent.mouseLocation
        let localPoint = convertScreenToGrid(screenPoint)

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            draggingItem = .app(app)
            dragSourceItems = appStore.items
            dragOverlay.begin(item: .app(app), at: localPoint)
            dragOverlay.isOptionLockMode = appStore.isOptionFolderMode
        }
        isKeyboardNavigationActive = false
        appStore.isDragCreatingFolder = false
        appStore.folderCreationTarget = nil
        isHandoffDragging = true

        if let existing = handoffEventMonitor { NSEvent.removeMonitor(existing) }
        handoffEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { event in
            switch event.type {
            case .leftMouseDragged:
                let lp = convertScreenToGrid(NSEvent.mouseLocation)
                applyDragUpdate(at: lp)
                return nil
            case .leftMouseUp:
                finalizeHandoffDrag()
                return nil
            default:
                return event
            }
        }

        appStore.handoffDraggingApp = nil
        appStore.handoffDragScreenLocation = nil
    }

    private func finalizeHandoffDrag() {
        guard !isSettlingDrop, draggingItem != nil else { return }
        if isHandoffDragging && pendingDropIndex == nil && !appStore.isDragCreatingFolder {
            pendingDropIndex = indexAt(point: dragOverlay.position, pageIndex: appStore.currentPage)
                ?? predictedDropIndex(for: dragOverlay.position)
        }
        finalizeDragOperation()
        if let monitor = handoffEventMonitor {
            NSEvent.removeMonitor(monitor)
            handoffEventMonitor = nil
        }
    }

    private func abortActiveDragCleanly() {
        springHover.cancel()
        if let monitor = handoffEventMonitor {
            NSEvent.removeMonitor(monitor)
            handoffEventMonitor = nil
        }
        dragMouseDownItem = nil
        draggingItem = nil
        settlingItemID = nil
        dragSourceItems = nil
        pendingDropIndex = nil
        dragOriginalIndex = nil
        isSettlingDrop = false
        dragOverlay.reset()
        clearHoveringState()
        resetDragPagingState()
        appStore.finalizeGridCleanup()
    }

    // MARK: - Core Drag Update, 2-Second Spring-Loaded Folder Trigger & Finalization

    private func applyDragUpdate(at point: CGPoint) {
        dragOverlay.updatePosition(point)

        if let hoveringIndex = indexAt(point: point, pageIndex: appStore.currentPage),
           currentItems.indices.contains(hoveringIndex) {
            if appStore.isOptionFolderMode {
                cancelPendingReorder()
                let isInFolderZone = isPointInFolderHoverZone(
                    point: point,
                    targetIndex: hoveringIndex,
                    pageIndex: appStore.currentPage,
                    isAlreadyTargeted: activeFolderHoverItemID == currentItems[hoveringIndex].id
                )
                if isInFolderZone {
                    handleHoveringLogic(hoveringIndex: hoveringIndex, point: point)
                } else {
                    clearHoveringState()
                }
            } else {
                handleHoveringLogic(hoveringIndex: hoveringIndex, point: point)
            }
        } else {
            clearHoveringState()
        }

        if flipPageIfNeeded(at: point) {
            springHover.cancel()
            cancelPendingReorder()
            clearFolderTargetOnly()
            let nextPending = appStore.isOptionFolderMode ? nil : predictedDropIndex(for: point)
            if pendingDropIndex != nextPending {
                pendingDropIndex = nextPending
            }
        }
    }

    private func handleHoveringLogic(hoveringIndex: Int, point: CGPoint) {
        guard currentItems.indices.contains(hoveringIndex),
              pageOf(index: hoveringIndex) == appStore.currentPage,
              let dragging = draggingItem else {
            clearHoveringState()
            return
        }

        let hoveringItem = currentItems[hoveringIndex]
        let isAlreadyTargeted = (activeFolderHoverItemID == hoveringItem.id)
        let isInFolderZone = isPointInFolderHoverZone(
            point: point,
            targetIndex: hoveringIndex,
            pageIndex: appStore.currentPage,
            isAlreadyTargeted: isAlreadyTargeted
        )

        switch hoveringItem {
        case .app(let targetApp):
            if case .app(let draggedApp) = dragging, draggedApp.id != targetApp.id {
                applyFolderCandidate(
                    draggedApp: draggedApp,
                    targetApp: targetApp,
                    targetFolder: nil,
                    targetItemID: hoveringItem.id,
                    hoveringIndex: hoveringIndex,
                    isInFolderZone: isInFolderZone
                )
            } else {
                clearFolderTargetOnly()
                if !dragging.isFolder {
                    scheduleReorder(to: hoveringIndex)
                } else {
                    commitReorderImmediately(to: hoveringIndex)
                }
            }

        case .folder(let targetFolder):
            if case .app(let draggedApp) = dragging {
                applyFolderCandidate(
                    draggedApp: draggedApp,
                    targetApp: nil,
                    targetFolder: targetFolder,
                    targetItemID: hoveringItem.id,
                    hoveringIndex: hoveringIndex,
                    isInFolderZone: isInFolderZone
                )
            } else {
                clearFolderTargetOnly()
                commitReorderImmediately(to: hoveringIndex)
            }

        case .empty:
            clearFolderTargetOnly()
            commitReorderImmediately(to: hoveringIndex)
        }
    }

    private func applyFolderCandidate(
        draggedApp: AppInfo,
        targetApp: AppInfo?,
        targetFolder: FolderInfo?,
        targetItemID: String,
        hoveringIndex: Int,
        isInFolderZone: Bool
    ) {
        if isInFolderZone {
            cancelPendingReorder()
            if activeFolderHoverItemID != targetItemID { activeFolderHoverItemID = targetItemID }
            if folderHoverCandidateIndex != hoveringIndex { folderHoverCandidateIndex = hoveringIndex }
            if folderHoverTargetFolder?.id != targetFolder?.id { folderHoverTargetFolder = targetFolder }
            if !appStore.isDragCreatingFolder { appStore.isDragCreatingFolder = true }
            if appStore.folderCreationTarget != targetApp { appStore.folderCreationTarget = targetApp }

            // Start/continue the 2.0-second spring-loaded folder dwell timer!
            springHover.updateHover(targetID: targetItemID) {
                triggerSpringLoadedFolderOpen(
                    draggedApp: draggedApp,
                    targetApp: targetApp,
                    targetFolder: targetFolder
                )
            }
        } else {
            clearFolderTargetOnly()
            if appStore.isOptionFolderMode {
                cancelPendingReorder()
            } else {
                scheduleReorder(to: hoveringIndex)
            }
        }
    }

    private func scheduleReorder(to targetIndex: Int) {
        if pendingDropIndex == targetIndex {
            cancelPendingReorder()
            return
        }
        if pendingReorderCandidateIndex == targetIndex && pendingReorderTask != nil {
            return
        }
        cancelPendingReorder()
        pendingReorderCandidateIndex = targetIndex
        pendingReorderTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(reorderDwellDelay))
            guard !Task.isCancelled else { return }
            guard draggingItem != nil, !appStore.isDragCreatingFolder, !appStore.isOptionFolderMode else { return }
            guard pendingReorderCandidateIndex == targetIndex else { return }
            pendingReorderTask = nil
            pendingReorderCandidateIndex = nil
            if pendingDropIndex != targetIndex {
                pendingDropIndex = targetIndex
            }
        }
    }

    private func commitReorderImmediately(to targetIndex: Int) {
        cancelPendingReorder()
        if pendingDropIndex != targetIndex {
            pendingDropIndex = targetIndex
        }
    }

    private func cancelPendingReorder() {
        pendingReorderTask?.cancel()
        pendingReorderTask = nil
        pendingReorderCandidateIndex = nil
    }

    private func clearFolderTargetOnly() {
        springHover.cancel()
        if activeFolderHoverItemID != nil { activeFolderHoverItemID = nil }
        if folderHoverTargetFolder != nil { folderHoverTargetFolder = nil }
        if folderHoverCandidateIndex != nil { folderHoverCandidateIndex = nil }
        if appStore.isDragCreatingFolder { appStore.isDragCreatingFolder = false }
        if appStore.folderCreationTarget != nil { appStore.folderCreationTarget = nil }
    }

    /// Invoked after hovering a dragged app over another app or folder for 2.0 seconds:
    /// opens the folder (creating one first if hovering over an app) and hands off the live drag!
    private func triggerSpringLoadedFolderOpen(
        draggedApp: AppInfo,
        targetApp: AppInfo?,
        targetFolder: FolderInfo?
    ) {
        guard draggingItem == .app(draggedApp), !isSettlingDrop, !isFolderOpen else { return }

        // Cleanly release LaunchpadView's own drag tracking before handing off to FolderView.
        if let monitor = handoffEventMonitor {
            NSEvent.removeMonitor(monitor)
            handoffEventMonitor = nil
        }

        let folderToOpen: FolderInfo
        if let existingFolder = targetFolder {
            folderToOpen = appStore.folders.first(where: { $0.id == existingFolder.id }) ?? existingFolder
            appStore.springCreatedFolderID = nil
        } else if let targetApp {
            let insertAt = appStore.items.firstIndex(where: { $0.appInfoIfApp?.id == targetApp.id })
            folderToOpen = appStore.createSpringFolder(around: targetApp, insertAt: insertAt)
        } else {
            return
        }

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            draggingItem = nil
            dragSourceItems = nil
            pendingDropIndex = nil
            dragOriginalIndex = nil
            isHandoffDragging = false
            dragOverlay.reset()
            clearHoveringState()
            resetDragPagingState()
        }

        appStore.handoffDragScreenLocation = NSEvent.mouseLocation
        appStore.handoffIntoFolderDraggingApp = draggedApp
        openFolder(folderToOpen, startRename: false)
    }

    private func clearHoveringState() {
        cancelPendingReorder()
        clearFolderTargetOnly()
        if pendingDropIndex != nil { pendingDropIndex = nil }
    }

    private func finalizeDragOperation() {
        springHover.cancel()
        guard !isSettlingDrop, let dragging = draggingItem else { return }
        isSettlingDrop = true

        // 1. Option Lock Mode cancelled (no valid folder target): glide continuously back to original slot!
        if appStore.isOptionFolderMode && !appStore.isDragCreatingFolder {
            let originIndex = dragOriginalIndex ?? appStore.items.firstIndex(of: dragging)
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                settlingItemID = dragging.id
                draggingItem = nil
                dragSourceItems = nil
                pendingDropIndex = nil
                dragOriginalIndex = nil
                clearHoveringState()
                resetDragPagingState()
            }

            if let originIndex {
                let targetCenter = cellCenter(for: originIndex, pageIndex: pageOf(index: originIndex))
                animateOverlayLanding(to: targetCenter, fadeIntoFolder: false, runGridCleanup: false)
            } else {
                finishOverlayLandingImmediately(runGridCleanup: false)
            }
            return
        }

        // 2. Quick-drop onto another app (create folder) or onto an existing folder (add to folder):
        //    animate the main grid smoothly closing the vacated gap while the floating icon glides
        //    and scales cleanly into the target folder center!
        if appStore.isDragCreatingFolder, case .app(let draggedApp) = dragging {
            if let targetApp = appStore.folderCreationTarget {
                let insertAt = appStore.items.firstIndex(where: { $0.appInfoIfApp?.id == targetApp.id })
                resetDragPagingState()
                let newFolder: FolderInfo = withAnimation(LNAnimations.layout) {
                    let created = appStore.createFolder(with: [targetApp, draggedApp], insertAt: insertAt, animated: false)
                    draggingItem = nil
                    dragSourceItems = nil
                    pendingDropIndex = nil
                    dragOriginalIndex = nil
                    clearHoveringState()
                    return created
                }
                let folderIndex = appStore.items.firstIndex(where: { $0.folderInfoIfFolder?.id == newFolder.id })
                if let folderIndex {
                    let center = cellCenter(for: folderIndex, pageIndex: pageOf(index: folderIndex))
                    animateOverlayLanding(to: center, fadeIntoFolder: true, runGridCleanup: false)
                } else {
                    finishOverlayLandingImmediately(runGridCleanup: false)
                }
                return
            } else if let targetFolder = folderHoverTargetFolder ?? {
                guard let hoverIdx = folderHoverCandidateIndex ?? indexAt(point: dragOverlay.position, pageIndex: appStore.currentPage),
                      currentItems.indices.contains(hoverIdx),
                      case .folder(let fallbackFolder) = currentItems[hoverIdx] else { return nil }
                return fallbackFolder
            }() {
                resetDragPagingState()
                withAnimation(LNAnimations.layout) {
                    appStore.addAppToFolder(draggedApp, folder: targetFolder, animated: false)
                    draggingItem = nil
                    dragSourceItems = nil
                    pendingDropIndex = nil
                    dragOriginalIndex = nil
                    clearHoveringState()
                }
                let landedFolderIdx = appStore.items.firstIndex(where: { $0.folderInfoIfFolder?.id == targetFolder.id })
                if let landedFolderIdx {
                    let center = cellCenter(for: landedFolderIdx, pageIndex: pageOf(index: landedFolderIdx))
                    animateOverlayLanding(to: center, fadeIntoFolder: true, runGridCleanup: false)
                } else {
                    finishOverlayLandingImmediately(runGridCleanup: false)
                }
                return
            }
            appStore.isDragCreatingFolder = false
            appStore.folderCreationTarget = nil
        }

        // 3. Standard reorder (same-page or cross-page):
        //    Commit layout immediately (without animating surrounding tiles, which already opened the gap),
        //    keep the real landed tile hidden via `settlingItemID`, and continuously glide `dragOverlay`
        //    at 100% full opacity directly from the mouse-release position into the EXACT landed cell!
        let sourceItems = dragSourceItems ?? appStore.items
        guard let sourceIndex = sourceItems.firstIndex(of: dragging) else {
            finishOverlayLandingImmediately(runGridCleanup: true)
            return
        }

        let itemsPerPage = config.itemsPerPage
        let pageStart = appStore.currentPage * itemsPerPage
        let pageEnd = min(pageStart + itemsPerPage, sourceItems.count)
        let lastOnPage = max(pageStart, pageEnd - 1)

        let resolvedTarget: Int = {
            if let pending = pendingDropIndex, pending >= 0, pending < sourceItems.count {
                return pending
            }
            if let candidate = pendingReorderCandidateIndex, candidate >= 0, candidate < sourceItems.count {
                return candidate
            }
            if let idx = indexAt(point: dragOverlay.position, pageIndex: appStore.currentPage),
               idx >= pageStart, idx < pageEnd {
                return idx
            }
            return lastOnPage
        }()

        let boundedTarget = max(0, min(resolvedTarget, max(0, sourceItems.count - 1)))
        let targetPage = boundedTarget / itemsPerPage
        let sourcePage = sourceIndex / itemsPerPage

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            settlingItemID = dragging.id
            draggingItem = nil
            dragSourceItems = nil
            pendingDropIndex = nil
            dragOriginalIndex = nil
            clearHoveringState()
            resetDragPagingState()

            if targetPage == sourcePage {
                appStore.moveItemWithinPage(from: sourceIndex, to: boundedTarget, using: sourceItems, animated: false)
            } else {
                appStore.moveItemAcrossPagesWithCascade(item: dragging, to: boundedTarget, using: sourceItems, animated: false)
            }
        }

        // Look up the EXACT final post-compaction slot so the landing glide aligns 1:1 with the real tile!
        let actualLandedIndex = appStore.items.firstIndex(of: dragging) ?? boundedTarget
        let landedPage = pageOf(index: actualLandedIndex)
        let targetCenter = cellCenter(for: actualLandedIndex, pageIndex: landedPage)

        animateOverlayLanding(to: targetCenter, fadeIntoFolder: false, runGridCleanup: true)
    }

    private func animateOverlayLanding(to targetCenter: CGPoint, fadeIntoFolder: Bool, runGridCleanup: Bool) {
        let animation: Animation = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .linear(duration: 0.01)
            : .spring(response: 0.24, dampingFraction: 0.88)

        withAnimation(animation, completionCriteria: .logicallyComplete) {
            dragOverlay.position = targetCenter
            dragOverlay.scale = fadeIntoFolder ? 0.45 : 1.0
            dragOverlay.opacity = fadeIntoFolder ? 0.0 : 1.0
        } completion: {
            finishOverlayLandingImmediately(runGridCleanup: runGridCleanup)
        }
    }

    private func finishOverlayLandingImmediately(runGridCleanup: Bool) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            draggingItem = nil
            settlingItemID = nil
            dragSourceItems = nil
            pendingDropIndex = nil
            dragOriginalIndex = nil
            isSettlingDrop = false
            dragOverlay.reset()
            clearHoveringState()
            resetDragPagingState()
        }
        if runGridCleanup {
            appStore.finalizeGridCleanup()
        }
        clampSelection()
    }

    // MARK: - Edge Flipping & Coordinate Conversion

    private func convertScreenToGrid(_ screenPoint: CGPoint) -> CGPoint {
        guard let window = NSApp.keyWindow else { return screenPoint }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let windowHeight = window.contentView?.bounds.height ?? window.frame.size.height
        let x = windowPoint.x - gridOriginInWindow.x
        let y = (windowHeight - windowPoint.y) - gridOriginInWindow.y
        return CGPoint(x: x, y: y)
    }

    private func pageOf(index: Int) -> Int {
        index / config.itemsPerPage
    }

    private func cellOrigin(for globalIndex: Int, pageIndex: Int) -> CGPoint {
        let displayedOffset = globalIndex % config.itemsPerPage
        let base = GeometryUtils.cellOrigin(
            for: displayedOffset,
            containerSize: gridMetrics.containerSize,
            pageIndex: pageIndex,
            columnWidth: gridMetrics.columnWidth,
            appHeight: gridMetrics.appHeight,
            columns: config.columns,
            columnSpacing: config.columnSpacing,
            rowSpacing: config.rowSpacing,
            pageSpacing: config.pageSpacing,
            currentPage: appStore.currentPage
        )
        return CGPoint(x: base.x, y: base.y + gridMetrics.verticalTopInset)
    }

    private func cellCenter(for globalIndex: Int, pageIndex: Int) -> CGPoint {
        let origin = cellOrigin(for: globalIndex, pageIndex: pageIndex)
        return CGPoint(x: origin.x + gridMetrics.columnWidth / 2, y: origin.y + gridMetrics.appHeight / 2)
    }

    private func indexAt(point: CGPoint, pageIndex: Int) -> Int? {
        guard pages.indices.contains(pageIndex) else { return nil }
        let pageCount = pages[pageIndex].count
        let adjusted = CGPoint(x: point.x, y: point.y - gridMetrics.verticalTopInset)

        guard let offsetInPage = GeometryUtils.indexAt(
            point: adjusted,
            containerSize: gridMetrics.containerSize,
            pageIndex: pageIndex,
            columnWidth: gridMetrics.columnWidth,
            appHeight: gridMetrics.appHeight,
            columns: config.columns,
            columnSpacing: config.columnSpacing,
            rowSpacing: config.rowSpacing,
            pageSpacing: config.pageSpacing,
            currentPage: appStore.currentPage,
            itemsPerPage: config.itemsPerPage,
            pageItemCount: pageCount
        ) else {
            return nil
        }

        let globalIndex = pageIndex * config.itemsPerPage + offsetInPage
        return currentItems.indices.contains(globalIndex) ? globalIndex : nil
    }

    /// Returns true only when `point` falls inside the visual bounds of the cell at `index`
    /// (excluding inter-column and inter-row spacing gaps, which count as empty grid space).
    private func isPointInsideCellVisualRect(_ point: CGPoint, index: Int, pageIndex: Int) -> Bool {
        let origin = cellOrigin(for: index, pageIndex: pageIndex)
        let rect = CGRect(
            x: origin.x,
            y: origin.y,
            width: gridMetrics.columnWidth,
            height: gridMetrics.appHeight
        )
        return rect.contains(point)
    }

    /// Hit-tests against the actual visual icon position inside a cell (accounting for the
    /// label height below the icon), with slight hysteresis once locked onto a target so
    /// creating or dropping into a folder feels effortless while keeping generous reorder gaps.
    private func isPointInFolderHoverZone(
        point: CGPoint,
        targetIndex: Int,
        pageIndex: Int,
        isAlreadyTargeted: Bool
    ) -> Bool {
        let origin = cellOrigin(for: targetIndex, pageIndex: pageIndex)
        let centerX = origin.x + gridMetrics.columnWidth / 2
        let cellCenterY = origin.y + gridMetrics.appHeight / 2

        let iconCenterY: CGFloat = appStore.showAppNameBelowIcon
            ? max(origin.y + gridMetrics.iconSize / 2, cellCenterY - 12)
            : cellCenterY

        let hysteresis: CGFloat = isAlreadyTargeted ? 6 : 0
        let baseWidth: CGFloat
        let baseHeight: CGFloat
        if appStore.isOptionFolderMode {
            baseWidth = min(gridMetrics.columnWidth + config.columnSpacing * 0.6, max(gridMetrics.iconSize * 1.2, 64))
            baseHeight = min(gridMetrics.appHeight + config.rowSpacing * 0.6, max(gridMetrics.iconSize * 1.2, 64))
        } else {
            baseWidth = min(gridMetrics.columnWidth * 0.90, max(gridMetrics.iconSize * 1.04, 56))
            baseHeight = min(gridMetrics.appHeight * 0.88, max(gridMetrics.iconSize * 1.04, 56))
        }

        let width = baseWidth + hysteresis * 2
        let height = baseHeight + hysteresis * 2
        let rect = CGRect(
            x: centerX - width / 2,
            y: iconCenterY - height / 2,
            width: width,
            height: height
        )
        return rect.contains(point)
    }

    private func flipPageIfNeeded(at point: CGPoint) -> Bool {
        let edgeMargin = config.pageNavigation.edgeFlipMargin
        let pageWidth = max(1, gridMetrics.effectivePageWidth)
        pageFlipCooldown.interval = config.pageNavigation.autoFlipInterval
        guard pageFlipCooldown.canFlip() else { return false }

        if point.x <= edgeMargin && appStore.currentPage > 0 {
            if performSmoothPageFlipDuringDrag(to: appStore.currentPage - 1, pageWidth: pageWidth) {
                pageFlipCooldown.recordFlip()
                return true
            }
        } else if point.x >= gridMetrics.containerSize.width - edgeMargin {
            let nextPage = appStore.currentPage + 1
            let storePages = max(1, (appStore.items.count + config.itemsPerPage - 1) / config.itemsPerPage)
            if nextPage >= storePages {
                if appStore.createNewPageForDrag() {
                    dragSourceItems = appStore.items
                }
            }
            let maxPage = max(0, (max(appStore.items.count, 1) - 1) / config.itemsPerPage)
            let targetPage = min(nextPage, maxPage)
            if performSmoothPageFlipDuringDrag(to: targetPage, pageWidth: pageWidth) {
                pageFlipCooldown.recordFlip()
                return true
            }
        }
        return false
    }

    private func predictedDropIndex(for point: CGPoint) -> Int? {
        if let direct = indexAt(point: point, pageIndex: appStore.currentPage) {
            return direct
        }
        let itemsPerPage = config.itemsPerPage
        let effectiveCount = max(currentItems.count, appStore.items.count)
        guard effectiveCount > 0 else { return nil }
        let start = appStore.currentPage * itemsPerPage
        let end = min(start + itemsPerPage, effectiveCount)
        return point.x <= gridMetrics.containerSize.width / 2 ? start : max(start, end - 1)
    }

    private func performSmoothPageFlipDuringDrag(to targetPage: Int, pageWidth: CGFloat) -> Bool {
        let sourcePage = appStore.currentPage
        guard targetPage != sourcePage else { return false }

        let settleToken = UUID()
        activeScrollSettleToken = settleToken
        InteractionFlags.isPagingActive = true
        scrollCoordinator.finishInteractiveGesture()

        let transitionalOffset = CGFloat(targetPage - sourcePage) * pageWidth
        var tx = Transaction(animation: nil)
        tx.disablesAnimations = true
        withTransaction(tx) {
            appStore.currentPage = targetPage
            scrollCoordinator.publishImmediately(transitionalOffset)
        }

        withAnimation(LNAnimations.smooth, completionCriteria: .logicallyComplete) {
            scrollCoordinator.publishImmediately(0)
        } completion: {
            if activeScrollSettleToken == settleToken {
                InteractionFlags.isPagingActive = false
                mountedCenterPage = targetPage
            }
        }
        return true
    }

    private func resetDragPagingState() {
        pageFlipCooldown.reset()
        activeScrollSettleToken = UUID()
        isHandoffDragging = false
        isPotentialEmptySpacePan = false
        isPanningEmptySpace = false
        InteractionFlags.isPagingActive = false
        pageIndicatorCoordinator.setPending(nil)
        scrollCoordinator.resetAll()
        mountedCenterPage = appStore.currentPage
    }

    // MARK: - Zero-Diff 120Hz Interactive Paging (Trackpad Swipe & Empty-Space Drag)

    private func beginInteractivePagePan(pageWidth: CGFloat) {
        activeScrollSettleToken = UUID()
        // If interrupting an in-flight settle glide, commit the settled destination first.
        if let pendingPage = scrollCoordinator.pendingSettleTargetPage {
            commitSettledPageImmediately(pendingPage)
        } else {
            let currentOffset = scrollCoordinator.renderedOffset
            if currentOffset <= -pageWidth / 2 {
                let next = min(appStore.currentPage + 1, max(0, pages.count - 1))
                commitSettledPageImmediately(next)
            } else if currentOffset >= pageWidth / 2 {
                let prev = max(appStore.currentPage - 1, 0)
                commitSettledPageImmediately(prev)
            }
        }
        InteractionFlags.isPagingActive = true
        scrollCoordinator.beginInteractiveGesture()
    }

    private func applyInteractivePageDelta(_ delta: CGFloat, pageWidth: CGFloat) {
        InteractionFlags.isPagingActive = true
        scrollCoordinator.accumulatedScrollX += delta
        var proposed = scrollCoordinator.accumulatedScrollX
        let atFirst = appStore.currentPage <= 0
        let atLast = appStore.currentPage >= max(0, pages.count - 1)

        func rubberband(_ x: CGFloat, limit: CGFloat) -> CGFloat {
            let d = abs(x)
            return ((0.55 * d) / (d + limit)) * (x >= 0 ? 1 : -1) * limit
        }

        if atFirst && proposed > 0 {
            proposed = rubberband(proposed, limit: pageWidth)
        } else if atLast && proposed < 0 {
            proposed = rubberband(proposed, limit: pageWidth)
        } else {
            proposed = max(-pageWidth, min(pageWidth, proposed))
        }
        scrollCoordinator.recordDelta(delta, proposedOffset: proposed)
    }

    private func settleInteractivePagePan(pageWidth: CGFloat, distanceThreshold: CGFloat) {
        let settleToken = activeScrollSettleToken
        let total = scrollCoordinator.accumulatedScrollX
        let velocity = scrollCoordinator.recentVelocityX

        let isFastNextFlick = velocity <= -flickVelocityThreshold && total < -16
        let isFastPrevFlick = velocity >= flickVelocityThreshold && total > 16

        let oldPage = appStore.currentPage
        let targetPage: Int
        if total <= -distanceThreshold || isFastNextFlick {
            targetPage = min(oldPage + 1, max(0, pages.count - 1))
        } else if total >= distanceThreshold || isFastPrevFlick {
            targetPage = max(oldPage - 1, 0)
        } else {
            targetPage = oldPage
        }

        // ZERO-DIFF SETTLE ANIMATION:
        // Glide `scrollCoordinator.renderedOffset` smoothly to the target page offset FIRST
        // (ZERO `LaunchpadView.body` evaluations, ZERO view creation/destruction during the entire slide!),
        // then commit `currentPage` + `mountedCenterPage` atomically once resting!
        let targetOffset = CGFloat(oldPage - targetPage) * pageWidth
        scrollCoordinator.finishInteractiveGesture()

        if abs(scrollCoordinator.renderedOffset - targetOffset) < 0.5 {
            InteractionFlags.isPagingActive = false
            commitSettledPageImmediately(targetPage)
            return
        }

        scrollCoordinator.pendingSettleTargetPage = targetPage
        pageIndicatorCoordinator.setPending(targetPage)

        withAnimation(LNAnimations.smooth, completionCriteria: .logicallyComplete) {
            scrollCoordinator.publishImmediately(targetOffset)
        } completion: {
            guard activeScrollSettleToken == settleToken else { return }
            InteractionFlags.isPagingActive = false
            commitSettledPageImmediately(targetPage)
        }
    }

    private func finishEmptySpacePan() {
        isPanningEmptySpace = false
        isPotentialEmptySpacePan = false
        lastEmptySpacePanEndUptime = ProcessInfo.processInfo.systemUptime
        let pageWidth = max(1, gridMetrics.effectivePageWidth)
        settleInteractivePagePan(pageWidth: pageWidth, distanceThreshold: pageWidth * 0.15)
    }

    private func handleScroll(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        isMomentum: Bool,
        isPrecise: Bool,
        pageWidth: CGFloat
    ) {
        guard !isFolderOpen, !appStore.isSetting, !isPanningEmptySpace else { return }

        if !isPrecise {
            let primaryDelta = abs(deltaX) >= abs(deltaY) ? deltaX : -deltaY
            guard primaryDelta != 0 else { return }
            let direction = primaryDelta > 0 ? 1 : -1
            if wheelLastDirection != direction { wheelAccumulatedSinceFlip = 0 }
            wheelLastDirection = direction
            wheelAccumulatedSinceFlip += abs(primaryDelta)

            let threshold: CGFloat = 2.0 / CGFloat(max(appStore.scrollSensitivity, 0.01) / 0.15)
            let now = ProcessInfo.processInfo.systemUptime
            if wheelAccumulatedSinceFlip >= threshold {
                if (now - wheelLastFlipUptime) < wheelFlipCooldown { return }
                if direction > 0 { navigateToNextPage() } else { navigateToPreviousPage() }
                wheelLastFlipUptime = now
                wheelAccumulatedSinceFlip = 0
            }
            return
        }

        if isMomentum { return }
        let delta = abs(deltaX) >= abs(deltaY) ? deltaX : -deltaY

        switch phase {
        case .began:
            beginInteractivePagePan(pageWidth: pageWidth)

        case .changed:
            applyInteractivePageDelta(delta, pageWidth: pageWidth)

        case .ended, .cancelled:
            let threshold = pageWidth * (0.0225 / max(appStore.scrollSensitivity, 0.005))
            settleInteractivePagePan(pageWidth: pageWidth, distanceThreshold: threshold)

        default:
            break
        }
    }

    private func commitSettledPageImmediately(_ targetPage: Int) {
        scrollCoordinator.pendingSettleTargetPage = nil
        pageIndicatorCoordinator.setPending(nil)
        var tx = Transaction(animation: nil)
        tx.disablesAnimations = true
        withTransaction(tx) {
            if appStore.currentPage != targetPage {
                appStore.currentPage = targetPage
            }
            if mountedCenterPage != targetPage {
                mountedCenterPage = targetPage
            }
            scrollCoordinator.publishImmediately(0)
        }
    }

    // MARK: - Page & Keyboard Navigation

    private func navigateToPage(_ targetPage: Int, animated: Bool = true) {
        let total = max(1, pages.count)
        let clamped = max(0, min(targetPage, total - 1))

        // Commit any in-flight settle glide before starting the next navigation so rapid wheel ticks work cleanly.
        if let pending = scrollCoordinator.pendingSettleTargetPage {
            activeScrollSettleToken = UUID()
            InteractionFlags.isPagingActive = false
            commitSettledPageImmediately(pending)
        }

        guard clamped != appStore.currentPage else { return }

        if animated {
            let pageWidth = max(1, gridMetrics.effectivePageWidth)
            let oldPage = appStore.currentPage
            // For adjacent jumps (wheel / Tab / dot click), use the exact same zero-diff GPU glide!
            if abs(clamped - oldPage) == 1 && pageWidth > 1 {
                let settleToken = UUID()
                activeScrollSettleToken = settleToken
                scrollCoordinator.pendingSettleTargetPage = clamped
                pageIndicatorCoordinator.setPending(clamped)
                InteractionFlags.isPagingActive = true
                let targetOffset = CGFloat(oldPage - clamped) * pageWidth

                withAnimation(LNAnimations.smooth, completionCriteria: .logicallyComplete) {
                    scrollCoordinator.publishImmediately(targetOffset)
                } completion: {
                    guard activeScrollSettleToken == settleToken else { return }
                    InteractionFlags.isPagingActive = false
                    commitSettledPageImmediately(clamped)
                }
            } else {
                withAnimation(LNAnimations.smooth) {
                    appStore.currentPage = clamped
                    mountedCenterPage = clamped
                }
            }
        } else {
            commitSettledPageImmediately(clamped)
        }

        if isKeyboardNavigationActive {
            selectedIndex = firstNonEmptyIndex(onPage: clamped)
        }
    }

    private func navigateToNextPage() {
        let base = scrollCoordinator.pendingSettleTargetPage ?? appStore.currentPage
        navigateToPage(base + 1)
    }

    private func navigateToPreviousPage() {
        let base = scrollCoordinator.pendingSettleTargetPage ?? appStore.currentPage
        navigateToPage(base - 1)
    }

    private func setupKeyHandlers() {
        if let monitor = keyMonitor { NSEvent.removeMonitor(monitor) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handleKeyEvent(event)
        }
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        guard !appStore.isSetting else { return event }
        if isFolderOpen { return event }

        let code = event.keyCode
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f":
                focusSearchFieldReliably()
                return nil
            case ",":
                appStore.isSetting = true
                return nil
            case "r":
                appStore.refresh()
                return nil
            case let char? where appStore.searchText.isEmpty && char.count == 1 && ("1"..."9").contains(char):
                if let digit = Int(char), digit - 1 < pages.count {
                    navigateToPage(digit - 1)
                    return nil
                }
            default:
                break
            }
        }

        if code == 53 {
            if !appStore.searchText.isEmpty {
                if isIMEComposing() { return event }
                appStore.searchText = ""
                isKeyboardNavigationActive = false
                selectedIndex = nil
                focusSearchFieldReliably()
                return nil
            }
            AppDelegate.shared?.requestHideWindow()
            return nil
        }

        guard !filteredItems.isEmpty else { return event }

        if draggingItem != nil {
            switch code {
            case 123, 124, 125, 126, 48, 36: return nil
            default: return event
            }
        }

        if code == 36 {
            if isSearchFieldFocused && isIMEComposing() { return event }
            if !isKeyboardNavigationActive {
                if !appStore.searchText.isEmpty, let first = firstNonEmptyIndex(onPage: 0) {
                    launchOrOpen(at: first)
                    return nil
                }
                isKeyboardNavigationActive = true
                selectedIndex = firstNonEmptyIndex(onPage: appStore.currentPage)
                return nil
            }
            if let idx = selectedIndex {
                launchOrOpen(at: idx)
                return nil
            }
            return event
        }

        if code == 48 {
            if !isKeyboardNavigationActive {
                isKeyboardNavigationActive = true
                selectedIndex = firstNonEmptyIndex(onPage: appStore.currentPage)
                return nil
            }
            if flags.contains(.shift) {
                navigateToPreviousPage()
            } else {
                navigateToNextPage()
            }
            selectedIndex = firstNonEmptyIndex(onPage: appStore.currentPage)
            return nil
        }

        if flags.contains(.shift) && isKeyboardNavigationActive {
            if code == 123 {
                navigateToPreviousPage()
                selectedIndex = firstNonEmptyIndex(onPage: appStore.currentPage)
                return nil
            } else if code == 124 {
                navigateToNextPage()
                selectedIndex = firstNonEmptyIndex(onPage: appStore.currentPage)
                return nil
            }
        }

        if code == 125 {
            if isSearchFieldFocused && isIMEComposing() { return event }
            if !isKeyboardNavigationActive {
                isKeyboardNavigationActive = true
                selectedIndex = firstNonEmptyIndex(onPage: appStore.currentPage)
                return nil
            }
            moveSelection(dx: 0, dy: 1)
            return nil
        }

        if code == 126 {
            guard isKeyboardNavigationActive else { return event }
            if let idx = selectedIndex, ((idx % config.itemsPerPage) / config.columns) == 0 {
                isKeyboardNavigationActive = false
                selectedIndex = nil
                focusSearchFieldReliably()
                return nil
            }
            moveSelection(dx: 0, dy: -1)
            return nil
        }

        if !flags.contains(.shift), let (dx, dy) = arrowDelta(for: code) {
            guard isKeyboardNavigationActive else { return event }
            moveSelection(dx: dx, dy: dy)
            return nil
        }

        return event
    }

    private func launchOrOpen(at index: Int) {
        guard filteredItems.indices.contains(index) else { return }
        let item = filteredItems[index]
        guard !item.isEmpty else { return }
        if case .folder = item {
            appStore.openFolderActivatedByKeyboard = true
        }
        handleItemTap(item)
    }

    private func firstNonEmptyIndex(onPage page: Int) -> Int? {
        let start = page * config.itemsPerPage
        let end = min(start + config.itemsPerPage, filteredItems.count)
        guard start < end else { return filteredItems.indices.first(where: { !filteredItems[$0].isEmpty }) }
        return (start..<end).first(where: { !filteredItems[$0].isEmpty })
    }

    private func moveSelection(dx: Int, dy: Int) {
        guard let current = selectedIndex else { return }
        let itemsPerPage = config.itemsPerPage
        let columns = config.columns

        if dy == 0 {
            var probe = current + dx
            while filteredItems.indices.contains(probe) {
                if !filteredItems[probe].isEmpty {
                    selectedIndex = probe
                    let targetPage = probe / itemsPerPage
                    if targetPage != appStore.currentPage {
                        navigateToPage(targetPage, animated: true)
                    }
                    return
                }
                probe += dx
            }
        } else {
            let page = current / itemsPerPage
            let pageStart = page * itemsPerPage
            let pageEnd = min(pageStart + itemsPerPage, filteredItems.count)
            let localOffset = current - pageStart
            let targetRow = (localOffset / columns) + dy
            let targetCol = localOffset % columns
            guard targetRow >= 0, targetRow < config.rows else { return }

            let candidate = pageStart + targetRow * columns + targetCol
            if candidate < pageEnd, !filteredItems[candidate].isEmpty {
                selectedIndex = candidate
                return
            }
            let rowStart = pageStart + targetRow * columns
            let rowEnd = min(rowStart + columns, pageEnd)
            if rowStart < rowEnd,
               let fallback = (rowStart..<rowEnd).reversed().first(where: { !filteredItems[$0].isEmpty }) {
                selectedIndex = fallback
            }
        }
    }

    private func clampSelection() {
        guard isKeyboardNavigationActive else { return }
        guard let idx = selectedIndex, filteredItems.indices.contains(idx), !filteredItems[idx].isEmpty else {
            selectedIndex = firstNonEmptyIndex(onPage: appStore.currentPage)
            return
        }
        let page = idx / config.itemsPerPage
        if page != appStore.currentPage {
            navigateToPage(page, animated: true)
        }
    }

    private func isIMEComposing() -> Bool {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return editor.hasMarkedText()
    }
}

// MARK: - Zero-Rebuild 120Hz Scroll Offset ViewModifier

/// Observes `ScrollInteractionCoordinator` solely to update `.offset(x:)` on the already-built
/// horizontal page track without ever re-invoking `ForEach`, `LazyVGrid`, or tile builders!
private struct ScrollOffsetModifier: ViewModifier {
    @ObservedObject var scrollCoordinator: ScrollInteractionCoordinator
    let baseOffset: CGFloat

    func body(content: Content) -> some View {
        content.offset(x: baseOffset + scrollCoordinator.renderedOffset)
    }
}

// MARK: - Equatable Per-Page Grid Subview (Eliminates Cross-Page Re-Diffs & Structural Destruction)

private struct LaunchpadPageGrid: View, Equatable {
    let pageIndex: Int
    let pageItems: [LaunchpadItem]
    let config: GridConfig
    let metrics: GridMetrics
    let showAppNameBelowIcon: Bool
    let shouldAllowHover: Bool
    let selectedLocalOffset: Int?
    let hiddenTileID: String?
    let isDragCreatingFolder: Bool
    let folderCreationTargetID: String?
    let folderHoverLocalOffset: Int?
    let springHoverTargetID: String?
    let springHoverToken: UUID
    let springHoverDuration: TimeInterval
    let animateLayout: Bool
    let folders: [FolderInfo]

    let onTapItem: (LaunchpadItem) -> Void
    let onOpenApp: (AppInfo) -> Void
    let onMoveAppToFolder: (AppInfo, FolderInfo) -> Void
    let onHideApp: (AppInfo) -> Void
    let onOpenFolder: (FolderInfo, Bool) -> Void
    let onDissolveFolder: (FolderInfo) -> Void

    static func == (lhs: LaunchpadPageGrid, rhs: LaunchpadPageGrid) -> Bool {
        lhs.pageIndex == rhs.pageIndex &&
        lhs.config == rhs.config &&
        lhs.metrics == rhs.metrics &&
        lhs.showAppNameBelowIcon == rhs.showAppNameBelowIcon &&
        lhs.shouldAllowHover == rhs.shouldAllowHover &&
        lhs.selectedLocalOffset == rhs.selectedLocalOffset &&
        lhs.hiddenTileID == rhs.hiddenTileID &&
        lhs.isDragCreatingFolder == rhs.isDragCreatingFolder &&
        lhs.folderCreationTargetID == rhs.folderCreationTargetID &&
        lhs.folderHoverLocalOffset == rhs.folderHoverLocalOffset &&
        lhs.springHoverTargetID == rhs.springHoverTargetID &&
        (lhs.springHoverTargetID == nil || lhs.springHoverToken == rhs.springHoverToken) &&
        lhs.animateLayout == rhs.animateLayout &&
        lhs.folders.count == rhs.folders.count &&
        zip(lhs.folders, rhs.folders).allSatisfy { $0.id == $1.id && $0.name == $1.name } &&
        lhs.pageItems.count == rhs.pageItems.count &&
        zip(lhs.pageItems, rhs.pageItems).allSatisfy { $0.isVisuallyEquivalent(to: $1) }
    }

    var body: some View {
        let pageOrderKey = pageItems.map(\.id)

        LazyVGrid(columns: config.gridItems, spacing: config.rowSpacing) {
            ForEach(Array(pageItems.enumerated()), id: \.element.id) { localOffset, item in
                if case .empty = item {
                    Color.clear
                        .frame(height: metrics.appHeight)
                } else {
                    let isHiddenTile = (hiddenTileID == item.id)
                    let isCenterTarget: Bool = {
                        guard isDragCreatingFolder else { return false }
                        switch item {
                        case .app(let app):
                            return folderCreationTargetID == app.id
                        case .folder:
                            return folderHoverLocalOffset == localOffset
                        case .empty:
                            return false
                        }
                    }()
                    let cueToken: UUID? = (springHoverTargetID == item.id) ? springHoverToken : nil

                    LaunchpadItemButton(
                        item: item,
                        iconSize: metrics.iconSize,
                        labelWidth: metrics.labelWidth,
                        isSelected: selectedLocalOffset == localOffset,
                        showAppNameBelowIcon: showAppNameBelowIcon,
                        shouldAllowHover: shouldAllowHover,
                        externalScale: isCenterTarget ? 1.2 : nil,
                        springHoverCueToken: cueToken,
                        springHoverDuration: springHoverDuration,
                        onTap: { onTapItem(item) }
                    )
                    .equatable()
                    .frame(height: metrics.appHeight)
                    .id(item.id)
                    .opacity(isHiddenTile ? 0 : 1)
                    .allowsHitTesting(!isHiddenTile)
                    .contextMenu {
                        contextMenuContent(for: item)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(animateLayout ? LNAnimations.layout : nil, value: pageOrderKey)
    }

    @ViewBuilder
    private func contextMenuContent(for item: LaunchpadItem) -> some View {
        switch item {
        case .app(let app):
            Button {
                onOpenApp(app)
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

            if !folders.isEmpty {
                Divider()
                Menu {
                    ForEach(folders) { folder in
                        Button {
                            onMoveAppToFolder(app, folder)
                        } label: {
                            Label(folder.name, systemImage: "folder")
                        }
                    }
                } label: {
                    Label(NSLocalizedString("MoveToFolder", comment: "Move to Folder"), systemImage: "folder.badge.plus")
                }
            }

            Divider()

            Button(role: .destructive) {
                onHideApp(app)
            } label: {
                Label(NSLocalizedString("HideApp", comment: "Hide App"), systemImage: "eye.slash")
            }

        case .folder(let folder):
            Button {
                onOpenFolder(folder, false)
            } label: {
                Label(NSLocalizedString("OpenFolder", comment: "Open Folder"), systemImage: "folder")
            }

            Button {
                onOpenFolder(folder, true)
            } label: {
                Label(NSLocalizedString("RenameFolder", comment: "Rename Folder"), systemImage: "pencil")
            }

            Divider()

            Button(role: .destructive) {
                onDissolveFolder(folder)
            } label: {
                Label(NSLocalizedString("DissolveFolder", comment: "Ungroup Folder"), systemImage: "rectangle.stack.badge.minus")
            }

        case .empty:
            EmptyView()
        }
    }
}
