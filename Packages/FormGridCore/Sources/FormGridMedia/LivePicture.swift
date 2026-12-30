import CoreGraphics
import FormGridCore
import VideoToolbox

extension DelayedPlayer {
    /// What this camera shows on the monitor right now, or nil while it has nothing to show.
    public func picture(camID: String) throws -> CGImage? {
        try channel(camID)?.picture(at: onScreenNs)
    }
}

extension CameraChannel {
    /// Decodes the frame that is on screen at `time`, from the keyframe before it.
    func picture(at time: Int64) throws -> CGImage? {
        guard nearestTime(to: time) != nil else { return nil }
        let frames = decodableFrames(in: time...time)
        guard let last = frames.last else { return nil }
        let description = try last.format.makeDescription()
        var session: VTDecompressionSession?
        var status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
                                                  imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { throw MediaError("No decoder", status: status) }
        defer { VTDecompressionSessionInvalidate(session) }
        // Without the asynchronous flag every call returns after its frame is done.
        nonisolated(unsafe) var pixels: CVImageBuffer?
        for frame in frames where frame.format == last.format {
            let sample = try frame.makeSampleBuffer(description: description)
            status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
                if let image { pixels = image }
            }
            guard status == noErr else { throw MediaError("Frame could not be decoded", status: status) }
        }
        guard let pixels else { throw MediaError("Frame could not be decoded") }
        var image: CGImage?
        status = VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        guard let image else { throw MediaError("Picture could not be made", status: status) }
        return image
    }
}
