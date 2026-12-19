import Foundation
import SwiftUI

/// A command-server connection without video, for changing camera settings.
/// Settings are sent the way the vendor app does: `save-property` (kept by the
/// server and applied when the camera next wakes) plus `set-property`
/// (applied straight away if the camera is awake).
@MainActor
final class CameraControl: ObservableObject {
    enum State: Equatable {
        case idle, connecting, ready
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    /// Properties the camera or server reported over this connection.
    @Published private(set) var reported: [String: Any] = [:]
    @Published private(set) var lastReply: String?

    let device: Device
    private var conn: CmdServerConnection?
    private var appSn = ""
    private var heartbeat: Task<Void, Never>?

    init(device: Device) { self.device = device }

    func connect(client: AiwitClient, email: String) async {
        guard state != .connecting, state != .ready else { return }
        state = .connecting
        appSn = client.appSn
        var config = await client.config
        if config == nil {
            _ = try? await client.listDevices()
            config = await client.config
        }
        guard let server = config?.cmdServers.first(where: { !$0.ip.isEmpty }) else {
            state = .failed("No command server in the device list.")
            return
        }
        let port = server.tlsPort > 0 ? server.tlsPort : (server.sslPort > 0 ? server.sslPort : server.port)
        let c = CmdServerConnection(host: server.ip, port: UInt16(clamping: port))
        c.onEvent = { [weak self, weak c] event in
            Task { @MainActor in
                guard let self, let c, self.conn === c else { return }
                self.handle(event, email: email)
            }
        }
        conn = c
        c.start()
    }

    func disconnect() {
        heartbeat?.cancel()
        heartbeat = nil
        conn?.cancel()
        conn = nil
        if state != .idle { state = .idle }
    }

    func apply(_ properties: [String: Any]) {
        guard let conn, state == .ready, !properties.isEmpty else { return }
        conn.send(["cmd": "save-property", "udid": appSn, "peer": device.deviceSn, "properties": properties])
        conn.send(["cmd": "set-property", "udid": appSn, "peer": device.deviceSn, "properties": properties])
        reported.merge(properties) { _, new in new }
    }

    private func handle(_ event: CmdServerConnection.Event, email: String) {
        switch event {
        case .ready:
            conn?.send([
                "cmd": "app-login", "udid": appSn, "username": email, "pushToken": "",
                "lang": "en", "platform_id": 1, "AppName": "aiwit",
                "k": LiveConst.sign(udid: appSn, cmd: "app-login"),
            ])
            heartbeat = Task { @MainActor [weak self] in
                var n = 0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard let self, !Task.isCancelled else { return }
                    n += 1
                    self.conn?.send(["cmd": "heartbeat", "udid": self.appSn, "sn": n])
                }
            }
        case let .message(obj, _):
            let name = obj["cmd"] as? String ?? ""
            switch name {
            case "app-login":
                let err = LiveSession.int(obj["err_no"]) ?? 0
                state = err == 0 ? .ready : .failed("Sign-in to the command server was refused (\(err)).")
            case "save-property", "set-property":
                let err = LiveSession.int(obj["err_no"]) ?? 0
                lastReply = err == 0 ? "Saved" : "Camera replied with error \(err)" +
                    ((obj["err_txt"] as? String).map { ": \($0)" } ?? "")
            default:
                break
            }
            for key in ["properties", "info", "content"] {
                if let d = obj[key] as? [String: Any] { reported.merge(d) { _, new in new } }
            }
        case .untrusted:
            state = .failed("The server's certificate hasn't been trusted yet. Open Live view once and tap Trust.")
        case .failed(let msg):
            if state != .idle { state = .failed(msg) }
        case .closed:
            if state == .ready { state = .idle }
        }
    }
}
