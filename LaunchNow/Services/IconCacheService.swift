import AppKit
import CoreGraphics
import Foundation
import os

/// High-performance, thread-safe icon rasterization and folder thumbnail service.
///
/// Key v2.0 optimizations:
/// - Aspect-preserving off-main-thread Retina rasterization (`192×192` px) with accurate byte cost.
/// - Exact original v1.9.2 2×2 folder thumbnail geometry rendered purely with thread-safe CoreGraphics.
/// - Priority-ordered gradual preloading (active page -> adjacent pages -> background rest) with
///   bounded concurrency so app launch never stampedes CPU/IO during the user's first swipe.
/// - Zero global Combine fan-out: O(1) cache lookup + coalesced per-key async rendering.
nonisolated final class IconCacheService: @unchecked Sendable {
    static let shared = IconCacheService()

    // MARK: - Storage

    private let appIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 600
        cache.totalCostLimit = 80 * 1024 * 1024
        return cache
    }()

    private let folderIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    private struct InFlightEntry {
        let task: Task<NSImage?, Never>
        var operation: BlockOperation?
    }

    private struct InFlightState {
        var generation: UInt64 = 0
        var appTasks: [String: InFlightEntry] = [:]
        var folderTasks: [String: InFlightEntry] = [:]
    }

    private struct WarmSignature: Equatable {
        let currentPage: Int
        let itemCount: Int
        let itemsPerPage: Int
        let side: Int
    }

    private struct WarmState {
        var task: Task<Void, Never>? = nil
        var signature: WarmSignature? = nil
    }

    private let lock = OSAllocatedUnfairLock(initialState: InFlightState())
    private let gradualWarmLock = OSAllocatedUnfairLock(initialState: WarmState())
    private let pagingActiveLock = OSAllocatedUnfairLock(initialState: false)

    /// Dedicated bounded queue for synchronous `NSWorkspace.shared.icon` XPC + CoreGraphics work.
    /// Hard-capped at 6 concurrent operations so cold start stays snappy without starving Swift's
    /// cooperative thread pool or stalling the main thread during the first page swipe.
    private let renderQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.launchnow.icon-rasterizer"
        q.maxConcurrentOperationCount = 6
        q.qualityOfService = .userInitiated
        return q
    }()

    /// 96pt @ 2× = 192×192px — razor-sharp on Retina while 44% faster to decode & upload than 256px.
    private let rasterLogicalSide: CGFloat = 96
    private let rasterScale: CGFloat = 2.0

    private init() {}

    func setPagingActive(_ active: Bool) {
        pagingActiveLock.withLock { $0 = active }
    }

    private func isPagingActive() -> Bool {
        pagingActiveLock.withLock { $0 }
    }

    private func runOnRenderQueue<T: Sendable>(
        priority: Operation.QueuePriority = .normal,
        registerOperation: (@Sendable (BlockOperation) -> Void)? = nil,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            let op = BlockOperation {
                continuation.resume(returning: work())
            }
            op.queuePriority = priority
            registerOperation?(op)
            renderQueue.addOperation(op)
        }
    }

    // MARK: - Fast Synchronous Lookups (O(1), Zero Disk I/O)

    func cachedIcon(for appPath: String) -> NSImage? {
        appIconCache.object(forKey: appPath as NSString)
    }

    func icon(for appPath: String) -> NSImage {
        if let cached = appIconCache.object(forKey: appPath as NSString) {
            return cached
        }
        Task.detached(priority: .userInitiated) { [self] in
            _ = await self.loadIconAsync(for: appPath)
        }
        return NSWorkspace.shared.icon(forFile: appPath)
    }

    func areIconsCached(for appPaths: [String]) -> Bool {
        appPaths.allSatisfy { appIconCache.object(forKey: $0 as NSString) != nil }
    }

    func folderCacheKey(for folder: FolderInfo, side: CGFloat) -> String {
        let exactSide = normalizedFolderSide(side)
        let gen = lock.withLock { $0.generation }
        return "folder:\(gen):\(folder.id):\(Int(exactSide)):\(folder.previewAppPaths.joined(separator: "|"))"
    }

    private func folderAnySizeKey(for folder: FolderInfo) -> String {
        let gen = lock.withLock { $0.generation }
        return "folderAny:\(gen):\(folder.id):\(folder.previewAppPaths.joined(separator: "|"))"
    }

    func cachedFolderIcon(for folder: FolderInfo, side: CGFloat) -> NSImage? {
        let key = folderCacheKey(for: folder, side: side)
        return folderIconCache.object(forKey: key as NSString)
    }

    /// Returns any previously rendered thumbnail matching this folder's exact contents (even from a
    /// slightly different icon size) so resizing or initial display never flashes an empty glass box.
    func fallbackCachedFolderIcon(for folder: FolderInfo) -> NSImage? {
        folderIconCache.object(forKey: folderAnySizeKey(for: folder) as NSString)
    }

    func folderIcon(for folder: FolderInfo, side: CGFloat) -> NSImage {
        if let cached = cachedFolderIcon(for: folder, side: side) {
            return cached
        }
        let exactSide = normalizedFolderSide(side)
        let paths = folder.previewAppPaths
        let key = folderCacheKey(for: folder, side: exactSide)
        let anyKey = folderAnySizeKey(for: folder)
        if let fallback = folderIconCache.object(forKey: anyKey as NSString) {
            Task.detached(priority: .userInitiated) { [self] in
                _ = await self.loadFolderIconAsync(appPaths: paths, side: exactSide, cacheKey: key, anySizeKey: anyKey, queuePriority: .veryHigh)
            }
            return fallback
        }
        // Synchronous render strictly for drag-preview fallback so a dragged folder is never blank.
        if let rendered = renderFolderThumbnail(appPaths: paths, side: exactSide) {
            let pixelSide = Int(exactSide * rasterScale)
            folderIconCache.setObject(rendered, forKey: key as NSString, cost: pixelSide * pixelSide * 4)
            folderIconCache.setObject(rendered, forKey: anyKey as NSString, cost: 0)
            return rendered
        }
        return NSImage(size: NSSize(width: exactSide, height: exactSide))
    }

    // MARK: - Targeted Coalesced Async Loaders

    func loadIconAsync(for appPath: String, queuePriority: Operation.QueuePriority = .normal) async -> NSImage? {
        if let cached = appIconCache.object(forKey: appPath as NSString) {
            return cached
        }

        let task: Task<NSImage?, Never> = lock.withLock { state in
            if let existing = state.appTasks[appPath] {
                // Dynamically boost priority when a visible tile awaits an already-queued warmup op!
                if let op = existing.operation, queuePriority.rawValue > op.queuePriority.rawValue {
                    op.queuePriority = queuePriority
                }
                return existing.task
            }
            let newTask = Task.detached(priority: .userInitiated) { [self] () -> NSImage? in
                let result = await self.runOnRenderQueue(
                    priority: queuePriority,
                    registerOperation: { op in
                        self.lock.withLock { s in
                            s.appTasks[appPath]?.operation = op
                        }
                    }
                ) {
                    self.rasterizeAndCacheAppIcon(for: appPath)
                }
                _ = self.lock.withLock { $0.appTasks.removeValue(forKey: appPath) }
                return result
            }
            state.appTasks[appPath] = InFlightEntry(task: newTask, operation: nil)
            return newTask
        }

        return await task.value
    }

    func loadFolderIconAsync(for folder: FolderInfo, side: CGFloat, queuePriority: Operation.QueuePriority = .normal) async -> NSImage? {
        let exactSide = normalizedFolderSide(side)
        let key = folderCacheKey(for: folder, side: exactSide)
        if let cached = folderIconCache.object(forKey: key as NSString) {
            return cached
        }
        let anyKey = folderAnySizeKey(for: folder)
        return await loadFolderIconAsync(appPaths: folder.previewAppPaths, side: exactSide, cacheKey: key, anySizeKey: anyKey, queuePriority: queuePriority)
    }

    private func loadFolderIconAsync(
        appPaths: [String],
        side: CGFloat,
        cacheKey: String,
        anySizeKey: String,
        queuePriority: Operation.QueuePriority = .normal
    ) async -> NSImage? {
        if let cached = folderIconCache.object(forKey: cacheKey as NSString) {
            return cached
        }

        let task: Task<NSImage?, Never> = lock.withLock { state in
            if let existing = state.folderTasks[cacheKey] {
                if let op = existing.operation, queuePriority.rawValue > op.queuePriority.rawValue {
                    op.queuePriority = queuePriority
                }
                return existing.task
            }
            let genSnapshot = state.generation
            let newTask = Task.detached(priority: .userInitiated) { [self] () -> NSImage? in
                let rendered = await self.runOnRenderQueue(
                    priority: queuePriority,
                    registerOperation: { op in
                        self.lock.withLock { s in
                            s.folderTasks[cacheKey]?.operation = op
                        }
                    }
                ) {
                    self.renderFolderThumbnail(appPaths: appPaths, side: side)
                }
                let stillValid = self.lock.withLock { s -> Bool in
                    s.folderTasks.removeValue(forKey: cacheKey)
                    return s.generation == genSnapshot
                }
                guard stillValid, let rendered else { return rendered }
                let pixelSide = Int(side * self.rasterScale)
                self.folderIconCache.setObject(rendered, forKey: cacheKey as NSString, cost: pixelSide * pixelSide * 4)
                self.folderIconCache.setObject(rendered, forKey: anySizeKey as NSString, cost: 0)
                return rendered
            }
            state.folderTasks[cacheKey] = InFlightEntry(task: newTask, operation: nil)
            return newTask
        }

        return await task.value
    }

    // MARK: - Priority-Ordered Preloading

    /// Pre-warms icons in strict priority order:
    /// 1) Current page first (instant initial display),
    /// 2) Immediate neighbor pages (instant first swipe),
    /// 3) Remaining pages gradually at `.background` priority so every page is warm before reached.
    func preloadPagesGradually(
        items: [LaunchpadItem],
        currentPage: Int,
        itemsPerPage: Int,
        folderIconSide: CGFloat = 72
    ) {
        guard !items.isEmpty, itemsPerPage > 0 else { return }
        let totalPages = (items.count + itemsPerPage - 1) / itemsPerPage
        let safeCurrent = max(0, min(currentPage, totalPages - 1))
        let side = normalizedFolderSide(folderIconSide)
        let signature = WarmSignature(
            currentPage: safeCurrent,
            itemCount: items.count,
            itemsPerPage: itemsPerPage,
            side: Int(side)
        )

        // Avoid cancelling and restarting an already-active warmup for the exact same page/layout.
        let alreadyActive: Bool = gradualWarmLock.withLock { state in
            state.signature == signature && state.task != nil
        }
        if alreadyActive { return }

        func extractPage(_ pageIndex: Int) -> (paths: [String], folders: [FolderInfo]) {
            let start = pageIndex * itemsPerPage
            let end = min(start + itemsPerPage, items.count)
            guard start < end else { return ([], []) }
            var paths: [String] = []
            var folders: [FolderInfo] = []
            for item in items[start..<end] {
                switch item {
                case .app(let app):
                    paths.append(app.url.path)
                case .folder(let folder):
                    folders.append(folder)
                    paths.append(contentsOf: folder.previewAppPaths)
                case .empty:
                    break
                }
            }
            return (paths, folders)
        }

        var pageOrder: [Int] = [safeCurrent]
        if safeCurrent + 1 < totalPages { pageOrder.append(safeCurrent + 1) }
        if safeCurrent - 1 >= 0 { pageOrder.append(safeCurrent - 1) }
        for p in 0..<totalPages where !pageOrder.contains(p) {
            pageOrder.append(p)
        }

        let orderedPages = pageOrder.map { extractPage($0) }

        let newTask = Task.detached(priority: .utility) { [self] in
            defer {
                self.gradualWarmLock.withLock { state in
                    if state.signature == signature {
                        state.task = nil
                    }
                }
            }

            for (rank, page) in orderedPages.enumerated() {
                guard !Task.isCancelled else { return }

                // Pause non-visible page warmup while the user is actively swiping so GPU/CPU stay 100% free!
                if rank >= 2 {
                    while self.isPagingActive() && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                    guard !Task.isCancelled else { return }
                }

                let concurrency = rank == 0 ? 4 : (rank <= 2 ? 3 : 2)
                let queuePriority: Operation.QueuePriority = rank == 0 ? .high : (rank <= 2 ? .normal : .low)
                await self.warmBatch(paths: page.paths, maxConcurrency: concurrency, queuePriority: queuePriority)
                for folder in page.folders {
                    guard !Task.isCancelled else { return }
                    _ = await self.loadFolderIconAsync(for: folder, side: side, queuePriority: queuePriority)
                }
                // Yield briefly after neighbor pages so UI / scrolling always wins CPU scheduling.
                if rank >= 2 {
                    try? await Task.sleep(for: .milliseconds(35))
                }
            }
        }

        gradualWarmLock.withLock { state in
            state.task?.cancel()
            state.task = newTask
            state.signature = signature
        }
    }

    private func warmBatch(paths: [String], maxConcurrency: Int, queuePriority: Operation.QueuePriority) async {
        var seen = Set<String>()
        var uncached: [String] = []
        for path in paths where seen.insert(path).inserted {
            if appIconCache.object(forKey: path as NSString) == nil {
                uncached.append(path)
            }
        }
        guard !uncached.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            var iterator = uncached.makeIterator()
            for _ in 0..<min(maxConcurrency, uncached.count) {
                if let path = iterator.next() {
                    group.addTask {
                        _ = await self.loadIconAsync(for: path, queuePriority: queuePriority)
                    }
                }
            }
            while await group.next() != nil {
                if Task.isCancelled { break }
                if let nextPath = iterator.next() {
                    group.addTask {
                        _ = await self.loadIconAsync(for: nextPath, queuePriority: queuePriority)
                    }
                }
            }
        }
    }

    // MARK: - Invalidation

    func invalidateApp(at path: String) {
        appIconCache.removeObject(forKey: path as NSString)
    }

    func invalidateFolderIcons() {
        lock.withLock { state in
            state.generation &+= 1
            state.folderTasks.values.forEach { $0.task.cancel() }
            state.folderTasks.removeAll()
        }
        folderIconCache.removeAllObjects()
    }

    func clearAll() {
        gradualWarmLock.withLock { state in
            state.task?.cancel()
            state.task = nil
            state.signature = nil
        }
        lock.withLock { state in
            state.generation &+= 1
            state.appTasks.values.forEach { $0.task.cancel() }
            state.appTasks.removeAll()
            state.folderTasks.values.forEach { $0.task.cancel() }
            state.folderTasks.removeAll()
        }
        appIconCache.removeAllObjects()
        folderIconCache.removeAllObjects()
    }

    // MARK: - CoreGraphics Rasterization

    @discardableResult
    private func rasterizeAndCacheAppIcon(for appPath: String) -> NSImage? {
        if let existing = appIconCache.object(forKey: appPath as NSString) {
            return existing
        }

        let rasterized: NSImage? = autoreleasepool {
            let source = NSWorkspace.shared.icon(forFile: appPath)
            return renderCrispAppIcon(source)
        }

        guard let rasterized else { return nil }
        let pixelSide = Int(rasterLogicalSide * rasterScale)
        appIconCache.setObject(rasterized, forKey: appPath as NSString, cost: pixelSide * pixelSide * 4)
        return rasterized
    }

    private func renderCrispAppIcon(_ source: NSImage) -> NSImage? {
        let pixelSide = Int(rasterLogicalSide * rasterScale)
        let targetLogicalSize = NSSize(width: rasterLogicalSide, height: rasterLogicalSide)
        var proposedRect = NSRect(origin: .zero, size: NSSize(width: pixelSide, height: pixelSide))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pixelSide,
            height: pixelSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            if let cgImage = source.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
                return NSImage(cgImage: cgImage, size: targetLogicalSize)
            }
            return source.size.width > 0 ? source : nil
        }

        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)

        if let cgImage = source.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
            // Aspect-fit to avoid ever stretching non-square icons.
            let srcW = CGFloat(max(1, cgImage.width))
            let srcH = CGFloat(max(1, cgImage.height))
            let scaleFactor = min(CGFloat(pixelSide) / srcW, CGFloat(pixelSide) / srcH)
            let drawW = srcW * scaleFactor
            let drawH = srcH * scaleFactor
            let drawRect = CGRect(
                x: (CGFloat(pixelSide) - drawW) / 2,
                y: (CGFloat(pixelSide) - drawH) / 2,
                width: drawW,
                height: drawH
            )
            ctx.draw(cgImage, in: drawRect)
        } else if source.size.width > 0 && source.size.height > 0 {
            // Fallback for vector/PDF/custom NSImageReps that do not expose a direct CGImage.
            let nsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsContext
            let scaleFactor = min(CGFloat(pixelSide) / source.size.width, CGFloat(pixelSide) / source.size.height)
            let drawW = source.size.width * scaleFactor
            let drawH = source.size.height * scaleFactor
            let drawRect = NSRect(
                x: (CGFloat(pixelSide) - drawW) / 2,
                y: (CGFloat(pixelSide) - drawH) / 2,
                width: drawW,
                height: drawH
            )
            source.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            return nil
        }

        guard let outputCG = ctx.makeImage() else {
            return source.size.width > 0 ? source : nil
        }
        return NSImage(cgImage: outputCG, size: targetLogicalSize)
    }

    /// Exact original v1.9.2 2×2 mini-grid folder icon geometry rendered purely with CoreGraphics.
    private func renderFolderThumbnail(appPaths: [String], side: CGFloat) -> NSImage? {
        autoreleasepool {
            let scale = rasterScale
            let pixelSide = max(32, Int(side * scale))
            let pixelSize = CGSize(width: pixelSide, height: pixelSide)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

            guard let ctx = CGContext(
                data: nil,
                width: pixelSide,
                height: pixelSide,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return nil
            }

            ctx.interpolationQuality = .high
            ctx.setShouldAntialias(true)

            let rect = CGRect(origin: .zero, size: pixelSize)
            let outerInset = round(side * 0.12) * scale
            let contentRect = rect.insetBy(dx: outerInset, dy: outerInset)
            let innerInset = round(contentRect.width * 0.08)
            let innerRect = contentRect.insetBy(dx: innerInset, dy: innerInset)

            let spacing = max(2, round(innerRect.width * 0.04))
            let tile = max(1, floor((innerRect.width - spacing) / 2))
            let startX = innerRect.minX
            let topY = innerRect.maxY

            for (index, appPath) in appPaths.prefix(4).enumerated() {
                let rowTopFirst = index / 2
                let col = index % 2
                let x = startX + CGFloat(col) * (tile + spacing)
                let y = topY - CGFloat(rowTopFirst + 1) * tile - CGFloat(rowTopFirst) * spacing
                let iconRect = CGRect(x: x, y: y, width: tile, height: tile)

                let nsIcon = rasterizeAndCacheAppIcon(for: appPath) ?? NSWorkspace.shared.icon(forFile: appPath)
                var proposed = NSRect(origin: .zero, size: NSSize(width: tile, height: tile))
                if let cgImage = nsIcon.cgImage(forProposedRect: &proposed, context: nil, hints: nil) {
                    ctx.draw(cgImage, in: iconRect)
                } else if nsIcon.size.width > 0 && nsIcon.size.height > 0 {
                    let nsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = nsContext
                    nsIcon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                    NSGraphicsContext.restoreGraphicsState()
                }
            }

            guard let resultCG = ctx.makeImage() else { return nil }
            return NSImage(cgImage: resultCG, size: NSSize(width: side, height: side))
        }
    }

    private func normalizedFolderSide(_ side: CGFloat) -> CGFloat {
        max(16, side.rounded())
    }
}
