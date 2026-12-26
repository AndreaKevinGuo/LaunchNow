import Foundation

/// Represents a user-created Launchpad folder containing ordered applications.
nonisolated struct FolderInfo: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var apps: [AppInfo]
    let createdAt: Date

    init(
        id: String = UUID().uuidString,
        name: String = NSLocalizedString("Untitled", comment: "Untitled"),
        apps: [AppInfo] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.apps = apps
        self.createdAt = createdAt
    }

    /// Stable signature of the first 4 apps used to key cached 2×2 folder thumbnails.
    var previewAppPaths: [String] {
        apps.prefix(4).map(\.url.path)
    }

    static func == (lhs: FolderInfo, rhs: FolderInfo) -> Bool {
        lhs.id == rhs.id
    }

    /// Full structural equality including name and contained apps (used for SwiftUI diffing).
    func isVisuallyEquivalent(to other: FolderInfo) -> Bool {
        guard id == other.id,
              name == other.name,
              apps.count == other.apps.count else {
            return false
        }
        return zip(apps, other.apps).allSatisfy { $0.hasSameMetadata(as: $1) }
    }
}

/// A single slot in the top-level Launchpad grid.
nonisolated enum LaunchpadItem: Identifiable, Equatable, Sendable {
    case app(AppInfo)
    case folder(FolderInfo)
    case empty(String)

    var id: String {
        switch self {
        case .app(let app):
            return "app_\(app.id)"
        case .folder(let folder):
            return "folder_\(folder.id)"
        case .empty(let token):
            return "empty_\(token)"
        }
    }

    var name: String {
        switch self {
        case .app(let app):
            return app.name
        case .folder(let folder):
            return folder.name
        case .empty:
            return ""
        }
    }

    var isEmpty: Bool {
        if case .empty = self { return true }
        return false
    }

    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }

    var appInfoIfApp: AppInfo? {
        if case let .app(app) = self { return app }
        return nil
    }

    var folderInfoIfFolder: FolderInfo? {
        if case let .folder(folder) = self { return folder }
        return nil
    }

    static func == (lhs: LaunchpadItem, rhs: LaunchpadItem) -> Bool {
        lhs.id == rhs.id
    }

    /// Visual equivalence check including names and folder contents.
    func isVisuallyEquivalent(to other: LaunchpadItem) -> Bool {
        switch (self, other) {
        case let (.app(lhs), .app(rhs)):
            return lhs.hasSameMetadata(as: rhs)
        case let (.folder(lhs), .folder(rhs)):
            return lhs.isVisuallyEquivalent(to: rhs)
        case let (.empty(lhs), .empty(rhs)):
            return lhs == rhs
        default:
            return false
        }
    }
}
