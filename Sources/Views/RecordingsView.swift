import SwiftUI
import AVKit

struct PlayItem: Identifiable {
    let url: URL
    var id: URL { url }
}

struct RecordingsView: View {
    @EnvironmentObject private var model: AppModel
    let device: Device

    @State private var day = Calendar.current.startOfDay(for: Date())
    @State private var recordings: [Recording] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var busy: Set<String> = []
    @State private var revision = 0
    @State private var actionError: String?
    @State private var playing: PlayItem?
    @State private var showCalendar = false

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyyMMdd"
        return f
    }()

    private var dayKey: String { Self.dayFormatter.string(from: day) }
    private var recentDays: [Date] {
        (0..<14).compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: Calendar.current.startOfDay(for: Date())) }
    }
    private var missing: [Recording] {
        let _ = revision
        return recordings.filter { !ClipFiles.hasMP4($0) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                dayStrip

                HStack {
                    Text(summary).font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    if !missing.isEmpty {
                        Button {
                            Task { for r in missing { await save(r) } }
                        } label: {
                            Label("Save all", systemImage: "arrow.down.circle")
                        }
                        .font(.subheadline.weight(.semibold))
                        .disabled(!busy.isEmpty)
                    }
                }
                .padding(.horizontal)

                if isLoading && recordings.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                } else if let loadError {
                    Text(loadError).foregroundStyle(.red).font(.footnote).padding(.horizontal)
                } else if recordings.isEmpty {
                    ContentUnavailableView("No clips", systemImage: "film",
                                           description: Text("Nothing was recorded on \(day.clipDayLabel.lowercased())."))
                        .padding(.top, 30)
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(recordings) { rec in
                        ClipTile(rec: rec, revision: revision, isBusy: busy.contains(rec.id)) {
                            Task { await open(rec) }
                        }
                        .contextMenu { menu(rec) }
                    }
                }
                .padding(.horizontal)
            }
            .padding(.vertical)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Clips")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showCalendar = true } label: { Image(systemName: "calendar") }
            }
        }
        .sheet(isPresented: $showCalendar) {
            NavigationStack {
                DatePicker("Day", selection: $day, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .padding()
                    .navigationTitle("Pick a day")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showCalendar = false } } }
            }
            .presentationDetents([.medium])
        }
        .sheet(item: $playing) { item in ClipPlayerView(url: item.url) }
        .task(id: dayKey) { await load() }
        .refreshable { await load() }
        .alert("Something went wrong",
               isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(actionError ?? "") }
        .tint(Theme.accent)
    }

    private var dayStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(recentDays, id: \.self) { d in
                    let selected = Calendar.current.isDate(d, inSameDayAs: day)
                    Button { day = d } label: {
                        Text(d.clipDayLabel)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(selected ? Theme.accent : Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(selected ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    private var summary: String {
        let saved = recordings.count - missing.count
        guard !recordings.isEmpty else { return day.clipDayLabel }
        return "\(recordings.count) clip\(recordings.count == 1 ? "" : "s") · \(saved) on iPhone"
    }

    @ViewBuilder
    private func menu(_ rec: Recording) -> some View {
        let mp4 = ClipFiles.mp4URL(for: rec)
        if ClipFiles.hasMP4(rec) {
            ShareLink(item: mp4) { Label("Share", systemImage: "square.and.arrow.up") }
            Button(role: .destructive) {
                try? FileManager.default.removeItem(at: mp4)
                Task { await Thumbnails.shared.forget(mp4) }
                revision += 1
            } label: { Label("Delete from iPhone", systemImage: "trash") }
        } else {
            Button { Task { await save(rec) } } label: { Label("Save to iPhone", systemImage: "arrow.down.circle") }
        }
    }

    // MARK: Actions

    private func load() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let items = try await model.client.listRecordings(deviceSn: device.deviceSn, day: dayKey)
            recordings = items.sorted { $0.time > $1.time }
        } catch is CancellationError {
        } catch {
            recordings = []
            loadError = error.localizedDescription
        }
    }

    private func open(_ rec: Recording) async {
        if !ClipFiles.hasMP4(rec) { await save(rec) }
        if ClipFiles.hasMP4(rec) { playing = PlayItem(url: ClipFiles.mp4URL(for: rec)) }
    }

    private func save(_ rec: Recording) async {
        guard !busy.contains(rec.id) else { return }
        busy.insert(rec.id)
        defer { busy.remove(rec.id); revision += 1 }
        do {
            _ = try await ClipFiles.fetch(rec, device: device, client: model.client)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

private struct ClipTile: View {
    let rec: Recording
    let revision: Int
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        let saved = ClipFiles.hasMP4(rec)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    ThumbnailView(url: saved ? ClipFiles.mp4URL(for: rec) : nil,
                                  placeholderIcon: rec.type == "ring" ? "bell.fill" : "figure.walk")
                        .aspectRatio(16 / 9, contentMode: .fill)
                    if isBusy {
                        Color.black.opacity(0.4)
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: saved ? "play.circle.fill" : "icloud.and.arrow.down")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .shadow(radius: 3)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if rec.duration > 0 {
                        Text(durationText)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(6)
                    }
                }
                HStack(spacing: 4) {
                    Text(timeText).font(.subheadline.weight(.semibold)).monospacedDigit()
                    Spacer()
                    Text(kindText).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .id("\(rec.id)-\(revision)")
    }

    private var timeText: String {
        // "2026-12-17 05:15:08" → "05:15"
        let parts = rec.time.split(separator: " ")
        if parts.count == 2 { return String(parts[1].prefix(5)) }
        return rec.baseName
    }

    private var kindText: String {
        switch rec.type.lowercased() {
        case "pir": return "Motion"
        case "ring": return "Doorbell"
        case "": return ""
        default: return rec.type.capitalized
        }
    }

    private var durationText: String {
        let s = max(0, rec.duration / 1000)
        return String(format: "%d:%02d", s / 60, s % 60)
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
