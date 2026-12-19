import Foundation

// MARK: - Lenient decoding helpers
// The gdxp API is loose about types (numbers sometimes arrive as strings),
// so every field is decoded leniently with a sensible default.

extension KeyedDecodingContainer {
    func lossyInt(_ key: Key) -> Int? {
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return v }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int(s) }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int(d) }
        return nil
    }

    func lossyString(_ key: Key) -> String? {
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return String(i) }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return String(d) }
        return nil
    }
}

// MARK: - Envelope

/// Every gdxp response is `{ "resultCode": 0, "msg": "...", "content": {...} }`.
struct APIEnvelope<T: Decodable>: Decodable {
    let resultCode: Int
    let msg: String
    let content: T?

    private enum CodingKeys: String, CodingKey { case resultCode, msg, content }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resultCode = c.lossyInt(.resultCode) ?? -1
        msg = c.lossyString(.msg) ?? ""
        if resultCode == 0 {
            content = try c.decodeIfPresent(T.self, forKey: .content)
        } else {
            // Error responses may carry an unrelated "content" shape.
            content = (try? c.decodeIfPresent(T.self, forKey: .content)) ?? nil
        }
    }
}

// MARK: - Login

struct LoginContent: Decodable {
    let sessionId: String
    let username: String
    let uid: Int

    private enum CodingKeys: String, CodingKey {
        case sessionId = "session_id", username, uid
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let sid = c.lossyString(.sessionId), !sid.isEmpty else {
            throw DecodingError.keyNotFound(CodingKeys.sessionId,
                .init(codingPath: c.codingPath, debugDescription: "session_id missing"))
        }
        sessionId = sid
        username = c.lossyString(.username) ?? ""
        uid = c.lossyInt(.uid) ?? 0
    }
}

// MARK: - Devices

struct DeviceListContent: Decodable {
    let list: [Device]
    let config: ConnectionConfig?

    private enum CodingKeys: String, CodingKey { case list, config }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        list = (try? c.decodeIfPresent([Device].self, forKey: .list)) ?? []
        config = (try? c.decodeIfPresent(ConnectionConfig.self, forKey: .config)) ?? nil
    }
}

/// Server map returned alongside the device list (used for live view).
struct ConnectionConfig: Decodable, Sendable {
    let cmdServers: [ServerAddress]

    private enum CodingKeys: String, CodingKey { case cmdServers = "cmd_servers" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cmdServers = (try? c.decodeIfPresent([ServerAddress].self, forKey: .cmdServers)) ?? []
    }
}

struct ServerAddress: Decodable, Sendable {
    let ip: String
    let port: Int
    let sslPort: Int
    let tlsPort: Int

    private enum CodingKeys: String, CodingKey {
        case ip, port
        case sslPort = "ssl_port"
        case tlsPort = "tls_port"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ip = c.lossyString(.ip) ?? ""
        port = c.lossyInt(.port) ?? 0
        sslPort = c.lossyInt(.sslPort) ?? 0
        tlsPort = c.lossyInt(.tlsPort) ?? 0
    }
}

struct Device: Decodable, Identifiable, Hashable, Sendable {
    let deviceSn: String
    let name: String
    let oem: String
    let mac: String
    let firmwareVersion: String
    let batteryLevel: Int
    let timezone: String
    let cloudService: Int
    let state: Int
    let ossFromId: Int
    let endpoint: String
    let bucket: String

    var id: String { deviceSn }
    var displayName: String { name.isEmpty ? deviceSn : name }

    private enum CodingKeys: String, CodingKey {
        case deviceSn = "device_sn", name, oem, mac
        case firmwareVersion = "firmware_ver"
        case batteryLevel = "battery_level"
        case timezone
        case cloudService = "cloud_service"
        case state, ossFromId, endpoint, bucket
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceSn = c.lossyString(.deviceSn) ?? ""
        name = c.lossyString(.name) ?? ""
        oem = c.lossyString(.oem) ?? ""
        mac = c.lossyString(.mac) ?? ""
        firmwareVersion = c.lossyString(.firmwareVersion) ?? ""
        batteryLevel = c.lossyInt(.batteryLevel) ?? 0
        timezone = c.lossyString(.timezone) ?? ""
        cloudService = c.lossyInt(.cloudService) ?? 0
        state = c.lossyInt(.state) ?? 0
        ossFromId = c.lossyInt(.ossFromId) ?? 5
        endpoint = c.lossyString(.endpoint) ?? ""
        bucket = c.lossyString(.bucket) ?? ""
    }
}

// MARK: - Recordings

struct RecordingsContent: Decodable {
    let items: [Recording]
    let itemMaxPage: Int
    let itemCount: Int

    private enum CodingKeys: String, CodingKey {
        case items
        case itemMaxPage = "item_max_page"
        case itemCount = "item_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = (try? c.decodeIfPresent([Recording].self, forKey: .items)) ?? []
        itemMaxPage = c.lossyInt(.itemMaxPage) ?? 0
        itemCount = c.lossyInt(.itemCount) ?? 0
    }
}

struct Recording: Decodable, Identifiable, Hashable, Sendable {
    let deviceSn: String
    let deviceName: String
    /// OSS object key, e.g. "<sn>/<date>/<something>.ts2"
    let fileName: String
    let ossFromId: Int
    /// Size in bytes.
    let length: Int
    let type: String
    /// Duration in milliseconds.
    let duration: Int
    let pk: String
    let bucket: String
    let endpoint: String
    let time: String

    var id: String { fileName }
    var baseName: String { (fileName as NSString).lastPathComponent }

    private enum CodingKeys: String, CodingKey {
        case deviceSn, deviceName, fileName, ossFromId, length, type
        case duration, pk, bucket, endpoint, time
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceSn = c.lossyString(.deviceSn) ?? ""
        deviceName = c.lossyString(.deviceName) ?? ""
        fileName = c.lossyString(.fileName) ?? ""
        ossFromId = c.lossyInt(.ossFromId) ?? 5
        length = c.lossyInt(.length) ?? 0
        type = c.lossyString(.type) ?? ""
        duration = c.lossyInt(.duration) ?? 0
        pk = c.lossyString(.pk) ?? ""
        bucket = c.lossyString(.bucket) ?? ""
        endpoint = c.lossyString(.endpoint) ?? ""
        time = c.lossyString(.time) ?? ""
    }
}

// MARK: - OSS STS token

struct OSSToken: Decodable, Sendable {
    let accessKeyId: String
    let accessKeySecret: String
    let expiration: String
    let securityToken: String
    let ossFromId: Int

    private enum CodingKeys: String, CodingKey {
        case accessKeyId = "AccessKeyId"
        case accessKeySecret = "AccessKeySecret"
        case expiration = "Expiration"
        case securityToken = "SecurityToken"
        case ossFromId = "OssFromId"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessKeyId = try c.decode(String.self, forKey: .accessKeyId)
        accessKeySecret = try c.decode(String.self, forKey: .accessKeySecret)
        securityToken = try c.decode(String.self, forKey: .securityToken)
        expiration = c.lossyString(.expiration) ?? ""
        ossFromId = c.lossyInt(.ossFromId) ?? 5
    }

    /// "2026-05-25T19:58:25Z" → Date. Falls back to 10 minutes from now.
    var expiresAt: Date {
        ISO8601DateFormatter().date(from: expiration) ?? Date().addingTimeInterval(600)
    }
}
