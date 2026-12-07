// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import CoreMedia
import Foundation
import VideoToolbox

/// Set by the decode callback; a class so the escaping closure can write to it.
private final class DecodeResult: @unchecked Sendable {
    var decoded = false
}

/// Hardware H.264/HEVC decoding. Used from chiaki's video thread only.
final class VideoDecoder {
    private let hevc: Bool
    private let tenBit: Bool
    private let onFrame: (CVPixelBuffer) -> Void
    private var parameterSets: [UInt32: Data] = [:]
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var scratch: [UInt8] = []

    init(hevc: Bool, tenBit: Bool, onFrame: @escaping (CVPixelBuffer) -> Void) {
        self.hevc = hevc
        self.tenBit = tenBit
        self.onFrame = onFrame
    }

    deinit {
        invalidate()
    }

    private func invalidate() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        format = nil
    }

    /// Returning false makes chiaki ask the console for a fresh keyframe.
    func decode(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        var changed = false
        var hasPicture = false
        var position = 0
        var nal = BPNal()
        while bp_annexb_next(bytes, count, &position, &nal) {
            let kind = bp_nal_kind(&nal, hevc)
            if kind == BP_NAL_VPS || kind == BP_NAL_SPS || kind == BP_NAL_PPS {
                let data = Data(bytes: nal.data, count: Int(nal.size))
                if parameterSets[kind.rawValue] != data {
                    parameterSets[kind.rawValue] = data
                    changed = true
                }
            } else if kind == BP_NAL_OTHER {
                hasPicture = true
            }
        }

        if changed || session == nil {
            rebuild()
        }
        guard hasPicture else { return true }
        guard let session, let format else { return false }

        // Each NAL grows by at most one byte (3-byte start code to 4-byte length).
        let capacity = count + count / 3 + 16
        if scratch.count < capacity {
            scratch = [UInt8](repeating: 0, count: capacity)
        }
        let length = scratch.withUnsafeMutableBufferPointer {
            Int(bp_annexb_to_avcc(bytes, count, hevc, $0.baseAddress, $0.count))
        }
        guard length > 0 else { return false }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block
        else { return false }
        let copied = scratch.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return false }

        var sample: CMSampleBuffer?
        var sampleSize = length
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr,
            let sample
        else { return false }

        let result = DecodeResult()
        var info = VTDecodeInfoFlags()
        // No asynchronous flag: the handler runs before this call returns.
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: &info
        ) { [onFrame] status, _, image, _, _ in
            if status == noErr, let image {
                result.decoded = true
                onFrame(image)
            }
        }
        if status == kVTInvalidSessionErr {
            invalidate()
        }
        return status == noErr && result.decoded
    }

    private func rebuild() {
        let order = hevc ? [BP_NAL_VPS, BP_NAL_SPS, BP_NAL_PPS] : [BP_NAL_SPS, BP_NAL_PPS]
        let sets = order.compactMap { parameterSets[$0.rawValue] }
        guard sets.count == order.count else { return }
        invalidate()

        let pointers: [UnsafeMutablePointer<UInt8>] = sets.map { data in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
            data.copyBytes(to: pointer, count: data.count)
            return pointer
        }
        defer { pointers.forEach { $0.deallocate() } }
        let constPointers = pointers.map { UnsafePointer($0) }
        let sizes = sets.map { $0.count }

        var description: CMFormatDescription?
        let status: OSStatus
        if hevc {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                parameterSetPointers: constPointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
        } else {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                parameterSetPointers: constPointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else { return }

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                                     : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var created: VTDecompressionSession?
        guard VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &created) == noErr,
            let created
        else { return }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        session = created
    }
}
