import Foundation

/// A saved shot on disk.
public struct ShotFolder: Hashable, Identifiable, Sendable {
    public let url: URL
    public var id: URL { url }
    public var name: String { url.lastPathComponent }

    public init(url: URL) { self.url = url }

    private var manifestURL: URL { url.appending(path: "shot.json") }
    private var framesURL: URL { url.appending(path: "frames.jsonl") }
    private var overlaysURL: URL { url.appending(path: "overlays.json") }

    /// Complete shots, newest first. A half-written shot has a hidden folder and is skipped.
    public static func list(in root: URL) throws -> [ShotFolder] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default
            .contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .map(ShotFolder.init)
            .filter { FileManager.default.fileExists(atPath: $0.manifestURL.path) }
            .sorted { $0.name > $1.name }
    }

    public func manifest() throws -> ShotManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ShotManifest.self, from: Data(contentsOf: manifestURL))
    }

    public func write(manifest: ShotManifest, records: [FrameRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines = Data()
        for record in records {
            lines.append(try encoder.encode(record))
            lines.append(0x0A)
        }
        try lines.write(to: framesURL)
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL)
    }

    public func tracks(manifest: ShotManifest) throws -> [CameraTrack] {
        let decoder = JSONDecoder()
        let records = try Data(contentsOf: framesURL).split(separator: 0x0A)
            .map { try decoder.decode(FrameRecord.self, from: $0) }
        let byCamera = Dictionary(grouping: records, by: \.camID)
        return manifest.cameras.compactMap { camera in
            CameraTrack(camID: camera.camID,
                        timesNs: (byCamera[camera.camID] ?? []).map { $0.ptsNs - manifest.triggerNs })
        }
    }

    public func overlays() throws -> OverlayDocument {
        guard FileManager.default.fileExists(atPath: overlaysURL.path) else { return OverlayDocument() }
        return try JSONDecoder().decode(OverlayDocument.self, from: Data(contentsOf: overlaysURL))
    }

    public func save(overlays: OverlayDocument) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(overlays).write(to: overlaysURL, options: .atomic)
    }
}
