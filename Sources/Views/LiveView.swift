import SwiftUI
import AVFoundation
import UIKit
import CoreMedia

struct LiveView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var session: LiveSession
    @State private var showSettings = false
    @State private var showLog = false

    init(device: Device) {
        _session = StateObject(wrappedValue: LiveSession(device: device))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                videoArea
                controlRow
                infoCard
                if model.debugLog { debugCard }
            }
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(session.device.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
            }
        }
        .sheet(isPresented: $showSettings) { CameraSettingsView(device: session.device, live: session) }
        .sheet(item: Binding(get: { session.lastRecording.map { PlayItem(url: $0) } },
                             set: { if $0 == nil { session.lastRecording = nil } })) { item in
            ClipPlayerView(url: item.url)
        }
        .task { await session.start(client: model.client, email: model.email) }
        .onDisappear { session.stop() }
        .alert("Trust the doorbell server?",
               isPresented: Binding(get: { session.untrustedCert != nil },
                                    set: { if !$0 { session.untrustedCert = nil } }),
               presenting: session.untrustedCert) { cert in
            Button("Trust This Certificate") {
                Task { await session.trustAndRetry(cert, client: model.client, email: model.email) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { cert in
            Text("The vendor's server \(cert.host) uses a certificate iOS doesn't recognise (normal for servers reached by IP address).\n\nSHA-256:\n\(cert.sha256)\n\nTrusting pins exactly this certificate; any other is still rejected.")
        }
        .tint(Theme.accent)
    }

    // MARK: Video

    private var videoArea: some View {
        VideoLayerView(layer: session.renderer.layer)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .background(Color.black)
            .overlay { BoxesOverlay(boxes: session.boxes, space: session.boxSpace) }
            .overlay {
                if session.stats.framesShown == 0 {
                    VStack(spacing: 12) {
                        if isBusy { ProgressView().tint(.white).controlSize(.large) }
                        Text(waitingText)
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 30)
                        if isFailed || session.phase == .idle {
                            Button {
                                Task { await session.start(client: model.client, email: model.email) }
                            } label: { Label("Try again", systemImage: "arrow.clockwise") }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 8) {
                    if session.isRecording, let started = session.recordingStarted {
                        TimelineView(.periodic(from: started, by: 1)) { ctx in
                            StatusPill(text: "REC " + elapsed(from: started, to: ctx.date), color: Theme.live, dot: .white)
                        }
                    } else if session.phase == .streaming {
                        StatusPill(text: "LIVE", color: Theme.live, dot: .white)
                    }
                    if let night = session.isNight, session.phase == .streaming {
                        StatusPill(text: night ? "Night" : "Day")
                    }
                }
                .padding(10)
            }
    }

    private var waitingText: String {
        switch session.phase {
        case .idle: return "Live view stopped"
        case .connecting: return "Connecting…"
        case .waking, .waitingForVideo: return "Waking the camera…\nThis can take 10–20 seconds"
        case .streaming: return "Starting video…"
        case .failed(let m): return m
        }
    }

    private func elapsed(from: Date, to: Date) -> String {
        let s = max(0, Int(to.timeIntervalSince(from)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private var isBusy: Bool {
        switch session.phase {
        case .connecting, .waking, .waitingForVideo: return true
        default: return false
        }
    }

    private var isFailed: Bool {
        if case .failed = session.phase { return true }
        return false
    }

    // MARK: Controls

    private var controlRow: some View {
        HStack(alignment: .top, spacing: 0) {
            RoundControl(systemImage: session.isRecording ? "stop.fill" : "record.circle",
                         title: session.isRecording ? "Stop rec" : "Record",
                         isOn: session.isRecording, tint: Theme.live) {
                session.toggleRecording()
            }
            .disabled(session.phase != .streaming && !session.isRecording)
            .opacity(session.phase != .streaming && !session.isRecording ? 0.4 : 1)
            .frame(maxWidth: .infinity)

            RoundControl(systemImage: "moon.stars.fill", title: "IR light",
                         isOn: (session.irLed ?? 0) != 0, tint: .indigo) {
                session.setIRLed((session.irLed ?? 0) == 0)
            }
            .disabled(!session.cmdReady)
            .opacity(session.cmdReady ? 1 : 0.4)
            .frame(maxWidth: .infinity)

            Menu {
                Picker("LED", selection: Binding(get: { nearestLevel(session.ledMode) },
                                                 set: { session.setLedMode($0) })) {
                    Text("Off").tag(0)
                    Text("Low").tag(10)
                    Text("Medium").tag(40)
                    Text("High").tag(60)
                }
            } label: {
                RoundControl(systemImage: "lightbulb.fill", title: "LED",
                             isOn: (session.ledMode ?? 0) != 0, tint: .yellow) {}
                    .allowsHitTesting(false)
            }
            .disabled(!session.cmdReady)
            .opacity(session.cmdReady ? 1 : 0.4)
            .frame(maxWidth: .infinity)

            RoundControl(systemImage: isActive ? "pause.fill" : "play.fill",
                         title: isActive ? "Stop" : "Start", isOn: false) {
                if isActive { session.stop() }
                else { Task { await session.start(client: model.client, email: model.email) } }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal)
    }

    private var isActive: Bool {
        switch session.phase {
        case .idle, .failed: return false
        default: return true
        }
    }

    private func nearestLevel(_ v: Int?) -> Int {
        guard let v else { return 0 }
        return [0, 10, 40, 60].min { abs($0 - v) < abs($1 - v) } ?? 0
    }

    // MARK: Info

    private var infoCard: some View {
        HStack(spacing: 18) {
            BatteryBadge(level: session.battery ?? session.device.batteryLevel)
            SignalBadge(rssi: session.rssi)
            Spacer()
            if session.stats.framesShown > 0 {
                Text(session.stats.codec).foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal)
    }

    private var debugCard: some View {
        let s = session.stats
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Debug", systemImage: "ladybug").font(.subheadline.weight(.semibold))
                Spacer()
                ShareLink(item: session.logFile) { Image(systemName: "square.and.arrow.up") }
                Button { showLog.toggle() } label: {
                    Image(systemName: showLog ? "chevron.up" : "chevron.down")
                }
            }
            Text("msgs \(s.cmdMessages) · udp \(s.udpPackets) (\(s.udpBytes / 1024) KB) · rtp \(s.rtpPackets) · frames \(s.framesComplete) · shown \(s.framesShown) · dropped \(s.framesDropped)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            if let err = s.decoderError {
                Text("decoder: \(err)").font(.caption2).foregroundStyle(.red)
            }
            if showLog {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(session.logLines.enumerated()), id: \.offset) { i, line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .id(i)
                            }
                        }
                    }
                    .frame(height: 260)
                    .onChange(of: session.logLines.count) { _, count in
                        if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
                    }
                }
            }
        }
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal)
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
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Theme.accent, lineWidth: 2)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
            }
        }
        .allowsHitTesting(false)
    }

    /// Coordinates: normalised (0…1) or stream pixels. Confirm against the logged pt95 JSON.
    private func rect(_ b: DetectionBox, in size: CGSize) -> CGRect {
        let maxV = max(b.x + b.w, b.y + b.h)
        let sx: Double, sy: Double
        if maxV <= 1.0 {
            sx = 1; sy = 1
        } else if space.width > 0 {
            sx = Double(space.width); sy = Double(space.height)
        } else {
            sx = 1280; sy = 720
        }
        return CGRect(x: b.x / sx * size.width, y: b.y / sy * size.height,
                      width: b.w / sx * size.width, height: b.h / sy * size.height)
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
