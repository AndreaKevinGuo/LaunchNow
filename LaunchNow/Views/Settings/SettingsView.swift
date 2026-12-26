import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var appStore: AppStore
    @ObservedObject private var settings: AppSettings
    @StateObject private var updater = UpdaterService.shared

    init(appStore: AppStore) {
        self.appStore = appStore
        self._settings = ObservedObject(wrappedValue: appStore.settings)
    }

    @State private var showResetConfirm = false
    @State private var showAddHiddenApps = false
    @State private var hideAppSearchText: String = ""
    @State private var pendingHiddenSelections: Set<String> = []
    @State private var cachedManageableApps: [AppInfo] = []
    @State private var launchAtLogin: Bool = LoginItemService.isEnabled

    // Export / Import feedback alert
    @State private var showBackupAlert = false
    @State private var backupAlertTitle = ""
    @State private var backupAlertMessage = ""

    private var hiddenApps: [AppInfo] {
        cachedManageableApps.filter { appStore.isAppHidden(path: $0.url.path) }
    }

    private var filteredAddableApps: [AppInfo] {
        let query = hideAppSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return cachedManageableApps.filter { app in
            guard !appStore.isAppHidden(path: app.url.path) else { return false }
            if query.isEmpty { return true }
            return app.name.lowercased().contains(query) ||
                   app.englishName.lowercased().contains(query) ||
                   app.url.path.lowercased().contains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection

            ScrollView {
                VStack(spacing: 14) {
                    appearanceAndBehaviorSection
                    Divider()
                    scannedFoldersSection
                    Divider()
                    hiddenAppsSection
                    Divider()
                    backupSection
                    Divider()
                    updatesAndWelcomeSection
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.automatic)

            Divider()
                .padding(.horizontal)
                .padding(.vertical, 8)

            footerActionsSection
        }
        .padding()
        .frame(minWidth: 470, maxWidth: 540, minHeight: 540, maxHeight: 680)
        .onAppear {
            refreshManageableApps()
            launchAtLogin = LoginItemService.isEnabled
        }
        .onChange(of: appStore.apps) { _, _ in
            refreshManageableApps()
        }
        .onChange(of: appStore.settings.hiddenAppPaths) { _, _ in
            refreshManageableApps()
        }
        .alert(backupAlertTitle, isPresented: $showBackupAlert) {
            Button(NSLocalizedString("Confirm", comment: "Confirm"), role: .cancel) {}
        } message: {
            Text(backupAlertMessage)
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("LaunchNow")
                .font(.title)
            Text("v\(appVersion())")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                appStore.isSetting = false
            } label: {
                Image(systemName: "xmark")
                    .font(.title2.bold())
                    .foregroundStyle(.placeholder)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
        }
        .padding()
    }

    // MARK: - Appearance & Behavior

    private var appearanceAndBehaviorSection: some View {
        VStack(spacing: 10) {
            HStack {
                Text(NSLocalizedString("Style", comment: "Classic Launchpad (Fullscreen)"))
                Spacer()
                Toggle("", isOn: $settings.isFullscreenMode)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            HStack {
                Text(NSLocalizedString("ShowAppName", comment: "Show app name"))
                Spacer()
                Toggle("", isOn: $settings.showAppNameBelowIcon)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            HStack {
                Text(NSLocalizedString("Gesture", comment: "4-Finger Trackpad Gesture"))
                Spacer()
                Toggle("", isOn: $settings.isGlobalPinchEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            HStack {
                Text(NSLocalizedString("GlobalShortcut", comment: "Global shortcut"))
                Spacer()
                HotKeyRecorderView(shortcut: $settings.globalHotKey)
            }

            HStack {
                Text(NSLocalizedString("ShowMenuBarIcon", comment: "Show menu bar icon"))
                Spacer()
                Toggle("", isOn: $settings.showMenuBarIcon)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            HStack {
                Text(NSLocalizedString("LaunchAtLogin", comment: "Launch at login"))
                Spacer()
                Toggle("", isOn: Binding(
                    get: { launchAtLogin },
                    set: { enabled in
                        launchAtLogin = LoginItemService.setEnabled(enabled)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            HStack {
                Text(NSLocalizedString("StartInBackground", comment: "Start silently in background"))
                Spacer()
                Toggle("", isOn: $settings.startInBackground)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            HStack {
                Text(NSLocalizedString("MaterialOpacity", comment: "Material opacity"))
                VStack(spacing: 2) {
                    Slider(value: $settings.materialOpacity, in: 0.1...1.0)
                    HStack {
                        Text(NSLocalizedString("Low", comment: "Low")).font(.footnote)
                        Spacer()
                        Text(NSLocalizedString("High", comment: "High")).font(.footnote)
                    }
                }
            }

            HStack {
                Text(NSLocalizedString("ScrollSensitivity", comment: "Scrolling sensitivity"))
                VStack(spacing: 2) {
                    Slider(value: $settings.scrollSensitivity, in: 0.01...0.99)
                    HStack {
                        Text(NSLocalizedString("Low", comment: "Low")).font(.footnote)
                        Spacer()
                        Text(NSLocalizedString("High", comment: "High")).font(.footnote)
                    }
                }
            }

            HStack {
                Text(NSLocalizedString("IconSize", comment: "Icon size"))
                VStack(spacing: 2) {
                    Slider(value: $settings.iconScale, in: 0.3...1.2)
                    HStack {
                        Text(NSLocalizedString("Small", comment: "Small")).font(.footnote)
                        Spacer()
                        Text(NSLocalizedString("Large", comment: "Large")).font(.footnote)
                    }
                }
                Button {
                    settings.iconScale = 0.8
                } label: {
                    Text(NSLocalizedString("DefaultSize", comment: "Default size"))
                }
            }

            HStack {
                Text(NSLocalizedString("DisplayedLanguage", comment: "Displayed language"))
                Spacer()
                Button {
                    AppDelegate.shared?.requestHideWindow {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } label: {
                    Text(NSLocalizedString("Language", comment: "Language..."))
                }
            }
        }
    }

    // MARK: - Scanned Folders

    private var scannedFoldersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(NSLocalizedString("CustomizeScannedFolder", comment: "Customize scanned folder"))
                Spacer()
                Button {
                    addCustomSearchFolder()
                } label: {
                    Label(NSLocalizedString("Add", comment: "Add"), systemImage: "plus")
                }
                Button {
                    appStore.settings.resetSearchPathsToDefault()
                } label: {
                    Label(NSLocalizedString("ResetToDefault", comment: "Reset to default"), systemImage: "arrow.uturn.backward")
                }
            }

            if appStore.defaultSearchPaths.isEmpty && appStore.customSearchPaths.isEmpty {
                Text(NSLocalizedString("NoFolders", comment: "No folders"))
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(appStore.defaultSearchPaths, id: \.self) { path in
                            folderPathRow(path: path) {
                                appStore.settings.defaultSearchPaths.removeAll { $0 == path }
                            }
                        }
                        ForEach(appStore.customSearchPaths, id: \.self) { path in
                            folderPathRow(path: path) {
                                appStore.settings.customSearchPaths.removeAll { $0 == path }
                            }
                        }
                    }
                }
                .frame(height: 80)
                .scrollIndicators(.hidden)
            }
        }
    }

    private func folderPathRow(path: String, onDelete: @escaping () -> Void) -> some View {
        HStack {
            Text(path)
                .font(.footnote)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.vertical, 2)
            Spacer()
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .font(.footnote)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Hidden Apps

    private var hiddenAppsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(NSLocalizedString("HiddenApps", comment: "Hidden apps"))
                Spacer()
                Button {
                    hideAppSearchText = ""
                    pendingHiddenSelections.removeAll()
                    showAddHiddenApps = true
                } label: {
                    Label(NSLocalizedString("Add", comment: "Add"), systemImage: "plus")
                }
                Button {
                    appStore.clearAllHiddenApps()
                } label: {
                    Label(NSLocalizedString("ClearHiddenApps", comment: "Clear hidden"), systemImage: "arrow.uturn.backward")
                }
                .disabled(hiddenApps.isEmpty)
            }

            if hiddenApps.isEmpty {
                Text(NSLocalizedString("NoHiddenApps", comment: "No hidden apps"))
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(hiddenApps, id: \.id) { app in
                            HStack(spacing: 10) {
                                Image(nsImage: IconCacheService.shared.icon(for: app.url.path))
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: 20, height: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.name)
                                        .font(.body)
                                    Text(app.url.path)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    appStore.setAppHidden(false, app: app)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.footnote)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.hidden)
                .frame(height: 80)
            }
        }
        .sheet(isPresented: $showAddHiddenApps) {
            addHiddenAppsSheet
        }
    }

    private var addHiddenAppsSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(NSLocalizedString("AddHiddenApps", comment: "Add hidden apps"))
                    .font(.title2.bold())
                Spacer()
                Button {
                    showAddHiddenApps = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.title3.bold())
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            TextField(NSLocalizedString("Search", comment: "Search"), text: $hideAppSearchText)
                .textFieldStyle(.roundedBorder)

            if filteredAddableApps.isEmpty {
                Spacer()
                HStack {
                    Spacer()
                    Text(NSLocalizedString("NoAppsFound", comment: "No apps found"))
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredAddableApps, id: \.id) { app in
                            HStack(spacing: 10) {
                                Image(nsImage: IconCacheService.shared.icon(for: app.url.path))
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: 20, height: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.name)
                                        .font(.body)
                                    Text(app.url.path)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { pendingHiddenSelections.contains(app.url.path) },
                                    set: { isOn in
                                        if isOn {
                                            pendingHiddenSelections.insert(app.url.path)
                                        } else {
                                            pendingHiddenSelections.remove(app.url.path)
                                        }
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 4)
                }
                .frame(height: 380)
            }

            HStack {
                Spacer()
                Button(NSLocalizedString("Cancel", comment: "Cancel")) {
                    showAddHiddenApps = false
                }
                Button(NSLocalizedString("Confirm", comment: "Confirm")) {
                    appStore.setAppsHidden(true, paths: Array(pendingHiddenSelections))
                    pendingHiddenSelections.removeAll()
                    showAddHiddenApps = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(pendingHiddenSelections.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    // MARK: - Backup (Export / Import)

    private var backupSection: some View {
        HStack {
            Button {
                exportBackupFile()
            } label: {
                Label(NSLocalizedString("Export", comment: "Export Data"), systemImage: "square.and.arrow.up")
            }

            Button {
                importBackupFile()
            } label: {
                Label(NSLocalizedString("Import", comment: "Import Data"), systemImage: "square.and.arrow.down")
            }
        }
    }

    // MARK: - Updates & Introduction

    private var updatesAndWelcomeSection: some View {
        HStack {
            Button {
                updater.checkForUpdate()
            } label: {
                HStack(spacing: 6) {
                    if updater.isChecking {
                        ProgressView()
                            .controlSize(.small)
                        Text(NSLocalizedString("CheckingUpdates", comment: "Checking..."))
                    } else {
                        Text(NSLocalizedString("CheckUpdates", comment: "Check for Updates"))
                    }
                }
            }
            .disabled(updater.isChecking)
            .alert(updater.alertTitle, isPresented: $updater.showAlert) {
                if let url = updater.alertURL {
                    Button(NSLocalizedString("Confirm", comment: "Confirm")) {
                        AppDelegate.shared?.requestHideWindow {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button(NSLocalizedString("Cancel", comment: "Cancel"), role: .cancel) {}
                } else {
                    Button(NSLocalizedString("Confirm", comment: "Confirm"), role: .cancel) {}
                }
            } message: {
                Text(updater.alertMessage)
            }

            Spacer()

            Button {
                appStore.showWelcomeSheet = true
            } label: {
                Text(NSLocalizedString("About", comment: "About"))
            }
            .sheet(isPresented: $appStore.showWelcomeSheet) {
                WelcomeView(appStore: appStore)
            }
        }
    }

    // MARK: - Footer Actions

    private var footerActionsSection: some View {
        HStack {
            Button {
                appStore.refresh()
            } label: {
                Label(NSLocalizedString("Refresh", comment: "Refresh"), systemImage: "arrow.clockwise")
            }

            Spacer()

            Button {
                showResetConfirm = true
            } label: {
                Label(NSLocalizedString("ResetLayout", comment: "Reset Layout"), systemImage: "arrow.counterclockwise")
                    .foregroundStyle(Color.red)
            }
            .alert(NSLocalizedString("ConfirmReset", comment: "Confirm to reset layout?"), isPresented: $showResetConfirm) {
                Button(NSLocalizedString("Reset", comment: "Reset"), role: .destructive) {
                    appStore.resetLayout()
                }
                Button(NSLocalizedString("Cancel", comment: "Cancel"), role: .cancel) {}
            } message: {
                Text(NSLocalizedString("ResetAlert", comment: "ResetAlert"))
            }

            Button {
                if let delegate = AppDelegate.shared {
                    delegate.terminateApplication()
                } else {
                    NSApp.terminate(nil)
                }
            } label: {
                Label(NSLocalizedString("Quit", comment: "Quit"), systemImage: "xmark.circle")
                    .foregroundStyle(Color.red)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 6)
    }

    // MARK: - Helpers & Actions

    private func refreshManageableApps() {
        cachedManageableApps = appStore.allManageableApps()
    }

    private func appVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0.0"
    }

    private func addCustomSearchFolder() {
        let urls: [URL]? = AppDelegate.shared?.runModalPanel {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            panel.canCreateDirectories = false
            panel.prompt = NSLocalizedString("Add", comment: "Add")
            panel.message = NSLocalizedString("AddFolder", comment: "Add folder")
            return panel.runModal() == .OK ? panel.urls : nil
        }

        guard let urls, !urls.isEmpty else { return }
        var merged = appStore.settings.customSearchPaths
        for url in urls {
            let normalized = url.standardizedFileURL.path
            if !merged.contains(normalized) {
                merged.append(normalized)
            }
        }
        appStore.settings.customSearchPaths = merged
    }

    private func exportBackupFile() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let defaultFilename = "LaunchNow_Backup_\(formatter.string(from: Date())).json"

        let destinationURL: URL? = AppDelegate.shared?.runModalPanel {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = defaultFilename
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            panel.message = NSLocalizedString("ExportPrompt", comment: "Choose export location")
            return panel.runModal() == .OK ? panel.url : nil
        }

        guard let destinationURL else { return }

        do {
            try appStore.exportBackup(to: destinationURL)
            backupAlertTitle = NSLocalizedString("ExportSuccessTitle", comment: "Export Successful")
            backupAlertMessage = NSLocalizedString("ExportSuccessMessage", comment: "Export message")
            showBackupAlert = true
        } catch {
            backupAlertTitle = NSLocalizedString("ExportFailedTitle", comment: "Export Failed")
            backupAlertMessage = error.localizedDescription
            showBackupAlert = true
        }
    }

    private func importBackupFile() {
        let sourceURL: URL? = AppDelegate.shared?.runModalPanel {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [.json, .folder]
            panel.prompt = NSLocalizedString("Import", comment: "Import")
            panel.message = NSLocalizedString("ImportPrompt", comment: "Choose backup file or folder")
            return panel.runModal() == .OK ? panel.url : nil
        }

        guard let sourceURL else { return }

        do {
            try appStore.importBackup(from: sourceURL)
            backupAlertTitle = NSLocalizedString("ImportSuccessTitle", comment: "Import Successful")
            backupAlertMessage = NSLocalizedString("ImportSuccessMessage", comment: "Import message")
            showBackupAlert = true
        } catch {
            backupAlertTitle = NSLocalizedString("ImportFailedTitle", comment: "Import Failed")
            backupAlertMessage = error.localizedDescription
            showBackupAlert = true
        }
    }
}
