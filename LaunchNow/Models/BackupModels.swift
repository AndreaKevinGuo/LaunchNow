import Foundation

/// Portable JSON backup format introduced in LaunchNow 2.0.
/// Preserves page-slot layout, folders, hidden apps, custom search paths, and user preferences.
nonisolated struct LaunchNowBackup: Codable, Sendable {
    static let currentFormatVersion = 3

    let formatVersion: Int
    let appVersion: String
    let exportedAt: Date
    let itemsPerPage: Int
    let slots: [SlotEntry]
    let hiddenAppPaths: [String]
    let defaultSearchPaths: [String]?
    let customSearchPaths: [String]?
    let preferences: PreferencesSnapshot?

    nonisolated struct SlotEntry: Codable, Sendable {
        let pageIndex: Int
        let position: Int
        let kind: String // "app" | "folder" | "empty"
        let appPath: String?
        let folderId: String?
        let folderName: String?
        let folderAppPaths: [String]?
        let createdAt: Date?
    }

    nonisolated struct PreferencesSnapshot: Codable, Sendable {
        let isFullscreenMode: Bool?
        let showAppNameBelowIcon: Bool?
        let isGlobalPinchEnabled: Bool?
        let materialOpacity: Double?
        let scrollSensitivity: Double?
        let iconScale: Double?
        let showMenuBarIcon: Bool?
        let startInBackground: Bool?
    }
}
