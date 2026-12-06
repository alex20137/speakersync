import SwiftUI

@main
struct SpeakerSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("SpeakerSync", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.meters)
                .environmentObject(model.profileStore)
                .frame(minWidth: 1020, minHeight: 700)
                .onAppear {
                    delegate.model = model
                    model.applyActivationPolicy()
                }
                .onDisappear {
                    DispatchQueue.main.async { model.applyActivationPolicy() }
                }
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Setup Guide…") {
                    NotificationCenter.default.post(name: .speakerSyncShowOnboarding, object: nil)
                }
            }
        }

        MenuBarExtra {
            MenuBarView()
                .environmentObject(model)
                .environmentObject(model.meters)
                .environmentObject(model.profileStore)
        } label: {
            Image(systemName: menuBarSymbol)
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarSymbol: String {
        if !model.detachedSpeakers.isEmpty {
            return "exclamationmark.triangle.fill"
        }
        if model.running {
            return model.masterMuted ? "speaker.slash.fill" : "hifispeaker.2.fill"
        }
        return "hifispeaker.2"
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationWillTerminate(_ notification: Notification) {
        // Tear down the tap + aggregate so system audio is unmuted immediately.
        model?.shutdown()
    }

    /// Keep SpeakerSync running quietly in the menu bar when the main window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
