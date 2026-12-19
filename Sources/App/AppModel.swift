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

    static func exists(_ rec: Recording) -> Bool {
        FileManager.default.fileExists(atPath: localURL(for: rec).path)
    }
}
