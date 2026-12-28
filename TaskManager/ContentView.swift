import AppKit
import SwiftUI

struct ContentView: View {
    @Environment(\.openWindow) private var openWindow
    private let model = AppModel.shared

    var body: some View {
        TabView {
            ProcessesView(store: model.processes, monitor: model.system)
                .tabItem { Label("Processes", systemImage: "list.bullet.rectangle") }
            PerformanceView(monitor: model.system)
                .tabItem { Label("Performance", systemImage: "waveform.path.ecg") }
            StartupView(store: model.startup)
                .tabItem { Label("Startup Items", systemImage: "power") }
            DetailsView(store: model.processes)
                .tabItem { Label("Details", systemImage: "tablecells") }
        }
        .padding(.top, 8)
        .onAppear {
            model.openMainWindow = { openWindow(id: "main") }
            model.startSampling()
        }
        .onDisappear {
            model.stopSampling()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            guard let window = note.object as? NSWindow,
                  window.canBecomeMain, // the Task Manager window, not a menu or panel
                  window.isVisible || window.isMiniaturized else { return }
            model.windowVisibilityChanged(isVisible: window.occlusionState.contains(.visible) && !window.isMiniaturized)
        }
    }
}
