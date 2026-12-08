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
            .onOpenURL { model.handleOpenURL($0) }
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
    @State private var manualAddress: String = UserDefaults.standard.string(forKey: "lastManualHost") ?? ""
    @State private var showStallHint = false

    var body: some View {
        NavigationStack {
            List {
                if model.localNetworkDenied {
                    Section {
                        Label("Local Network permission is off for SpeakerSync.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Button("Open iPhone Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    } footer: {
                        Text("Turn on Settings › Privacy & Security › Local Network › SpeakerSync, then tap Refresh.")
                    }
                }

                Section {
                    if model.found.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Looking for your Mac…")
                                    .foregroundStyle(.secondary)
                            }
                            if let err = model.browseError, !model.localNetworkDenied {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if showStallHint && !model.localNetworkDenied {
                                Text("Can't see your Mac? Check Local Network permission and Wi-Fi, scan the QR code on your Mac, or connect by IP below.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                                if model.found.isEmpty { showStallHint = true }
                            }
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

                Section {
                    HStack(spacing: 10) {
                        TextField("Mac IP (e.g. 10.20.72.78)", text: $manualAddress)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Button("Connect") {
                            model.connectManual(address: manualAddress)
                        }
                        .disabled(manualAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.connectingTo != nil)
                    }
                } header: {
                    Text("Connect by IP")
                } footer: {
                    Text("If campus or guest Wi-Fi blocks automatic discovery, enter the address shown under Sync & Setup on your Mac.")
                }
            }
            .navigationTitle("SpeakerSync")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.restartBrowsing()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
    }
}
