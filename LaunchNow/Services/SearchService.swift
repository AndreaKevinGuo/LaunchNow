import Foundation
import os

/// Fast, incrementally cached, relevance-ranked application and folder search engine.
/// Supports localized names, English/bundle names, acronyms, and Chinese Pinyin full/initials.
nonisolated final class SearchService: @unchecked Sendable {

    struct SearchRecord: Sendable {
        let primary: String
        let english: String
        let primaryLower: String
        let englishLower: String
        let acronym: String
        let pinyinFull: String
        let pinyinInitials: String
    }

    private struct IndexState {
        var appsByPath: [String: SearchRecord] = [:]
        var foldersByID: [String: SearchRecord] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: IndexState())

    /// Incrementally updates the search index, reusing cached Pinyin/acronym records for unchanged apps
    /// so `CFStringTransform` only ever runs once per app name!
    func rebuildIndex(apps: [AppInfo], folders: [FolderInfo]) {
        let previous = lock.withLock { $0 }

        var appRecords: [String: SearchRecord] = [:]
        appRecords.reserveCapacity(apps.count + folders.reduce(0) { $0 + $1.apps.count })

        func recordForApp(_ app: AppInfo) -> SearchRecord {
            if let existing = previous.appsByPath[app.url.path],
               existing.primary == app.name && existing.english == app.englishName {
                return existing
            }
            return Self.buildRecord(primary: app.name, english: app.englishName)
        }

        for app in apps {
            appRecords[app.url.path] = recordForApp(app)
        }
        for folder in folders {
            for app in folder.apps where appRecords[app.url.path] == nil {
                appRecords[app.url.path] = recordForApp(app)
            }
        }

        var folderRecords: [String: SearchRecord] = [:]
        folderRecords.reserveCapacity(folders.count)
        for folder in folders {
            if let existing = previous.foldersByID[folder.id], existing.primary == folder.name {
                folderRecords[folder.id] = existing
            } else {
                folderRecords[folder.id] = Self.buildRecord(primary: folder.name, english: folder.name)
            }
        }

        let finalAppRecords = appRecords
        let finalFolderRecords = folderRecords
        lock.withLock { state in
            state.appsByPath = finalAppRecords
            state.foldersByID = finalFolderRecords
        }
    }

    /// Filters and ranks Launchpad items (including apps inside folders) against `query`.
    func filter(
        items: [LaunchpadItem],
        query rawQuery: String,
        hiddenPaths: Set<String>
    ) -> [LaunchpadItem] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            return items
        }

        let compactQuery = query.replacingOccurrences(of: " ", with: "")
        let snapshot = lock.withLock { $0 }

        var scoredResults: [(item: LaunchpadItem, score: Int, order: Int)] = []
        scoredResults.reserveCapacity(32)
        var seenAppPaths = Set<String>()
        var orderCounter = 0

        func considerApp(_ app: AppInfo) {
            let path = app.url.path
            guard !hiddenPaths.contains(path), seenAppPaths.insert(path).inserted else { return }
            let record = snapshot.appsByPath[path] ?? Self.buildRecord(primary: app.name, english: app.englishName)
            if let score = Self.matchScore(query: query, compactQuery: compactQuery, record: record) {
                scoredResults.append((.app(app), score, orderCounter))
                orderCounter += 1
            }
        }

        for item in items {
            switch item {
            case .app(let app):
                considerApp(app)

            case .folder(let folder):
                let folderRecord = snapshot.foldersByID[folder.id]
                    ?? Self.buildRecord(primary: folder.name, english: folder.name)
                if let score = Self.matchScore(query: query, compactQuery: compactQuery, record: folderRecord) {
                    scoredResults.append((.folder(folder), max(1, score - 2), orderCounter))
                    orderCounter += 1
                }
                for app in folder.apps {
                    considerApp(app)
                }

            case .empty:
                break
            }
        }

        scoredResults.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let nameCmp = lhs.item.name.localizedCaseInsensitiveCompare(rhs.item.name)
            if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
            return lhs.order < rhs.order
        }

        return scoredResults.map(\.item)
    }

    // MARK: - Record Construction & Scoring

    static func buildRecord(primary: String, english: String) -> SearchRecord {
        let primaryLower = primary.lowercased()
        let englishLower = english.lowercased()

        let acronym = extractAcronym(from: primary) + " " + extractAcronym(from: english)
        let (pinyinFull, pinyinInitials) = extractPinyinIfNeeded(from: primary)

        return SearchRecord(
            primary: primary,
            english: english,
            primaryLower: primaryLower,
            englishLower: englishLower,
            acronym: acronym.trimmingCharacters(in: .whitespaces),
            pinyinFull: pinyinFull,
            pinyinInitials: pinyinInitials
        )
    }

    static func matchScore(query: String, compactQuery: String, record: SearchRecord) -> Int? {
        if record.primaryLower == query || record.englishLower == query {
            return 100
        }
        if record.primaryLower.hasPrefix(query) {
            return 90
        }
        if record.englishLower.hasPrefix(query) {
            return 85
        }
        if !compactQuery.isEmpty {
            if !record.pinyinInitials.isEmpty && record.pinyinInitials.hasPrefix(compactQuery) {
                return 78
            }
            if !record.acronym.isEmpty && record.acronym.split(separator: " ").contains(where: { $0.hasPrefix(compactQuery) }) {
                return 74
            }
            if !record.pinyinFull.isEmpty && record.pinyinFull.hasPrefix(compactQuery) {
                return 70
            }
        }
        if record.primaryLower.contains(query) {
            return 60
        }
        if record.englishLower.contains(query) {
            return 55
        }
        if !compactQuery.isEmpty {
            if !record.pinyinFull.isEmpty && record.pinyinFull.contains(compactQuery) {
                return 45
            }
            if !record.pinyinInitials.isEmpty && record.pinyinInitials.contains(compactQuery) {
                return 42
            }
            if !record.acronym.isEmpty && record.acronym.contains(compactQuery) {
                return 40
            }
        }
        return nil
    }

    private static func extractAcronym(from text: String) -> String {
        var initials = ""
        var previousWasBoundary = true
        var previousWasLowercase = false

        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                let isUpper = CharacterSet.uppercaseLetters.contains(scalar)
                if previousWasBoundary || (isUpper && previousWasLowercase) {
                    initials.append(Character(scalar).lowercased())
                }
                previousWasBoundary = false
                previousWasLowercase = CharacterSet.lowercaseLetters.contains(scalar)
            } else {
                previousWasBoundary = true
                previousWasLowercase = false
            }
        }
        return initials
    }

    private static func extractPinyinIfNeeded(from text: String) -> (full: String, initials: String) {
        guard text.unicodeScalars.contains(where: { !$0.isASCII }) else {
            return ("", "")
        }

        let mutable = NSMutableString(string: text) as CFMutableString
        guard CFStringTransform(mutable, nil, kCFStringTransformToLatin, false) else {
            return ("", "")
        }
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)

        let latin = (mutable as String).lowercased()
        let tokens = latin
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }

        guard !tokens.isEmpty else { return ("", "") }
        return (tokens.joined(), String(tokens.compactMap(\.first)))
    }
}
