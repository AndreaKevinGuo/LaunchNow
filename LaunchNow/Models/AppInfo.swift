import Foundation

/// Immutable, thread-safe value representing an installed macOS application.
nonisolated struct AppInfo: Identifiable, Equatable, Hashable, Sendable {
    let name: String
    let englishName: String
    let url: URL
    let bundleIdentifier: String?

    /// Canonical path used as stable unique identifier.
    var id: String { url.path }

    init(name: String, englishName: String? = nil, url: URL, bundleIdentifier: String? = nil) {
        let normalizedURL = url.standardizedFileURL
        self.name = name
        self.englishName = englishName ?? normalizedURL.deletingPathExtension().lastPathComponent
        self.url = normalizedURL
        self.bundleIdentifier = bundleIdentifier
    }

    static func == (lhs: AppInfo, rhs: AppInfo) -> Bool {
        lhs.url.path == rhs.url.path
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url.path)
    }

    /// Full content equality including localized/English metadata (used for UI diffing and refresh checks).
    func hasSameMetadata(as other: AppInfo) -> Bool {
        url.path == other.url.path &&
        name == other.name &&
        englishName == other.englishName &&
        bundleIdentifier == other.bundleIdentifier
    }
}
