import Combine
import Foundation
import SwiftUI

nonisolated struct GitHubRelease: Decodable, Sendable {
    let tagName: String
    let htmlURL: String

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
    }
}

/// Modern async/await GitHub Release update checker targeting `AndreaKevinGuo/LaunchNow`.
@MainActor
final class UpdaterService: ObservableObject {
    static let shared = UpdaterService()

    nonisolated static let repositoryOwner = "AndreaKevinGuo"
    nonisolated static let repositoryName = "LaunchNow"
    nonisolated static let repositoryURLString = "https://github.com/AndreaKevinGuo/LaunchNow"

    @Published var isChecking = false
    @Published var showAlert = false
    @Published var alertTitle = ""
    @Published var alertMessage = ""
    @Published var alertURL: URL? = nil

    private var activeTask: Task<Void, Never>?

    private init() {}

    func checkForUpdate() {
        guard !isChecking else { return }
        isChecking = true

        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isChecking = false }

            guard let url = URL(string: "https://api.github.com/repos/\(Self.repositoryOwner)/\(Self.repositoryName)/releases/latest") else {
                return
            }

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0.0"
            request.setValue("LaunchNow/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard !Task.isCancelled else { return }

                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    presentCheckFailedAlert()
                    return
                }

                let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
                if Self.isVersion(release.tagName, greaterThan: currentVersion) {
                    self.alertTitle = NSLocalizedString("FoundNewVersion", comment: "Found New Version: ") + release.tagName
                    self.alertMessage = NSLocalizedString("GoToGithub", comment: "Go to Github to download the latest version")
                    self.alertURL = URL(string: release.htmlURL)
                } else {
                    self.alertTitle = NSLocalizedString("AlreadyLatest", comment: "Already the latest version: ") + "v\(currentVersion)"
                    self.alertMessage = NSLocalizedString("Enjoy", comment: "Enjoy")
                    self.alertURL = nil
                }
                self.showAlert = true
            } catch {
                guard !Task.isCancelled else { return }
                presentCheckFailedAlert()
            }
        }
    }

    private func presentCheckFailedAlert() {
        alertTitle = NSLocalizedString("UpdateCheckFailed", comment: "Update Check Failed")
        alertMessage = NSLocalizedString("UpdateCheckFailedMessage", comment: "Could not reach GitHub. Please check your internet connection and try again.")
        alertURL = URL(string: "\(Self.repositoryURLString)/releases")
        showAlert = true
    }

    /// SemVer comparison that correctly handles `v` prefixes and prerelease tags (e.g. `v3.0.0` > `v3.0.0-beta1`).
    nonisolated static func isVersion(_ versionA: String, greaterThan versionB: String) -> Bool {
        let parsedA = parseSemVer(versionA)
        let parsedB = parseSemVer(versionB)

        let maxCount = max(parsedA.core.count, parsedB.core.count)
        for idx in 0..<maxCount {
            let a = idx < parsedA.core.count ? parsedA.core[idx] : 0
            let b = idx < parsedB.core.count ? parsedB.core[idx] : 0
            if a != b { return a > b }
        }

        // Equal core numbers: a stable release is newer than a prerelease.
        switch (parsedA.prerelease, parsedB.prerelease) {
        case (nil, nil):
            return false
        case (nil, .some):
            return true
        case (.some, nil):
            return false
        case let (.some(preA), .some(preB)):
            return preA.localizedStandardCompare(preB) == .orderedDescending
        }
    }

    private nonisolated static func parseSemVer(_ raw: String) -> (core: [Int], prerelease: String?) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }

        let hyphenParts = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreString = String(hyphenParts[0])
        let prerelease: String? = hyphenParts.count > 1 ? String(hyphenParts[1]) : nil

        let core = coreString.split(separator: ".").map { segment -> Int in
            let digits = segment.prefix(while: { $0.isNumber })
            return Int(digits) ?? 0
        }
        return (core, prerelease)
    }
}
