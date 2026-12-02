#if os(macOS)
import CoreImage
import CoreMedia
import Foundation
import VideoToolbox

/// Confined to the video task. Only immutable CGImages leave the decoder's
/// callbacks; no camera buffers or unsafe pointers cross the actor boundary.
final class ScrcpyDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private let context = CIContext()
    private let output: @Sendable (CGImage) -> Void

    init(output: @escaping @Sendable (CGImage) -> Void) {
        self.output = output
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    func configure(_ packet: Data) throws {
        let units = ScrcpyWire.nalUnits(packet)
        guard let sps = units.first(where: { $0.first.map { $0 & 0x1f == 7 } ?? false }),
              let pps = units.first(where: { $0.first.map { $0 & 0x1f == 8 } ?? false }) else {
            throw ADBError.protocolError("scrcpy H.264 parameter sets")
        }
        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                guard let spsAddress = spsBytes.baseAddress, let ppsAddress = ppsBytes.baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers = [spsAddress.assumingMemoryBound(to: UInt8.self), ppsAddress.assumingMemoryBound(to: UInt8.self)]
                let sizes = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { pointers in
                    sizes.withUnsafeBufferPointer { sizes in
                        guard let addresses = pointers.baseAddress, let lengths = sizes.baseAddress else {
                            return kCMFormatDescriptionError_InvalidParameter
                        }
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault, parameterSetCount: 2,
                            parameterSetPointers: addresses, parameterSetSizes: lengths,
                            nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                    }
                }
            }
        }
        try check(status)
        guard let format else { throw ADBError.protocolError("scrcpy H.264 format") }
        if let session { VTDecompressionSessionInvalidate(session) }
        self.session = nil
        self.format = format
        let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA]
        try check(VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session))
        if let session {
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
    }

    func decode(_ packet: Data, timestamp: UInt64) throws {
        guard let session, let format else { throw ADBError.protocolError("scrcpy frame before H.264 configuration") }
        var data = Data()
        for unit in ScrcpyWire.nalUnits(packet) {
            data.appendInteger(UInt32(unit.count))
            data.append(unit)
        }
        guard !data.isEmpty else { throw ADBError.protocolError("empty scrcpy H.264 frame") }
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: data.count, flags: 0, blockBufferOut: &block))
        guard let block else { throw ADBError.protocolError("scrcpy sample allocation") }
        try data.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { throw ADBError.protocolError("empty scrcpy sample") }
            try check(CMBlockBufferReplaceDataBytes(with: address, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count))
        }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(timestamp), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample))
        guard let sample else { throw ADBError.protocolError("scrcpy video sample") }
        let context = context, output = output
        try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, buffer, _, _ in
            guard status == noErr, let buffer else { return }
            let image = CIImage(cvPixelBuffer: buffer)
            if let frame = context.createCGImage(image, from: image.extent) { output(frame) }
        })
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw ADBError.protocolError("video decoder status \(status)") }
    }
}
#endif
