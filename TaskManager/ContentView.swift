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
    }
}
