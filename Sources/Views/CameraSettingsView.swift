import SwiftUI

/// Camera settings. Current values come from the cloud (`/device_property`)
/// and from what the camera reports; changes are sent like the vendor app does
/// (`save-property` + `set-property`) — through live view if it's running,
/// otherwise over a separate command-server connection.
struct CameraSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let device: Device
    var live: LiveSession?

    @StateObject private var control: CameraControl
    @State private var cloud: [String: Any] = [:]
    @State private var draft: [String: Int] = [:]
    @State private var loading = false
    @State private var loadNote: String?
    @State private var zonesRaw: String?
    @State private var savedNote: String?

    init(device: Device, live: LiveSession? = nil) {
        self.device = device
        self.live = live
        _control = StateObject(wrappedValue: CameraControl(device: device))
    }

    private var useLive: Bool { live?.cmdReady == true }
    private var canSend: Bool { useLive || control.state == .ready }

    var body: some View {
        NavigationStack {
            Form {
                connectionSection

                Section {
                    picker("Wake & record on motion", key: "PIR",
                           options: [("Off", 0), ("Low", 1), ("Medium", 2), ("High", 3)])
                    if known("pir_duration") {
                        stepper("Clip length", key: "pir_duration", range: 5...120, step: 5, unit: "s")
                    }
                    if known("motion_enable") {
                        toggle("Video motion detection", key: "motion_enable")
                    }
                } header: {
                    Label("Motion & recording", systemImage: "figure.walk.motion")
                } footer: {
                    Text("Motion (PIR) wakes the camera and records a clip to the cloud. Off stops motion recordings; the doorbell button still works.")
                }

                Section {
                    slider("Person detection sensitivity", key: "nn_sens", range: 15...80,
                           labels: ("Low", "High"))
                    toggle("Show person boxes in live view", key: "nn_label")
                } header: {
                    Label("Person detection (AI)", systemImage: "person.crop.rectangle")
                } footer: {
                    Text("The camera's on-board AI. Higher sensitivity catches more people but may trigger on other movement.")
                }

                Section {
                    toggle("IR night vision light", key: "ir_led")
                    picker("LED", key: "led_mode", options: [("Off", 0), ("Low", 10), ("Medium", 40), ("High", 60)])
                    if known("c_night_mode") { toggle("Colour night vision", key: "c_night_mode") }
                    if known("wdr_enable") { toggle("WDR (bright/dark balance)", key: "wdr_enable") }
                    if known("reverse_video") { toggle("Flip picture", key: "reverse_video") }
                } header: {
                    Label("Picture & lights", systemImage: "camera.aperture")
                }

                Section {
                    slider("Chime volume", key: "ring_volume", range: 0...100, labels: ("Quiet", "Loud"))
                } header: {
                    Label("Doorbell", systemImage: "bell")
                }

                Section {
                    NavigationLink {
                        FirmwareInfoView(device: device,
                                         firmware: (value("firmware_ver") as? String) ?? device.firmwareVersion.nonEmpty,
                                         mcu: value("mcu_ver") as? String)
                    } label: {
                        LabeledContent {
                            Text((value("firmware_ver") as? String) ?? device.firmwareVersion.nonEmpty ?? "")
                        } label: {
                            Label("Firmware info", systemImage: "cpu")
                        }
                    }
                } header: {
                    Label("About this camera", systemImage: "info.circle")
                }

                if model.debugLog { debugSections }
            }
            .navigationTitle(device.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                        .disabled(changes.isEmpty || !canSend)
                }
            }
            .task {
                await reload()
                if !useLive { await control.connect(client: model.client, email: model.email) }
            }
            .onDisappear { control.disconnect() }
        }
        .tint(Theme.accent)
    }

    // MARK: Sections

    private var connectionSection: some View {
        Section {
            HStack(spacing: 10) {
                switch (useLive, control.state) {
                case (true, _):
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Connected through live view")
                case (_, .ready):
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Connected — changes apply when the camera next wakes")
                case (_, .failed(let m)):
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(m)
                default:
                    ProgressView()
                    Text("Connecting…")
                }
            }
            .font(.footnote)
            if let savedNote {
                Label(savedNote, systemImage: "paperplane").font(.footnote).foregroundStyle(.secondary)
            }
            if let loadNote {
                Text(loadNote).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var debugSections: some View {
        Section("Raw values (debug)") {
            ForEach(allKeys, id: \.self) { k in
                LabeledContent(k) {
                    Text(describe(value(k))).font(.caption.monospaced()).lineLimit(2)
                }
                .font(.caption.monospaced())
            }
        }
        Section("Detection zones (debug, read-only)") {
            Text(zonesRaw ?? "–").font(.caption.monospaced()).textSelection(.enabled)
        }
    }

    // MARK: Controls

    private func toggle(_ title: String, key: String) -> some View {
        Toggle(title, isOn: Binding(get: { (current(key) ?? 0) != 0 },
                                    set: { draft[key] = $0 ? 1 : 0 }))
            .tint(Theme.accent)
            .badge(changedBadge(key))
    }

    private func picker(_ title: String, key: String, options: [(String, Int)]) -> some View {
        Picker(title, selection: Binding(get: { nearest(current(key), in: options.map(\.1)) },
                                         set: { draft[key] = $0 })) {
            ForEach(options, id: \.1) { Text($0.0).tag($0.1) }
        }
    }

    private func stepper(_ title: String, key: String, range: ClosedRange<Int>, step: Int, unit: String) -> some View {
        let v = current(key) ?? range.lowerBound
        return Stepper(value: Binding(get: { v }, set: { draft[key] = $0 }), in: range, step: step) {
            LabeledContent(title, value: "\(v) \(unit)")
        }
    }

    private func slider(_ title: String, key: String, range: ClosedRange<Int>, labels: (String, String)) -> some View {
        let v = current(key)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(v.map(String.init) ?? "–").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(v ?? range.lowerBound) },
                                  set: { draft[key] = Int($0.rounded()) }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: 1) {
                Text(title)
            } minimumValueLabel: {
                Text(labels.0).font(.caption2)
            } maximumValueLabel: {
                Text(labels.1).font(.caption2)
            }
        }
    }

    private func changedBadge(_ key: String) -> Text? {
        draft[key] != nil && draft[key] != stored(key) ? Text("edited") : nil
    }

    // MARK: Data

    private var changes: [String: Int] { draft.filter { stored($0.key) != $0.value } }

    private func value(_ key: String) -> Any? {
        live?.reported[key] ?? control.reported[key] ?? cloud[key]
    }

    private func stored(_ key: String) -> Int? {
        if key == "ir_led", let v = live?.irLed { return v }
        if key == "led_mode", let v = live?.ledMode { return v }
        return LiveSession.int(value(key))
    }

    private func current(_ key: String) -> Int? { draft[key] ?? stored(key) }
    private func known(_ key: String) -> Bool { value(key) != nil }

    private func nearest(_ v: Int?, in options: [Int]) -> Int {
        guard let v else { return options.first ?? 0 }
        return options.min { abs($0 - v) < abs($1 - v) } ?? v
    }

    private var allKeys: [String] {
        Array(Set(cloud.keys).union(control.reported.keys).union(live.map { Array($0.reported.keys) } ?? [])).sorted()
    }

    private func describe(_ v: Any?) -> String {
        guard let v else { return "–" }
        if let d = v as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: d) {
            return String(decoding: data, as: UTF8.self)
        }
        return "\(v)"
    }

    private func save() {
        let props = changes
        guard !props.isEmpty else { return }
        if useLive, let live {
            live.saveProperties(props)
        } else {
            control.apply(props)
        }
        for (k, v) in props { cloud[k] = v }
        draft = [:]
        savedNote = "Sent: " + props.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", ")
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let (_, json) = try await model.client.deviceProperties(deviceSn: device.deviceSn)
            cloud = Self.flatten(json)
            loadNote = nil
        } catch {
            loadNote = "Couldn't read current values from the cloud (\(error.localizedDescription)). Values appear once the camera reports them."
        }
        if model.debugLog {
            if let z = try? await model.client.detectionArea(deviceSn: device.deviceSn),
               let data = try? JSONSerialization.data(withJSONObject: z, options: [.prettyPrinted, .sortedKeys]) {
                zonesRaw = String(decoding: data, as: UTF8.self)
            }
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
