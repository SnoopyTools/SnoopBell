import SwiftUI

enum DeviceRoute: Hashable {
    case live(Device)
    case clips(Device)
}

struct DeviceListView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showAppSettings = false
    @State private var settingsDevice: Device?
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 16) {
                    if let err = model.errorMessage {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if model.autoSave, let status = model.autoSaveStatus {
                        Label(status, systemImage: "arrow.down.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if model.devices.isEmpty {
                        ContentUnavailableView(model.isBusy ? "Loading…" : "No doorbells",
                                               systemImage: "bell.slash",
                                               description: Text(model.isBusy ? "" : "No devices on this account."))
                            .padding(.top, 60)
                    }
                    ForEach(model.devices) { device in
                        DeviceCard(device: device,
                                   onLive: { path.append(DeviceRoute.live(device)) },
                                   onClips: { path.append(DeviceRoute.clips(device)) },
                                   onSettings: { settingsDevice = device })
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Doorbells")
            .navigationDestination(for: DeviceRoute.self) { route in
                switch route {
                case .live(let d): LiveView(device: d)
                case .clips(let d): RecordingsView(device: d)
                }
            }
            .refreshable { await model.refreshDevices() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAppSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showAppSettings) { AppSettingsView() }
            .sheet(item: $settingsDevice) { d in CameraSettingsView(device: d) }
        }
        .tint(Theme.accent)
    }
}

private struct DeviceCard: View {
    let device: Device
    let onLive: () -> Void
    let onClips: () -> Void
    let onSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onLive) {
                ZStack(alignment: .bottomLeading) {
                    ThumbnailView(url: ClipFiles.latestMP4(deviceSn: device.deviceSn), placeholderIcon: "video.fill")
                        .aspectRatio(16 / 9, contentMode: .fit)
                    LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                    HStack {
                        Image(systemName: "play.circle.fill").font(.title)
                        Text("Watch live").font(.headline)
                    }
                    .foregroundStyle(.white)
                    .padding(12)
                }
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(device.displayName).font(.title3.bold())
                    Spacer()
                    BatteryBadge(level: device.batteryLevel).font(.footnote)
                }
                HStack(spacing: 10) {
                    Button(action: onClips) {
                        Label("Clips", systemImage: "film.stack").frame(maxWidth: .infinity)
                    }
                    Button(action: onSettings) {
                        Label("Settings", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(14)
        }
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
    }
}

/// App-wide options.
struct AppSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmSignOut = false
    @State private var confirmDeleteClips = false
    @State private var storage: Int64 = 0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $model.autoSave) {
                        Label("Auto-save new clips", systemImage: "arrow.down.circle")
                    }
                } footer: {
                    Text("When the app opens, today's and yesterday's clips are downloaded and saved as MP4.")
                }

                Section {
                    LabeledContent("Saved clips", value: ByteCountFormatter.string(fromByteCount: storage, countStyle: .file))
                    Button("Delete all saved clips", role: .destructive) { confirmDeleteClips = true }
                } footer: {
                    Text("Clips are in Files › On My iPhone › SnoopBell › Clips; live recordings in › Recordings.")
                }

                Section {
                    Toggle(isOn: $model.debugLog) {
                        Label("Debug log", systemImage: "ladybug")
                    }
                } footer: {
                    Text("Shows the connection log on the live screen and saves it (and raw video captures) for troubleshooting. Off: nothing is written.")
                }

                Section {
                    LabeledContent("Account", value: model.email)
                    Button("Sign Out", role: .destructive) { confirmSignOut = true }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .onAppear { storage = ClipFiles.totalSize() }
            .confirmationDialog("Sign out and remove the saved login from the Keychain?",
                                isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) {
                    dismiss()
                    Task { await model.signOut() }
                }
            }
            .confirmationDialog("Delete every saved clip from this iPhone? Cloud copies are not affected.",
                                isPresented: $confirmDeleteClips, titleVisibility: .visible) {
                Button("Delete Clips", role: .destructive) {
                    try? FileManager.default.removeItem(at: ClipFiles.root)
                    storage = ClipFiles.totalSize()
                }
            }
        }
        .tint(Theme.accent)
    }
}
