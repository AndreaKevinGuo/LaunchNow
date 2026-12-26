import AppKit
import Foundation

/// Optional macOS menu bar status icon providing one-click toggle and quick actions.
@MainActor
final class MenuBarController: NSObject {
    private var statusItem: NSStatusItem?
    private let onToggle: () -> Void
    private let onOpenSettings: () -> Void
    private let onRefresh: () -> Void
    private let onQuit: () -> Void

    init(
        onToggle: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onRefresh: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.onToggle = onToggle
        self.onOpenSettings = onOpenSettings
        self.onRefresh = onRefresh
        self.onQuit = onQuit
        super.init()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            installIfNeeded()
        } else {
            remove()
        }
    }

    private func installIfNeeded() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let symbol = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "LaunchNow")
            symbol?.isTemplate = true
            button.image = symbol
            button.toolTip = "LaunchNow"
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    func remove() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            onToggle()
            return
        }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            presentContextMenu(from: sender)
        } else {
            onToggle()
        }
    }

    private func presentContextMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()

        let toggleItem = NSMenuItem(
            title: NSLocalizedString("MenuOpenLaunchNow", comment: "Toggle LaunchNow"),
            action: #selector(menuToggle),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let settingsItem = NSMenuItem(
            title: NSLocalizedString("MenuSettings", comment: "Settings..."),
            action: #selector(menuSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let refreshItem = NSMenuItem(
            title: NSLocalizedString("Refresh", comment: "Refresh"),
            action: #selector(menuRefresh),
            keyEquivalent: "r"
        )
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: NSLocalizedString("Quit", comment: "Quit"),
            action: #selector(menuQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
        button.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func menuToggle() { onToggle() }
    @objc private func menuSettings() { onOpenSettings() }
    @objc private func menuRefresh() { onRefresh() }
    @objc private func menuQuit() { onQuit() }
}
