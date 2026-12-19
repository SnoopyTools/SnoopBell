import Foundation
import AVFoundation
import CoreMedia
import UIKit

/// Turns Annex B video frames (HEVC or H.264, detected automatically) into
/// CMSampleBuffers and shows them on an AVSampleBufferDisplayLayer, which
/// does the hardware decode.
final class LiveVideoRenderer {
    enum Codec: String { case hevc = "HEVC", h264 = "H.264" }

    let layer = AVSampleBufferDisplayLayer()

    private(set) var codec: Codec?
    private(set) var framesEnqueued = 0
    private(set) var framesSkipped = 0
    private(set) var lastError: String?

    private(set) var format: CMVideoFormatDescription?

    /// Video size from the current parameter sets (zero until known).
    var dimensions: CMVideoDimensions {
        format.map { CMVideoFormatDescriptionGetDimensions($0) } ?? CMVideoDimensions(width: 0, height: 0)
    }

    /// A frame ready for display/recording: length-prefixed NALs + format.
    struct Prepared {
        let body: Data
        let isKeyFrame: Bool
        let format: CMVideoFormatDescription
    }
    private(set) var lastPrepared: Prepared?
    private var vps: Data?, sps: Data?, pps: Data?

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    /// Call from one serial queue. Returns true if the frame was displayed.
    @discardableResult
    func handle(frame annexB: Data) -> Bool {
        let nals = HEVC.nalUnits(in: annexB)
        guard !nals.isEmpty else { framesSkipped += 1; return false }

        if codec == nil { codec = Self.detect(nals) }
        guard let codec else { framesSkipped += 1; return false }

        var changed = false
        var isKey = false
        var body = Data()
        for nal in nals {
            guard let h = nal.first else { continue }
            switch codec {
            case .hevc:
                switch Int((h >> 1) & 0x3F) {
                case 32: if vps != nal { vps = nal; changed = true }; continue
                case 33: if sps != nal { sps = nal; changed = true }; continue
                case 34: if pps != nal { pps = nal; changed = true }; continue
                case 35: continue   // access unit delimiter
                case 16...21: isKey = true
                default: break
                }
            case .h264:
                switch Int(h & 0x1F) {
                case 7: if sps != nal { sps = nal; changed = true }; continue
                case 8: if pps != nal { pps = nal; changed = true }; continue
                case 9: continue
                case 5: isKey = true
                default: break
                }
            }
            var len = UInt32(nal.count).bigEndian
            body.append(Data(bytes: &len, count: 4))
            body.append(nal)
        }

        if changed || format == nil {
            do {
                format = try makeFormat()
            } catch {
                lastError = error.localizedDescription
            }
        }
        guard let format, !body.isEmpty else { framesSkipped += 1; lastPrepared = nil; return false }
        lastPrepared = Prepared(body: body, isKeyFrame: isKey, format: format)

        do {
            let sample = try makeSample(body, format: format)
            DispatchQueue.main.async { [layer] in
                if layer.status == .failed { layer.flush() }
                layer.enqueue(sample)
            }
            framesEnqueued += 1
            return true
        } catch {
            lastError = error.localizedDescription
            framesSkipped += 1
            return false
        }
    }

    func reset() {
        format = nil; vps = nil; sps = nil; pps = nil; codec = nil
        framesEnqueued = 0; framesSkipped = 0; lastError = nil
        DispatchQueue.main.async { [layer] in layer.flushAndRemoveImage() }
    }

    var layerError: String? {
        layer.status == .failed ? (layer.error?.localizedDescription ?? "display layer failed") : nil
    }

    // MARK: Helpers

    private static func detect(_ nals: [Data]) -> Codec? {
        for nal in nals {
            guard let h = nal.first, h & 0x80 == 0 else { continue }
            if (32...34).contains(Int((h >> 1) & 0x3F)) { return .hevc }
            if Int(h & 0x1F) == 7 { return .h264 }
        }
        return nil
    }

    private func makeFormat() throws -> CMVideoFormatDescription? {
        switch codec {
        case .hevc:
            guard let vps, let sps, let pps else { return nil }
            return try HEVC.formatDescription(vps: vps, sps: sps, pps: pps)
        case .h264:
            guard let sps, let pps else { return nil }
            var format: CMVideoFormatDescription?
            let status: OSStatus = sps.withUnsafeBytes { s in
                pps.withUnsafeBytes { p in
                    let pointers: [UnsafePointer<UInt8>] = [
                        s.bindMemory(to: UInt8.self).baseAddress!,
                        p.bindMemory(to: UInt8.self).baseAddress!,
                    ]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: 2,
                        parameterSetPointers: pointers, parameterSetSizes: [sps.count, pps.count],
                        nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                }
            }
            guard status == noErr else { throw TS2Error.formatDescription(status) }
            return format
        case nil:
            return nil
        }
    }

    private func makeSample(_ data: Data, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw TS2Error.sampleBuffer(status) }
        status = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: data.count)
        }
        guard status == noErr else { throw TS2Error.sampleBuffer(status) }

        var size = data.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw TS2Error.sampleBuffer(status) }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
