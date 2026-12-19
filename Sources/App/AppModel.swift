import Foundation
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    enum Phase { case starting, signedOut, signedIn }

    @Published var phase: Phase = .starting
    @Published var devices: [Device] = []
    @Published var email: String = ""
    @Published var errorMessage: String?
    @Published var isBusy = false
    @Published var autoSave: Bool = UserDefaults.standard.bool(forKey: "autoSaveClips") {
        didSet {
            UserDefaults.standard.set(autoSave, forKey: "autoSaveClips")
            if autoSave { Task { await autoSaveNewClips() } }
        }
    }
    @Published private(set) var autoSaveStatus: String?
    @Published var debugLog: Bool = AppPrefs.debugLog {
        didSet {
            AppPrefs.debugLog = debugLog
            AppPrefs.cleanUpDebugFiles()
        }
    }
    private var autoSaving = false

    let credentials = CredentialStore()
    let client: AiwitClient

    init() {
        let appSn: String
        var keychainWarning: String?
        do {
            appSn = try CredentialStore().loadOrCreateAppSn()
        } catch {
            appSn = "APK_" + UUID().uuidString.lowercased()
            keychainWarning = "Keychain unavailable: \(error.localizedDescription)"
        }
        client = AiwitClient(appSn: appSn)
        errorMessage = keychainWarning
    }

    /// Signs in automatically with credentials saved in the Keychain.
    func start() async {
        guard phase == .starting else { return }
        AppPrefs.cleanUpDebugFiles()
        Task.detached(priority: .utility) { await ClipFiles.cleanUpLegacyFiles() }
        do {
            guard let saved = try credentials.loadLogin() else {
                phase = .signedOut
                return
            }
            email = saved.email
            isBusy = true
            defer { isBusy = false }
            try await client.login(email: saved.email, password: saved.password)
            phase = .signedIn
            await refreshDevices()
        } catch {
            errorMessage = error.localizedDescription
            phase = .signedOut
        }
    }

    func signIn(email: String, password: String) async {
        errorMessage = nil
        isBusy = true
        defer { isBusy = false }
        do {
            try await client.login(email: email, password: password)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        // Only persist credentials that actually worked.
        do {
            try credentials.saveLogin(email: email, password: password)
        } catch {
            errorMessage = "Signed in, but couldn't save to the Keychain: \(error.localizedDescription)"
        }
        self.email = email
        phase = .signedIn
        await refreshDevices()
    }

    func refreshDevices() async {
        do {
            devices = try await client.listDevices()
        } catch {
            errorMessage = error.localizedDescription
        }
        if autoSave { await autoSaveNewClips() }
    }

    /// Downloads and converts any of today's and yesterday's clips that aren't
    /// on the phone yet. Runs while the app is open (iOS doesn't let a
    /// sideloaded app do this reliably in the background).
    func autoSaveNewClips() async {
        guard autoSave, !autoSaving, phase == .signedIn else { return }
        autoSaving = true
        defer { autoSaving = false }
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        let days = [Date(), Date().addingTimeInterval(-86_400)].map { f.string(from: $0) }
        var saved = 0, failed = 0
        for device in devices {
            for day in days {
                guard let recs = try? await client.listRecordings(deviceSn: device.deviceSn, day: day) else { continue }
                for rec in recs where !ClipFiles.hasMP4(rec) {
                    autoSaveStatus = "Saving clip from \(rec.time.isEmpty ? rec.baseName : rec.time)…"
                    do {
                        _ = try await ClipFiles.fetch(rec, device: device, client: client)
                        saved += 1
                    } catch {
                        failed += 1
                    }
                }
            }
        }
        autoSaveStatus = saved + failed == 0 ? "All clips saved" :
            "Saved \(saved) new clip\(saved == 1 ? "" : "s")" + (failed > 0 ? ", \(failed) failed" : "")
    }

    func signOut() async {
        credentials.deleteLogin()
        await client.reset()
        devices = []
        email = ""
        errorMessage = nil
        phase = .signedOut
    }
}

/// Clips are kept only as .mp4 in Documents/Clips/<device>/ (visible in the
/// Files app). The encrypted .ts2 is downloaded to a temporary file,
/// converted, and deleted.
enum ClipFiles {
    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clips", isDirectory: true)
    }

    static func mp4URL(for rec: Recording) -> URL {
        let folder = rec.deviceSn.isEmpty ? "unknown" : rec.deviceSn
        let base = (rec.baseName as NSString).deletingPathExtension
        return root.appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(base).appendingPathExtension("mp4")
    }

    static func hasMP4(_ rec: Recording) -> Bool {
        FileManager.default.fileExists(atPath: mp4URL(for: rec).path)
    }

    /// Downloads the encrypted clip to a temporary file, converts it to MP4,
    /// and removes the temporary file whatever happens.
    static func fetch(_ rec: Recording, device: Device?, client: AiwitClient) async throws -> URL {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("ts2")
        defer { try? FileManager.default.removeItem(at: tmp) }
        _ = try await client.download(rec, device: device, to: tmp)
        let out = mp4URL(for: rec)
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try await TS2Converter.convert(ts2: tmp, pk: rec.pk, to: out)
        return out
    }

    /// One-off tidy-up from earlier builds: converts any leftover .ts2 that has
    /// a .json sidecar (for its key), then deletes every .ts2 and .json.
    static func cleanUpLegacyFiles() async {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        let files = walker.compactMap { $0 as? URL }
        for ts2 in files where ts2.pathExtension == "ts2" {
            let mp4 = ts2.deletingPathExtension().appendingPathExtension("mp4")
            let json = ts2.appendingPathExtension("json")
            if !fm.fileExists(atPath: mp4.path),
               let data = try? Data(contentsOf: json),
               let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let pk = meta["pk"] as? String {
                try? await TS2Converter.convert(ts2: ts2, pk: pk, to: mp4)
            }
        }
        for f in files where f.pathExtension == "ts2" || f.pathExtension == "json" {
            try? fm.removeItem(at: f)
        }
    }

    static func allMP4s() -> [URL] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "mp4" }
    }

    static func totalSize() -> Int64 {
        allMP4s().reduce(0) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    /// Newest saved clip for a device (by file name, which is a timestamp).
    static func latestMP4(deviceSn: String) -> URL? {
        let dir = root.appendingPathComponent(deviceSn, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "mp4" }.max { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// App-wide preferences.
enum AppPrefs {
    static var debugLog: Bool {
        get { UserDefaults.standard.bool(forKey: "debugLog") }
        set { UserDefaults.standard.set(newValue, forKey: "debugLog") }
    }

    static var liveDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Live", isDirectory: true)
    }

    /// Removes logs and raw captures when debug logging is off.
    static func cleanUpDebugFiles() {
        guard !debugLog else { return }
        try? FileManager.default.removeItem(at: liveDir)
    }
}
