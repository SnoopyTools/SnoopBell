import SwiftUI
import AVFoundation
import UIKit

enum Theme {
    static let accent = Color(red: 1.0, green: 0.62, blue: 0.18)      // warm amber
    static let live = Color(red: 0.95, green: 0.23, blue: 0.27)
    static let card = Color(.secondarySystemGroupedBackground)
}

// MARK: - Thumbnails

/// First-second frame of a local MP4, cached in memory and on disk.
actor Thumbnails {
    static let shared = Thumbnails()
    private let memory = NSCache<NSURL, UIImage>()
    private let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    func image(for url: URL) async -> UIImage? {
        if let hit = memory.object(forKey: url as NSURL) { return hit }
        let key = url.path.replacingOccurrences(of: "/", with: "_") + ".jpg"
        let cached = dir.appendingPathComponent(key)
        if let data = try? Data(contentsOf: cached), let img = UIImage(data: data) {
            memory.setObject(img, forKey: url as NSURL)
            return img
        }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 640)
        guard let cg = try? await gen.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image else { return nil }
        let img = UIImage(cgImage: cg)
        memory.setObject(img, forKey: url as NSURL)
        try? img.jpegData(compressionQuality: 0.75)?.write(to: cached)
        return img
    }

    func forget(_ url: URL) {
        memory.removeObject(forKey: url as NSURL)
        let key = url.path.replacingOccurrences(of: "/", with: "_") + ".jpg"
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(key))
    }
}

struct ThumbnailView: View {
    let url: URL?
    var placeholderIcon = "video"
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Rectangle().fill(Color.black.opacity(0.85))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: placeholderIcon)
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .clipped()
        .task(id: url) {
            image = nil
            if let url { image = await Thumbnails.shared.image(for: url) }
        }
    }
}

// MARK: - Small pieces

struct BatteryBadge: View {
    let level: Int?

    var body: some View {
        if let level, level > 0 {
            Label("\(level)%", systemImage: symbol(level))
                .labelStyle(.titleAndIcon)
                .foregroundStyle(level <= 20 ? .red : .secondary)
        }
    }

    private func symbol(_ l: Int) -> String {
        switch l {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }
}

struct SignalBadge: View {
    let rssi: Int?

    var body: some View {
        if let rssi, rssi != 0 {
            Label("\(rssi) dBm", systemImage: rssi > -70 ? "wifi" : (rssi > -85 ? "wifi" : "wifi.exclamationmark"))
                .foregroundStyle(rssi > -85 ? Color.secondary : Color.orange)
        }
    }
}

/// Round icon button used on the live screen.
struct RoundControl: View {
    let systemImage: String
    let title: String
    var isOn = false
    var tint: Color = Theme.accent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: 58, height: 58)
                    .background(isOn ? tint : Color(.tertiarySystemFill), in: Circle())
                    .foregroundStyle(isOn ? .white : .primary)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }
}

struct StatusPill: View {
    let text: String
    var color: Color = .black.opacity(0.55)
    var dot: Color?

    var body: some View {
        HStack(spacing: 6) {
            if let dot { Circle().fill(dot).frame(width: 8, height: 8) }
            Text(text).font(.caption.weight(.semibold)).monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(color, in: Capsule())
    }
}

extension Date {
    var clipDayLabel: String {
        let cal = Calendar.current
        if cal.isDateInToday(self) { return "Today" }
        if cal.isDateInYesterday(self) { return "Yesterday" }
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM"
        return f.string(from: self)
    }
}
