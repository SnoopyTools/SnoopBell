import Foundation
import Network
import Security
import CryptoKit

enum LiveConst {
    /// Salt used for the "k" signature on command-server and relay messages.
    static let signSalt = "eead%Hb27Zf$v#vG"
    /// Key for the XOR wrapping of JSON control packets on the UDP relay.
    static let xorKey: [UInt8] = Array("jq_Q#`@Ui{&Nx:1HVMrvw$zKT[GX<9Wg".utf8)

    static func sign(udid: String, cmd: String) -> String {
        "0" + AiwitClient.md5Hex(signSalt + udid + cmd)
    }
}

/// Certificates the user has explicitly chosen to trust for a given host
/// (only used when normal system validation fails). Stored as SHA-256 of the
/// leaf certificate; a mismatch is always rejected.
enum CertPins {
    private static func key(_ host: String) -> String { "certpin.\(host)" }

    static func pinned(host: String) -> String? {
        UserDefaults.standard.string(forKey: key(host))
    }

    static func pin(host: String, sha256: String) {
        UserDefaults.standard.set(sha256, forKey: key(host))
    }

    static func remove(host: String) {
        UserDefaults.standard.removeObject(forKey: key(host))
    }

    static func leafSHA256(_ trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

/// TLS connection to the vendor's command server. Messages are bare JSON
/// objects written back to back with no delimiter, in both directions.
final class CmdServerConnection {
    enum Event {
        case ready
        case message([String: Any], raw: String)
        case untrusted(host: String, sha256: String)
        case failed(String)
        case closed
    }

    let host: String
    let port: UInt16
    /// An extra exact fingerprint to accept (the one the user pinned for the
    /// vendor server that redirected us here).
    let alsoAccept: String?
    var onEvent: ((Event) -> Void)?

    private let queue = DispatchQueue(label: "snoopbell.cmd")
    private var connection: NWConnection?
    private var buffer = Data()
    private var untrustedFingerprint: String?
    private var finished = false

    init(host: String, port: UInt16, alsoAccept: String? = nil) {
        self.host = host
        self.port = port
        self.alsoAccept = alsoAccept
    }

    func start() {
        let tls = NWProtocolTLS.Options()
        let host = self.host
        let alsoAccept = self.alsoAccept
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { [weak self] _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            var error: CFError?
            if SecTrustEvaluateWithError(trust, &error) {
                complete(true)          // normal system validation passed
                return
            }
            let fingerprint = CertPins.leafSHA256(trust)
            if let fingerprint,
               CertPins.pinned(host: host) == fingerprint || alsoAccept == fingerprint {
                complete(true)          // exactly the certificate the user pinned
                return
            }
            self?.untrustedFingerprint = fingerprint
            complete(false)
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        let params = NWParameters(tls: tls, tcp: tcp)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            onEvent?(.failed("bad port \(port)"))
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        conn.stateUpdateHandler = { [weak self] state in self?.handle(state) }
        connection = conn
        conn.start(queue: queue)
    }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        connection?.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error { self?.onEvent?(.failed("send: \(error)")) }
        })
    }

    func cancel() {
        queue.async { [weak self] in
            self?.finished = true
            self?.connection?.cancel()
        }
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            onEvent?(.ready)
            receive()
        case .waiting(let error), .failed(let error):
            guard !finished else { return }
            finished = true
            if let fp = untrustedFingerprint {
                onEvent?(.untrusted(host: host, sha256: fp))
            } else {
                onEvent?(.failed("\(error)"))
            }
            connection?.cancel()
        case .cancelled:
            onEvent?(.closed)
        default:
            break
        }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.drainObjects()
            }
            if isComplete || error != nil {
                if !self.finished {
                    self.finished = true
                    self.onEvent?(.failed(error.map { "\($0)" } ?? "server closed the connection"))
                    self.connection?.cancel()
                }
                return
            }
            self.receive()
        }
    }

    /// Pulls every complete top-level JSON object out of the buffer.
    private func drainObjects() {
        let bytes = [UInt8](buffer)
        var depth = 0
        var inString = false
        var escaped = false
        var start: Int?
        var consumed = 0

        for (i, b) in bytes.enumerated() {
            if inString {
                if escaped { escaped = false }
                else if b == 0x5C { escaped = true }
                else if b == 0x22 { inString = false }
                continue
            }
            switch b {
            case 0x22:
                if depth > 0 { inString = true }
            case 0x7B:
                if depth == 0 { start = i }
                depth += 1
            case 0x7D:
                guard depth > 0 else { continue }
                depth -= 1
                if depth == 0, let s = start {
                    let slice = Data(bytes[s...i])
                    let raw = String(decoding: slice, as: UTF8.self)
                    if let obj = try? JSONSerialization.jsonObject(with: slice) as? [String: Any] {
                        onEvent?(.message(obj, raw: raw))
                    } else {
                        onEvent?(.message([:], raw: raw))
                    }
                    consumed = i + 1
                    start = nil
                }
            default:
                break
            }
        }
        if depth == 0 { consumed = bytes.count }   // drop whitespace/garbage between objects
        if consumed > 0 { buffer.removeFirst(consumed) }
        if buffer.count > 1_000_000 { buffer.removeAll() }
    }
}
