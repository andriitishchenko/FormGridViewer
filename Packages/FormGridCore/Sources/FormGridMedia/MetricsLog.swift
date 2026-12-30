import FormGridCore
import Foundation

/// Appends one line per camera per second to a session file (FR-4). Use from one thread.
public final class MetricsLog {
    private struct Line: Encodable {
        var time: Date
        var cam_id: String
        var online: Bool
        var fps: Int
        var buffer_ms: Int
        var dropped: Int
        var capture_dropped: Int
        var jitter_ms: Double
        var clock_offset_ns: Int64?
        var clock_round_trip_ns: Int64?
        var thermal_state: Int
        var skew_ms: Double
        var queue_ms: Int
        var battery: Double?
        var is_charging: Bool?
        var target_height: Int?
        var target_fps: Int?
        var target_bitrate: Int?
        var limited_by: String?
        var diagnostics: [String: String]?
    }

    private let file: FileHandle
    private let encoder = JSONEncoder()

    public init(folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let url = folder.appending(path: "\(formatter.string(from: Date())).jsonl")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
    }

    public func write(_ cameras: [CameraChannel.Snapshot], skewNs: Int64) throws {
        for camera in cameras where camera.deviceName != nil {
            var line = try encoder.encode(Line(
                time: Date(), cam_id: camera.camID, online: camera.isOnline, fps: camera.fps,
                buffer_ms: camera.bufferMs, dropped: camera.dropped, capture_dropped: camera.status.captureDropped,
                jitter_ms: camera.jitterMs, clock_offset_ns: camera.clockOffsetNs,
                clock_round_trip_ns: camera.clockRoundTripNs, thermal_state: camera.status.thermalState,
                skew_ms: Double(skewNs) / 1_000_000,
                queue_ms: camera.queueMs, battery: camera.status.battery, is_charging: camera.status.isCharging,
                target_height: camera.target?.height, target_fps: camera.target?.fps,
                target_bitrate: camera.target?.bitrate, limited_by: camera.limit?.rawValue, diagnostics: camera.status.diagnostics))
            line.append(0x0A)
            try file.write(contentsOf: line)
        }
    }
}
