import SwiftUI

@main
struct SpeakerSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("SpeakerSync") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.meters)
                .frame(minWidth: 1020, minHeight: 700)
                .onAppear { delegate.model = model }
        }
        .windowToolbarStyle(.unified(showsTitle: false))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationWillTerminate(_ notification: Notification) {
        // Tear down the tap + aggregate so system audio is unmuted immediately.
        model?.engine.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
