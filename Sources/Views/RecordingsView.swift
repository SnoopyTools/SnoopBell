import SwiftUI
import UIKit
import AVKit

struct PlayItem: Identifiable {
    let url: URL
    var id: URL { url }
}

struct RecordingsView: View {
    @EnvironmentObject private var model: AppModel
    let device: Device

    @State private var day = Date()
    @State private var recordings: [Recording] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var downloading: Set<String> = []
    @State private var fileRevision = 0          // bump to re-check local files
    @State private var actionError: String?
    @State private var toast: String?
    @State private var playing: PlayItem?

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyyMMdd"
        return f
    }()

    private var dayKey: String { Self.dayFormatter.string(from: day) }
    private var isToday: Bool { Calendar.current.isDateInToday(day) }

    var body: some View {
        List {
            Section {
                DatePicker("Day", selection: $day, in: ...Date(), displayedComponents: .date)
                HStack {
                    Button { shiftDay(-1) } label: { Label("Previous", systemImage: "chevron.left") }
                    Spacer()
                    Button { shiftDay(1) } label: { Label("Next", systemImage: "chevron.right") }
                        .disabled(isToday)
                }
                .buttonStyle(.borderless)
            }

            Section {
                if isLoading {
                    ProgressView()
                } else if let loadError {
                    Text(loadError).foregroundStyle(.red).font(.footnote)
                } else if recordings.isEmpty {
                    Text("No clips for this day.").foregroundStyle(.secondary)
                }
                ForEach(recordings) { rec in
                    row(rec)
                }
            } header: {
                Text(recordings.isEmpty ? "Clips" : "\(recordings.count) clips")
            } footer: {
                Text("Downloaded clips are decrypted into .mp4 (HEVC + AAC) next to the original .ts2 in Files › On My iPhone › SnoopBell › Clips.")
            }
        }
        .navigationTitle(device.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    LiveView(device: device)
                } label: {
                    Label("Live", systemImage: "video.fill")
                }
            }
        }
        .task(id: dayKey) { await load() }
        .refreshable { await load() }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
        .sheet(item: $playing) { item in
            ClipPlayerView(url: item.url)
        }
        .alert("Something went wrong",
               isPresented: Binding(get: { actionError != nil },
                                    set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    // MARK: Row

    @ViewBuilder
    private func row(_ rec: Recording) -> some View {
        let _ = fileRevision
        let local = ClipFiles.localURL(for: rec)
        let mp4 = ClipFiles.mp4URL(for: rec)
        let isLocal = ClipFiles.exists(rec)
        let hasMP4 = FileManager.default.fileExists(atPath: mp4.path)

        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(rec.time.isEmpty ? rec.baseName : rec.time)
                    .font(.body.monospacedDigit())
                HStack(spacing: 10) {
                    if rec.duration > 0 { Text(Self.durationText(ms: rec.duration)) }
                    if rec.length > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(rec.length), countStyle: .file))
                    }
                    if !rec.type.isEmpty { Text(rec.type) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if downloading.contains(rec.id) {
                ProgressView()
            } else if hasMP4 {
                Button { playing = PlayItem(url: mp4) } label: {
                    Image(systemName: "play.circle.fill").font(.title2)
                }
                ShareLink(item: mp4) { Image(systemName: "square.and.arrow.up") }
            } else if isLocal {
                Button { Task { await convert(rec) } } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.circle")
                }
            } else {
                Button { Task { await download(rec) } } label: {
                    Image(systemName: "arrow.down.circle")
                }
            }
        }
        .buttonStyle(.borderless)
        .contextMenu {
            Button { Task { await copyLink(rec) } } label: {
                Label("Copy Signed Link (5 min)", systemImage: "link")
            }
            if isLocal {
                Button { Task { await convert(rec) } } label: {
                    Label("Re-convert to MP4", systemImage: "arrow.triangle.2.circlepath")
                }
                ShareLink(item: local) { Label("Share Original .ts2", systemImage: "doc") }
            }
            if isLocal {
                Button(role: .destructive) {
                    try? FileManager.default.removeItem(at: local)
                    try? FileManager.default.removeItem(at: local.appendingPathExtension("json"))
                    try? FileManager.default.removeItem(at: mp4)
                    fileRevision += 1
                } label: {
                    Label("Delete Downloaded File", systemImage: "trash")
                }
            } else {
                Button { Task { await download(rec) } } label: {
                    Label("Download .ts2", systemImage: "arrow.down.circle")
                }
            }
        }
    }

    // MARK: Actions

    private func shiftDay(_ delta: Int) {
        if let d = Calendar.current.date(byAdding: .day, value: delta, to: day), d <= Date() {
            day = d
        }
    }

    private func load() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let items = try await model.client.listRecordings(deviceSn: device.deviceSn, day: dayKey)
            recordings = items.sorted { $0.time > $1.time }
        } catch is CancellationError {
            // Day changed mid-request; the next .task run takes over.
        } catch {
            recordings = []
            loadError = error.localizedDescription
        }
    }

    private func download(_ rec: Recording) async {
        downloading.insert(rec.id)
        defer { downloading.remove(rec.id) }
        do {
            let local = try await model.client.download(rec, device: device, to: ClipFiles.localURL(for: rec))
            // Sidecar with the clip's metadata (incl. pk, needed for .ts2 decryption work).
            let meta: [String: Any] = [
                "deviceSn": rec.deviceSn, "deviceName": rec.deviceName, "fileName": rec.fileName,
                "ossFromId": rec.ossFromId, "length": rec.length, "type": rec.type,
                "duration": rec.duration, "pk": rec.pk, "bucket": rec.bucket,
                "endpoint": rec.endpoint, "time": rec.time,
            ]
            if let json = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
                try? json.write(to: local.appendingPathExtension("json"))
            }
            fileRevision += 1
        } catch {
            actionError = error.localizedDescription
            return
        }
        await convert(rec)
    }

    private func convert(_ rec: Recording) async {
        downloading.insert(rec.id)
        defer { downloading.remove(rec.id) }
        do {
            try await TS2Converter.convert(ts2: ClipFiles.localURL(for: rec), pk: rec.pk,
                                           to: ClipFiles.mp4URL(for: rec))
            fileRevision += 1
            show("Ready to play")
        } catch {
            fileRevision += 1
            actionError = "Downloaded, but conversion failed: \(error.localizedDescription)"
        }
    }

    private func copyLink(_ rec: Recording) async {
        do {
            let url = try await model.client.signedURL(for: rec, device: device)
            UIPasteboard.general.string = url.absoluteString
            show("Link copied (valid 5 minutes)")
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func show(_ message: String) {
        withAnimation { toast = message }
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            withAnimation { if toast == message { toast = nil } }
        }
    }

    private static func durationText(ms: Int) -> String {
        let total = max(0, ms / 1000)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct ClipPlayerView: View {
    let url: URL
    @State private var player: AVPlayer?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .ignoresSafeArea(edges: .bottom)
                .background(Color.black)
                .navigationTitle(url.deletingPathExtension().lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .topBarTrailing) { ShareLink(item: url) }
                }
        }
        .onAppear {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            let p = AVPlayer(url: url)
            player = p
            p.play()
        }
        .onDisappear { player?.pause() }
    }
}
