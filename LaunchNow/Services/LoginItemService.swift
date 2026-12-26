import Foundation
import ServiceManagement

/// Native macOS Login Item controller using `SMAppService.mainApp`.
@MainActor
enum LoginItemService {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            return isEnabled
        } catch {
            NSLog("LaunchNow: Failed to update Login Item state (\(enabled)): \(error)")
            return isEnabled
        }
    }
}
