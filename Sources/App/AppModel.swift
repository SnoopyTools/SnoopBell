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
                for rec in recs where !FileManager.default.fileExists(atPath: ClipFiles.mp4URL(for: rec).path) {
                    autoSaveStatus = "Saving \(rec.baseName)…"
                    do {
                        let local = ClipFiles.localURL(for: rec)
                        if !FileManager.default.fileExists(atPath: local.path) {
                            _ = try await client.download(rec, device: device, to: local)
                            ClipFiles.writeSidecar(rec)
                        }
                        try await TS2Converter.convert(ts2: local, pk: rec.pk, to: ClipFiles.mp4URL(for: rec))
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

/// Where downloaded (still-encrypted) clips are kept. Documents is exposed in
/// the Files app via UIFileSharingEnabled.
enum ClipFiles {
    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clips", isDirectory: true)
    }

    static func localURL(for rec: Recording) -> URL {
        let folder = rec.deviceSn.isEmpty ? "unknown" : rec.deviceSn
        return root.appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(rec.baseName)
    }

    static func mp4URL(for rec: Recording) -> URL {
        localURL(for: rec).deletingPathExtension().appendingPathExtension("mp4")
    }

    static func writeSidecar(_ rec: Recording) {
        let meta: [String: Any] = [
            "deviceSn": rec.deviceSn, "deviceName": rec.deviceName, "fileName": rec.fileName,
            "ossFromId": rec.ossFromId, "length": rec.length, "type": rec.type,
            "duration": rec.duration, "pk": rec.pk, "bucket": rec.bucket,
            "endpoint": rec.endpoint, "time": rec.time,
        ]
        if let json = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? json.write(to: localURL(for: rec).appendingPathExtension("json"))
        }
    }

    static func exists(_ rec: Recording) -> Bool {
        FileManager.default.fileExists(atPath: localURL(for: rec).path)
    }
}
