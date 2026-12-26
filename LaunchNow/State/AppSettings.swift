import Combine
import Foundation

/// Centralized, UserDefaults-backed preferences store preserving 100% key compatibility with v1.x.
@MainActor
final class AppSettings: ObservableObject {

    private enum Keys {
        static let isFullscreenMode = "isFullscreenMode"
        static let scrollSensitivity = "scrollSensitivity"
        static let iconScale = "iconScale"
        static let showAppNameBelowIcon = "showAppNameBelowIcon"
        static let isGlobalPinchEnabled = "isGlobalPinchEnabled"
        static let materialOpacity = "materialOpacity"
        static let defaultSearchPaths = "defaultApplicationSearchPaths"
        static let customSearchPaths = "customApplicationSearchPaths"
        static let hiddenApplicationPaths = "hiddenApplicationPaths"
        static let globalHotKeyShortcut = "globalHotKeyShortcut"
        static let showMenuBarIcon = "showMenuBarIcon"
        static let startInBackground = "startInBackground"
        static let hasSeenWelcome = "hasSeenWelcomeV3"
    }

    private let defaults: UserDefaults
    private var isBootstrapping = true

    @Published var isFullscreenMode: Bool {
        didSet {
            guard !isBootstrapping, oldValue != isFullscreenMode else { return }
            defaults.set(isFullscreenMode, forKey: Keys.isFullscreenMode)
        }
    }

    @Published var scrollSensitivity: Double {
        didSet {
            guard !isBootstrapping, oldValue != scrollSensitivity else { return }
            defaults.set(scrollSensitivity, forKey: Keys.scrollSensitivity)
        }
    }

    @Published var iconScale: Double {
        didSet {
            guard !isBootstrapping, oldValue != iconScale else { return }
            defaults.set(iconScale, forKey: Keys.iconScale)
        }
    }

    @Published var showAppNameBelowIcon: Bool {
        didSet {
            guard !isBootstrapping, oldValue != showAppNameBelowIcon else { return }
            defaults.set(showAppNameBelowIcon, forKey: Keys.showAppNameBelowIcon)
        }
    }

    @Published var isGlobalPinchEnabled: Bool {
        didSet {
            guard !isBootstrapping, oldValue != isGlobalPinchEnabled else { return }
            defaults.set(isGlobalPinchEnabled, forKey: Keys.isGlobalPinchEnabled)
        }
    }

    @Published var materialOpacity: Double {
        didSet {
            guard !isBootstrapping, oldValue != materialOpacity else { return }
            defaults.set(materialOpacity, forKey: Keys.materialOpacity)
        }
    }

    @Published var defaultSearchPaths: [String] {
        didSet {
            guard !isBootstrapping, oldValue != defaultSearchPaths else { return }
            defaults.set(defaultSearchPaths, forKey: Keys.defaultSearchPaths)
        }
    }

    @Published var customSearchPaths: [String] {
        didSet {
            guard !isBootstrapping, oldValue != customSearchPaths else { return }
            defaults.set(customSearchPaths, forKey: Keys.customSearchPaths)
        }
    }

    @Published var hiddenAppPaths: Set<String> {
        didSet {
            guard !isBootstrapping, oldValue != hiddenAppPaths else { return }
            defaults.set(Array(hiddenAppPaths).sorted(), forKey: Keys.hiddenApplicationPaths)
        }
    }

    @Published var globalHotKey: HotKeyShortcut? {
        didSet {
            guard !isBootstrapping, oldValue != globalHotKey else { return }
            if let globalHotKey, let data = try? JSONEncoder().encode(globalHotKey) {
                defaults.set(data, forKey: Keys.globalHotKeyShortcut)
            } else {
                defaults.removeObject(forKey: Keys.globalHotKeyShortcut)
            }
        }
    }

    @Published var showMenuBarIcon: Bool {
        didSet {
            guard !isBootstrapping, oldValue != showMenuBarIcon else { return }
            defaults.set(showMenuBarIcon, forKey: Keys.showMenuBarIcon)
        }
    }

    @Published var startInBackground: Bool {
        didSet {
            guard !isBootstrapping, oldValue != startInBackground else { return }
            defaults.set(startInBackground, forKey: Keys.startInBackground)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        self.isFullscreenMode = defaults.bool(forKey: Keys.isFullscreenMode)

        let savedSensitivity = defaults.double(forKey: Keys.scrollSensitivity)
        self.scrollSensitivity = savedSensitivity > 0 ? savedSensitivity : 0.15

        if let savedScale = defaults.object(forKey: Keys.iconScale) as? Double, savedScale > 0 {
            self.iconScale = savedScale
        } else {
            self.iconScale = 0.8
        }

        self.showAppNameBelowIcon = defaults.object(forKey: Keys.showAppNameBelowIcon) as? Bool ?? true
        self.isGlobalPinchEnabled = defaults.bool(forKey: Keys.isGlobalPinchEnabled)

        if let savedOpacity = defaults.object(forKey: Keys.materialOpacity) as? Double, savedOpacity > 0 {
            self.materialOpacity = savedOpacity
        } else {
            self.materialOpacity = 0.72
        }

        if let savedDefaults = defaults.array(forKey: Keys.defaultSearchPaths) as? [String], !savedDefaults.isEmpty {
            self.defaultSearchPaths = savedDefaults
        } else {
            self.defaultSearchPaths = AppScannerService.systemDefaultSearchPaths
        }

        self.customSearchPaths = defaults.array(forKey: Keys.customSearchPaths) as? [String] ?? []

        let savedHidden = defaults.array(forKey: Keys.hiddenApplicationPaths) as? [String] ?? []
        self.hiddenAppPaths = Set(savedHidden.map { URL(fileURLWithPath: $0).standardizedFileURL.path })

        if let hotKeyData = defaults.data(forKey: Keys.globalHotKeyShortcut),
           let decoded = try? JSONDecoder().decode(HotKeyShortcut.self, from: hotKeyData) {
            self.globalHotKey = decoded
        } else {
            self.globalHotKey = nil
        }

        self.showMenuBarIcon = defaults.bool(forKey: Keys.showMenuBarIcon)
        self.startInBackground = defaults.bool(forKey: Keys.startInBackground)

        self.isBootstrapping = false
    }

    var effectiveSearchPaths: [String] {
        AppScannerService.effectiveSearchPaths(defaultPaths: defaultSearchPaths, customPaths: customSearchPaths)
    }

    func resetSearchPathsToDefault() {
        defaultSearchPaths = AppScannerService.systemDefaultSearchPaths
        customSearchPaths = []
    }

    func preferencesSnapshot() -> LaunchNowBackup.PreferencesSnapshot {
        LaunchNowBackup.PreferencesSnapshot(
            isFullscreenMode: isFullscreenMode,
            showAppNameBelowIcon: showAppNameBelowIcon,
            isGlobalPinchEnabled: isGlobalPinchEnabled,
            materialOpacity: materialOpacity,
            scrollSensitivity: scrollSensitivity,
            iconScale: iconScale,
            showMenuBarIcon: showMenuBarIcon,
            startInBackground: startInBackground
        )
    }

    func applyPreferencesSnapshot(_ snapshot: LaunchNowBackup.PreferencesSnapshot) {
        if let v = snapshot.isFullscreenMode { isFullscreenMode = v }
        if let v = snapshot.showAppNameBelowIcon { showAppNameBelowIcon = v }
        if let v = snapshot.isGlobalPinchEnabled { isGlobalPinchEnabled = v }
        if let v = snapshot.materialOpacity, v >= 0.1, v <= 1.0 { materialOpacity = v }
        if let v = snapshot.scrollSensitivity, v >= 0.01, v <= 0.99 { scrollSensitivity = v }
        if let v = snapshot.iconScale, v >= 0.3, v <= 1.2 { iconScale = v }
        if let v = snapshot.showMenuBarIcon { showMenuBarIcon = v }
        if let v = snapshot.startInBackground { startInBackground = v }
    }
}
