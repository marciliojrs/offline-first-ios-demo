import SwiftUI

@main
struct OfflineFirstDemoApp: App {
    @StateObject private var model = DemoModel()

    var body: some Scene {
        WindowGroup {
            TabView {
                ContentView(model: model).tabItem { Label("Part 1", systemImage: "tray.full") }
                ConflictLabView().tabItem { Label("Part 2", systemImage: "arrow.triangle.branch") }
            }
        }
    }
}
