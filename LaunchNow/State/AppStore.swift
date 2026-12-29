import AppKit
import Combine
import Foundation
import SwiftData
import SwiftUI

/// Slim, modular coordinator connecting AppSettings, LayoutEngine, PersistenceService,
/// AppScannerService, SearchService, and IconCacheService.
@MainActor
final class AppStore: ObservableObject {

    // MARK: - Sub-Stores & Services

    let settings: AppSettings
    let persistence: PersistenceService
    let searchService: SearchService
    let iconCache: IconCacheService
    private let watcher = AppDirectoryWatcher()

    // MARK: - Core Data State

    /// Canonical deduplicated list of ALL discovered installed apps (including apps inside folders).
    @Published private(set) var apps: [AppInfo] = []
    @Published private(set) var folders: [FolderInfo] = []
    @Published private(set) var items: [LaunchpadItem] = []
    @Published private(set) var filteredItems: [LaunchpadItem] = []

    // MARK: - UI Navigation & Transient State

    @Published var currentPage: Int = 0
    @Published var searchText: String = ""
    @Published var isSetting: Bool = false
    @Published var showWelcomeSheet: Bool = false
    @Published var referenceContentSize: CGSize = .zero

    @Published var openFolder: FolderInfo? = nil {
        didSet {
            if oldValue != nil && openFolder == nil {
                isFolderNameEditing = false
                openFolderActivatedByKeyboard = false
                openFolderShouldStartRename = false
                if handoffDraggingApp == nil && handoffIntoFolderDraggingApp == nil {
                    handoffDragScreenLocation = nil
                }
            }
        }
    }
    @Published var openFolderActivatedByKeyboard: Bool = false
    @Published var openFolderShouldStartRename: Bool = false
    @Published var isFolderNameEditing: Bool = false

    // Cross-surface drag handoff (FolderView -> LaunchpadView AND LaunchpadView -> FolderView)
    @Published var handoffDraggingApp: AppInfo? = nil
    @Published var handoffIntoFolderDraggingApp: AppInfo? = nil
    @Published var handoffDragScreenLocation: CGPoint? = nil
    /// Tracks a temporary 1-app folder created by 2s hover over an app so dragging back out dissolves it cleanly.
    var springCreatedFolderID: String? = nil

    // Folder hover creation target (published discretely only when hover target changes)
    @Published var isDragCreatingFolder: Bool = false
    @Published var folderCreationTarget: AppInfo? = nil
    @Published var isOptionFolderMode: Bool = false

    /// Incremented only when layout metadata requires a lightweight UI sync.
    @Published private(set) var layoutVersion: UInt64 = 0

    // MARK: - Constants & Internal Tracking

    let itemsPerPage: Int = 35
    private var isConfigured = false
    private var hasLoadedPersistedOrder = false
    private var activeScanTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var pendingNewPage: (pageIndex: Int, itemCount: Int)? = nil
    private var hasUnsavedChanges = false

    // MARK: - Convenience Forwarding Properties (for clean view bindings)

    var isFullscreenMode: Bool {
        get { settings.isFullscreenMode }
        set { settings.isFullscreenMode = newValue }
    }

    var scrollSensitivity: Double {
        get { settings.scrollSensitivity }
        set { settings.scrollSensitivity = newValue }
    }

    var iconScale: Double {
        get { settings.iconScale }
        set { settings.iconScale = newValue }
    }

    var showAppNameBelowIcon: Bool {
        get { settings.showAppNameBelowIcon }
        set { settings.showAppNameBelowIcon = newValue }
    }

    var isGlobalPinchEnabled: Bool {
        get { settings.isGlobalPinchEnabled }
        set { settings.isGlobalPinchEnabled = newValue }
    }

    var materialOpacity: Double {
        get { settings.materialOpacity }
        set { settings.materialOpacity = newValue }
    }

    var defaultSearchPaths: [String] {
        get { settings.defaultSearchPaths }
        set { settings.defaultSearchPaths = newValue }
    }

    var customSearchPaths: [String] {
        get { settings.customSearchPaths }
        set { settings.customSearchPaths = newValue }
    }

    var hiddenAppPaths: Set<String> {
        get { settings.hiddenAppPaths }
        set { settings.hiddenAppPaths = newValue }
    }

    // MARK: - Init

    init(
        settings: AppSettings? = nil,
        persistence: PersistenceService? = nil,
        searchService: SearchService? = nil,
        iconCache: IconCacheService? = nil
    ) {
        self.settings = settings ?? AppSettings()
        self.persistence = persistence ?? PersistenceService()
        self.searchService = searchService ?? SearchService()
        self.iconCache = iconCache ?? .shared
        bindSettingsChanges()
        bindSearch()
    }

    deinit {
        watcher.stop()
    }

    // MARK: - Configuration & Startup

    func configure(modelContext: ModelContext) {
        persistence.configure(modelContext: modelContext)
        isConfigured = true
        loadPersistedOrderIfNeeded()
    }

    func performInitialLoadAndScan() {
        loadPersistedOrderIfNeeded()
        startAutoRescan()

        if items.isEmpty {
            // Fresh install: scan immediately at high priority.
            rescanPreservingOrder(priority: .userInitiated)
        } else {
            // Warm persisted layout already visible: defer background filesystem reconciliation
            // briefly so the user's first page swipe has zero CPU/UI contention!
            activeScanTask?.cancel()
            let paths = settings.effectiveSearchPaths
            activeScanTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.8))
                guard !Task.isCancelled else { return }
                let scannedApps = await Task.detached(priority: .background) {
                    await AppScannerService.scanApplications(in: paths)
                }.value
                guard !Task.isCancelled, let self else { return }
                // Never apply background scan diffs mid-swipe — wait briefly until resting.
                while InteractionFlags.isPagingActive && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(120))
                }
                guard !Task.isCancelled else { return }
                self.applyScannedApps(scannedApps)
            }
        }
    }

    /// Lightweight preparation when window is dismissed — saves only if dirty, NEVER clears icon cache!
    func handleWindowDidHide() {
        if let springID = springCreatedFolderID {
            cancelSpringCreatedFolderIfNeeded(folderID: springID)
        }
        handoffDraggingApp = nil
        handoffIntoFolderDraggingApp = nil
        handoffDragScreenLocation = nil
        isSetting = false
        openFolder = nil
        if !searchText.isEmpty {
            searchText = ""
        }
        currentPage = 0
        if hasUnsavedChanges {
            flushPersistence()
        }
    }

    func flushPersistence() {
        guard !items.isEmpty else { return }
        persistence.saveImmediately(items: items, folders: folders, itemsPerPage: itemsPerPage)
        hasUnsavedChanges = false
    }

    // MARK: - Bindings

    private func bindSettingsChanges() {
        // Forward ONLY visual layout settings that affect LaunchpadView rendering so unrelated
        // toggles (menu bar icon, hotkey, login item, background start) never re-evaluate the grid!
        Publishers.Merge4(
            settings.$isFullscreenMode.dropFirst().map { _ in () },
            settings.$iconScale.dropFirst().map { _ in () },
            settings.$showAppNameBelowIcon.dropFirst().map { _ in () },
            settings.$materialOpacity.dropFirst().map { _ in () }
        )
        .sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        .store(in: &cancellables)

        // When search directories change, restart watcher and rescan cleanly.
        Publishers.CombineLatest(settings.$defaultSearchPaths, settings.$customSearchPaths)
            .dropFirst()
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self, self.isConfigured else { return }
                self.restartAutoRescan()
                self.rescanPreservingOrder()
            }
            .store(in: &cancellables)
    }

    private func bindSearch() {
        $searchText
            .removeDuplicates()
            .sink { [weak self] query in
                guard let self else { return }
                self.scheduleFilterUpdate(query: query)
            }
            .store(in: &cancellables)
    }

    // MARK: - Loading & Scanning

    private func loadPersistedOrderIfNeeded() {
        guard isConfigured, !hasLoadedPersistedOrder else { return }
        hasLoadedPersistedOrder = true

        guard let loaded = persistence.loadLayout(
            knownApps: apps,
            hiddenPaths: settings.hiddenAppPaths,
            itemsPerPage: itemsPerPage
        ) else {
            return
        }

        // Seed `apps` from persisted layout so icons & search are usable immediately before background scan finishes.
        if apps.isEmpty {
            var seeded: [AppInfo] = []
            for item in loaded.items {
                if case let .app(app) = item { seeded.append(app) }
            }
            for folder in loaded.folders {
                seeded.append(contentsOf: folder.apps)
            }
            apps = LayoutEngine.deduplicateApps(seeded, preferLatest: true)
        }

        folders = loaded.folders
        items = loaded.items
        filteredItems = searchText.isEmpty ? loaded.items : filteredItems
        rebuildSearchIndexAsync()
        preloadVisibleIcons()
    }

    /// Scans all configured search paths off the main thread and reconciles results without disrupting user layout.
    func rescanPreservingOrder(priority: TaskPriority = .userInitiated) {
        activeScanTask?.cancel()
        let paths = settings.effectiveSearchPaths

        activeScanTask = Task { [weak self] in
            let scannedApps = await Task.detached(priority: priority) {
                await AppScannerService.scanApplications(in: paths)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.applyScannedApps(scannedApps)
        }
    }

    /// Manual full refresh (from Settings or ⌘R): clears icon caches and rescans all applications cleanly.
    func refresh() {
        iconCache.clearAll()
        openFolder = nil
        if !searchText.isEmpty { searchText = "" }
        currentPage = 0
        bumpLayoutVersion()
        rescanPreservingOrder()
    }

    private func applyScannedApps(_ scannedApps: [AppInfo]) {
        let deduplicated = LayoutEngine.deduplicateApps(scannedApps, preferLatest: true)
        apps = deduplicated

        let result = LayoutEngine.reconcileScannedApps(
            currentItems: items,
            currentFolders: folders,
            scannedApps: deduplicated,
            hiddenPaths: settings.hiddenAppPaths,
            preferredPage: currentPage,
            itemsPerPage: itemsPerPage
        )

        let itemsChanged = !elementsVisuallyEqual(items, result.items)
        let foldersChanged = !foldersVisuallyEqual(folders, result.folders)

        if itemsChanged || foldersChanged || items.isEmpty {
            folders = result.folders
            items = result.items
            clampCurrentPage()
            markDirtyAndScheduleSave()
            bumpLayoutVersion()
        }

        syncOpenFolderSnapshot()
        if searchText.isEmpty {
            filteredItems = items
            rebuildSearchIndexAsync()
        } else {
            rebuildSearchIndexAndFilter(immediate: false)
        }
        preloadVisibleIcons()
    }

    // MARK: - FSEvents Auto-Rescan

    func startAutoRescan() {
        let paths = settings.effectiveSearchPaths
        watcher.start(paths: paths) { [weak self] batch in
            guard let self else { return }
            switch batch {
            case .fullRescan:
                self.rescanPreservingOrder()
            case .incremental(let changedPaths):
                self.applyIncrementalChanges(for: changedPaths)
            }
        }
    }

    func stopAutoRescan() {
        watcher.stop()
    }

    func restartAutoRescan() {
        watcher.stop()
        startAutoRescan()
    }

    private func applyIncrementalChanges(for changedPaths: Set<String>) {
        guard !changedPaths.isEmpty else { return }
        let pathsSnapshot = changedPaths
        let currentApps = apps

        Task { [weak self] in
            let updatedApps = await Task.detached(priority: .utility) { () -> [AppInfo] in
                var updatedMap = LayoutEngine.appLookup(from: currentApps)
                var invalidatedIconPaths: [String] = []

                for rawPath in pathsSnapshot {
                    let canonical = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL.path
                    invalidatedIconPaths.append(canonical)
                    if let info = AppScannerService.scanSingleApp(atPath: canonical) {
                        updatedMap[info.url.path] = info
                    } else {
                        updatedMap.removeValue(forKey: canonical)
                        updatedMap.removeValue(forKey: rawPath)
                    }
                }

                for path in invalidatedIconPaths {
                    IconCacheService.shared.invalidateApp(at: path)
                }
                IconCacheService.shared.invalidateFolderIcons()

                return Array(updatedMap.values)
            }.value

            guard let self else { return }
            self.applyScannedApps(updatedApps)
        }
    }

    // MARK: - Search & Filtering

    private func rebuildSearchIndexAsync() {
        let appsSnapshot = apps
        let foldersSnapshot = folders
        let service = searchService
        Task.detached(priority: .utility) {
            service.rebuildIndex(apps: appsSnapshot, folders: foldersSnapshot)
        }
    }

    private func rebuildSearchIndexAndFilter(immediate: Bool) {
        let appsSnapshot = apps
        let foldersSnapshot = folders
        let itemsSnapshot = items
        let querySnapshot = searchText
        let hiddenSnapshot = settings.hiddenAppPaths

        if querySnapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            filteredItems = itemsSnapshot
            rebuildSearchIndexAsync()
            return
        }

        if immediate {
            searchService.rebuildIndex(apps: appsSnapshot, folders: foldersSnapshot)
            filteredItems = searchService.filter(
                items: itemsSnapshot,
                query: querySnapshot,
                hiddenPaths: hiddenSnapshot
            )
            return
        }

        searchTask?.cancel()
        let service = searchService
        searchTask = Task { [weak self] in
            let filtered = await Task.detached(priority: .userInitiated) {
                service.rebuildIndex(apps: appsSnapshot, folders: foldersSnapshot)
                return service.filter(
                    items: itemsSnapshot,
                    query: querySnapshot,
                    hiddenPaths: hiddenSnapshot
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.filteredItems = filtered
        }
    }

    private func scheduleFilterUpdate(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            searchTask?.cancel()
            filteredItems = items
            return
        }

        let itemsSnapshot = items
        let hiddenSnapshot = settings.hiddenAppPaths
        searchTask?.cancel()
        let service = searchService
        searchTask = Task { [weak self] in
            let filtered = await Task.detached(priority: .userInitiated) {
                service.filter(
                    items: itemsSnapshot,
                    query: trimmed,
                    hiddenPaths: hiddenSnapshot
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.filteredItems = filtered
        }
    }

    func refreshFilteredItemsImmediately() {
        filteredItems = searchService.filter(
            items: items,
            query: searchText,
            hiddenPaths: settings.hiddenAppPaths
        )
    }

    // MARK: - Hidden Apps Management (Batch-Optimized)

    func isAppHidden(path: String) -> Bool {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        return settings.hiddenAppPaths.contains(normalized) || settings.hiddenAppPaths.contains(path)
    }

    func setAppHidden(_ hidden: Bool, app: AppInfo) {
        setAppsHidden(hidden, paths: [app.url.path])
    }

    /// Batch updates hidden apps in a single layout pass and a single persistence write!
    func setAppsHidden(_ hidden: Bool, paths: [String]) {
        guard !paths.isEmpty else { return }
        var updatedSet = settings.hiddenAppPaths
        for rawPath in paths {
            let normalized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
            if hidden {
                updatedSet.insert(normalized)
            } else {
                updatedSet.remove(normalized)
                updatedSet.remove(rawPath)
            }
        }
        guard updatedSet != settings.hiddenAppPaths else { return }
        settings.hiddenAppPaths = updatedSet
        applyHiddenAppsChange()
    }

    func clearAllHiddenApps() {
        guard !settings.hiddenAppPaths.isEmpty else { return }
        settings.hiddenAppPaths = []
        applyHiddenAppsChange()
    }

    /// Returns all known apps (including currently hidden ones that still exist on disk), sorted A–Z.
    func allManageableApps(searchQuery: String = "") -> [AppInfo] {
        var byPath = LayoutEngine.appLookup(from: apps)
        let effectivePaths = settings.effectiveSearchPaths

        for hiddenPath in settings.hiddenAppPaths where byPath[hiddenPath] == nil {
            if AppScannerService.isPathUnderSearchPaths(hiddenPath, searchPaths: effectivePaths),
               let scanned = AppScannerService.scanSingleApp(atPath: hiddenPath) {
                byPath[scanned.url.path] = scanned
            }
        }

        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let list = Array(byPath.values)
        let filtered: [AppInfo]
        if query.isEmpty {
            filtered = list
        } else {
            filtered = list.filter { app in
                app.name.lowercased().contains(query) ||
                app.englishName.lowercased().contains(query) ||
                app.url.path.lowercased().contains(query)
            }
        }
        return filtered.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func applyHiddenAppsChange() {
        let result = LayoutEngine.reconcileScannedApps(
            currentItems: items,
            currentFolders: folders,
            scannedApps: apps,
            hiddenPaths: settings.hiddenAppPaths,
            preferredPage: currentPage,
            itemsPerPage: itemsPerPage
        )
        applyLayoutMutation(result, animated: true)
    }

    // MARK: - Folder Operations

    @discardableResult
    func createFolder(
        with folderApps: [AppInfo],
        name: String = NSLocalizedString("Untitled", comment: "Untitled"),
        insertAt insertIndex: Int? = nil,
        animated: Bool = true
    ) -> FolderInfo {
        let outcome = LayoutEngine.createFolder(
            items: items,
            folders: folders,
            apps: folderApps,
            name: name,
            insertAt: insertIndex,
            itemsPerPage: itemsPerPage
        )
        applyLayoutMutation(outcome.result, animated: animated)
        return outcome.createdFolder
    }

    func addAppToFolder(_ app: AppInfo, folder: FolderInfo, insertAt index: Int? = nil, animated: Bool = true) {
        springCreatedFolderID = nil
        let result = LayoutEngine.addAppToFolder(
            items: items,
            folders: folders,
            app: app,
            folderID: folder.id,
            insertAt: index,
            itemsPerPage: itemsPerPage
        )
        applyLayoutMutation(result, animated: animated)
    }

    /// Creates a temporary single-app folder around `targetApp` when the user hovers another app
    /// over it for 2 seconds, opening the folder so the user can drop the dragged app anywhere inside.
    @discardableResult
    func createSpringFolder(around targetApp: AppInfo, insertAt insertIndex: Int?) -> FolderInfo {
        let outcome = LayoutEngine.createFolder(
            items: items,
            folders: folders,
            apps: [targetApp],
            name: NSLocalizedString("Untitled", comment: "Untitled"),
            insertAt: insertIndex,
            itemsPerPage: itemsPerPage
        )
        springCreatedFolderID = outcome.createdFolder.id
        applyLayoutMutation(outcome.result, animated: false)
        return outcome.createdFolder
    }

    /// Reverts a temporary spring-created 1-app folder back to a standalone app when the user drags out without dropping.
    func cancelSpringCreatedFolderIfNeeded(folderID: String) {
        guard springCreatedFolderID == folderID else { return }
        springCreatedFolderID = nil
        let result = LayoutEngine.restoreSingleAppFolderInPlace(
            items: items,
            folders: folders,
            folderID: folderID
        )
        applyLayoutMutation(result, animated: false)
    }

    func removeAppFromFolder(_ app: AppInfo, folder: FolderInfo, isHandoffDrag: Bool = false) {
        let result = LayoutEngine.removeAppFromFolder(
            items: items,
            folders: folders,
            app: app,
            folderID: folder.id,
            preferredPage: currentPage,
            isHandoffDrag: isHandoffDrag,
            itemsPerPage: itemsPerPage
        )
        if isHandoffDrag {
            handoffDraggingApp = app
        }
        applyLayoutMutation(result, animated: !isHandoffDrag)
    }

    func dissolveFolder(_ folder: FolderInfo) {
        if openFolder?.id == folder.id {
            openFolder = nil
        }
        let result = LayoutEngine.dissolveFolder(
            items: items,
            folders: folders,
            folderID: folder.id,
            itemsPerPage: itemsPerPage
        )
        applyLayoutMutation(result, animated: true)
    }

    func renameFolder(_ folder: FolderInfo, newName: String) {
        let result = LayoutEngine.renameFolder(
            items: items,
            folders: folders,
            folderID: folder.id,
            newName: newName
        )
        isFolderNameEditing = false
        applyLayoutMutation(result, animated: false)
    }

    func reorderAppsInsideFolder(_ reorderedApps: [AppInfo], in folder: FolderInfo, animated: Bool = true) {
        let result = LayoutEngine.reorderAppsInFolder(
            items: items,
            folders: folders,
            folderID: folder.id,
            reorderedApps: reorderedApps
        )
        applyLayoutMutation(result, animated: animated)
    }

    func updateFolderSnapshot(_ updated: FolderInfo) {
        var newFolders = folders
        if let idx = newFolders.firstIndex(where: { $0.id == updated.id }) {
            newFolders[idx] = updated
        } else {
            newFolders.append(updated)
        }
        var newItems = items
        for idx in newItems.indices {
            if case .folder(let f) = newItems[idx], f.id == updated.id {
                newItems[idx] = .folder(updated)
            }
        }
        applyLayoutMutation(LayoutEngine.MutationResult(items: newItems, folders: newFolders), animated: false)
    }

    // MARK: - Grid Reordering & Paging

    func moveItemWithinPage(
        from sourceIndex: Int,
        to targetIndex: Int,
        using sourceItems: [LaunchpadItem]? = nil,
        animated: Bool = true
    ) {
        let base = sourceItems ?? items
        let updated = LayoutEngine.moveWithinPage(base, from: sourceIndex, to: targetIndex, itemsPerPage: itemsPerPage)
        applyItemsMutation(updated, animated: animated)
    }

    func moveItemAcrossPagesWithCascade(
        item: LaunchpadItem,
        to targetIndex: Int,
        using sourceItems: [LaunchpadItem]? = nil,
        animated: Bool = true
    ) {
        let base = sourceItems ?? items
        let updated = LayoutEngine.moveAcrossPagesWithCascade(base, item: item, to: targetIndex, itemsPerPage: itemsPerPage)
        applyItemsMutation(updated, animated: animated)
    }

    func createNewPageForDrag() -> Bool {
        if let pending = pendingNewPage {
            let start = pending.pageIndex * pending.itemCount
            let end = min(start + pending.itemCount, items.count)
            if start < items.count {
                let hasContent = items[start..<end].contains { !$0.isEmpty }
                if !hasContent && currentPage < pending.pageIndex {
                    return false
                }
            }
            pendingNewPage = nil
        }

        let currentPages = max(1, (items.count + itemsPerPage - 1) / itemsPerPage)
        var expanded = LayoutEngine.padToPageBoundary(items, itemsPerPage: itemsPerPage)
        let newPageIndex = expanded.count / itemsPerPage
        expanded.reserveCapacity(expanded.count + itemsPerPage)
        for _ in 0..<itemsPerPage {
            expanded.append(.empty(UUID().uuidString))
        }

        items = expanded
        refreshFilteredItemsImmediately()
        pendingNewPage = (pageIndex: max(currentPages, newPageIndex), itemCount: itemsPerPage)
        return true
    }

    func cleanupUnusedNewPage() {
        defer { pendingNewPage = nil }
        guard let pending = pendingNewPage else { return }
        let start = pending.pageIndex * pending.itemCount
        let end = min(start + pending.itemCount, items.count)
        guard start < items.count else { return }

        let hasContent = items[start..<end].contains { !$0.isEmpty }
        if !hasContent {
            items.removeSubrange(start..<end)
            clampCurrentPage()
            refreshFilteredItemsImmediately()
        }
    }

    func finalizeGridCleanup() {
        cleanupUnusedNewPage()
        let compacted = LayoutEngine.padToPageBoundary(
            LayoutEngine.removeEmptyPages(
                LayoutEngine.compactWithinPages(items, itemsPerPage: itemsPerPage),
                itemsPerPage: itemsPerPage
            ),
            itemsPerPage: itemsPerPage
        )
        if !elementsVisuallyEqual(items, compacted) {
            items = compacted
            clampCurrentPage()
            refreshFilteredItemsImmediately()
            markDirtyAndScheduleSave()
        }
    }

    func sortAlphabetically() {
        openFolder = nil
        let result = LayoutEngine.sortAlphabetically(items: items, folders: folders, itemsPerPage: itemsPerPage)
        applyLayoutMutation(result, animated: true)
        currentPage = 0
    }

    func resetLayout() {
        openFolder = nil
        folders = []
        items = []
        filteredItems = []
        currentPage = 0
        persistence.clearAllPersistedData()
        iconCache.clearAll()
        rescanPreservingOrder()
    }

    // MARK: - Backup Export / Import

    func exportBackup(to destinationURL: URL) throws {
        try persistence.exportBackupJSON(
            items: items,
            folders: folders,
            itemsPerPage: itemsPerPage,
            hiddenAppPaths: settings.hiddenAppPaths,
            defaultSearchPaths: settings.defaultSearchPaths,
            customSearchPaths: settings.customSearchPaths,
            preferences: settings.preferencesSnapshot(),
            to: destinationURL
        )
    }

    func importBackup(from sourceURL: URL) throws {
        let payload = try persistence.importBackup(
            from: sourceURL,
            knownApps: apps,
            fallbackHiddenPaths: settings.hiddenAppPaths,
            itemsPerPage: itemsPerPage
        )

        if let hidden = payload.hiddenAppPaths {
            settings.hiddenAppPaths = hidden
        }
        if let defaultPaths = payload.defaultSearchPaths, !defaultPaths.isEmpty {
            settings.defaultSearchPaths = defaultPaths
        }
        if let customPaths = payload.customSearchPaths {
            settings.customSearchPaths = customPaths
        }
        if let prefs = payload.preferences {
            settings.applyPreferencesSnapshot(prefs)
        }

        openFolder = nil
        currentPage = 0

        // Reconcile imported layout with currently installed apps so missing apps are cleaned
        // and any newly installed local apps appear cleanly at the end.
        let reconciled = LayoutEngine.reconcileScannedApps(
            currentItems: payload.layout.items,
            currentFolders: payload.layout.folders,
            scannedApps: apps,
            hiddenPaths: settings.hiddenAppPaths,
            preferredPage: 0,
            itemsPerPage: itemsPerPage
        )

        folders = reconciled.folders
        items = reconciled.items
        rebuildSearchIndexAndFilter(immediate: true)
        flushPersistence()
        preloadVisibleIcons()
        bumpLayoutVersion()
    }

    // MARK: - Preloading

    func preloadVisibleIcons(folderIconSide: CGFloat = 72) {
        iconCache.preloadPagesGradually(
            items: items,
            currentPage: currentPage,
            itemsPerPage: itemsPerPage,
            folderIconSide: folderIconSide
        )
    }

    // MARK: - Private State Application Helpers

    private func applyLayoutMutation(_ result: LayoutEngine.MutationResult, animated: Bool) {
        let update = {
            self.folders = result.folders
            self.items = result.items
            self.clampCurrentPage()
            self.syncOpenFolderSnapshot()
            if self.searchText.isEmpty {
                self.filteredItems = result.items
            } else {
                self.refreshFilteredItemsImmediately()
            }
        }

        if animated {
            withAnimation(LNAnimations.layout) {
                update()
            }
        } else {
            update()
        }

        rebuildSearchIndexAsync()
        markDirtyAndScheduleSave()
        bumpLayoutVersion()
    }

    private func applyItemsMutation(_ newItems: [LaunchpadItem], animated: Bool) {
        let update = {
            self.items = newItems
            self.clampCurrentPage()
            self.refreshFilteredItemsImmediately()
        }

        if animated {
            withAnimation(LNAnimations.layout) {
                update()
            }
        } else {
            update()
        }

        markDirtyAndScheduleSave()
        bumpLayoutVersion()
    }

    private func syncOpenFolderSnapshot() {
        guard let current = openFolder else { return }
        if let updated = folders.first(where: { $0.id == current.id }) {
            if !current.isVisuallyEquivalent(to: updated) {
                openFolder = updated
            }
        } else {
            openFolder = nil
        }
    }

    private func clampCurrentPage() {
        let total = max(1, (items.count + itemsPerPage - 1) / itemsPerPage)
        if currentPage >= total {
            currentPage = max(0, total - 1)
        } else if currentPage < 0 {
            currentPage = 0
        }
    }

    private func markDirtyAndScheduleSave() {
        hasUnsavedChanges = true
        persistence.scheduleSave(items: items, folders: folders, itemsPerPage: itemsPerPage)
    }

    private func bumpLayoutVersion() {
        layoutVersion &+= 1
    }

    private func elementsVisuallyEqual(_ lhs: [LaunchpadItem], _ rhs: [LaunchpadItem]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { $0.isVisuallyEquivalent(to: $1) }
    }

    private func foldersVisuallyEqual(_ lhs: [FolderInfo], _ rhs: [FolderInfo]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { $0.isVisuallyEquivalent(to: $1) }
    }
}
