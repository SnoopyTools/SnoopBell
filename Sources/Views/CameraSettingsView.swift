import SwiftUI

/// Camera settings, read from the cloud (`/device_property`) and from what the
/// camera reports, and written with the command server's `set-property` —
/// the same message the vendor app's settings page sends.
struct CameraSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var session: LiveSession
    @Environment(\.dismiss) private var dismiss

    @State private var cloud: [String: Any] = [:]
    @State private var cloudPath = ""
    @State private var loadError: String?
    @State private var loading = false
    @State private var draft: [String: Int] = [:]
    @State private var sentNote: String?
    @State private var zonesRaw: String?

    enum Kind {
        case toggle
        case number(ClosedRange<Int>, step: Int)
        case choice([(String, Int)])
    }

    struct Setting {
        let key: String
        let title: String
        let note: String
        let kind: Kind
    }

    static let settings: [Setting] = [
        Setting(key: "nn_label", title: "Person boxes in live view",
                note: "Camera sends AI detection rectangles with the live stream.", kind: .toggle),
        Setting(key: "nn_sens", title: "Person detection sensitivity",
                note: "Vendor app uses a slider; higher is more sensitive.", kind: .number(0...100, step: 5)),
        Setting(key: "PIR", title: "Motion (PIR) sensitivity",
                note: "Vendor app offers off / low / medium / high.", kind: .number(0...5, step: 1)),
        Setting(key: "motion_enable", title: "Motion detection", note: "", kind: .toggle),
        Setting(key: "pir_duration", title: "Clip length (seconds)",
                note: "How long each motion recording runs.", kind: .number(5...120, step: 5)),
        Setting(key: "record_mode", title: "Record mode", note: "Raw value; meaning not yet confirmed.",
                kind: .number(0...5, step: 1)),
        Setting(key: "bs_track_mode", title: "Follow people (pan/tilt)",
                note: "Only on cameras that can turn.", kind: .toggle),
        Setting(key: "c_night_mode", title: "Colour night vision", note: "", kind: .toggle),
        Setting(key: "wdr_enable", title: "WDR (bright/dark balance)", note: "", kind: .toggle),
        Setting(key: "reverse_video", title: "Flip image", note: "", kind: .toggle),
        Setting(key: "ring_volume", title: "Chime volume", note: "", kind: .number(0...100, step: 10)),
    ]

    private static let known = Set(settings.map(\.key) + ["ir_led", "led_mode"])

    var body: some View {
        NavigationStack {
            Form {
                if !session.cmdReady {
                    Section {
                        Text("Start live view first: changes are sent to the camera over the live connection while it's awake.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }

                Section {
                    ForEach(Self.settings, id: \.key) { s in
                        if current(s.key) != nil || draft[s.key] != nil {
                            row(s)
                        }
                    }
                    if Self.settings.allSatisfy({ current($0.key) == nil }) {
                        Text(loading ? "Loading…" : "The camera hasn't reported any of these settings yet.")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Detection & recording")
                } footer: {
                    Text("Only settings your camera reports are shown. Values are the raw numbers the camera uses.")
                }

                if !changes.isEmpty {
                    Section {
                        Button {
                            session.setProperties(changes)
                            sentNote = "Sent \(changes.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", "))"
                            Task {
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                await reload()
                            }
                        } label: {
                            Label("Send \(changes.count) change\(changes.count == 1 ? "" : "s") to camera",
                                  systemImage: "paperplane.fill")
                        }
                        .disabled(!session.cmdReady)
                        Button("Discard changes", role: .destructive) { draft = [:] }
                    }
                }
                if let sentNote {
                    Section { Text(sentNote).font(.footnote).foregroundStyle(.secondary) }
                }

                Section("Detection zones (read-only for now)") {
                    Text(zonesRaw ?? "Loading…")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }

                Section("Everything the camera reports") {
                    ForEach(allKeys, id: \.self) { k in
                        HStack {
                            Text(k).font(.caption.monospaced())
                            Spacer()
                            Text(describe(value(k))).font(.caption.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(2).multilineTextAlignment(.trailing)
                        }
                    }
                    if let loadError {
                        Text("Cloud read failed: \(loadError)").font(.footnote).foregroundStyle(.red)
                    } else if !cloudPath.isEmpty {
                        Text("Cloud values from \(cloudPath)").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Camera Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .task { await reload() }
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ s: Setting) -> some View {
        let value = draft[s.key] ?? current(s.key) ?? 0
        let changed = draft[s.key] != nil && draft[s.key] != current(s.key)
        VStack(alignment: .leading, spacing: 4) {
            switch s.kind {
            case .toggle:
                Toggle(s.title, isOn: Binding(get: { value != 0 }, set: { draft[s.key] = $0 ? 1 : 0 }))
            case let .number(range, step):
                Stepper(value: Binding(get: { value }, set: { draft[s.key] = $0 }), in: range, step: step) {
                    HStack {
                        Text(s.title)
                        Spacer()
                        Text("\(value)").monospacedDigit().foregroundStyle(changed ? .orange : .secondary)
                    }
                }
            case let .choice(options):
                Picker(s.title, selection: Binding(get: { value }, set: { draft[s.key] = $0 })) {
                    ForEach(options, id: \.1) { Text($0.0).tag($0.1) }
                }
            }
            if !s.note.isEmpty || changed {
                Text(changed ? "Changed from \(current(s.key).map(String.init) ?? "?") — not sent yet" : s.note)
                    .font(.caption2)
                    .foregroundStyle(changed ? .orange : .secondary)
            }
        }
    }

    // MARK: Data

    private var changes: [String: Int] {
        draft.filter { current($0.key) != $0.value }
    }

    private func value(_ key: String) -> Any? {
        session.reported[key] ?? cloud[key]
    }

    private func current(_ key: String) -> Int? {
        LiveSession.int(value(key))
    }

    private var allKeys: [String] {
        Array(Set(cloud.keys).union(session.reported.keys)).sorted()
    }

    private func describe(_ v: Any?) -> String {
        guard let v else { return "–" }
        if let d = v as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: d) {
            return String(decoding: data, as: UTF8.self)
        }
        return "\(v)"
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let (path, json) = try await model.client.deviceProperties(deviceSn: session.device.deviceSn)
            cloudPath = path
            loadError = nil
            cloud = Self.flatten(json)
            session.log("device_property \(path): \(String(describing: cloud).prefix(400))")
        } catch {
            loadError = error.localizedDescription
        }
        do {
            let z = try await model.client.detectionArea(deviceSn: session.device.deviceSn)
            let data = try JSONSerialization.data(withJSONObject: z, options: [.prettyPrinted, .sortedKeys])
            zonesRaw = String(decoding: data, as: UTF8.self)
            session.log("get_detection_area: \(zonesRaw?.prefix(400) ?? "")")
        } catch {
            zonesRaw = "Couldn't read zones: \(error.localizedDescription)"
        }
    }

    /// The settings dict may sit at content.properties, content, or the top level.
    static func flatten(_ json: [String: Any]) -> [String: Any] {
        let content = json["content"] as? [String: Any] ?? json
        if let props = content["properties"] as? [String: Any] {
            return content.filter { $0.key != "properties" }.merging(props) { _, new in new }
        }
        if let props = content["properties"] as? String,
           let data = props.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return content.filter { $0.key != "properties" }.merging(obj) { _, new in new }
        }
        return content
    }
}
