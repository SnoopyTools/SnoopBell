import Foundation
import CryptoKit

enum AiwitError: LocalizedError {
    case notSignedIn
    case http(Int, String)
    case api(Int, String)
    case badResponse(String)
    case missingStorageInfo

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Not signed in."
        case let .http(code, context): return "HTTP \(code) (\(context))"
        case let .api(code, msg): return msg.isEmpty ? "Server error \(code)" : "\(msg) (code \(code))"
        case let .badResponse(snippet): return "Unexpected server response: \(snippet)"
        case .missingStorageInfo: return "This clip has no bucket/endpoint to download from."
        }
    }
}

/// Client for the EKEN/AIWIT cloud REST API at api.v2.gdxp.com
/// (shared by AIWIT, Kemo Pro, EKEN and other rebrands).
///
/// Uses a plain URLSession with no custom delegate, so the system's normal
/// TLS certificate validation applies to every request.
actor AiwitClient {

    private static let base = "https://api.v2.gdxp.com"
    /// Constant appended to "user/password" before MD5 for the login `sign`.
    private static let signSalt = "EKDB_ni&Hb&Zt&zz^7qn9"
    private static let appVersion = "3.5.6"

    let appSn: String
    private let session: URLSession
    private let decoder = JSONDecoder()

    private(set) var sessionId: String?
    private(set) var uid: Int?
    private(set) var config: ConnectionConfig?
    private var credentials: (email: String, password: String)?
    private var ossTokens: [Int: OSSToken] = [:]

    init(appSn: String) {
        self.appSn = appSn
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 300
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg)
    }

    // MARK: Session

    func login(email: String, password: String) async throws {
        let sign = Self.md5Hex("\(email)/\(password)\(Self.signSalt)")
        let form: [(String, String)] = [
            ("username", email),
            ("password", password),
            ("pushToken", "pushToken"),
            ("sign", sign),
            ("appSn", appSn),
        ]
        var req = URLRequest(url: URL(string: "\(Self.base)/app_group/login")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(form.map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }
            .joined(separator: "&").utf8)

        let env: APIEnvelope<LoginContent> = try await send(req, context: "login")
        guard env.resultCode == 0, let content = env.content else {
            throw AiwitError.api(env.resultCode, env.msg.isEmpty ? "Login failed" : env.msg)
        }
        sessionId = content.sessionId
        uid = content.uid
        credentials = (email, password)
        ossTokens.removeAll()
    }

    func reset() {
        sessionId = nil
        uid = nil
        credentials = nil
        ossTokens.removeAll()
    }

    // MARK: Devices & recordings

    func listDevices() async throws -> [Device] {
        try await withReauth { sid in
            let env: APIEnvelope<DeviceListContent> =
                try await self.get(["app_group", "list_v2", sid, self.appSn], context: "device list")
            guard env.resultCode == 0, let content = env.content else {
                throw AiwitError.api(env.resultCode, env.msg)
            }
            if let cfg = content.config { self.config = cfg }
            return content.list
        }
    }

    /// - Parameter day: "yyyyMMdd"
    func listRecordings(deviceSn: String, day: String) async throws -> [Recording] {
        try await withReauth { sid in
            // Trailing "/1/0/0" copied from the reference client; pagination
            // semantics of those segments are not yet confirmed.
            let env: APIEnvelope<RecordingsContent> =
                try await self.get(["oss_get_files_v11", sid, day, deviceSn, "1", "0", "0"],
                                   context: "recordings")
            guard env.resultCode == 0, let content = env.content else {
                throw AiwitError.api(env.resultCode, env.msg)
            }
            return content.items
        }
    }

    // MARK: Device properties (raw)

    /// Reads the camera's settings from `/device_property`. The vendor app
    /// passes only the device serial; the session is tried in the path first
    /// to match the other endpoints. Returns the URL that worked and the JSON.
    func deviceProperties(deviceSn: String) async throws -> (path: String, json: [String: Any]) {
        guard let sid = sessionId else { throw AiwitError.notSignedIn }
        var lastError: Error = AiwitError.badResponse("device_property")
        for segments in [["device_property", sid, deviceSn], ["device_property", deviceSn]] {
            do {
                let obj = try await getRawJSON(segments)
                if let code = obj["resultCode"] as? Int, code != 0 {
                    lastError = AiwitError.api(code, obj["msg"] as? String ?? "")
                    continue
                }
                let shown = segments.map { $0 == sid ? "<session>" : $0 }.joined(separator: "/")
                return ("/" + shown, obj)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Detection zones as the vendor app reads them: GET /get_detection_area/{session}/{sn}.
    func detectionArea(deviceSn: String) async throws -> [String: Any] {
        guard let sid = sessionId else { throw AiwitError.notSignedIn }
        return try await getRawJSON(["get_detection_area", sid, deviceSn])
    }

    /// Read-only firmware lookups the vendor app makes. Each result is the raw
    /// reply text (or the error). `/device_apply_upgrade_cloud`, which starts
    /// an update, is deliberately never called.
    func firmwareLookups(deviceSn: String, firmware: String?, mcu: String?) async -> [(title: String, path: String, reply: String)] {
        guard let sid = sessionId else { return [("Not signed in", "", "")] }
        var calls: [(String, [String])] = [
            ("Camera version check", ["device_select_version", deviceSn]),
            ("Update check", ["ota_upgrade_v2", sid, deviceSn]),
            ("Update status", ["ota_get_state", deviceSn]),
            ("Update history", ["log_show_ota_list", deviceSn]),
        ]
        if let firmware, let mcu, !firmware.isEmpty, !mcu.isEmpty {
            calls.insert(("MCU version check", ["device_update_version", sid, deviceSn, mcu, firmware]), at: 1)
        }
        var out: [(String, String, String)] = []
        for (title, segments) in calls {
            let shown = "/" + segments.map { $0 == sid ? "<session>" : $0 }.joined(separator: "/")
            do {
                let text = try await getRawText(segments)
                out.append((title, shown, text))
            } catch {
                out.append((title, shown, "Error: \(error.localizedDescription)"))
            }
        }
        return out
    }

    private func getRawText(_ segments: [String]) async throws -> String {
        let path = segments.map(Self.pathEncode).joined(separator: "/")
        guard let url = URL(string: "\(Self.base)/\(path)") else { throw AiwitError.badResponse("bad URL") }
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        var text = String(decoding: data.prefix(20_000), as: UTF8.self)
        if let obj = try? JSONSerialization.jsonObject(with: data),
           let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            text = String(decoding: pretty, as: UTF8.self)
        }
        return status == 200 ? text : "HTTP \(status)\n\(text)"
    }

    private func getRawJSON(_ segments: [String]) async throws -> [String: Any] {
        let path = segments.map(Self.pathEncode).joined(separator: "/")
        guard let url = URL(string: "\(Self.base)/\(path)") else { throw AiwitError.badResponse("bad URL") }
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw AiwitError.http(status, segments.first ?? "") }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AiwitError.badResponse(String(decoding: data.prefix(200), as: UTF8.self))
        }
        return obj
    }

    // MARK: OSS

    func ossToken(fromId: Int) async throws -> OSSToken {
        if let cached = ossTokens[fromId], cached.expiresAt.timeIntervalSinceNow > 60 {
            return cached
        }
        let token = try await withReauth { sid -> OSSToken in
            let env: APIEnvelope<OSSToken> =
                try await self.get(["sts", "token", sid, "oss-us-west-1.aliyuncs.com", String(fromId)],
                                   context: "STS token")
            guard let t = env.content else { throw AiwitError.api(env.resultCode, env.msg) }
            return t
        }
        ossTokens[fromId] = token
        return token
    }

    func signedURL(for rec: Recording, device: Device?, expiresIn: TimeInterval = 300) async throws -> URL {
        let bucket = rec.bucket.isEmpty ? (device?.bucket ?? "") : rec.bucket
        let endpoint = rec.endpoint.isEmpty ? (device?.endpoint ?? "") : rec.endpoint
        let token = try await ossToken(fromId: rec.ossFromId)
        guard let url = OSSSigner.presignedGet(bucket: bucket, endpoint: endpoint,
                                               key: rec.fileName, token: token,
                                               expiresIn: expiresIn) else {
            throw AiwitError.missingStorageInfo
        }
        return url
    }

    /// Downloads the raw (still encrypted) .ts2 clip to `destination`.
    func download(_ rec: Recording, device: Device?, to destination: URL) async throws -> URL {
        let url = try await signedURL(for: rec, device: device)
        let (tmp, response) = try await session.download(from: url)
        let fm = FileManager.default
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? fm.removeItem(at: tmp)
            throw AiwitError.http((response as? HTTPURLResponse)?.statusCode ?? -1, "clip download")
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: tmp, to: destination)
        return destination
    }

    // MARK: Plumbing

    /// Runs `op` with the current session; on an API/auth failure, signs in
    /// again with the remembered credentials and retries once.
    private func withReauth<T>(_ op: (String) async throws -> T) async throws -> T {
        guard let sid = sessionId else { throw AiwitError.notSignedIn }
        do {
            return try await op(sid)
        } catch let error as AiwitError {
            guard let creds = credentials else { throw error }
            switch error {
            case .api, .http(401, _), .http(403, _):
                try await login(email: creds.email, password: creds.password)
                guard let fresh = sessionId else { throw AiwitError.notSignedIn }
                return try await op(fresh)
            default:
                throw error
            }
        }
    }

    private func get<T: Decodable>(_ segments: [String], context: String) async throws -> APIEnvelope<T> {
        let path = segments.map(Self.pathEncode).joined(separator: "/")
        guard let url = URL(string: "\(Self.base)/\(path)") else {
            throw AiwitError.badResponse("bad URL for \(context)")
        }
        return try await send(URLRequest(url: url), context: context)
    }

    private func send<T: Decodable>(_ request: URLRequest, context: String) async throws -> APIEnvelope<T> {
        var req = request
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw AiwitError.http(status, context) }
        do {
            return try decoder.decode(APIEnvelope<T>.self, from: data)
        } catch {
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            throw AiwitError.badResponse(snippet)
        }
    }

    /// Headers the reference client sends (it identifies as the Android app,
    /// which is the combination known to work).
    private var headers: [String: String] {
        [
            "AppName": "aiwit",
            "AppLang": "en",
            "AppVersion": Self.appVersion,
            "AppID": appSn,
            "OS": "2",
            "User-Agent": "okhttp/4.10.0",
        ]
    }

    // MARK: Encoding helpers

    static func md5Hex(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// application/x-www-form-urlencoded, matching Java's URLEncoder.
    static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._* ")
        let encoded = s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
        return encoded.replacingOccurrences(of: " ", with: "+")
    }

    static func pathEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
