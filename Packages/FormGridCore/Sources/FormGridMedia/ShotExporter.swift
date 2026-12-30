@preconcurrency import AVFoundation
import CoreImage
import FormGridCore
import ImageIO
import UniformTypeIdentifiers

/// Exports pictures and video with the overlay drawn in. The shot itself is never changed.
public enum ShotExporter {
    public static func frame(of movie: URL, atNs time: Int64) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(ns: time)).image
    }

    public static func exportStill(movie: URL, atNs time: Int64, overlay: CameraOverlay, to url: URL) async throws {
        let picture = try await frame(of: movie, atNs: time)
        let image = try OverlayRenderer.image(
            overlay, size: CGSize(width: picture.width, height: picture.height), background: picture)
        guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw MediaError("File could not be created")
        }
        CGImageDestinationAddImage(file, image, nil)
        guard CGImageDestinationFinalize(file) else { throw MediaError("Image could not be saved") }
    }

    /// `url` must not exist yet.
    public static func exportVideo(movie: URL, overlay: CameraOverlay, to url: URL) async throws {
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MediaError("No video track") }
        let layer = CIImage(cgImage: try OverlayRenderer.image(overlay, size: try await track.load(.naturalSize)))
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            request.finish(with: layer.composited(over: request.sourceImage), context: nil)
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw MediaError("Export is unavailable")
        }
        session.videoComposition = composition
        session.outputURL = url
        session.outputFileType = .mov
        await session.export()
        guard session.status == .completed else { throw session.error ?? MediaError("Export was interrupted") }
    }
}
