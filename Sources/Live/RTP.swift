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

    /// Returns a complete frame (payloads concatenated) when one finishes.
    func add(_ p: RTPPacket) -> Data? {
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
        var frame = Data()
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
