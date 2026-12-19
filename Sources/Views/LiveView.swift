import SwiftUI
import AVFoundation
import UIKit

struct LiveView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var session: LiveSession
    @State private var showLog = true

    init(device: Device) {
        _session = StateObject(wrappedValue: LiveSession(device: device))
    }

    var body: some View {
        VStack(spacing: 0) {
            VideoLayerView(layer: session.renderer.layer)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(Color.black)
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
                Button { showLog.toggle() } label: {
                    Image(systemName: showLog ? "text.bubble.fill" : "text.bubble")
                }
                ShareLink(item: session.logFile) { Image(systemName: "square.and.arrow.up") }
            }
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
            if session.phase == .streaming {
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
