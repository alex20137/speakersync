import SwiftUI

@main
struct SpeakerSyncRemoteApp: App {
    @StateObject private var model = RemoteModel()

    var body: some Scene {
        WindowGroup {
            Group {
                if model.connectedName != nil {
                    SessionView()
                } else {
                    DiscoveryView()
                }
            }
            .environmentObject(model)
            .onAppear { model.startBrowsing() }
            .alert("SpeakerSync", isPresented: Binding(get: { model.banner != nil }, set: { if !$0 { model.banner = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.banner ?? "")
            }
        }
    }
}

struct DiscoveryView: View {
    @EnvironmentObject var model: RemoteModel

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.found.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Looking for your Mac…")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(model.found) { mac in
                        Button {
                            model.connect(mac)
                        } label: {
                            HStack {
                                Label(mac.id, systemImage: "laptopcomputer")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if model.connectingTo == mac.id {
                                    ProgressView()
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Macs running SpeakerSync")
                } footer: {
                    Text("Open SpeakerSync on your Mac. Both devices need to be on the same Wi-Fi network.")
                }
            }
            .navigationTitle("SpeakerSync")
        }
    }
}
