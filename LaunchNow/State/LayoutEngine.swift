import Foundation

/// Pure, side-effect-free layout mutation engine for LaunchNow.
/// Enforces invariants:
/// - No duplicate app paths across top-level items and folders.
/// - No duplicate folder IDs.
/// - Per-page independence (each page holds up to `itemsPerPage` slots; empty slots stay at page tails).
nonisolated enum LayoutEngine {

    struct MutationResult: Sendable {
        var items: [LaunchpadItem]
        var folders: [FolderInfo]
    }

    // MARK: - Deduplication Helpers

    /// Deduplicates an array of apps by canonical path while preserving order (latest metadata wins on refresh).
    static func deduplicateApps(_ apps: [AppInfo], preferLatest: Bool = true) -> [AppInfo] {
        var indexByPath: [String: Int] = [:]
        var result: [AppInfo] = []
        result.reserveCapacity(apps.count)

        for app in apps {
            if let existingIdx = indexByPath[app.url.path] {
                if preferLatest {
                    result[existingIdx] = app
                }
            } else {
                indexByPath[app.url.path] = result.count
                result.append(app)
            }
        }
        return result
    }

    /// Deduplicates folders by ID while deduplicating apps inside each folder.
    static func deduplicateFolders(_ folders: [FolderInfo]) -> [FolderInfo] {
        var seenFolderIDs = Set<String>()
        var seenAppPaths = Set<String>()
        var result: [FolderInfo] = []
        result.reserveCapacity(folders.count)

        for folder in folders {
            guard !seenFolderIDs.contains(folder.id) else { continue }
            seenFolderIDs.insert(folder.id)

            var uniqueFolderApps: [AppInfo] = []
            uniqueFolderApps.reserveCapacity(folder.apps.count)
            for app in folder.apps {
                if !seenAppPaths.contains(app.url.path) {
                    seenAppPaths.insert(app.url.path)
                    uniqueFolderApps.append(app)
                }
            }

            if !uniqueFolderApps.isEmpty {
                var cleaned = folder
                cleaned.apps = uniqueFolderApps
                result.append(cleaned)
            }
        }
        return result
    }

    /// Safe dictionary keyed by app path (never crashes on duplicates).
    static func appLookup(from apps: [AppInfo]) -> [String: AppInfo] {
        Dictionary(apps.map { ($0.url.path, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    /// Safe dictionary keyed by folder ID (never crashes on duplicates).
    static func folderLookup(from folders: [FolderInfo]) -> [String: FolderInfo] {
        Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Pagination & Compaction

    /// Slices flat items into pages of at most `itemsPerPage`.
    static func paginate(_ items: [LaunchpadItem], itemsPerPage: Int) -> [[LaunchpadItem]] {
        guard !items.isEmpty, itemsPerPage > 0 else { return [] }
        let pageCount = (items.count + itemsPerPage - 1) / itemsPerPage
        var pages: [[LaunchpadItem]] = []
        pages.reserveCapacity(pageCount)
        for pageIndex in 0..<pageCount {
            let start = pageIndex * itemsPerPage
            let end = min(start + itemsPerPage, items.count)
            pages.append(Array(items[start..<end]))
        }
        return pages
    }

    /// Moves `.empty` slots to the tail of each page while preserving non-empty order and page boundaries.
    /// Existing empty slot tokens are reused to minimize SwiftUI diff churn.
    static func compactWithinPages(_ items: [LaunchpadItem], itemsPerPage: Int) -> [LaunchpadItem] {
        guard !items.isEmpty, itemsPerPage > 0 else { return items }
        var result: [LaunchpadItem] = []
        result.reserveCapacity(items.count)

        var start = 0
        while start < items.count {
            let end = min(start + itemsPerPage, items.count)
            let page = items[start..<end]

            var nonEmpty: [LaunchpadItem] = []
            var empties: [LaunchpadItem] = []
            nonEmpty.reserveCapacity(page.count)

            for item in page {
                if item.isEmpty {
                    empties.append(item)
                } else {
                    nonEmpty.append(item)
                }
            }

            result.append(contentsOf: nonEmpty)
            result.append(contentsOf: empties)
            start = end
        }
        return result
    }

    /// Removes pages that consist exclusively of `.empty` slots.
    static func removeEmptyPages(_ items: [LaunchpadItem], itemsPerPage: Int) -> [LaunchpadItem] {
        guard !items.isEmpty, itemsPerPage > 0 else { return items }
        var result: [LaunchpadItem] = []
        result.reserveCapacity(items.count)

        var start = 0
        while start < items.count {
            let end = min(start + itemsPerPage, items.count)
            let page = items[start..<end]
            if page.contains(where: { !$0.isEmpty }) {
                result.append(contentsOf: page)
            }
            start = end
        }
        return result
    }

    /// Ensures the final page is padded to a full `itemsPerPage` boundary when needed (e.g., before cross-page operations).
    static func padToPageBoundary(_ items: [LaunchpadItem], itemsPerPage: Int) -> [LaunchpadItem] {
        guard !items.isEmpty, itemsPerPage > 0 else { return items }
        let remainder = items.count % itemsPerPage
        guard remainder != 0 else { return items }
        var padded = items
        padded.reserveCapacity(items.count + (itemsPerPage - remainder))
        for _ in 0..<(itemsPerPage - remainder) {
            padded.append(.empty(UUID().uuidString))
        }
        return padded
    }

    // MARK: - Reconciliation with Scanned Apps

    /// Reconciles the current layout (items + folders) against a freshly scanned list of installed applications.
    /// Guarantees:
    /// - Existing positions of surviving apps & folders are strictly preserved.
    /// - Surviving apps receive updated localized names / metadata.
    /// - Deleted or hidden apps are cleanly removed from both top-level grid and folders.
    /// - Empty folders are dissolved.
    /// - Newly discovered apps are placed without ever duplicating existing apps!
    static func reconcileScannedApps(
        currentItems: [LaunchpadItem],
        currentFolders: [FolderInfo],
        scannedApps: [AppInfo],
        hiddenPaths: Set<String>,
        preferredPage: Int,
        itemsPerPage: Int
    ) -> MutationResult {
        let uniqueScanned = deduplicateApps(scannedApps, preferLatest: true)
        let scannedByPath = appLookup(from: uniqueScanned)

        // 1. Refresh folders: keep only existing, non-hidden apps with latest metadata.
        var refreshedFolders: [FolderInfo] = []
        var seenFolderIDs = Set<String>()
        var appsInFolders = Set<String>()

        for folder in currentFolders {
            guard !seenFolderIDs.contains(folder.id) else { continue }
            var survivingApps: [AppInfo] = []
            for app in folder.apps {
                let path = app.url.path
                guard !hiddenPaths.contains(path),
                      !appsInFolders.contains(path),
                      let latest = scannedByPath[path] else {
                    continue
                }
                survivingApps.append(latest)
                appsInFolders.insert(path)
            }
            if !survivingApps.isEmpty {
                seenFolderIDs.insert(folder.id)
                var updated = folder
                updated.apps = survivingApps
                refreshedFolders.append(updated)
            }
        }

        let folderByID = folderLookup(from: refreshedFolders)

        // 2. If there is no existing layout at all (fresh install or reset), build cleanly A–Z with zero duplicates.
        if currentItems.isEmpty {
            let visibleFreeApps = uniqueScanned
                .filter { !hiddenPaths.contains($0.url.path) && !appsInFolders.contains($0.url.path) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            var initialItems: [LaunchpadItem] = visibleFreeApps.map { .app($0) }
            initialItems.append(contentsOf: refreshedFolders.map { .folder($0) })
            initialItems = padToPageBoundary(initialItems, itemsPerPage: itemsPerPage)
            return MutationResult(items: initialItems, folders: refreshedFolders)
        }

        // 3. Preserve existing grid slots in place.
        var rebuilt: [LaunchpadItem] = []
        rebuilt.reserveCapacity(currentItems.count)
        var placedAppPaths = Set<String>()
        var placedFolderIDs = Set<String>()

        for item in currentItems {
            switch item {
            case .folder(let folder):
                if let latestFolder = folderByID[folder.id], !placedFolderIDs.contains(folder.id) {
                    placedFolderIDs.insert(folder.id)
                    rebuilt.append(.folder(latestFolder))
                } else {
                    rebuilt.append(.empty(UUID().uuidString))
                }

            case .app(let app):
                let path = app.url.path
                if !hiddenPaths.contains(path),
                   !appsInFolders.contains(path),
                   !placedAppPaths.contains(path),
                   let latestApp = scannedByPath[path] {
                    placedAppPaths.insert(path)
                    rebuilt.append(.app(latestApp))
                } else {
                    rebuilt.append(.empty(UUID().uuidString))
                }

            case .empty(let token):
                rebuilt.append(.empty(token))
            }
        }

        // Compact each page so empty slots sit at page tails, then drop completely empty pages.
        rebuilt = compactWithinPages(rebuilt, itemsPerPage: itemsPerPage)
        rebuilt = removeEmptyPages(rebuilt, itemsPerPage: itemsPerPage)

        // 4. Collect newly discovered free apps (sorted alphabetically) and missing folders (rare recovery).
        let unplacedFolders = refreshedFolders.filter { !placedFolderIDs.contains($0.id) }
        let newFreeApps = uniqueScanned
            .filter { app in
                let path = app.url.path
                return !hiddenPaths.contains(path) &&
                       !appsInFolders.contains(path) &&
                       !placedAppPaths.contains(path)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        var itemsToInsert: [LaunchpadItem] = unplacedFolders.map { .folder($0) } + newFreeApps.map { .app($0) }

        if !itemsToInsert.isEmpty {
            rebuilt = insertItemsIntoTrailingSlots(
                items: rebuilt,
                additions: &itemsToInsert,
                preferredPage: preferredPage,
                itemsPerPage: itemsPerPage
            )
        }

        rebuilt = compactWithinPages(rebuilt, itemsPerPage: itemsPerPage)
        rebuilt = removeEmptyPages(rebuilt, itemsPerPage: itemsPerPage)
        rebuilt = padToPageBoundary(rebuilt, itemsPerPage: itemsPerPage)

        return MutationResult(items: rebuilt, folders: refreshedFolders)
    }

    /// Places newly added items into trailing empty slots of the last page (or preferred page when specified),
    /// creating new pages as needed.
    private static func insertItemsIntoTrailingSlots(
        items: [LaunchpadItem],
        additions: inout [LaunchpadItem],
        preferredPage: Int,
        itemsPerPage: Int
    ) -> [LaunchpadItem] {
        guard !additions.isEmpty, itemsPerPage > 0 else { return items }
        var result = padToPageBoundary(items, itemsPerPage: itemsPerPage)
        let pageCount = result.count / itemsPerPage

        // Prefer last page's empty slots so earlier carefully-arranged pages aren't disturbed.
        if pageCount > 0 {
            let lastPage = pageCount - 1
            let start = lastPage * itemsPerPage
            let end = min(start + itemsPerPage, result.count)
            for idx in start..<end where !additions.isEmpty {
                if result[idx].isEmpty {
                    result[idx] = additions.removeFirst()
                }
            }
        }

        // Append any remaining items onto fresh page(s).
        if !additions.isEmpty {
            result.append(contentsOf: additions)
            additions.removeAll()
        }

        return padToPageBoundary(result, itemsPerPage: itemsPerPage)
    }

    // MARK: - Reordering & Cross-Page Moves

    /// Reorders an item within its own page without affecting any other page.
    static func moveWithinPage(
        _ items: [LaunchpadItem],
        from sourceIndex: Int,
        to targetIndex: Int,
        itemsPerPage: Int
    ) -> [LaunchpadItem] {
        guard items.indices.contains(sourceIndex),
              items.indices.contains(targetIndex),
              itemsPerPage > 0 else {
            return items
        }

        let sourcePage = sourceIndex / itemsPerPage
        let targetPage = targetIndex / itemsPerPage
        guard sourcePage == targetPage else { return items }

        let pageStart = sourcePage * itemsPerPage
        let pageEnd = min(pageStart + itemsPerPage, items.count)
        var result = items
        var slice = Array(result[pageStart..<pageEnd])

        let localFrom = sourceIndex - pageStart
        let localTo = max(0, min(targetIndex - pageStart, slice.count - 1))
        guard localFrom != localTo else { return items }

        let moving = slice.remove(at: localFrom)
        slice.insert(moving, at: localTo)
        result.replaceSubrange(pageStart..<pageEnd, with: slice)
        return compactWithinPages(result, itemsPerPage: itemsPerPage)
    }

    /// Moves an item to a different page with cascade overflow (if target page is full,
    /// its last item spills onto the start of the next page, mirroring native macOS Launchpad).
    static func moveAcrossPagesWithCascade(
        _ items: [LaunchpadItem],
        item: LaunchpadItem,
        to targetIndex: Int,
        itemsPerPage: Int
    ) -> [LaunchpadItem] {
        guard itemsPerPage > 0,
              let sourceIndex = items.firstIndex(of: item) else {
            return items
        }

        var result = padToPageBoundary(items, itemsPerPage: itemsPerPage)
        let safeTarget = max(0, targetIndex)

        // Ensure result covers target page.
        let requiredPages = (safeTarget / itemsPerPage) + 1
        let requiredCount = requiredPages * itemsPerPage
        if result.count < requiredCount {
            for _ in 0..<(requiredCount - result.count) {
                result.append(.empty(UUID().uuidString))
            }
        }

        // Clear source slot (preserving source page independence).
        result[sourceIndex] = .empty(UUID().uuidString)

        var currentPage = safeTarget / itemsPerPage
        var localIndex = safeTarget % itemsPerPage
        var carry: LaunchpadItem? = item

        while let moving = carry {
            let pageStart = currentPage * itemsPerPage
            let pageEnd = pageStart + itemsPerPage
            if result.count < pageEnd {
                for _ in 0..<(pageEnd - result.count) {
                    result.append(.empty(UUID().uuidString))
                }
            }

            var slice = Array(result[pageStart..<pageEnd])
            let clampedLocal = max(0, min(localIndex, slice.count))
            slice.insert(moving, at: clampedLocal)

            let spilled: LaunchpadItem? = slice.count > itemsPerPage ? slice.removeLast() : nil
            result.replaceSubrange(pageStart..<pageEnd, with: slice)

            if let spilled, !spilled.isEmpty {
                carry = spilled
                currentPage += 1
                localIndex = 0
            } else {
                carry = nil
            }
        }

        result = compactWithinPages(result, itemsPerPage: itemsPerPage)
        result = removeEmptyPages(result, itemsPerPage: itemsPerPage)
        return padToPageBoundary(result, itemsPerPage: itemsPerPage)
    }

    /// Computes live visual preview slots during a drag operation, matching the actual drop behavior
    /// without shifting unrelated pages across page boundaries!
    static func visualItemsForDrag(
        sourceItems: [LaunchpadItem],
        dragging: LaunchpadItem,
        pendingDropIndex: Int?,
        itemsPerPage: Int
    ) -> [LaunchpadItem] {
        guard let pending = pendingDropIndex,
              itemsPerPage > 0,
              let sourceIndex = sourceItems.firstIndex(of: dragging) else {
            return sourceItems
        }

        var result = padToPageBoundary(sourceItems, itemsPerPage: itemsPerPage)
        let clampedPending = max(0, min(pending, max(0, result.count - 1)))
        let sourcePage = sourceIndex / itemsPerPage
        let targetPage = clampedPending / itemsPerPage

        let placeholder = LaunchpadItem.empty("drag_placeholder_\(dragging.id)")

        if sourcePage == targetPage {
            let pageStart = sourcePage * itemsPerPage
            let pageEnd = min(pageStart + itemsPerPage, result.count)
            var slice = Array(result[pageStart..<pageEnd])
            let localFrom = sourceIndex - pageStart
            let localTo = max(0, min(clampedPending - pageStart, slice.count - 1))
            slice.remove(at: localFrom)
            slice.insert(placeholder, at: localTo)
            result.replaceSubrange(pageStart..<pageEnd, with: slice)
        } else {
            // Leave source slot visually empty (source page stays stable) and open a placeholder slot on target page.
            result[sourceIndex] = .empty("drag_origin_\(dragging.id)")
            let pageStart = targetPage * itemsPerPage
            let pageEnd = min(pageStart + itemsPerPage, result.count)
            var slice = Array(result[pageStart..<pageEnd])
            let localTo = max(0, min(clampedPending - pageStart, slice.count - 1))
            slice.insert(placeholder, at: localTo)
            if slice.count > itemsPerPage {
                slice.removeLast()
            }
            result.replaceSubrange(pageStart..<pageEnd, with: slice)
        }

        return result
    }

    // MARK: - Folder Operations

    static func createFolder(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        apps folderApps: [AppInfo],
        name: String,
        insertAt insertIndex: Int?,
        itemsPerPage: Int
    ) -> (result: MutationResult, createdFolder: FolderInfo) {
        let uniqueApps = deduplicateApps(folderApps, preferLatest: true)
        let folder = FolderInfo(name: name, apps: uniqueApps)
        var newFolders = folders
        newFolders.append(folder)

        let appPathSet = Set(uniqueApps.map(\.url.path))
        var newItems = items
        var matchedIndices: [Int] = []

        for (idx, item) in newItems.enumerated() {
            if case let .app(app) = item, appPathSet.contains(app.url.path) {
                matchedIndices.append(idx)
                newItems[idx] = .empty(UUID().uuidString)
            }
        }

        if newItems.isEmpty {
            newItems = [.folder(folder)]
        } else {
            let desired = insertIndex ?? matchedIndices.min() ?? 0
            let safeIndex = max(0, min(desired, newItems.count - 1))
            if newItems[safeIndex].isEmpty {
                newItems[safeIndex] = .folder(folder)
            } else {
                newItems.insert(.folder(folder), at: safeIndex)
            }
        }

        newItems = compactWithinPages(newItems, itemsPerPage: itemsPerPage)
        newItems = removeEmptyPages(newItems, itemsPerPage: itemsPerPage)
        newItems = padToPageBoundary(newItems, itemsPerPage: itemsPerPage)

        return (MutationResult(items: newItems, folders: newFolders), folder)
    }

    static func addAppToFolder(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        app: AppInfo,
        folderID: String,
        insertAt targetIndexInFolder: Int? = nil,
        itemsPerPage: Int
    ) -> MutationResult {
        var newFolders = folders
        guard let folderIndex = newFolders.firstIndex(where: { $0.id == folderID }) else {
            return MutationResult(items: items, folders: folders)
        }

        // Remove app from any other folder first to maintain uniqueness invariant.
        for idx in newFolders.indices where idx != folderIndex {
            newFolders[idx].apps.removeAll { $0.url.path == app.url.path }
        }

        var updatedFolder = newFolders[folderIndex]
        updatedFolder.apps.removeAll { $0.url.path == app.url.path }
        if let targetIndexInFolder {
            let clamped = max(0, min(targetIndexInFolder, updatedFolder.apps.count))
            updatedFolder.apps.insert(app, at: clamped)
        } else {
            updatedFolder.apps.append(app)
        }
        newFolders[folderIndex] = updatedFolder

        // Remove any other folders that became empty.
        let emptyOtherIDs = Set(newFolders.filter { $0.apps.isEmpty }.map(\.id))
        newFolders.removeAll { emptyOtherIDs.contains($0.id) }

        var newItems = items
        for idx in newItems.indices {
            switch newItems[idx] {
            case .app(let existing) where existing.url.path == app.url.path:
                newItems[idx] = .empty(UUID().uuidString)
            case .folder(let existing) where existing.id == updatedFolder.id:
                newItems[idx] = .folder(updatedFolder)
            case .folder(let existing) where emptyOtherIDs.contains(existing.id):
                newItems[idx] = .empty(UUID().uuidString)
            default:
                break
            }
        }

        newItems = compactWithinPages(newItems, itemsPerPage: itemsPerPage)
        newItems = removeEmptyPages(newItems, itemsPerPage: itemsPerPage)
        newItems = padToPageBoundary(newItems, itemsPerPage: itemsPerPage)

        return MutationResult(items: newItems, folders: newFolders)
    }

    static func removeAppFromFolder(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        app: AppInfo,
        folderID: String,
        preferredPage: Int,
        isHandoffDrag: Bool,
        itemsPerPage: Int
    ) -> MutationResult {
        var newFolders = folders
        guard let folderIndex = newFolders.firstIndex(where: { $0.id == folderID }) else {
            return MutationResult(items: items, folders: folders)
        }

        var updatedFolder = newFolders[folderIndex]
        updatedFolder.apps.removeAll { $0.url.path == app.url.path }
        let folderRemoved = updatedFolder.apps.isEmpty

        if folderRemoved {
            newFolders.remove(at: folderIndex)
        } else {
            newFolders[folderIndex] = updatedFolder
        }

        var newItems = padToPageBoundary(items, itemsPerPage: itemsPerPage)
        var folderPageIndex = preferredPage

        for idx in newItems.indices {
            switch newItems[idx] {
            case .folder(let f) where f.id == folderID:
                folderPageIndex = idx / max(1, itemsPerPage)
                newItems[idx] = folderRemoved ? .empty(UUID().uuidString) : .folder(updatedFolder)
            case .app(let existing) where existing.url.path == app.url.path:
                // Clean any accidental duplicate top-level entry.
                newItems[idx] = .empty(UUID().uuidString)
            default:
                break
            }
        }

        // Place the extracted app on the folder's page first (if an empty slot exists),
        // then preferred page, then any empty slot, otherwise append to a new page.
        let placed = placeAppInPageOrFallback(
            app,
            items: &newItems,
            preferredPage: folderPageIndex,
            itemsPerPage: itemsPerPage
        )
        if !placed {
            newItems.append(.app(app))
            newItems = padToPageBoundary(newItems, itemsPerPage: itemsPerPage)
        }

        if !isHandoffDrag {
            newItems = compactWithinPages(newItems, itemsPerPage: itemsPerPage)
            newItems = removeEmptyPages(newItems, itemsPerPage: itemsPerPage)
            newItems = padToPageBoundary(newItems, itemsPerPage: itemsPerPage)
        }

        return MutationResult(items: newItems, folders: newFolders)
    }

    /// Dissolves a folder, releasing all its apps back onto the top-level grid near the folder's page.
    static func dissolveFolder(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        folderID: String,
        itemsPerPage: Int
    ) -> MutationResult {
        var newFolders = folders
        guard let folderIndex = newFolders.firstIndex(where: { $0.id == folderID }) else {
            return MutationResult(items: items, folders: folders)
        }

        let releasedApps = newFolders.remove(at: folderIndex).apps
        var newItems = padToPageBoundary(items, itemsPerPage: itemsPerPage)
        var folderPage = 0

        for idx in newItems.indices {
            if case .folder(let f) = newItems[idx], f.id == folderID {
                folderPage = idx / max(1, itemsPerPage)
                newItems[idx] = .empty(UUID().uuidString)
            }
        }

        let existingPaths = Set(newItems.compactMap { $0.appInfoIfApp?.url.path })
        for app in releasedApps where !existingPaths.contains(app.url.path) {
            if !placeAppInPageOrFallback(app, items: &newItems, preferredPage: folderPage, itemsPerPage: itemsPerPage) {
                newItems.append(.app(app))
                newItems = padToPageBoundary(newItems, itemsPerPage: itemsPerPage)
            }
        }

        newItems = compactWithinPages(newItems, itemsPerPage: itemsPerPage)
        newItems = removeEmptyPages(newItems, itemsPerPage: itemsPerPage)
        newItems = padToPageBoundary(newItems, itemsPerPage: itemsPerPage)
        return MutationResult(items: newItems, folders: newFolders)
    }

    /// Replaces a temporary spring-created 1-app folder back with its single app in place
    /// (used when a user drags an app out of a spring-opened new folder without dropping it inside).
    static func restoreSingleAppFolderInPlace(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        folderID: String
    ) -> MutationResult {
        var newFolders = folders
        guard let folderIdx = newFolders.firstIndex(where: { $0.id == folderID }) else {
            return MutationResult(items: items, folders: folders)
        }
        let folder = newFolders[folderIdx]
        guard folder.apps.count == 1, let soleApp = folder.apps.first else {
            return MutationResult(items: items, folders: folders)
        }

        newFolders.remove(at: folderIdx)
        var newItems = items
        for idx in newItems.indices {
            if case .folder(let f) = newItems[idx], f.id == folderID {
                newItems[idx] = .app(soleApp)
                break
            }
        }
        return MutationResult(items: newItems, folders: newFolders)
    }

    static func renameFolder(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        folderID: String,
        newName: String
    ) -> MutationResult {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return MutationResult(items: items, folders: folders) }

        var newFolders = folders
        guard let folderIdx = newFolders.firstIndex(where: { $0.id == folderID }) else {
            return MutationResult(items: items, folders: folders)
        }
        guard newFolders[folderIdx].name != trimmed else {
            return MutationResult(items: items, folders: folders)
        }

        var updated = newFolders[folderIdx]
        updated.name = trimmed
        newFolders[folderIdx] = updated

        var newItems = items
        for idx in newItems.indices {
            if case .folder(let f) = newItems[idx], f.id == folderID {
                newItems[idx] = .folder(updated)
            }
        }

        return MutationResult(items: newItems, folders: newFolders)
    }

    static func reorderAppsInFolder(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        folderID: String,
        reorderedApps: [AppInfo]
    ) -> MutationResult {
        var newFolders = folders
        guard let folderIdx = newFolders.firstIndex(where: { $0.id == folderID }) else {
            return MutationResult(items: items, folders: folders)
        }
        var updated = newFolders[folderIdx]
        updated.apps = deduplicateApps(reorderedApps, preferLatest: true)
        newFolders[folderIdx] = updated

        var newItems = items
        for idx in newItems.indices {
            if case .folder(let f) = newItems[idx], f.id == folderID {
                newItems[idx] = .folder(updated)
            }
        }
        return MutationResult(items: newItems, folders: newFolders)
    }

    /// Sorts all top-level items alphabetically (A–Z) while preserving user-created folders (and sorting apps inside each folder too).
    static func sortAlphabetically(
        items: [LaunchpadItem],
        folders: [FolderInfo],
        itemsPerPage: Int
    ) -> MutationResult {
        let sortedFolders = folders.map { folder -> FolderInfo in
            var copy = folder
            copy.apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return copy
        }
        let folderByID = folderLookup(from: sortedFolders)

        var nonEmpty: [LaunchpadItem] = items.compactMap { item in
            switch item {
            case .app(let app):
                return .app(app)
            case .folder(let folder):
                return .folder(folderByID[folder.id] ?? folder)
            case .empty:
                return nil
            }
        }

        nonEmpty.sort { lhs, rhs in
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }

        let padded = padToPageBoundary(nonEmpty, itemsPerPage: itemsPerPage)
        return MutationResult(items: padded, folders: sortedFolders)
    }

    // MARK: - Private Helpers

    private static func placeAppInPageOrFallback(
        _ app: AppInfo,
        items: inout [LaunchpadItem],
        preferredPage: Int,
        itemsPerPage: Int
    ) -> Bool {
        guard itemsPerPage > 0, !items.isEmpty else { return false }
        let pageCount = (items.count + itemsPerPage - 1) / itemsPerPage
        let safePage = max(0, min(preferredPage, pageCount - 1))

        // 1. Try empty slot on the preferred page.
        let pageStart = safePage * itemsPerPage
        let pageEnd = min(pageStart + itemsPerPage, items.count)
        for idx in pageStart..<pageEnd {
            if items[idx].isEmpty {
                items[idx] = .app(app)
                return true
            }
        }

        // 2. Try empty slot on any subsequent page, then earlier pages.
        if let idx = items.indices.first(where: { items[$0].isEmpty }) {
            items[idx] = .app(app)
            return true
        }

        return false
    }
}
