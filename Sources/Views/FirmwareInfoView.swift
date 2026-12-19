import SwiftUI
import UIKit

/// Read-only look at what the vendor's cloud says about this camera's
/// firmware. Nothing here can start an update.
struct FirmwareInfoView: View {
    @EnvironmentObject private var model: AppModel
    let device: Device
    let firmware: String?
    let mcu: String?

    @State private var results: [(title: String, path: String, reply: String)] = []
    @State private var loading = false
    @State private var copied: String?

    private var links: [String] {
        let pattern = #"https?://[^\s"'<>\\]+"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        var found: [String] = []
        for r in results {
            let ns = r.reply as NSString
            for m in re.matches(in: r.reply, range: NSRange(location: 0, length: ns.length)) {
                let url = ns.substring(with: m.range).replacingOccurrences(of: "\\/", with: "/")
                if !found.contains(url) { found.append(url) }
            }
        }
        return found
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Firmware", value: firmware ?? device.firmwareVersion.nonEmpty ?? "–")
                LabeledContent("MCU", value: mcu ?? "–")
                LabeledContent("Serial", value: device.deviceSn).font(.footnote)
            } header: {
                Text("This camera")
            } footer: {
                Text("Read-only: these are the vendor app's version and update look-ups. SnoopBell never calls the request that starts an update.")
            }

            if !links.isEmpty {
                Section("Links found in the replies") {
                    ForEach(links, id: \.self) { url in
                        Button {
                            UIPasteboard.general.string = url
                            copied = url
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url).font(.caption.monospaced()).lineLimit(3)
                                Text(copied == url ? "Copied" : "Tap to copy")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            ForEach(Array(results.enumerated()), id: \.offset) { _, r in
                Section {
                    Text(r.reply.isEmpty ? "(empty reply)" : r.reply)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.title)
                        Text(r.path).font(.caption2.monospaced()).textCase(nil)
                    }
                }
            }

            if loading {
                Section { HStack { ProgressView(); Text("Asking the cloud…") } }
            }
        }
        .navigationTitle("Firmware info")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: shareText) { Image(systemName: "square.and.arrow.up") }
                    .disabled(results.isEmpty)
            }
        }
        .refreshable { await load() }
        .task { if results.isEmpty { await load() } }
    }

    private var shareText: String {
        results.map { "## \($0.title)  \($0.path)\n\($0.reply)" }.joined(separator: "\n\n")
    }

    private func load() async {
        loading = true
        defer { loading = false }
        results = await model.client.firmwareLookups(deviceSn: device.deviceSn,
                                                     firmware: firmware ?? device.firmwareVersion.nonEmpty,
                                                     mcu: mcu)
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
