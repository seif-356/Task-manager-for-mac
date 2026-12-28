import AppKit
import SwiftUI

@main
struct TaskManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Task Manager", id: "main") {
            ContentView()
                .frame(minWidth: 900, minHeight: 520)
        }
        .defaultSize(width: 1080, height: 660)
        .commands {
            CommandGroup(after: .appSettings) {
                OpenAtLoginToggle()
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotKey: GlobalHotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ctrl+Shift+Esc from anywhere, like on Windows.
        hotKey = GlobalHotKey.controlShiftEscape {
            MainActor.assumeIsolated {
                AppModel.shared.showMainWindow()
            }
        }
    }

    // Keep running after the window closes so Ctrl+Shift+Esc can bring it
    // back instantly. Quit with ⌘Q. Sampling pauses while the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        NetworkSampler.shared.stop()
    }
}
