import Foundation
import SwiftData

/// Safe SwiftData persistence and portable JSON/legacy backup service.
///
/// Key v2.0 improvements:
/// - Differential upsert into `PageEntryData` (avoids destructive delete-all unique-key conflicts).
/// - Safe deduplication when reading legacy or partially corrupted `Data.store` files.
/// - Portable `.json` backup export/import + read-only legacy `LaunchNow_Export_*` folder import
///   (never deletes the live SQLite store out from under an open `ModelContainer`!).
@MainActor
final class PersistenceService {

    struct LoadedLayout {
        let items: [LaunchpadItem]
        let folders: [FolderInfo]
    }

    enum BackupError: LocalizedError {
        case invalidBackupFile
        case emptyBackupData
        case unsupportedFormat
        case writeFailed(Error)
        case readFailed(Error)

        var errorDescription: String? {
            switch self {
            case .invalidBackupFile:
                return NSLocalizedString("ImportInvalidFile", comment: "Invalid backup file")
            case .emptyBackupData:
                return NSLocalizedString("ImportEmptyData", comment: "No layout data found in backup")
            case .unsupportedFormat:
                return NSLocalizedString("ImportUnsupportedFormat", comment: "Unsupported backup format")
            case .writeFailed(let error):
                return error.localizedDescription
            case .readFailed(let error):
                return error.localizedDescription
            }
        }
    }

    private var modelContext: ModelContext?
    private var pendingSaveTask: Task<Void, Never>?

    func configure(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    // MARK: - Store Directory

    static func supportDirectoryURL() throws -> URL {
        let fm = FileManager.default
        let appSupport = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = appSupport.appendingPathComponent("LaunchNow", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func makeModelContainer() -> ModelContainer? {
        do {
            let storeDir = try supportDirectoryURL()
            let storeURL = storeDir.appendingPathComponent("Data.store")
            let config = ModelConfiguration(url: storeURL)
            return try ModelContainer(for: TopItemData.self, PageEntryData.self, configurations: config)
        } catch {
            NSLog("LaunchNow: Failed to open Application Support SwiftData store, falling back to default: \(error)")
            return try? ModelContainer(for: TopItemData.self, PageEntryData.self)
        }
    }

    // MARK: - Load Persisted Layout

    func loadLayout(
        knownApps: [AppInfo],
        hiddenPaths: Set<String>,
        itemsPerPage: Int
    ) -> LoadedLayout? {
        guard let modelContext else { return nil }
        return loadLayout(from: modelContext, knownApps: knownApps, hiddenPaths: hiddenPaths, itemsPerPage: itemsPerPage)
    }

    private func loadLayout(
        from context: ModelContext,
        knownApps: [AppInfo],
        hiddenPaths: Set<String>,
        itemsPerPage: Int
    ) -> LoadedLayout? {
        let appByPath = LayoutEngine.appLookup(from: knownApps)

        func resolveApp(at rawPath: String) -> AppInfo? {
            let normalizedPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path
            guard !hiddenPaths.contains(normalizedPath), !hiddenPaths.contains(rawPath) else { return nil }
            if let existing = appByPath[normalizedPath] ?? appByPath[rawPath] {
                return existing
            }
            return AppScannerService.scanSingleApp(atPath: normalizedPath)
        }

        // 1. Primary: PageEntryData
        if let saved = try? context.fetch(
            FetchDescriptor<PageEntryData>(
                sortBy: [SortDescriptor(\.pageIndex, order: .forward), SortDescriptor(\.position, order: .forward)]
            )
        ), !saved.isEmpty {
            var folderMap: [String: FolderInfo] = [:]
            var foldersInOrder: [FolderInfo] = []
            var seenFolderApps = Set<String>()

            for row in saved where row.kind == "folder" {
                guard let fid = row.folderId, folderMap[fid] == nil else { continue }
                var folderApps: [AppInfo] = []
                for path in row.appPaths {
                    if let app = resolveApp(at: path), seenFolderApps.insert(app.url.path).inserted {
                        folderApps.append(app)
                    }
                }
                guard !folderApps.isEmpty else { continue }
                let folder = FolderInfo(
                    id: fid,
                    name: row.folderName ?? NSLocalizedString("Untitled", comment: "Untitled"),
                    apps: folderApps,
                    createdAt: row.createdAt
                )
                folderMap[fid] = folder
                foldersInOrder.append(folder)
            }

            // Reconstruct slot grid honoring exact (pageIndex, position) so gaps never shift pages.
            let maxPage = saved.map(\.pageIndex).max() ?? 0
            let totalSlots = max(itemsPerPage, (maxPage + 1) * itemsPerPage)
            var grid: [LaunchpadItem] = (0..<totalSlots).map { idx in
                let p = idx / itemsPerPage
                let pos = idx % itemsPerPage
                return .empty("page-\(p)-pos-\(pos)")
            }

            var placedApps = Set<String>()
            var placedFolders = Set<String>()

            for row in saved {
                guard row.pageIndex >= 0, row.position >= 0, row.position < itemsPerPage else { continue }
                let flatIndex = row.pageIndex * itemsPerPage + row.position
                guard grid.indices.contains(flatIndex) else { continue }

                switch row.kind {
                case "folder":
                    if let fid = row.folderId,
                       let folder = folderMap[fid],
                       placedFolders.insert(fid).inserted {
                        grid[flatIndex] = .folder(folder)
                    }
                case "app":
                    if let path = row.appPath,
                       let app = resolveApp(at: path),
                       !seenFolderApps.contains(app.url.path),
                       placedApps.insert(app.url.path).inserted {
                        grid[flatIndex] = .app(app)
                    }
                default:
                    break
                }
            }

            grid = LayoutEngine.compactWithinPages(grid, itemsPerPage: itemsPerPage)
            grid = LayoutEngine.removeEmptyPages(grid, itemsPerPage: itemsPerPage)
            return LoadedLayout(items: grid, folders: foldersInOrder)
        }

        // 2. Fallback: Legacy TopItemData
        if let legacy = try? context.fetch(
            FetchDescriptor<TopItemData>(sortBy: [SortDescriptor(\.orderIndex, order: .forward)])
        ), !legacy.isEmpty {
            var folderMap: [String: FolderInfo] = [:]
            var foldersInOrder: [FolderInfo] = []
            var seenFolderApps = Set<String>()

            for row in legacy where row.kind == "folder" {
                guard folderMap[row.id] == nil else { continue }
                var folderApps: [AppInfo] = []
                for path in row.appPaths {
                    if let app = resolveApp(at: path), seenFolderApps.insert(app.url.path).inserted {
                        folderApps.append(app)
                    }
                }
                guard !folderApps.isEmpty else { continue }
                let folder = FolderInfo(
                    id: row.id,
                    name: row.folderName ?? NSLocalizedString("Untitled", comment: "Untitled"),
                    apps: folderApps,
                    createdAt: row.createdAt
                )
                folderMap[row.id] = folder
                foldersInOrder.append(folder)
            }

            var combined: [LaunchpadItem] = []
            var placedApps = Set<String>()
            var placedFolders = Set<String>()

            for row in legacy {
                switch row.kind {
                case "folder":
                    if let folder = folderMap[row.id], placedFolders.insert(folder.id).inserted {
                        combined.append(.folder(folder))
                    } else {
                        combined.append(.empty(row.id))
                    }
                case "app":
                    if let path = row.appPath,
                       let app = resolveApp(at: path),
                       !seenFolderApps.contains(app.url.path),
                       placedApps.insert(app.url.path).inserted {
                        combined.append(.app(app))
                    } else {
                        combined.append(.empty(row.id))
                    }
                default:
                    combined.append(.empty(row.id))
                }
            }

            combined = LayoutEngine.compactWithinPages(combined, itemsPerPage: itemsPerPage)
            combined = LayoutEngine.removeEmptyPages(combined, itemsPerPage: itemsPerPage)
            return LoadedLayout(items: combined, folders: foldersInOrder)
        }

        return nil
    }

    // MARK: - Save Persisted Layout (Safe Upsert + Debounce)

    func scheduleSave(items: [LaunchpadItem], folders: [FolderInfo], itemsPerPage: Int) {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.saveImmediately(items: items, folders: folders, itemsPerPage: itemsPerPage)
        }
    }

    func saveImmediately(items: [LaunchpadItem], folders: [FolderInfo], itemsPerPage: Int) {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil

        guard let modelContext, !items.isEmpty, itemsPerPage > 0 else { return }

        do {
            let existingRows = try modelContext.fetch(FetchDescriptor<PageEntryData>())
            var existingBySlotID: [String: PageEntryData] = [:]
            existingBySlotID.reserveCapacity(existingRows.count)
            for row in existingRows {
                if existingBySlotID[row.slotId] == nil {
                    existingBySlotID[row.slotId] = row
                } else {
                    modelContext.delete(row)
                }
            }

            let folderByID = LayoutEngine.folderLookup(from: folders)
            var activeSlotIDs = Set<String>()
            activeSlotIDs.reserveCapacity(items.count)
            let now = Date()

            for (idx, item) in items.enumerated() {
                let pageIndex = idx / itemsPerPage
                let position = idx % itemsPerPage
                let slotId = "page-\(pageIndex)-pos-\(position)"
                activeSlotIDs.insert(slotId)

                let row: PageEntryData
                if let existing = existingBySlotID[slotId] {
                    row = existing
                } else {
                    row = PageEntryData(slotId: slotId, pageIndex: pageIndex, position: position, kind: "empty")
                    modelContext.insert(row)
                }

                row.pageIndex = pageIndex
                row.position = position
                row.updatedAt = now

                switch item {
                case .folder(let folder):
                    let authoritative = folderByID[folder.id] ?? folder
                    row.kind = "folder"
                    row.appPath = nil
                    row.folderId = authoritative.id
                    row.folderName = authoritative.name
                    row.appPaths = authoritative.apps.map(\.url.path)
                    row.createdAt = authoritative.createdAt

                case .app(let app):
                    row.kind = "app"
                    row.appPath = app.url.path
                    row.folderId = nil
                    row.folderName = nil
                    row.appPaths = []

                case .empty:
                    row.kind = "empty"
                    row.appPath = nil
                    row.folderId = nil
                    row.folderName = nil
                    row.appPaths = []
                }
            }

            // Delete obsolete slots beyond current layout length.
            for (slotID, row) in existingBySlotID where !activeSlotIDs.contains(slotID) {
                modelContext.delete(row)
            }

            // Clean up legacy TopItemData once migrated.
            if let legacyRows = try? modelContext.fetch(FetchDescriptor<TopItemData>()), !legacyRows.isEmpty {
                for legacy in legacyRows {
                    modelContext.delete(legacy)
                }
            }

            try modelContext.save()
        } catch {
            NSLog("LaunchNow: Failed to save layout: \(error)")
        }
    }

    func clearAllPersistedData() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard let modelContext else { return }

        do {
            let pageEntries = try modelContext.fetch(FetchDescriptor<PageEntryData>())
            for entry in pageEntries { modelContext.delete(entry) }

            let legacyEntries = try modelContext.fetch(FetchDescriptor<TopItemData>())
            for entry in legacyEntries { modelContext.delete(entry) }

            try modelContext.save()
        } catch {
            NSLog("LaunchNow: Failed to clear persisted data: \(error)")
        }
    }

    // MARK: - Portable JSON Backup Export & Import

    func exportBackupJSON(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        itemsPerPage: Int,
        hiddenAppPaths: Set<String>,
        defaultSearchPaths: [String],
        customSearchPaths: [String],
        preferences: LaunchNowBackup.PreferencesSnapshot,
        to destinationURL: URL
    ) throws {
        let folderByID = LayoutEngine.folderLookup(from: folders)
        var slots: [LaunchNowBackup.SlotEntry] = []
        slots.reserveCapacity(items.count)

        for (idx, item) in items.enumerated() {
            let pageIndex = idx / itemsPerPage
            let position = idx % itemsPerPage

            switch item {
            case .app(let app):
                slots.append(.init(
                    pageIndex: pageIndex,
                    position: position,
                    kind: "app",
                    appPath: app.url.path,
                    folderId: nil,
                    folderName: nil,
                    folderAppPaths: nil,
                    createdAt: nil
                ))
            case .folder(let folder):
                let authoritative = folderByID[folder.id] ?? folder
                slots.append(.init(
                    pageIndex: pageIndex,
                    position: position,
                    kind: "folder",
                    appPath: nil,
                    folderId: authoritative.id,
                    folderName: authoritative.name,
                    folderAppPaths: authoritative.apps.map(\.url.path),
                    createdAt: authoritative.createdAt
                ))
            case .empty:
                slots.append(.init(
                    pageIndex: pageIndex,
                    position: position,
                    kind: "empty",
                    appPath: nil,
                    folderId: nil,
                    folderName: nil,
                    folderAppPaths: nil,
                    createdAt: nil
                ))
            }
        }

        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0.1"
        let backup = LaunchNowBackup(
            formatVersion: LaunchNowBackup.currentFormatVersion,
            appVersion: appVersion,
            exportedAt: Date(),
            itemsPerPage: itemsPerPage,
            slots: slots,
            hiddenAppPaths: Array(hiddenAppPaths).sorted(),
            defaultSearchPaths: defaultSearchPaths,
            customSearchPaths: customSearchPaths,
            preferences: preferences
        )

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(backup)
            try data.write(to: destinationURL, options: [.atomic])
        } catch {
            throw BackupError.writeFailed(error)
        }
    }

    struct ImportedPayload {
        let layout: LoadedLayout
        let hiddenAppPaths: Set<String>?
        let defaultSearchPaths: [String]?
        let customSearchPaths: [String]?
        let preferences: LaunchNowBackup.PreferencesSnapshot?
    }

    /// Imports either a LaunchNow 2.0 `.json` backup file OR a legacy `LaunchNow_Export_*` folder
    /// containing `Data.store` (safely read into memory without mutating the live SQLite store on disk).
    func importBackup(
        from sourceURL: URL,
        knownApps: [AppInfo],
        fallbackHiddenPaths: Set<String>,
        itemsPerPage: Int
    ) throws -> ImportedPayload {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory) else {
            throw BackupError.invalidBackupFile
        }

        if isDirectory.boolValue {
            // Legacy folder export containing Data.store
            let storeURL = sourceURL.appendingPathComponent("Data.store")
            guard FileManager.default.fileExists(atPath: storeURL.path) else {
                throw BackupError.invalidBackupFile
            }
            do {
                let config = ModelConfiguration(url: storeURL, allowsSave: false)
                let tempContainer = try ModelContainer(for: TopItemData.self, PageEntryData.self, configurations: config)
                guard let loaded = loadLayout(
                    from: tempContainer.mainContext,
                    knownApps: knownApps,
                    hiddenPaths: fallbackHiddenPaths,
                    itemsPerPage: itemsPerPage
                ), !loaded.items.isEmpty else {
                    throw BackupError.emptyBackupData
                }
                return ImportedPayload(
                    layout: loaded,
                    hiddenAppPaths: nil,
                    defaultSearchPaths: nil,
                    customSearchPaths: nil,
                    preferences: nil
                )
            } catch let error as BackupError {
                throw error
            } catch {
                throw BackupError.readFailed(error)
            }
        } else {
            // Modern JSON backup
            let data: Data
            do {
                data = try Data(contentsOf: sourceURL)
            } catch {
                throw BackupError.readFailed(error)
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let backup = try? decoder.decode(LaunchNowBackup.self, from: data) else {
                throw BackupError.invalidBackupFile
            }
            guard !backup.slots.isEmpty else {
                throw BackupError.emptyBackupData
            }

            let hidden = Set(backup.hiddenAppPaths)
            let appByPath = LayoutEngine.appLookup(from: knownApps)

            func resolveApp(at rawPath: String) -> AppInfo? {
                let normalized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
                guard !hidden.contains(normalized), !hidden.contains(rawPath) else { return nil }
                return appByPath[normalized] ?? appByPath[rawPath] ?? AppScannerService.scanSingleApp(atPath: normalized)
            }

            let pageCapacity = max(1, backup.itemsPerPage)
            let maxPage = backup.slots.map(\.pageIndex).max() ?? 0
            let totalSlots = max(itemsPerPage, (maxPage + 1) * pageCapacity)
            var grid: [LaunchpadItem] = (0..<totalSlots).map { idx in
                .empty("import-\(idx)")
            }

            var folders: [FolderInfo] = []
            var seenFolderIDs = Set<String>()
            var seenFolderAppPaths = Set<String>()
            var seenTopAppPaths = Set<String>()

            // Pass 1: Build folders first so apps inside folders are never duplicated top-level.
            var folderBySlot: [Int: FolderInfo] = [:]
            for slot in backup.slots where slot.kind == "folder" {
                let fid = slot.folderId ?? UUID().uuidString
                guard seenFolderIDs.insert(fid).inserted else { continue }
                let folderApps = (slot.folderAppPaths ?? []).compactMap { path -> AppInfo? in
                    guard let app = resolveApp(at: path),
                          seenFolderAppPaths.insert(app.url.path).inserted else { return nil }
                    return app
                }
                guard !folderApps.isEmpty else { continue }
                let folder = FolderInfo(
                    id: fid,
                    name: slot.folderName ?? NSLocalizedString("Untitled", comment: "Untitled"),
                    apps: folderApps,
                    createdAt: slot.createdAt ?? Date()
                )
                folders.append(folder)
                let flatIndex = slot.pageIndex * pageCapacity + slot.position
                folderBySlot[flatIndex] = folder
            }

            // Pass 2: Place folders and free apps into slots.
            for slot in backup.slots {
                guard slot.pageIndex >= 0, slot.position >= 0 else { continue }
                let flatIndex = slot.pageIndex * pageCapacity + slot.position
                guard grid.indices.contains(flatIndex) else { continue }

                switch slot.kind {
                case "folder":
                    if let folder = folderBySlot[flatIndex] {
                        grid[flatIndex] = .folder(folder)
                    }
                case "app":
                    if let path = slot.appPath,
                       let app = resolveApp(at: path),
                       !seenFolderAppPaths.contains(app.url.path),
                       seenTopAppPaths.insert(app.url.path).inserted {
                        grid[flatIndex] = .app(app)
                    }
                default:
                    break
                }
            }

            grid = LayoutEngine.compactWithinPages(grid, itemsPerPage: itemsPerPage)
            grid = LayoutEngine.removeEmptyPages(grid, itemsPerPage: itemsPerPage)

            return ImportedPayload(
                layout: LoadedLayout(items: grid, folders: folders),
                hiddenAppPaths: hidden,
                defaultSearchPaths: backup.defaultSearchPaths,
                customSearchPaths: backup.customSearchPaths,
                preferences: backup.preferences
            )
        }
    }
}
