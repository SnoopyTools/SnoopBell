import SwiftUI
import AVFoundation
import UIKit
import CoreMedia

struct LiveView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var session: LiveSession
    @State private var showLog = true
    @State private var showSettings = false

    init(device: Device) {
        _session = StateObject(wrappedValue: LiveSession(device: device))
    }

    var body: some View {
        VStack(spacing: 0) {
            VideoLayerView(layer: session.renderer.layer)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(Color.black)
                .overlay { BoxesOverlay(boxes: session.boxes, space: session.boxSpace) }
                .overlay(alignment: .topLeading) { statusBadge }
                .overlay {
                    if session.phase != .streaming, session.stats.framesShown == 0 {
                        VStack(spacing: 8) {
                            if isBusy { ProgressView().tint(.white) }
                            Text(session.phase.label)
                                .font(.footnote)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.white)
                                .padding(.horizontal)
                        }
                    }
                }

            controls
            LightControls(session: session)
            statsGrid

            if showLog {
                LogList(lines: session.logLines)
            } else {
                Spacer()
            }
        }
        .navigationTitle(session.device.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                Button { showLog.toggle() } label: {
                    Image(systemName: showLog ? "text.bubble.fill" : "text.bubble")
                }
                ShareLink(item: session.logFile) { Image(systemName: "square.and.arrow.up") }
            }
        }
        .sheet(isPresented: $showSettings) {
            CameraSettingsView(session: session)
        }
        .sheet(item: Binding(get: { session.lastRecording.map { PlayItem(url: $0) } },
                             set: { if $0 == nil { session.lastRecording = nil } })) { item in
            ClipPlayerView(url: item.url)
        }
        .task { await session.start(client: model.client, email: model.email) }
        .onDisappear { session.stop() }
        .alert("Untrusted server certificate",
               isPresented: Binding(get: { session.untrustedCert != nil },
                                    set: { if !$0 { session.untrustedCert = nil } }),
               presenting: session.untrustedCert) { cert in
            Button("Trust This Certificate") {
                Task { await session.trustAndRetry(cert, client: model.client, email: model.email) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { cert in
            Text("The command server \(cert.host) presented a certificate iOS doesn't trust (common for servers reached by IP address).\n\nSHA-256:\n\(cert.sha256)\n\nTrusting pins exactly this certificate for this host; any other certificate will still be rejected.")
        }
    }

    private var isBusy: Bool {
        switch session.phase {
        case .connecting, .waking, .waitingForVideo: return true
        default: return false
        }
    }

    private var statusBadge: some View {
        Group {
            if session.isRecording {
                Text("● REC \(session.recordedFrames)")
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.red, in: Capsule())
                    .padding(8)
            } else if session.phase == .streaming {
                Text("● LIVE")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.red, in: Capsule())
                    .padding(8)
            }
        }
    }

    private var controls: some View {
        HStack {
            if session.phase == .idle || isFailed {
                Button {
                    Task { await session.start(client: model.client, email: model.email) }
                } label: { Label("Start", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent)
            } else {
                Button(role: .destructive) { session.stop() } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
                Button { session.toggleRecording() } label: {
                    Label(session.isRecording ? "Save" : "Record",
                          systemImage: session.isRecording ? "stop.circle.fill" : "record.circle")
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(session.phase != .streaming && !session.isRecording)
            }
            Spacer()
            Text("Live view wakes the camera and uses its battery.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var isFailed: Bool {
        if case .failed = session.phase { return true }
        return false
    }

    private var statsGrid: some View {
        let s = session.stats
        let pts = s.payloadTypes.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")
        return VStack(alignment: .leading, spacing: 2) {
            Text("server msgs \(s.cmdMessages) · udp \(s.udpPackets) (\(s.udpBytes / 1024) KB) · rtp \(s.rtpPackets) · ctl \(s.controlPackets)")
            Text("frames \(s.framesComplete) · dropped \(s.framesDropped) · shown \(s.framesShown) · \(s.codec)")
            if !pts.isEmpty { Text("payload types: \(pts)") }
            if let err = s.decoderError { Text("decoder: \(err)").foregroundStyle(.red) }
        }
        .font(.caption2.monospaced())
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.bottom, 6)
    }
}

private struct LogList: View {
    let lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                    Text(line)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
                        .id(i)
                }
            }
            .listStyle(.plain)
            .onChange(of: lines.count) { _, count in
                if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
    }
}

/// Hosts the AVSampleBufferDisplayLayer and keeps it sized to the view.
struct VideoLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> LayerHostView {
        let v = LayerHostView()
        v.backgroundColor = .black
        v.hosted = layer
        v.layer.addSublayer(layer)
        return v
    }

    func updateUIView(_ uiView: LayerHostView, context: Context) {}

    final class LayerHostView: UIView {
        var hosted: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }
    }
}

private struct LightControls: View {
    @ObservedObject var session: LiveSession

    private static let levels: [(String, Int)] = [("Off", 0), ("Low", 10), ("Med", 40), ("High", 60)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { (session.irLed ?? 0) != 0 },
                                 set: { session.setIRLed($0) })) {
                Label("IR night LEDs", systemImage: "moon.stars")
            }
            HStack {
                Label("LED", systemImage: "lightbulb")
                Spacer()
                Picker("LED", selection: Binding(get: { nearestLevel(session.ledMode) },
                                                 set: { session.setLedMode($0) })) {
                    ForEach(Self.levels, id: \.1) { Text($0.0).tag($0.1) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 240)
            }
            Text(stateLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .disabled(!session.cmdReady)
        .padding(.horizontal)
        .padding(.bottom, 6)
    }

    private var stateLine: String {
        var parts: [String] = []
        parts.append("Camera reports: IR \(session.irLed.map { $0 != 0 ? "on" : "off" } ?? "?")")
        parts.append("LED \(session.ledMode.map(String.init) ?? "?")")
        if let night = session.isNight { parts.append(night ? "night" : "day") }
        return parts.joined(separator: " · ")
    }

    private func nearestLevel(_ v: Int?) -> Int {
        guard let v else { return 0 }
        return Self.levels.map(\.1).min { abs($0 - v) < abs($1 - v) } ?? 0
    }
}

/// Draws the camera's person-detection rectangles over the (16:9, aspect-fit) video.
private struct BoxesOverlay: View {
    let boxes: [DetectionBox]
    let space: CMVideoDimensions

    var body: some View {
        GeometryReader { geo in
            ForEach(boxes) { b in
                let r = rect(b, in: geo.size)
                Rectangle()
                    .stroke(Color.yellow, lineWidth: 2)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                if b.confidence > 0 {
                    Text("\(Int(b.confidence))")
                        .font(.caption2.bold())
                        .foregroundStyle(.black)
                        .padding(2)
                        .background(Color.yellow)
                        .position(x: r.minX + 10, y: max(8, r.minY - 8))
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Coordinates: normalised (0…1) or stream pixels. Confirm against the logged pt95 JSON.
    private func rect(_ b: DetectionBox, in size: CGSize) -> CGRect {
        let maxV = max(b.x + b.w, b.y + b.h)
        let sx: Double, sy: Double
        if maxV <= 1.0 {
            sx = 1; sy = 1                                        // normalised
        } else if space.width > 0 {
            sx = Double(space.width); sy = Double(space.height)  // stream pixels
        } else {
            sx = 1280; sy = 720
        }
        return CGRect(x: b.x / sx * size.width, y: b.y / sy * size.height,
                      width: b.w / sx * size.width, height: b.h / sy * size.height)
    }
}
