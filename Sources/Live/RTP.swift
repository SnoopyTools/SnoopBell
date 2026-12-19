import Foundation
import CommonCrypto

/// One RTP packet from the vendor's UDP relay.
///
/// Header is standard RTPv2 (12 bytes, big-endian seq/timestamp), except the
/// SSRC field carries the *plaintext payload length* as a little-endian
/// UInt32. The payload is AES-CBC encrypted with key = IV = session `pk`
/// (the same scheme as .ts2 clips), padded to 16 bytes.
///
/// Payload types seen in the vendor app: 96 / 100 video, 97 audio,
/// 95 JSON (motion-detection boxes), others unknown.
struct RTPPacket {
    let payloadType: Int
    let marker: Bool
    let sequence: UInt16
    let timestamp: UInt32
    let flags: Int          // low 2 bits of byte 0
    let payload: Data
}

enum RTP {
    static func parse(_ data: Data, key: [UInt8]) -> RTPPacket? {
        let b = [UInt8](data)
        guard b.count >= 12, (0x80...0x83).contains(b[0]) else { return nil }
        let pt = Int(b[1] & 0x7F)
        let marker = (b[1] & 0x80) != 0
        let seq = UInt16(b[2]) << 8 | UInt16(b[3])
        let ts = UInt32(b[4]) << 24 | UInt32(b[5]) << 16 | UInt32(b[6]) << 8 | UInt32(b[7])
        let plainLength = Int(b[8]) | Int(b[9]) << 8 | Int(b[10]) << 16 | Int(b[11]) << 24
        let body = Array(b[12...])

        let payload: Data
        if [16, 24, 32].contains(key.count), body.count >= 16 {
            let usable = body.count / 16 * 16
            var out = [UInt8](repeating: 0, count: usable)
            var moved = 0
            let iv = Array(key.prefix(16))
            let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                                 key, key.count, iv, body, usable, &out, usable, &moved)
            guard status == kCCSuccess else { return nil }
            let length = (plainLength > 0 && plainLength <= moved) ? plainLength : moved
            payload = Data(out.prefix(length))
        } else {
            payload = Data(body)
        }
        return RTPPacket(payloadType: pt, marker: marker, sequence: seq, timestamp: ts,
                         flags: Int(b[0] & 0x3), payload: payload)
    }
}

/// Groups video RTP packets into whole frames: all packets of a frame share a
/// timestamp, are ordered by sequence number, and the last one has the
/// marker bit set. A frame is emitted only if no packet is missing.
final class RTPFrameAssembler {
    private struct Pending {
        var packets: [UInt16: Data] = [:]
        var markerSeq: UInt16?
        var age = 0
    }

    private var pending: [UInt32: Pending] = [:]
    private(set) var completed = 0
    private(set) var dropped = 0

    /// Returns a complete frame (payloads in sequence order) when one finishes.
    func add(_ p: RTPPacket) -> [Data]? {
        var entry = pending[p.timestamp] ?? Pending()
        entry.packets[p.sequence] = p.payload
        if p.marker { entry.markerSeq = p.sequence }
        pending[p.timestamp] = entry

        // Age out frames that never completed.
        for key in pending.keys where key != p.timestamp {
            pending[key]?.age += 1
            if let e = pending[key], e.age > 40 {
                pending[key] = nil
                dropped += 1
            }
        }

        guard let last = entry.markerSeq else { return nil }
        // Find the first packet: walk back from the marker while seqs exist.
        var first = last
        while entry.packets[first &- 1] != nil, last &- (first &- 1) < 4096 { first = first &- 1 }
        let count = Int(last &- first) + 1
        guard count == entry.packets.count else {
            // Something before `first` is still missing (or extra junk); wait.
            return nil
        }
        var frame: [Data] = []
        var s = first
        for _ in 0..<count {
            frame.append(entry.packets[s]!)
            s = s &+ 1
        }
        pending[p.timestamp] = nil
        completed += 1
        return frame
    }
}

/// RTP payload → Annex B depacketizers.
enum RTPDepacketizer {
    private static let startCode: [UInt8] = [0, 0, 0, 1]

    /// RFC 7798 (HEVC): single NAL, aggregation packet (type 48),
    /// fragmentation unit (type 49). Assumes no DONL fields.
    static func hevc(_ payloads: [Data]) -> Data {
        var out = Data()
        for payload in payloads {
            let b = [UInt8](payload)
            guard b.count >= 3 else { continue }
            let type = Int((b[0] >> 1) & 0x3F)
            switch type {
            case 48:
                var i = 2
                while i + 2 <= b.count {
                    let size = Int(b[i]) << 8 | Int(b[i + 1])
                    i += 2
                    guard size > 0, i + size <= b.count else { break }
                    out.append(contentsOf: startCode)
                    out.append(contentsOf: b[i..<(i + size)])
                    i += size
                }
            case 49:
                let fu = b[2]
                if fu & 0x80 != 0 {     // start of a fragmented NAL: rebuild its header
                    let nalType = fu & 0x3F
                    out.append(contentsOf: startCode)
                    out.append((b[0] & 0x81) | (nalType << 1))
                    out.append(b[1])
                }
                out.append(contentsOf: b[3...])
            default:
                out.append(contentsOf: startCode)
                out.append(contentsOf: b)
            }
        }
        return out
    }

    /// RFC 6184 (H.264): single NAL, STAP-A (24), FU-A (28).
    static func h264(_ payloads: [Data]) -> Data {
        var out = Data()
        for payload in payloads {
            let b = [UInt8](payload)
            guard b.count >= 2 else { continue }
            let type = Int(b[0] & 0x1F)
            switch type {
            case 24:
                var i = 1
                while i + 2 <= b.count {
                    let size = Int(b[i]) << 8 | Int(b[i + 1])
                    i += 2
                    guard size > 0, i + size <= b.count else { break }
                    out.append(contentsOf: startCode)
                    out.append(contentsOf: b[i..<(i + size)])
                    i += size
                }
            case 28:
                let fu = b[1]
                if fu & 0x80 != 0 {
                    out.append(contentsOf: startCode)
                    out.append((b[0] & 0xE0) | (fu & 0x1F))
                }
                out.append(contentsOf: b[2...])
            default:
                out.append(contentsOf: startCode)
                out.append(contentsOf: b)
            }
        }
        return out
    }

    /// Payloads that already carry Annex B start codes are passed through.
    static func annexB(_ payloads: [Data], payloadType: Int) -> Data {
        if let first = payloads.first, first.starts(with: [0, 0, 0, 1]) || first.starts(with: [0, 0, 1]) {
            return payloads.reduce(into: Data()) { $0.append($1) }
        }
        return payloadType == 96 ? h264(payloads) : hevc(payloads)
    }
}
