import AppKit
import CoreServices
import Foundation
import os

// MARK: - Localized App Name Resolution (Supports macOS 15/26+ .loctable + .lproj + System DisplayName)

nonisolated enum AppMetadataResolver {

    /// Resolves both the localized display name and the English/bundle fallback name for an `.app` bundle.
    static func resolveMetadata(for bundleURL: URL) -> AppInfo {
        let resolvedURL = bundleURL.standardizedFileURL
        let bundle = Bundle(url: resolvedURL)
        let bundleID = bundle?.bundleIdentifier
        let englishName = resolveEnglishName(for: resolvedURL, bundle: bundle)
        let localizedName = resolveLocalizedName(for: resolvedURL, bundle: bundle, fallback: englishName)

        return AppInfo(
            name: localizedName,
            englishName: englishName,
            url: resolvedURL,
            bundleIdentifier: bundleID
        )
    }

    /// Resolves the localized display name strictly honoring the winning localization for the app's
    /// active `Locale.preferredLanguages` (never leaking into lower-priority languages when the
    /// winning language relies on base `Info.plist`, such as macOS `System Settings` or `Calculator`).
    static func resolveLocalizedName(for bundleURL: URL, bundle: Bundle? = nil, fallback: String? = nil) -> String {
        let targetBundle = bundle ?? Bundle(url: bundleURL)

        // 0. Check explicit overrides from LaunchNow's own localization tables if defined for the active language.
        if let targetBundle, let special = specialCaseNameIfAny(for: targetBundle) {
            return special
        }

        let baseInfoName: String? = {
            guard let infoDict = targetBundle?.infoDictionary else { return nil }
            return nonEmpty(infoDict["CFBundleDisplayName"] as? String)
                ?? nonEmpty(infoDict["CFBundleName"] as? String)
        }()

        if let targetBundle {
            let preferences = Locale.preferredLanguages
            let loctable = loadMacInfoPlistLoctable(in: targetBundle)
            let devLoc = targetBundle.developmentLocalization

            // Gather every real localization advertised by the bundle or present in macOS InfoPlist.loctable.
            var availableSet = Set<String>()
            for loc in targetBundle.localizations where loc != "Base" {
                availableSet.insert(loc)
            }
            if let loctable {
                for key in loctable.keys {
                    availableSet.insert(key)
                }
            }
            if let devLoc, !devLoc.isEmpty, devLoc != "Base" {
                let devGroup = languageGroup(of: devLoc)
                let alreadyHasDevGroup = devGroup.map { group in
                    availableSet.contains { languageGroup(of: $0) == group }
                } ?? false
                if !alreadyHasDevGroup {
                    availableSet.insert(devLoc)
                }
            }

            if !availableSet.isEmpty {
                let matchedOrder = Bundle.preferredLocalizations(
                    from: availableSet.sorted(),
                    forPreferences: preferences
                )

                if let winner = matchedOrder.first {
                    // 1. Exact winning localization in macOS InfoPlist.loctable (macOS 13–27 apps).
                    if let loctable, let name = displayName(inLoctable: loctable, for: winner) {
                        return name
                    }

                    // 2. Exact winning localization in classic .lproj/InfoPlist.strings.
                    if let strings = readInfoPlistStrings(in: targetBundle, for: winner),
                       let name = nonEmpty(strings["CFBundleDisplayName"]) ?? nonEmpty(strings["CFBundleName"]) {
                        return name
                    }

                    // 3. Authoritative base Info.plist name when the winning localization matches the
                    //    app's development localization (e.g. `en` for System Settings, Calculator,
                    //    Image Capture, Tips, Print Center — prevents grabbing `en_AU`/`en_GB`
                    //    "Print Centre" or falling through to `zh_CN`!).
                    let winnerGroup = languageGroup(of: winner)
                    let devGroup = devLoc.flatMap { languageGroup(of: $0) }
                    if winner.caseInsensitiveCompare(devLoc ?? "") == .orderedSame ||
                       (winnerGroup != nil && winnerGroup == devGroup && !winner.contains("_") && !winner.contains("-")),
                       let baseInfoName {
                        return baseInfoName
                    }

                    // 4. Same-language/script fallback ONLY (e.g. `fr_CA` -> `fr`, `zh_HK` -> `zh_TW`,
                    //    `en_GB` -> `en`). NEVER crosses into a lower-priority language such as
                    //    falling from `en` down to `zh_CN`!
                    if let winnerGroup {
                        let sameGroupSiblings = availableSet
                            .filter { $0 != winner && languageGroup(of: $0) == winnerGroup }
                            .sorted { lhs, rhs in
                                let lParts = lhs.replacingOccurrences(of: "_", with: "-").split(separator: "-").count
                                let rParts = rhs.replacingOccurrences(of: "_", with: "-").split(separator: "-").count
                                if lParts != rParts { return lParts < rParts }
                                return lhs < rhs
                            }

                        if let loctable {
                            for sibling in sameGroupSiblings {
                                if let name = displayName(inLoctable: loctable, for: sibling) {
                                    return name
                                }
                            }
                        }
                        for sibling in sameGroupSiblings {
                            if let strings = readInfoPlistStrings(in: targetBundle, for: sibling),
                               let name = nonEmpty(strings["CFBundleDisplayName"]) ?? nonEmpty(strings["CFBundleName"]) {
                                return name
                            }
                        }
                    }

                    // 5. Fallback to base Info.plist name before ever touching Finder's global-language APIs.
                    if let baseInfoName {
                        return baseInfoName
                    }
                }
            }
        }

        // 5. Fallback to unlocalized Info.plist name before consulting Finder's global-language APIs.
        if let baseInfoName {
            return baseInfoName
        }

        if let values = try? bundleURL.resourceValues(forKeys: [.localizedNameKey]),
           let localized = nonEmpty(stripAppExtension(values.localizedName)) {
            return localized
        }

        let fsDisplay = stripAppExtension(FileManager.default.displayName(atPath: bundleURL.path))
        if let fsName = nonEmpty(fsDisplay) {
            return fsName
        }

        return fallback ?? bundleURL.deletingPathExtension().lastPathComponent
    }

    private static func resolveEnglishName(for bundleURL: URL, bundle: Bundle?) -> String {
        if let infoDict = bundle?.infoDictionary,
           let name = nonEmpty(infoDict["CFBundleDisplayName"] as? String)
                ?? nonEmpty(infoDict["CFBundleName"] as? String) {
            return name
        }
        return bundleURL.deletingPathExtension().lastPathComponent
    }

    private static func stripAppExtension(_ name: String?) -> String? {
        guard let name else { return nil }
        if name.lowercased().hasSuffix(".app") {
            return String(name.dropLast(4))
        }
        return name
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Maps a localization identifier (including legacy names like `"English"` and Chinese scripts)
    /// to a script-aware language group so `zh-Hans` never mixes with `zh-Hant` and `en` never leaks to `zh`.
    private static func languageGroup(of raw: String) -> String? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !lower.isEmpty else { return nil }

        switch lower {
        case "english": return "en"
        case "french": return "fr"
        case "german": return "de"
        case "japanese": return "ja"
        case "spanish": return "es"
        case "italian": return "it"
        case "dutch": return "nl"
        case "korean": return "ko"
        case "russian": return "ru"
        case "portuguese": return "pt"
        case "simplified chinese", "zh-hans", "zh-cn", "zh-sg": return "zh-hans"
        case "traditional chinese", "zh-hant", "zh-tw", "zh-hk", "zh-mo": return "zh-hant"
        default: break
        }

        let parts = lower.split(separator: "-")
        guard let lang = parts.first else { return nil }
        if lang == "zh" {
            if parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
                return "zh-hant"
            }
            if parts.contains("hans") || parts.contains("cn") || parts.contains("sg") {
                return "zh-hans"
            }
            return "zh-hans"
        }
        return String(lang)
    }

    /// Loads `InfoPlist.loctable`, excluding non-macOS device overrides (`~iphone`, `~ipad`, etc.)
    /// while preferring explicit `~mac` entries when present.
    private static func loadMacInfoPlistLoctable(in bundle: Bundle) -> [String: [String: Any]]? {
        guard let loctableURL = bundle.url(forResource: "InfoPlist", withExtension: "loctable"),
              let root = NSDictionary(contentsOf: loctableURL) as? [String: Any] else {
            return nil
        }

        var result: [String: [String: Any]] = [:]
        var macOverrides: [String: [String: Any]] = [:]

        for (rawKey, rawValue) in root {
            guard rawKey != "LocProvenance", let dict = rawValue as? [String: Any] else { continue }
            if let tildeIndex = rawKey.firstIndex(of: "~") {
                let suffix = rawKey[tildeIndex...].lowercased()
                if suffix == "~mac" {
                    let baseKey = String(rawKey[..<tildeIndex])
                    macOverrides[baseKey] = dict
                }
                continue
            }
            result[rawKey] = dict
        }

        for (key, dict) in macOverrides {
            result[key] = dict
        }
        return result.isEmpty ? nil : result
    }

    private static func displayName(inLoctable loctable: [String: [String: Any]], for localization: String) -> String? {
        let lower = localization.lowercased()
        let altUnderscore = lower.replacingOccurrences(of: "-", with: "_")
        let altHyphen = lower.replacingOccurrences(of: "_", with: "-")

        guard let entry = loctable.first(where: { key, _ in
            let k = key.lowercased()
            return k == lower || k == altUnderscore || k == altHyphen
        })?.value else {
            return nil
        }

        return nonEmpty(entry["CFBundleDisplayName"] as? String)
            ?? nonEmpty(entry["CFBundleName"] as? String)
    }

    private static func readInfoPlistStrings(in bundle: Bundle, for languageCode: String) -> [String: String]? {
        let variants = [
            languageCode,
            languageCode.replacingOccurrences(of: "-", with: "_"),
            languageCode.replacingOccurrences(of: "_", with: "-")
        ]

        for variant in variants {
            if let url = bundle.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: nil, localization: variant),
               let dict = NSDictionary(contentsOf: url) as? [String: String],
               !dict.isEmpty {
                return dict
            }
        }
        return nil
    }

    private static func specialCaseNameIfAny(for bundle: Bundle) -> String? {
        guard let bid = bundle.bundleIdentifier else { return nil }
        let key: String
        switch bid {
        case "com.apple.Safari":
            key = "Safari"
        case "com.apple.iWork.Pages":
            key = "Pages"
        case "com.apple.iWork.Numbers":
            key = "Numbers"
        case "com.apple.iWork.Keynote":
            key = "Keynote"
        default:
            return nil
        }
        // Only apply override if LaunchNow actually defines a localized translation for this key.
        let sentinel = "__LN_NO_OVERRIDE__"
        let localized = Bundle.main.localizedString(forKey: key, value: sentinel, table: nil)
        return localized == sentinel ? nil : localized
    }
}

// MARK: - Concurrent Application Scanner

nonisolated enum AppScannerService {

    static let systemDefaultSearchPaths: [String] = [
        "/Applications",
        "\(NSHomeDirectory())/Applications",
        "/System/Applications",
        "/System/Cryptexes/App/System/Applications"
    ]

    /// Normalizes and filters configured search paths to unique existing directories.
    static func effectiveSearchPaths(defaultPaths: [String], customPaths: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in defaultPaths + customPaths {
            let expanded = (raw as NSString).expandingTildeInPath
            let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            var isDir: ObjCBool = false
            if !seen.contains(standardized),
               FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir),
               isDir.boolValue {
                seen.insert(standardized)
                result.append(standardized)
            }
        }
        return result
    }

    static func isPathUnderSearchPaths(_ path: String, searchPaths: [String]) -> Bool {
        let expanded = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        return searchPaths.contains { base in
            expanded == base || expanded.hasPrefix(base + "/")
        }
    }

    /// Scans all search directories concurrently and returns deduplicated, metadata-enriched applications.
    static func scanApplications(in searchPaths: [String]) async -> [AppInfo] {
        guard !searchPaths.isEmpty else { return [] }

        return await withTaskGroup(of: [AppInfo].self) { group in
            for dirPath in searchPaths {
                group.addTask {
                    scanSingleDirectory(atPath: dirPath)
                }
            }

            var allApps: [AppInfo] = []
            for await batch in group {
                allApps.append(contentsOf: batch)
            }
            return LayoutEngine.deduplicateApps(allApps, preferLatest: true)
        }
    }

    static func scanSingleApp(atPath path: String) -> AppInfo? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        guard isValidApp(at: url), !isInsideAnotherApp(url) else { return nil }
        return AppMetadataResolver.resolveMetadata(for: url)
    }

    static func isValidApp(at url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "app" else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return NSWorkspace.shared.isFilePackage(atPath: url.path)
    }

    static func isInsideAnotherApp(_ url: URL) -> Bool {
        var count = 0
        for component in url.pathComponents {
            if component.lowercased().hasSuffix(".app") {
                count += 1
                if count > 1 { return true }
            }
        }
        return false
    }

    /// Extracts the outermost `.app` bundle path from an arbitrary file event path.
    /// Properly inspects path components so directories like `my.apple.stuff` are never misparsed!
    static func canonicalAppBundlePath(for rawPath: String) -> String? {
        let url = URL(fileURLWithPath: rawPath).standardizedFileURL
        var accumulated = URL(fileURLWithPath: "/")
        for component in url.pathComponents where component != "/" {
            accumulated.appendPathComponent(component)
            if component.lowercased().hasSuffix(".app") {
                return accumulated.path
            }
        }
        return nil
    }

    private static func scanSingleDirectory(atPath dirPath: String) -> [AppInfo] {
        let dirURL = URL(fileURLWithPath: dirPath)
        guard let enumerator = FileManager.default.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var found: [AppInfo] = []
        var seenPaths = Set<String>()

        for case let itemURL as URL in enumerator {
            guard itemURL.pathExtension.lowercased() == "app" else { continue }
            let resolved = itemURL.resolvingSymlinksInPath().standardizedFileURL
            guard isValidApp(at: resolved), !isInsideAnotherApp(resolved) else { continue }
            if seenPaths.insert(resolved.path).inserted {
                found.append(AppMetadataResolver.resolveMetadata(for: resolved))
            }
        }
        return found
    }
}

// MARK: - Smart FSEvents Watcher

/// Watches application directories with coalesced FSEvents and avoids false full-rescans
/// when an app updates internal files or subdirectories inside its `.app` bundle.
nonisolated final class AppDirectoryWatcher: @unchecked Sendable {

    enum ChangeBatch: Sendable {
        case fullRescan
        case incremental(Set<String>)
    }

    private struct PendingState {
        var changedAppPaths = Set<String>()
        var forceFullRescan = false
        var watchedPaths: [String] = []
    }

    private let queue = DispatchQueue(label: "com.launchnow.fsevents", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: PendingState())
    private var stream: FSEventStreamRef?
    private var debounceWorkItem: DispatchWorkItem?
    private var onChange: (@MainActor @Sendable (ChangeBatch) -> Void)?

    private let fullRescanThreshold = 40
    private let coalescingLatency: CFTimeInterval = 0.5
    private let debounceInterval: TimeInterval = 0.35

    deinit {
        stop()
    }

    func start(paths: [String], onChange: @escaping @MainActor @Sendable (ChangeBatch) -> Void) {
        stop()
        guard !paths.isEmpty else { return }

        self.onChange = onChange
        state.withLock { pending in
            pending.watchedPaths = paths
            pending.changedAppPaths.removeAll()
            pending.forceFullRescan = false
        }

        var context = FSEventStreamContext(
            version: 0,
            info: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientInfo, numEvents, eventPaths, eventFlags, _ in
            guard let clientInfo, numEvents > 0 else { return }
            let watcher = Unmanaged<AppDirectoryWatcher>.fromOpaque(clientInfo).takeUnretainedValue()
            let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            guard let pathsArray = (cfArray as NSArray) as? [String] else { return }
            watcher.handleEvents(paths: pathsArray, flagsPointer: eventFlags, count: numEvents)
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagUseCFTypes
        )

        guard let createdStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            coalescingLatency,
            flags
        ) else {
            return
        }

        stream = createdStream
        FSEventStreamSetDispatchQueue(createdStream, queue)
        FSEventStreamStart(createdStream)
    }

    func stop() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        if let activeStream = stream {
            FSEventStreamStop(activeStream)
            FSEventStreamInvalidate(activeStream)
            FSEventStreamRelease(activeStream)
            stream = nil
        }
        state.withLock { pending in
            pending.changedAppPaths.removeAll()
            pending.forceFullRescan = false
        }
    }

    private func handleEvents(
        paths: [String],
        flagsPointer: UnsafePointer<FSEventStreamEventFlags>?,
        count: Int
    ) {
        let maxCount = min(paths.count, count)
        var localForceFull = false
        var localChanged = Set<String>()

        for i in 0..<maxCount {
            let rawPath = paths[i]
            let flags = flagsPointer?[i] ?? 0

            let created = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)) != 0
            let removed = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)) != 0
            let renamed = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)) != 0
            let modified = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)) != 0
            let isDir = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
            let mustScanSubDirs = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)) != 0

            if mustScanSubDirs {
                localForceFull = true
                break
            }

            // Check `.app` bundle ownership FIRST so internal `.app/Contents/...` directory updates
            // only trigger an incremental update for that single app rather than a full system rescan!
            if let appBundlePath = AppScannerService.canonicalAppBundlePath(for: rawPath) {
                if created || removed || renamed || modified {
                    localChanged.insert(appBundlePath)
                }
                continue
            }

            // A non-bundle subdirectory inside a watched applications root changed (e.g. Utilities/ moved).
            if isDir && (created || removed || renamed) {
                localForceFull = true
                break
            }
        }

        guard localForceFull || !localChanged.isEmpty else { return }

        let forceFull = localForceFull
        let changedPaths = localChanged
        state.withLock { pending in
            if forceFull {
                pending.forceFullRescan = true
            }
            if !changedPaths.isEmpty {
                pending.changedAppPaths.formUnion(changedPaths)
            }
        }

        scheduleDebouncedDispatch()
    }

    private func scheduleDebouncedDispatch() {
        queue.async { [weak self] in
            guard let self else { return }
            self.debounceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.flushPendingChanges()
            }
            self.debounceWorkItem = work
            self.queue.asyncAfter(deadline: .now() + self.debounceInterval, execute: work)
        }
    }

    private func flushPendingChanges() {
        let batch: ChangeBatch? = state.withLock { pending in
            if pending.forceFullRescan || pending.changedAppPaths.count > fullRescanThreshold {
                pending.forceFullRescan = false
                pending.changedAppPaths.removeAll()
                return .fullRescan
            }
            guard !pending.changedAppPaths.isEmpty else { return nil }
            let paths = pending.changedAppPaths
            pending.changedAppPaths.removeAll()
            return .incremental(paths)
        }

        guard let batch, let handler = onChange else { return }
        Task { @MainActor in
            handler(batch)
        }
    }
}
