import Foundation
import CommonCrypto

/// Reader for the EKEN/AIWIT cloud ".ts2" clip container.
///
/// Layout (all little-endian), repeated until end of file:
///
///     off  size  field
///     0    2     magic D1 1D
///     2    1     packet type: 5 = video key frame, 1 = video frame, 2 = audio
///     3    1     header length (0x1C = 28)
///     4    4     timestamp, milliseconds from clip start
///     8    4     payload length (before padding)
///     12   2     CD AB
///     14   2     width          (e.g. 1920)
///     16   2     height         (e.g. 1080)
///     18   1     frame rate     (e.g. 20)
///     19   1     video codec?   (2 = HEVC observed)
///     20   2     audio sample rate (e.g. 16000)
///     22   6     unknown (01 01 00 00 00 00)
///     28   n     payload, padded up to a multiple of 16
///
/// Each payload is encrypted on its own with AES-CBC, key = the recording's
/// `pk` string (UTF-8), IV = the same 16 bytes. After decryption and trimming
/// to the payload length, video packets are one HEVC access unit in Annex B
/// form (start codes; key frames carry VPS/SPS/PPS) and audio packets are one
/// ADTS AAC frame.
struct TS2Packet {
    enum Kind { case keyFrame, frame, audio, other }

    let kind: Kind
    let timestampMs: Int
    let payload: Data
}

struct TS2Info {
    var width = 0
    var height = 0
    var fps = 0
    var audioSampleRate = 0
}

enum TS2Error: LocalizedError {
    case badMagic(offset: Int)
    case truncated(offset: Int)
    case badKey
    case decryptFailed(status: Int32, offset: Int)
    case noVideo
    case noParameterSets
    case formatDescription(OSStatus)
    case sampleBuffer(OSStatus)
    case writer(String)

    var errorDescription: String? {
        switch self {
        case .badMagic(let o): return "Not a .ts2 packet at byte \(o)."
        case .truncated(let o): return "Clip is truncated at byte \(o)."
        case .badKey: return "This clip has no usable key (pk)."
        case let .decryptFailed(s, o): return "Decryption failed (\(s)) at byte \(o)."
        case .noVideo: return "Clip contains no video."
        case .noParameterSets: return "Couldn't find the HEVC VPS/SPS/PPS in the clip."
        case .formatDescription(let s): return "Couldn't describe the video/audio format (\(s))."
        case .sampleBuffer(let s): return "Couldn't build a media sample (\(s))."
        case .writer(let m): return "MP4 writer: \(m)"
        }
    }
}

enum TS2Reader {
    static let headerMagic: [UInt8] = [0xD1, 0x1D]

    static func read(_ data: Data, pk: String) throws -> (info: TS2Info, packets: [TS2Packet]) {
        let key = Array(pk.utf8)
        guard [kCCKeySizeAES128, kCCKeySizeAES192, kCCKeySizeAES256].contains(key.count) else {
            throw TS2Error.badKey
        }
        let iv = Array(key.prefix(kCCBlockSizeAES128))

        let bytes = [UInt8](data)
        var info = TS2Info()
        var packets: [TS2Packet] = []
        var pos = 0

        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int {
            Int(bytes[o]) | Int(bytes[o + 1]) << 8 | Int(bytes[o + 2]) << 16 | Int(bytes[o + 3]) << 24
        }

        while pos < bytes.count {
            guard pos + 28 <= bytes.count else { throw TS2Error.truncated(offset: pos) }
            guard bytes[pos] == 0xD1, bytes[pos + 1] == 0x1D else { throw TS2Error.badMagic(offset: pos) }

            let type = bytes[pos + 2]
            let headerLength = max(28, Int(bytes[pos + 3]))
            let timestamp = u32(pos + 4)
            let length = u32(pos + 8)
            let padded = (length + 15) / 16 * 16

            if packets.isEmpty {
                info.width = u16(pos + 14)
                info.height = u16(pos + 16)
                info.fps = Int(bytes[pos + 18])
                info.audioSampleRate = u16(pos + 20)
            }

            let start = pos + headerLength
            guard start + padded <= bytes.count else { throw TS2Error.truncated(offset: pos) }

            var plain = [UInt8](repeating: 0, count: padded)
            var moved = 0
            let status = bytes.withUnsafeBufferPointer { src in
                CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                        key, key.count, iv,
                        src.baseAddress! + start, padded,
                        &plain, padded, &moved)
            }
            guard status == kCCSuccess else {
                throw TS2Error.decryptFailed(status: status, offset: pos)
            }

            let kind: TS2Packet.Kind
            switch type {
            case 5: kind = .keyFrame
            case 1: kind = .frame
            case 2: kind = .audio
            default: kind = .other
            }
            packets.append(TS2Packet(kind: kind, timestampMs: timestamp,
                                     payload: Data(plain.prefix(min(length, moved)))))
            pos = start + padded
        }
        return (info, packets)
    }
}
