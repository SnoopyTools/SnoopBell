import SwiftUI

struct DeviceListView: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmSignOut = false

    var body: some View {
        NavigationStack {
            List {
                if let err = model.errorMessage {
                    Text(err).foregroundStyle(.red).font(.footnote)
                }
                if model.devices.isEmpty {
                    Text(model.isBusy ? "Loading…" : "No devices on this account.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.devices) { device in
                    NavigationLink(value: device) {
                        DeviceRow(device: device)
                    }
                }
            }
            .navigationTitle("Doorbells")
            .navigationDestination(for: Device.self) { device in
                RecordingsView(device: device)
            }
            .refreshable { await model.refreshDevices() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Sign Out") { confirmSignOut = true }
                }
            }
            .confirmationDialog("Sign out and remove the saved login from the Keychain?",
                                isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
            }
        }
    }
}

private struct DeviceRow: View {
    let device: Device

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(device.displayName).font(.headline)
            Text(device.deviceSn).font(.caption.monospaced()).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                if device.batteryLevel > 0 {
                    Label("\(device.batteryLevel)%", systemImage: "battery.75")
                }
                if !device.firmwareVersion.isEmpty {
                    Label(device.firmwareVersion, systemImage: "cpu")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
