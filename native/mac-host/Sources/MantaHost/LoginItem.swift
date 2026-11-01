import Foundation
import ServiceManagement

/// LAUNCH AT LOGIN: the app itself as a login item (System Settings → General
/// → Login Items → Open at Login), what the Electron build's
/// app.setLoginItemSettings registered. The switch used to save
/// launchAtLogin to settings.json and nothing else, and init read it back from
/// there, so it said ON for an app that never started at login.
///
/// Same shape as Shell.cs on Windows and set_launch_at_login on Linux: a
/// change registers or removes the item, a failure is logged, and init shows
/// what the system has rather than what the file says. SMAppService needs
/// macOS 13; on macOS 12 nothing is registered, the change is logged, and the
/// switch reads OFF again at the next launch (INSTALL-MAC.md says so).
enum LoginItem {
    static var isOn: Bool {
        guard #available(macOS 13.0, *) else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    static func set(_ on: Bool) {
        guard #available(macOS 13.0, *) else {
            hostLog("launch at login needs macOS 13 or later; add Manta Monitor in System Settings → Users & Groups → Login Items instead")
            return
        }
        let item = SMAppService.mainApp
        do {
            if on {
                try item.register()
            } else if item.status == .enabled || item.status == .requiresApproval {
                try item.unregister()
            }
        } catch {
            hostLog("launch at login: \(on ? "register" : "unregister") failed: \(error.localizedDescription)")
            return
        }
        hostLog("launch at login -> \(on) (\(describe(item.status)))")
        // Turned off for this app in Login Items earlier: macOS keeps it
        // off until the user turns it back on there, so take them there.
        if on && item.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    @available(macOS 13.0, *)
    private static func describe(_ s: SMAppService.Status) -> String {
        switch s {
        case .enabled: return "enabled"
        case .notRegistered: return "not registered"
        case .requiresApproval: return "needs approval in System Settings → General → Login Items"
        case .notFound: return "not found"
        @unknown default: return "status \(s.rawValue)"
        }
    }
}
