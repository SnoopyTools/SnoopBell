import Foundation
import AVFoundation
import CoreMedia
import AudioToolbox

/// Remuxes a decrypted .ts2 clip into an .mp4 (HEVC 'hvc1' + AAC) without
/// re-encoding, using AVAssetWriter in passthrough mode.
enum TS2Converter {

    static func convert(ts2 url: URL, pk: String, to output: URL) async throws {
        let data = try Data(contentsOf: url)
        let (_, packets) = try TS2Reader.read(data, pk: pk)

        let videoPackets = packets.filter { $0.kind == .keyFrame || $0.kind == .frame }
        let audioPackets = packets.filter { $0.kind == .audio }
        guard !videoPackets.isEmpty else { throw TS2Error.noVideo }

        // --- Video format from the first VPS/SPS/PPS ---
        var vps: Data?, sps: Data?, pps: Data?
        for p in videoPackets where p.kind == .keyFrame {
            for nal in HEVC.nalUnits(in: p.payload) {
                switch HEVC.type(nal) {
                case 32: vps = vps ?? nal
                case 33: sps = sps ?? nal
                case 34: pps = pps ?? nal
                default: break
                }
            }
            if vps != nil, sps != nil, pps != nil { break }
        }
        guard let vps, let sps, let pps else { throw TS2Error.noParameterSets }
        let videoFormat = try HEVC.formatDescription(vps: vps, sps: sps, pps: pps)

        var videoSamples: [CMSampleBuffer] = []
        for (i, p) in videoPackets.enumerated() {
            let next = i + 1 < videoPackets.count ? videoPackets[i + 1].timestampMs : p.timestampMs + 50
            var sample = Data()
            for nal in HEVC.nalUnits(in: p.payload) {
                let t = HEVC.type(nal)
                if (32...35).contains(t) { continue }   // parameter sets / AUD live in the format
                var len = UInt32(nal.count).bigEndian
                sample.append(Data(bytes: &len, count: 4))
                sample.append(nal)
            }
            guard !sample.isEmpty else { continue }
            let sb = try makeSample(sample, format: videoFormat,
                                    ptsMs: p.timestampMs, durationMs: max(1, next - p.timestampMs),
                                    isSync: p.kind == .keyFrame)
            videoSamples.append(sb)
        }

        // --- Audio (optional: a clip still converts if audio can't be set up) ---
        var audioFormat: CMAudioFormatDescription?
        var audioSamples: [CMSampleBuffer] = []
        if let first = audioPackets.first, let adts = ADTS(first.payload) {
            audioFormat = try? adts.formatDescription()
            if let audioFormat {
                for p in audioPackets {
                    guard let frame = ADTS(p.payload) else { continue }
                    if let sb = try? makeAudioSample(frame.rawFrame(p.payload), format: audioFormat,
                                                     ptsMs: p.timestampMs, sampleRate: adts.sampleRate) {
                        audioSamples.append(sb)
                    }
                }
            }
        }

        // --- Write ---
        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                            sourceFormatHint: videoFormat)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw TS2Error.writer("can't add video track") }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let audioFormat, !audioSamples.isEmpty {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil,
                                           sourceFormatHint: audioFormat)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            throw TS2Error.writer(writer.error?.localizedDescription ?? "couldn't start")
        }
        let startMs = min(videoPackets[0].timestampMs, audioInput == nil ? Int.max : (audioPackets.first?.timestampMs ?? Int.max))
        writer.startSession(atSourceTime: CMTime(value: CMTimeValue(startMs), timescale: 1000))

        await withTaskGroup(of: Void.self) { group in
            group.addTask { await feed(videoInput, samples: videoSamples, label: "video") }
            if let audioInput {
                group.addTask { await feed(audioInput, samples: audioSamples, label: "audio") }
            }
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw TS2Error.writer(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
    }

    private final class FeedState: @unchecked Sendable {
        var index = 0
        var finished = false
    }

    /// Appends samples whenever the input asks for more, then marks it finished.
    private static func feed(_ input: AVAssetWriterInput, samples: [CMSampleBuffer], label: String) async {
        let queue = DispatchQueue(label: "snoopbell.mux.\(label)")
        let state = FeedState()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !state.finished {
                    if state.index >= samples.count || !input.append(samples[state.index]) {
                        state.finished = true
                        input.markAsFinished()
                        cont.resume()
                        return
                    }
                    state.index += 1
                }
            }
        }
    }

    // MARK: Sample buffers

    private static func blockBuffer(_ data: Data) throws -> CMBlockBuffer {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block)
        guard status == noErr, let block else { throw TS2Error.sampleBuffer(status) }
        status = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: data.count)
        }
        guard status == noErr else { throw TS2Error.sampleBuffer(status) }
        return block
    }

    private static func makeSample(_ data: Data, format: CMFormatDescription,
                                   ptsMs: Int, durationMs: Int, isSync: Bool) throws -> CMSampleBuffer {
        let block = try blockBuffer(data)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: CMTimeValue(durationMs), timescale: 1000),
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsMs), timescale: 1000),
            decodeTimeStamp: CMTime(value: CMTimeValue(ptsMs), timescale: 1000))
        var size = data.count
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw TS2Error.sampleBuffer(status) }

        if !isSync,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private static func makeAudioSample(_ data: Data, format: CMAudioFormatDescription,
                                        ptsMs: Int, sampleRate: Int) throws -> CMSampleBuffer {
        let block = try blockBuffer(data)
        var packet = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                  mDataByteSize: UInt32(data.count))
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1,
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsMs), timescale: 1000),
            packetDescriptions: &packet, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw TS2Error.sampleBuffer(status) }
        return sample
    }
}

// MARK: - HEVC helpers

enum HEVC {
    /// Splits an Annex B byte stream on 00 00 01 / 00 00 00 01 start codes.
    static func nalUnits(in data: Data) -> [Data] {
        let b = [UInt8](data)
        var starts: [(code: Int, nal: Int)] = []
        var i = 0
        while i + 3 <= b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                let code = (i > 0 && b[i - 1] == 0) ? i - 1 : i
                starts.append((code, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        var out: [Data] = []
        for (k, s) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1].code : b.count
            if end > s.nal { out.append(Data(b[s.nal..<end])) }
        }
        return out
    }

    static func type(_ nal: Data) -> Int {
        guard let first = nal.first else { return -1 }
        return Int((first >> 1) & 0x3F)
    }

    static func formatDescription(vps: Data, sps: Data, pps: Data) throws -> CMVideoFormatDescription {
        var format: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { v in
            sps.withUnsafeBytes { s in
                pps.withUnsafeBytes { p in
                    let pointers: [UnsafePointer<UInt8>] = [
                        v.bindMemory(to: UInt8.self).baseAddress!,
                        s.bindMemory(to: UInt8.self).baseAddress!,
                        p.bindMemory(to: UInt8.self).baseAddress!,
                    ]
                    let sizes = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: 3,
                        parameterSetPointers: pointers, parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
                }
            }
        }
        guard status == noErr, let format else { throw TS2Error.formatDescription(status) }
        return format
    }
}

// MARK: - ADTS (AAC) helpers

struct ADTS {
    let objectType: Int      // 2 = AAC-LC
    let frequencyIndex: Int
    let channels: Int
    let headerLength: Int
    let frameLength: Int

    static let sampleRates = [96000, 88200, 64000, 48000, 44100, 32000,
                              24000, 22050, 16000, 12000, 11025, 8000, 7350]

    init?(_ data: Data) {
        let b = [UInt8](data.prefix(9))
        guard b.count >= 7, b[0] == 0xFF, (b[1] & 0xF0) == 0xF0 else { return nil }
        objectType = Int((b[2] >> 6) & 0x3) + 1
        frequencyIndex = Int((b[2] >> 2) & 0xF)
        channels = Int((b[2] & 0x1) << 2 | (b[3] >> 6))
        headerLength = (b[1] & 0x1) == 1 ? 7 : 9
        frameLength = Int(b[3] & 0x3) << 11 | Int(b[4]) << 3 | Int(b[5] >> 5)
        guard frequencyIndex < Self.sampleRates.count else { return nil }
    }

    var sampleRate: Int { Self.sampleRates[frequencyIndex] }

    func rawFrame(_ data: Data) -> Data {
        let end = min(data.count, max(headerLength, frameLength))
        return data.subdata(in: data.startIndex + headerLength ..< data.startIndex + end)
    }

    func formatDescription() throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
            mBytesPerFrame: 0, mChannelsPerFrame: UInt32(max(1, channels)),
            mBitsPerChannel: 0, mReserved: 0)
        // AudioSpecificConfig: 5 bits object type, 4 bits freq index, 4 bits channels.
        let asc = UInt16(objectType) << 11 | UInt16(frequencyIndex) << 7 | UInt16(max(1, channels)) << 3
        let cookie: [UInt8] = [UInt8(asc >> 8), UInt8(asc & 0xFF)]
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBufferPointer { c in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                magicCookieSize: c.count, magicCookie: c.baseAddress, extensions: nil,
                formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { throw TS2Error.formatDescription(status) }
        return format
    }
}
