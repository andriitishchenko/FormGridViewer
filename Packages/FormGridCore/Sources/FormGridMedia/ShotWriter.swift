#if os(macOS)
import AVFoundation
import FormGridCore

/// Saves a moment from every camera's buffer as a shot folder.
public struct ShotWriter: Sendable {
    public var root: URL
    public var preSeconds: Double
    public var postSeconds: Double

    public init(root: URL, preSeconds: Double = 4, postSeconds: Double = 2) {
        self.root = root
        self.preSeconds = preSeconds
        self.postSeconds = postSeconds
    }

    /// Waits for the end of the window if it is still in the future, then writes the shot.
    /// `names` are the operator's names of the cameras, by their places.
    public func save(channels: [CameraChannel], triggerNs: Int64, names: [String: String] = [:]) async throws -> ShotFolder {
        let start = triggerNs - Int64(preSeconds * 1_000_000_000)
        let end = triggerNs + Int64(postSeconds * 1_000_000_000)
        let wait = end - HostClock.nowNs
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait)) }
        // The last frames are still on their way, on a slow network for seconds. A stalled camera must not hold the shot.
        let deadline = HostClock.nowNs + 10_000_000_000
        var waiting = channels.map { (channel: $0, newest: Int64.min, movedNs: HostClock.nowNs) }
        while HostClock.nowNs < deadline {
            waiting = waiting.compactMap { item in
                guard let newest = item.channel.newestNs(ifBefore: end) else { return nil }
                if newest != item.newest { return (item.channel, newest, HostClock.nowNs) }
                return HostClock.nowNs - item.movedNs < 2_000_000_000 ? item : nil
            }
            if waiting.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        // All cameras at once, before any file is written: meanwhile the buffer moves on, and another phone may
        // take the place of one that left.
        let sources = channels.map { ($0.snapshot(), $0.decodableFrames(in: start...end)) }
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let size = sources.reduce(0) { $0 + $1.1.reduce(0) { $0 + $1.data.count } }
        if let free = Self.freeBytes(at: root), free < Int64(size) + Self.reserveBytes {
            throw MediaError("The disk is full. Free some space and try again")
        }
        // A hidden folder becomes a visible shot only when it is complete.
        let draft = ShotFolder(url: root.appending(path: ".draft-\(UUID().uuidString)"))
        try files.createDirectory(at: draft.url, withIntermediateDirectories: false)
        do {
            var cameras: [ShotManifest.Camera] = []
            var records: [FrameRecord] = []
            var failure: Error?
            for (info, buffered) in sources {
                var frames = Self.longestPart(of: buffered)
                Self.dropLeadBeforeGap(&frames, start: start)
                guard let first = frames.first, let last = frames.last, last.hubNs >= start else { continue }
                let file = "\(info.camID).mov"
                do {
                    try await Self.writeMovie(frames, to: draft.url.appending(path: file))
                } catch {
                    // One camera with a broken stream must not cost the take of the others.
                    try? files.removeItem(at: draft.url.appending(path: file))
                    failure = error
                    continue
                }
                cameras.append(.init(
                    camID: info.camID, name: names[info.camID], deviceName: info.deviceName ?? "", file: file,
                    width: first.format.width, height: first.format.height, firstFrameNs: first.hubNs,
                    clockOffsetNs: info.clockOffsetNs, clockRoundTripNs: info.clockRoundTripNs))
                records += frames.map { FrameRecord(camID: info.camID, frame: $0) }
            }
            guard !cameras.isEmpty else { throw failure ?? MediaError("The buffer has no frames for this moment") }
            let date = Date()
            try draft.write(manifest: ShotManifest(createdAt: date, triggerNs: triggerNs, preSeconds: preSeconds,
                                                   postSeconds: postSeconds, cameras: cameras), records: records)
            return try publish(draft, date: date)
        } catch {
            try? files.removeItem(at: draft.url)
            throw error
        }
    }

    /// Left alone, because a Mac without any free space hardly works.
    private static let reserveBytes: Int64 = 300_000_000

    /// What the system can make available, including files it may remove by itself.
    public static func freeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Zero on disks that do not know the first number.
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// One file holds one picture size. If a phone was turned during the take, the longer part is kept.
    static func longestPart(of frames: [EncodedFrame]) -> [EncodedFrame] {
        guard !frames.isEmpty else { return [] }
        var starts = [0]
        for index in frames.indices.dropFirst() where !frames[index].format.hasSamePicture(as: frames[index - 1].format) {
            starts.append(index)
        }
        guard starts.count > 1 else { return frames }
        var longest = 0..<0, length = Int64.min
        for (number, start) in starts.enumerated() {
            let end = number + 1 < starts.count ? starts[number + 1] : frames.count
            let duration = frames[end - 1].hubNs - frames[start].hubNs
            if duration > length { (longest, length) = (start..<end, duration) }
        }
        return Array(frames[longest])
    }

    /// A camera that was away when the window began would otherwise bring along a piece from before it left.
    static func dropLeadBeforeGap(_ frames: inout [EncodedFrame], start: Int64) {
        guard let next = frames.firstIndex(where: { $0.hubNs > start }), next > 0, frames[next].isKeyframe,
              frames[next].hubNs - frames[next - 1].hubNs > 1_000_000_000 else { return }
        frames.removeFirst(next)
    }

    /// Never replaces an existing shot: a taken name gets a number.
    private func publish(_ draft: ShotFolder, date: Date) throws -> ShotFolder {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let base = formatter.string(from: date)
        for attempt in 1...100 {
            let url = root.appending(path: attempt == 1 ? base : "\(base)_\(attempt)")
            do {
                // Moving fails when the name is taken, also when another shot took it a moment ago.
                try FileManager.default.moveItem(at: draft.url, to: url)
                return ShotFolder(url: url)
            } catch where FileManager.default.fileExists(atPath: url.path) {
                continue
            }
        }
        throw MediaError("Could not name the take")
    }

    /// Stores compressed frames as they are, without encoding again.
    static func writeMovie(_ frames: [EncodedFrame], to url: URL) async throws {
        var format = frames[0].format
        var description = try format.makeDescription()
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: description)
        input.mediaTimeScale = 1_000_000
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MediaError("File could not be created") }
        writer.startSession(atSourceTime: CMTime(ns: frames[0].hubNs))
        for frame in frames {
            // An encoder that was set up anew describes the same picture in other words.
            if frame.format != format {
                format = frame.format
                description = try format.makeDescription()
            }
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? MediaError("Writing was interrupted") }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard input.append(try frame.makeSampleBuffer(description: description)) else {
                throw writer.error ?? MediaError("Frame could not be written")
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(ns: frames[frames.count - 1].hubNs + 16_000_000))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MediaError("File was not finished") }
    }
}
#endif
