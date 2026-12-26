import AppKit
import Combine
import SwiftData
import SwiftUI

@main
struct LaunchpadApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene {
        Settings {}
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?

    let appStore = AppStore()
    private(set) var modelContainer: ModelContainer?
    private(set) var windowController: LaunchpadWindowController?
    private var menuBarController: MenuBarController?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self

        let container = PersistenceService.makeModelContainer()
        modelContainer = container
        if let container {
            appStore.configure(modelContext: container.mainContext)
        }

        windowController = LaunchpadWindowController(appStore: appStore, modelContainer: container)
        setupMenuBar()
        setupGlobalHotKey()

        appStore.performInitialLoadAndScan()

        if !appStore.settings.startInBackground {
            windowController?.requestShowWindow()
        }
    }

    private func setupMenuBar() {
        let controller = MenuBarController(
            onToggle: { [weak self] in self?.windowController?.toggleWindow() },
            onOpenSettings: { [weak self] in self?.windowController?.openSettingsWindow() },
            onRefresh: { [weak self] in self?.appStore.refresh() },
            onQuit: { [weak self] in self?.terminateApplication() }
        )
        menuBarController = controller

        appStore.settings.$showMenuBarIcon
            .removeDuplicates()
            .sink { [weak controller] visible in
                controller?.setVisible(visible)
            }
            .store(in: &cancellables)
    }

    private func setupGlobalHotKey() {
        appStore.settings.$globalHotKey
            .removeDuplicates()
            .sink { [weak self] shortcut in
                GlobalHotKeyManager.shared.register(shortcut: shortcut) { [weak self] in
                    self?.windowController?.toggleWindow()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Window Forwarding API

    func requestShowWindow(completion: (() -> Void)? = nil) {
        windowController?.requestShowWindow(completion: completion)
    }

    func requestHideWindow(completion: (() -> Void)? = nil) {
        windowController?.requestHideWindow(completion: completion)
    }

    func runModalPanel<T>(_ block: () -> T) -> T {
        if let controller = windowController {
            return controller.runModalPanel(block)
        }
        return block()
    }

    /// Reliably terminates LaunchNow even when invoked from inside an attached SwiftUI sheet
    /// (such as SettingsView), where bare `NSApp.terminate(nil)` is refused by AppKit!
    func terminateApplication() {
        windowController?.saveCurrentFrameBeforeTermination()
        appStore.flushPersistence()
        appStore.stopAutoRescan()
        GlobalPinchGestureMonitor.shared.stop()
        GlobalHotKeyManager.shared.unregisterAll()
        menuBarController?.remove()

        appStore.isSetting = false
        appStore.showWelcomeSheet = false

        if let window = windowController?.window {
            // Dismiss any attached modal sheets and close window before requesting termination.
            var currentSheet = window.attachedSheet
            while let sheet = currentSheet {
                let nested = sheet.attachedSheet
                window.endSheet(sheet)
                sheet.orderOut(nil)
                currentSheet = nested
            }
            window.orderOut(nil)
            window.close()
        }

        DispatchQueue.main.async {
            NSApp.terminate(nil)
            // Guaranteed fallback after all state/DB/watchers are cleanly flushed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                exit(0)
            }
        }
    }

    // MARK: - NSApplicationDelegate

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windowController?.toggleWindow()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowController?.saveCurrentFrameBeforeTermination()
        appStore.flushPersistence()
        appStore.stopAutoRescan()
        GlobalPinchGestureMonitor.shared.stop()
        GlobalHotKeyManager.shared.unregisterAll()
        menuBarController?.remove()
    }
}
