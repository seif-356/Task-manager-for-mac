import AppKit
import ServiceManagement
import SwiftUI

/// App-wide state. The stores live here rather than in the window, because
/// the app keeps running after its window closes (so Ctrl+Shift+Esc can bring
/// it back) and reopening the window must not start a second set of samplers.
@MainActor
final class AppModel {
    static let shared = AppModel()

    let processes = ProcessStore()
    let system = SystemMonitor()
    let startup = StartupStore()

    /// Set by the window so the hotkey can reopen it after it was closed.
    var openMainWindow: (() -> Void)?

    private init() {}

    /// Sample only while the window is open; a closed window costs nothing.
    func startSampling() {
        processes.start()
        system.start()
    }

    func stopSampling() {
        processes.stop()
        system.stop()
    }

    /// While the window is open but fully covered or minimized, pause the
    /// process list (the expensive part) and keep the cheap Performance graphs
    /// recording so they have no gap when the window comes back.
    func windowVisibilityChanged(isVisible: Bool) {
        if isVisible {
            processes.start()
        } else {
            processes.stop(stopNetwork: false)
        }
    }

    /// Brings the Task Manager window to the front, reopening it if closed.
    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { window in
            window.canBecomeMain && (window.isVisible || window.isMiniaturized)
        }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let openMainWindow {
            openMainWindow()
        } else {
            // Opening a running app sends it a "reopen" event, which shows its window.
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

/// "Open at Login" menu item, so the Ctrl+Shift+Esc shortcut is always available.
struct OpenAtLoginToggle: View {
    @State private var isEnabled = SMAppService.mainApp.status == .enabled

    var body: some View {
        Toggle("Open at Login", isOn: Binding(
            get: { isEnabled },
            set: { wantsEnabled in
                do {
                    if wantsEnabled {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                } catch {
                    // Usually means macOS wants the user to allow it in System Settings.
                    SMAppService.openSystemSettingsLoginItems()
                }
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
                isEnabled = SMAppService.mainApp.status == .enabled
            }
        ))
    }
}
