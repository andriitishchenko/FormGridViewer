import CoreMedia
import FormGridCore

public struct MediaError: Error, LocalizedError {
    public var message: String
    public var errorDescription: String? { message }

    init(_ message: String, status: OSStatus? = nil) {
        self.message = status.map { "\(message) (\($0))" } ?? message
    }
}

extension VideoFormat {
    init(description: CMFormatDescription) throws {
        let codec: Codec = description.mediaSubType == .hevc ? .hevc : .h264
        func parameterSet(_ index: Int, count: inout Int) throws -> Data {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let get = codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
            let status = get(description, index, &pointer, &size, &count, nil)
            guard status == noErr, let pointer else { throw MediaError("No codec parameters", status: status) }
            return Data(bytes: pointer, count: size)
        }
        var count = 0
        var sets = [try parameterSet(0, count: &count)]
        for index in 1..<max(count, 1) { sets.append(try parameterSet(index, count: &count)) }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        self.init(codec: codec, width: Int(size.width), height: Int(size.height), parameterSets: sets)
    }

    func makeDescription() throws -> CMFormatDescription {
        guard !parameterSets.isEmpty, parameterSets.allSatisfy({ !$0.isEmpty }) else {
            throw MediaError("Codec parameters are empty")
        }
        // The buffers are copied so that the pointers stay valid together during the call.
        let copies = parameterSets.map { set in
            let copy = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: copy, count: set.count)
            return copy
        }
        defer { copies.forEach { $0.deallocate() } }
        let pointers = copies.map { UnsafePointer($0) }
        let sizes = parameterSets.map(\.count)
        var description: CMFormatDescription?
        let status = switch codec {
        case .hevc:
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
        case .h264:
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else { throw MediaError("Invalid codec parameters", status: status) }
        return description
    }
}

extension EncodedFrame {
    func makeSampleBuffer(description: CMFormatDescription, display: Bool = true) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw MediaError("No memory for a frame", status: status) }
        status = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: data.count)
        }
        guard status == noErr else { throw MediaError("Frame could not be copied", status: status) }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(ns: hubNs),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw MediaError("Frame could not be created", status: status) }
        sample.sampleAttachments[0][.notSync] = !isKeyframe
        sample.sampleAttachments[0][.doNotDisplay] = !display
        return sample
    }
}
