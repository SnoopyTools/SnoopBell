import Foundation
import AVFoundation
import CoreMedia

/// Writes live frames (already length-prefixed HEVC/H.264) to an .mp4 without
/// re-encoding. Starts at the next key frame; timestamps come from RTP (ms).
/// Call everything from the video pipeline's queue.
final class LiveRecorder {
    let url: URL
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstMs: Int64?
    private var lastMs: Int64 = -1
    private(set) var frames = 0
    private(set) var error: String?

    init(url: URL) { self.url = url }

    var started: Bool { writer != nil }

    func append(_ frame: LiveVideoRenderer.Prepared, timestampMs: Int64) {
        if writer == nil {
            guard frame.isKeyFrame else { return }      // wait for a clean start
            do {
                try? FileManager.default.removeItem(at: url)
                let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
                let i = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                           sourceFormatHint: frame.format)
                i.expectsMediaDataInRealTime = true
                guard w.canAdd(i) else { error = "can't add video track"; return }
                w.add(i)
                guard w.startWriting() else { error = w.error?.localizedDescription; return }
                w.startSession(atSourceTime: .zero)
                writer = w
                input = i
                firstMs = timestampMs
            } catch {
                self.error = error.localizedDescription
                return
            }
        }
        guard let input, let firstMs, input.isReadyForMoreMediaData else { return }
        var pts = timestampMs - firstMs
        if pts <= lastMs { pts = lastMs + 1 }        // keep strictly increasing
        lastMs = pts
        guard let sample = Self.sample(frame, ptsMs: pts) else { return }
        if input.append(sample) { frames += 1 }
    }

    func finish(_ done: @escaping (URL?, String?) -> Void) {
        guard let writer, let input else {
            done(nil, error ?? "No key frame arrived, so nothing was recorded.")
            return
        }
        input.markAsFinished()
        writer.finishWriting { [url] in
            if writer.status == .completed {
                done(url, nil)
            } else {
                done(nil, writer.error?.localizedDescription ?? "writer status \(writer.status.rawValue)")
            }
        }
    }

    private static func sample(_ frame: LiveVideoRenderer.Prepared, ptsMs: Int64) -> CMSampleBuffer? {
        let data = frame.body
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: ptsMs, timescale: 1000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: frame.format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if !frame.isKeyFrame,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
