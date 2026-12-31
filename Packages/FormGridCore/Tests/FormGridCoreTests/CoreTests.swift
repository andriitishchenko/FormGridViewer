import Foundation
import Testing
@testable import FormGridCore

private let format = VideoFormat(codec: .hevc, width: 1920, height: 1080, parameterSets: [Data([1]), Data([2]), Data([3])])
private let second: Int64 = 1_000_000_000

private func frame(_ index: Int, fps: Int64 = 10, gop: Int = 5, at time: Int64? = nil) -> EncodedFrame {
    let time = time ?? Int64(index) * second / fps
    return EncodedFrame(index: UInt64(index), hubNs: time, cameraPtsNs: time, arrivalNs: time,
                        isKeyframe: index % gop == 0, format: format, data: Data([0]))
}

private func ring(seconds: Int64, frames count: Int) -> FrameRing {
    var ring = FrameRing(durationNs: seconds * second)
    for index in 0..<count { ring.append(frame(index)) }
    return ring
}

@Suite struct WireTests {
    @Test(arguments: [
        WireMessage.hello(Hello(deviceID: "id", name: "Cámara")),
        .format(format),
        .frame(WireFrame(index: .max, ptsNs: -5, isKeyframe: true, data: Data([9, 8]))),
        .ping(hubSentNs: 1),
        .pong(hubSentNs: 1, cameraReceivedNs: 2, cameraSentNs: 3),
        .status(CameraStatus(captureFPS: 60, captureDropped: 2, isLocked: true, thermalState: 1)),
        .command(.setLocked(true)),
        .command(.setStream(StreamTarget(height: 1080, fps: 30, bitrate: 5_000_000, picture: .sharp))),
        .command(.reload),
        .command(.setZoom(1.5)),
        .status(CameraStatus(captureFPS: 60, zoom: CameraZoom(factor: 2, min: 1, max: 5))),
        .status(CameraStatus(captureFPS: 60, diagnostics: ["capture": "background"])),
        .command(.reject(reason: "full")),
        .trigger
    ])
    func roundTrip(message: WireMessage) throws {
        let data = try message.encoded()
        let header = try WireMessage.parseHeader(data.prefix(5))
        #expect(header.bodyLength == data.count - 5)
        // A slice keeps its parent's indices; parsing must not assume it starts at zero.
        #expect(try WireMessage(type: header.type, body: data.dropFirst(5)) == message)
    }

    /// The installed iPhone app sends a status without diagnostics.
    @Test func readsStatusOfOlderApps() throws {
        let body = Data(#"{"captureFPS":60,"captureDropped":0,"isLocked":true,"thermalState":1}"#.utf8)
        #expect(try WireMessage(type: 6, body: body) == .status(CameraStatus(captureFPS: 60, isLocked: true, thermalState: 1)))
    }

    @Test func zoomStaysInTheCamerasRange() {
        let zoom = CameraZoom(factor: 1, min: 0.5, max: 120)
        #expect(zoom.range == 0.5...CameraZoom.highest)
        #expect(zoom.nearest(to: 0.1) == 0.5)
        #expect(zoom.nearest(to: 3) == 3)
        #expect(zoom.nearest(to: 50) == CameraZoom.highest)
        // Nothing to choose, or nonsense.
        #expect(CameraZoom(factor: 1, min: 1, max: 1).range == nil)
        #expect(CameraZoom(factor: 1, min: 3, max: 2).range == nil)
        #expect(CameraZoom(factor: 1, min: 0, max: 2).range == nil)
        #expect(CameraZoom(factor: 1, min: 1, max: 1).nearest(to: 4) == 1)
    }

    @Test func readsWholeMessage() throws {
        let data = try WireMessage.ping(hubSentNs: 7).encoded()
        #expect(try WireMessage(whole: data) == .ping(hubSentNs: 7))
        #expect(throws: WireError.self) { try WireMessage(whole: data.dropLast()) }
        #expect(throws: WireError.self) { try WireMessage(whole: data + [0]) }
        #expect(throws: WireError.self) { try WireMessage(whole: Data()) }
    }

    @Test func rejectsHostileInput() {
        #expect(throws: WireError.self) { try WireMessage.parseHeader(Data([0xFF, 0xFF, 0xFF, 0xFF, 1])) }
        #expect(throws: WireError.unknownType(99)) { try WireMessage(type: 99, body: Data()) }
        #expect(throws: WireError.malformed) { try WireMessage(type: 3, body: Data([1, 2])) }
        #expect(throws: WireError.malformed) { try WireMessage(type: 1, body: Data("{".utf8)) }
    }
}

@Suite struct ClockTests {
    @Test func ignoresSamplesDelayedByQueueing() throws {
        var clock = ClockEstimator()
        let offset: Int64 = 7 * second
        for step in 0..<10 {
            let sent = Int64(step) * second
            // Every second reply waits 40 ms behind video on the way back.
            let queue: Int64 = step % 2 == 0 ? 40_000_000 : 0
            clock.add(hubSent: sent, cameraReceived: sent + 2_000_000 + offset,
                      cameraSent: sent + 2_000_000 + offset, hubReceived: sent + 4_000_000 + queue)
        }
        #expect(try abs(#require(clock.offsetNs) - offset) < 1_000)
        #expect(clock.hubTime(forCameraTime: offset + 5) == 5)
    }

    @Test func ignoresImpossibleTimes() {
        var clock = ClockEstimator()
        for _ in 0..<5 { clock.add(hubSent: 0, cameraReceived: 1, cameraSent: 1, hubReceived: 2) }
        for (received, sent) in [(Int64.min, Int64.max), (.max, .min), (.min, .min), (.max, .max)] {
            clock.add(hubSent: 0, cameraReceived: received, cameraSent: sent, hubReceived: 2)
        }
        #expect(clock.offsetNs == 0)
        #expect(clock.hubTime(forCameraTime: .min) == nil && clock.hubTime(forCameraTime: .max) == nil)
        #expect(clock.hubTime(forCameraTime: 5) == 5)
    }

    /// Measured with two phones: replies up to 15 s late moved the clocks apart by many seconds.
    @Test func crowdedNetworkDoesNotMoveAKnownClock() throws {
        var clock = ClockEstimator()
        let offset: Int64 = -3 * second
        func add(_ sent: Int64, waiting: Int64) {
            clock.add(hubSent: sent, cameraReceived: sent + 2_000_000 + offset, cameraSent: sent + 2_000_000 + offset,
                      hubReceived: sent + 4_000_000 + waiting)
        }
        for step in 0..<10 { add(Int64(step) * second, waiting: 0) }
        for step in 10..<300 { add(Int64(step) * second, waiting: 5 * second) }
        #expect(try abs(#require(clock.offsetNs) - offset) < 1_000_000)
        #expect(clock.bestRoundTripNs == 4_000_000 && clock.lastRoundTripNs == 5_004_000_000)
    }

    @Test func followsClocksThatDriftApart() throws {
        var clock = ClockEstimator()
        var offset: Int64 = 0
        for step in 0..<1800 {
            let sent = Int64(step) * second
            // Ten millionths, with replies between 4 and 24 ms.
            offset = sent / 100_000
            let waiting = Int64(step * 7 % 21) * 1_000_000
            clock.add(hubSent: sent, cameraReceived: sent + 2_000_000 + offset, cameraSent: sent + 2_000_000 + offset,
                      hubReceived: sent + 4_000_000 + waiting)
        }
        #expect(try abs(#require(clock.offsetNs) - offset) < 2_000_000)
    }

    @Test func isUnknownUntilEnoughSamples() {
        var clock = ClockEstimator()
        clock.add(hubSent: 0, cameraReceived: 1, cameraSent: 1, hubReceived: 2)
        #expect(clock.offsetNs == nil)
    }
}

@Suite struct RingTests {
    @Test func keepsWholeGroupsWithinDuration() throws {
        let ring = ring(seconds: 3, frames: 101)
        #expect(try #require(ring.frames.first).isKeyframe)
        #expect(ring.bufferedNs >= 3 * second)
        #expect(ring.bufferedNs <= 3 * second + second / 2)
    }

    @Test func refusesFramesBeforeFirstKeyframe() {
        var ring = FrameRing(durationNs: second)
        let early = ring.append(frame(1))
        let key = ring.append(frame(5))
        #expect(!early)
        #expect(key)
    }

    @Test func takeKeepsEverythingFromItsStart() {
        var ring = ring(seconds: 3, frames: 31)
        let take = UUID(), later = UUID()
        ring.takeStarts[take] = second
        ring.takeStarts[later] = 8 * second
        for index in 31..<300 { ring.append(frame(index)) }
        #expect(ring.frames.first!.hubNs <= second)
        #expect(zip(ring.frames.dropFirst(), ring.frames).allSatisfy { $0.index == $1.index + 1 })
        // The other take still needs its own part.
        ring.takeStarts[take] = nil
        for index in 300..<310 { ring.append(frame(index)) }
        #expect(ring.frames.first!.hubNs > 7 * second && ring.frames.first!.hubNs <= 8 * second)
        ring.takeStarts[later] = nil
        for index in 310..<320 { ring.append(frame(index)) }
        #expect(ring.bufferedNs < 5 * second)
    }

    @Test func takeBetweenTwoPresses() {
        #expect(TakeSpan.between(5 * second, 9 * second, longestNs: 30 * second) == (5 * second)...(9 * second))
        #expect(TakeSpan.between(9 * second, 5 * second, longestNs: 30 * second) == (5 * second)...(9 * second))
        #expect(TakeSpan.between(0, 90 * second, longestNs: 30 * second) == 0...(30 * second))
        #expect(TakeSpan.between(second, second, longestNs: 30 * second) == nil)
    }

    @Test func pinnedFragmentSurvivesAndIsReleased() {
        var ring = ring(seconds: 3, frames: 31)
        ring.pinned = second...(2 * second)
        for index in 31..<200 { ring.append(frame(index)) }
        #expect(ring.nearest(to: 3 * second / 2)?.hubNs == 3 * second / 2)
        ring.pinned = nil
        ring.append(frame(200))
        #expect(ring.frames.first!.hubNs > 10 * second)
    }

    @Test func longPauseKeepsWholeTake() {
        var timeline = ReplayTimeline(delayNs: 5 * second)
        var ring = FrameRing(durationNs: 30 * second)
        for index in 0..<1500 {
            if index == 400 { timeline.pause(now: 40 * second) }
            ring.pinned = timeline.pinnedRange
            ring.append(frame(index))
        }
        let take = ring.decodableFrames(in: (25 * second)...(45 * second))
        #expect(take.first?.hubNs == 25 * second)
        #expect(take.last?.hubNs == 45 * second)
        #expect(take.count == 201)
    }

    @Test func nearestPicksCloserNeighbour() {
        let ring = ring(seconds: 10, frames: 20)
        #expect(ring.nearest(to: 140_000_000)?.index == 1)
        #expect(ring.nearest(to: 160_000_000)?.index == 2)
        #expect(ring.nearest(to: -5)?.index == 0)
        #expect(ring.nearest(to: 99 * second)?.index == 19)
    }

    @Test func windowStartsAtKeyframe() {
        let window = ring(seconds: 10, frames: 50).decodableFrames(in: 1_250_000_000...2_000_000_000)
        #expect(window.first?.index == 10)
        #expect(window.last?.index == 20)
        #expect(ring(seconds: 10, frames: 5).decodableFrames(in: -9...(-1)).isEmpty)
    }

    @Test func decodingContinuesWithFramesThatArriveLate() {
        // The monitor wants 1.95 s, but only frames up to 1.7 s are here.
        var ring = ring(seconds: 10, frames: 18)
        let start = ring.decodingStart(for: 1_950_000_000)
        ring.append(frame(18))
        ring.append(frame(19))
        #expect(ring.frames(after: start, through: 1_950_000_000).map(\.index) == [15, 16, 17, 18, 19])
        #expect(FrameRing(durationNs: second).decodingStart(for: second) == .min)
    }

    @Test func timeNeverGoesBack() {
        var ring = FrameRing(durationNs: second)
        ring.append(frame(0, at: 100))
        ring.append(frame(1, at: 50))
        #expect(ring.frames[1].hubNs > ring.frames[0].hubNs)
    }
}

@Suite struct TimelineTests {
    @Test func pauseReplayAndReturnToLive() {
        var timeline = ReplayTimeline(delayNs: 5 * second)
        let live = timeline.position(now: 100 * second)
        #expect(live.time == 95 * second)
        timeline.pause(now: 100 * second)
        let frozen = timeline.position(now: 150 * second)
        #expect(frozen.time == 95 * second)
        #expect(timeline.pinnedRange == (79 * second)...(105 * second))
        timeline.restart(now: 150 * second)
        let replayed = timeline.position(now: 152 * second)
        #expect(replayed.time == 91 * second)
        timeline.restart(now: 153 * second)
        let again = timeline.position(now: 153 * second)
        #expect(again.time == 89 * second)
        let end = timeline.position(now: 160 * second)
        #expect(end.time == 155 * second)
        #expect(timeline.mode == .live)
        #expect(timeline.pinnedRange == nil)
    }

    @Test func delayIsClampedAndMarksJump() {
        var timeline = ReplayTimeline(delayNs: 0)
        let before = timeline.position(now: 0).epoch
        timeline.setDelay(99 * second)
        #expect(timeline.delayNs == ReplayTimeline.maxDelayNs)
        let after = timeline.position(now: 0).epoch
        #expect(after != before)
    }
}

@Suite struct MeterTests {
    @Test func countsGapsButNotReconnects() {
        var meter = StreamMeter()
        meter.add(index: 1, hubNs: 0, arrivalNs: 10)
        meter.add(index: 4, hubNs: 30, arrivalNs: 40)
        #expect(meter.dropped == 2)
        meter.streamRestarted()
        meter.add(index: 90, hubNs: 60, arrivalNs: 70)
        #expect(meter.dropped == 2)
        #expect(meter.fps(now: 80) == 3)
        #expect(meter.fps(now: 5 * second) == 0)
    }

    @Test func survivesAnyIndex() {
        var meter = StreamMeter()
        for index in [0, UInt64.max, UInt64.max, 0, UInt64.max] { meter.add(index: index, hubNs: 0, arrivalNs: 0) }
        #expect(meter.dropped == 1_000_000_000)
    }
}

@Suite struct TrackTests {
    private let track = CameraTrack(camID: "cam_1", timesNs: (0..<10).map { Int64($0) * 16_000_000 })!

    @Test func offsetsSelectFrames() {
        #expect(track.frameIndex(at: 33_000_000) == 2)
        #expect(track.frameIndex(at: 33_000_000, alignment: CameraAlignment(frameOffset: 1)) == 3)
        #expect(track.frameIndex(at: 33_000_000, alignment: CameraAlignment(msOffset: 16)) == 3)
        #expect(track.frameIndex(at: 0, alignment: CameraAlignment(frameOffset: -5)) == 0)
    }

    @Test(arguments: [CameraAlignment(), CameraAlignment(frameOffset: 3), CameraAlignment(frameOffset: -3),
                      CameraAlignment(msOffset: 32), CameraAlignment(frameOffset: -1, msOffset: -32)])
    func spanHasOwnFrameForEveryMoment(alignment: CameraAlignment) {
        let span = track.span(alignment: alignment)
        let step: Int64 = 16_000_000
        let shown = stride(from: span.lowerBound, through: span.upperBound, by: Int(step))
            .map { track.frameIndex(at: $0, alignment: alignment) }
        #expect(shown.count == 10 - abs(alignment.frameOffset))
        #expect(zip(shown, shown.dropFirst()).allSatisfy { $1 == $0 + 1 })
    }

    @Test func survivesAnyOffset() {
        for alignment in [CameraAlignment(frameOffset: .max, msOffset: 1e300), CameraAlignment(frameOffset: .min, msOffset: -1e300)] {
            #expect((0..<10).contains(track.frameIndex(at: 0, alignment: alignment)))
            _ = track.span(alignment: alignment)
            _ = track.time(steppingFrom: 0, by: 1, alignment: alignment)
        }
    }

    /// Times in milliseconds, in a take from -4 to 2 s.
    @Test func rangeCoversEveryCamera() {
        func range(_ spans: ClosedRange<Int64>...) -> ClosedRange<Int64> { CameraTrack.range(of: spans, window: -4000...2000) }
        // Whole cameras: the video before the window that only one of them has is left out.
        #expect(range(-4300 ... 1990, -4100 ... 2000) == -4100 ... 2000)
        #expect(range(-4300 ... 1990) == -4300 ... 1990)
        // One left early, one came late, and they never filmed together.
        #expect(range(-4300 ... 1990, -4100 ... -2000) == -4100 ... 1990)
        #expect(range(-4300 ... 1990, 500 ... 2000) == -4000 ... 2000)
        #expect(range(-4300 ... -2000, 500 ... 2000) == -4000 ... 2000)
        #expect(range(5000 ... 6000, 7000 ... 8000) == 5000 ... 8000)
        #expect(range() == 0...0)
    }

    @Test func hugeOffsetLeavesOneMoment() {
        for offset in [-99, 99] {
            let span = track.span(alignment: CameraAlignment(frameOffset: offset))
            #expect(span.lowerBound == span.upperBound)
        }
    }

    @Test(arguments: [CameraAlignment(), CameraAlignment(frameOffset: 2), CameraAlignment(msOffset: 7.5), CameraAlignment(msOffset: -20)])
    func stepMovesExactlyOneFrame(alignment: CameraAlignment) {
        let start = track.time(steppingFrom: 64_000_000, by: 0, alignment: alignment)
        let index = track.frameIndex(at: start, alignment: alignment)
        let next = track.time(steppingFrom: start, by: 1, alignment: alignment)
        #expect(track.frameIndex(at: next, alignment: alignment) == index + 1)
        #expect(track.time(steppingFrom: next, by: -1, alignment: alignment) == start)
    }
}

@Suite struct HubPickerTests {
    @Test func triesEveryMacAndRemembersTheRightOne() {
        var picker = HubPicker<String>()
        #expect(picker.pick(from: []) == nil)
        #expect(picker.pick(from: ["a", "b"]) == "a")
        picker.refuse("a")
        #expect(picker.pick(from: ["a"]) == nil)
        #expect(picker.pick(from: ["a", "b"]) == "b")
        picker.accept("b")
        #expect(picker.pick(from: ["a", "b"]) == "b")
        picker.refuse("b")
        #expect(picker.pick(from: ["b", "a"]) == "a")
        picker.refuse("a")
        #expect(picker.pick(from: ["a", "b"]) == nil)
        picker.forgetRefusals()
        #expect(picker.pick(from: ["a", "b"]) == "a")
    }

    @Test func triesTheSameMacWithoutTheCableBeforeAnotherOne() {
        var picker = HubPicker<String>()
        #expect(picker.triesCable(to: "a"))
        picker.refuse("a", byCable: true)
        #expect(picker.pick(from: ["a", "b"]) == "a")
        #expect(!picker.triesCable(to: "a"))
        #expect(picker.triesCable(to: "b"))
        // The next connection may use the cable again.
        picker.accept("a")
        #expect(picker.triesCable(to: "a"))
        // A cable that was pulled out does not make the phone forget its Mac.
        picker.refuse("a", byCable: true)
        #expect(picker.pick(from: ["b", "a"]) == "a")
    }
}

@Suite struct OverlayTests {
    private func point(_ x: Double, _ y: Double) -> PixelPoint { PixelPoint(x: x, y: y) }

    @Test func measuresAngleAndCalibratedLine() {
        let angle = OverlayItem(kind: .angle, points: [point(10, 0), point(0, 0), point(0, 10)])
        #expect(abs(angle.measurements(calibration: nil)[0].value - 90) < 1e-9)
        let calibration = Calibration(start: point(0, 0), end: point(100, 0), lengthCm: 50)
        let line = OverlayItem(kind: .line, points: [point(40, 0), point(0, 30)])
        let values = line.measurements(calibration: calibration)
        #expect(values[0] == .init(value: 25, unit: "cm"))
        #expect(values[1].value > 0) // the right end is higher on screen
        #expect(line.measurements(calibration: nil)[0].unit == "px")
    }

    @Test func isFoundAnywhereAlongItsLines() {
        let line = OverlayItem(kind: .line, points: [point(0, 0), point(100, 100)])
        #expect(line.isNear(point(50, 52), reach: 5))
        #expect(line.isNear(point(102, 101), reach: 5))
        #expect(!line.isNear(point(50, 70), reach: 5))
        // On the same straight line, but behind the end.
        #expect(!line.isNear(point(120, 120), reach: 5))
        let angle = OverlayItem(kind: .angle, points: [point(100, 0), point(0, 0), point(0, 100)])
        #expect(angle.isNear(point(50, 2), reach: 5) && angle.isNear(point(2, 50), reach: 5))
        // Nothing is drawn between the outer ends.
        #expect(!angle.isNear(point(50, 50), reach: 5))
        #expect(OverlayItem(kind: .horizontal, points: [point(0, 30)]).isNear(point(900, 32), reach: 5))
        #expect(OverlayItem(kind: .vertical, points: [point(30, 0)]).isNear(point(32, 900), reach: 5))
        let marker = OverlayItem(kind: .marker, points: [point(10, 10)])
        #expect(marker.isNear(point(12, 10), reach: 5) && !marker.isNear(point(30, 10), reach: 5))
        #expect(OverlayItem(kind: .line, points: [point(5, 5), point(5, 5)]).isNear(point(6, 5), reach: 5))
        #expect(!OverlayItem(kind: .horizontal, points: []).isNear(point(0, 0), reach: 5))
    }

    @Test func clickOnAnEndMeansThatDrawing() {
        let old = OverlayItem(kind: .line, points: [point(50, 50), point(50, 200)])
        let new = OverlayItem(kind: .line, points: [point(0, 50), point(100, 50)])
        var overlay = CameraOverlay()
        overlay.items = [old, new]
        // The end of the old line lies on the new one.
        #expect(overlay.item(at: point(51, 51), reach: 5)?.id == old.id)
        #expect(overlay.item(at: point(20, 51), reach: 5)?.id == new.id)
        #expect(overlay.item(at: point(51, 120), reach: 5)?.id == old.id)
        #expect(overlay.item(at: point(20, 120), reach: 5) == nil)
    }

    @Test func degenerateInputHasNoMeasurement() {
        let same = OverlayItem(kind: .angle, points: [point(0, 0), point(0, 0), point(1, 1)])
        #expect(same.measurements(calibration: nil).isEmpty)
        #expect(Calibration(start: point(1, 1), end: point(1, 1), lengthCm: 5).pixelsPerCm == nil)
        #expect(Calibration(start: point(0, 0), end: point(1, 1), lengthCm: 0).pixelsPerCm == nil)
    }

    @Test func documentSurvivesReopenAndExportsCSV() throws {
        let folder = ShotFolder(url: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.url) }
        #expect(try folder.overlays() == OverlayDocument())
        let item = OverlayItem(kind: .line, points: [point(0, 0), point(3, 4)])
        let document = OverlayDocument(cameras: ["cam_1": CameraOverlay(
            alignment: CameraAlignment(frameOffset: -1, msOffset: 2.5), items: [item])])
        try folder.save(overlays: document)
        #expect(try folder.overlays() == document)
        #expect(document.csv().contains("cam_1,\(item.id.uuidString),line,5.000,px,0.000 0.000;3.000 4.000"))
    }
}

@Test func bouncingPressCountsOnce() {
    var presses = PressFilter()
    let times: [Int64] = [0, 100, 299, 300, 450, 2000, 2100, 2301]
    #expect(times.filter { presses.accepts(at: $0 * 1_000_000) } == [0, 300, 2000, 2301])
}

@Test func damagedTakeIsRefused() throws {
    let folder = ShotFolder(url: FileManager.default.temporaryDirectory.appending(path: "formgrid-\(UUID().uuidString)"))
    try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder.url) }
    func tracks(cameras: Int = 1, trigger: Int64 = 0, times: [Int64]) throws -> [CameraTrack] {
        let camera = ShotManifest.Camera(camID: "cam_1", deviceName: "", file: "cam_1.mov", width: 1, height: 1,
                                         firstFrameNs: 0, clockOffsetNs: nil, clockRoundTripNs: nil)
        let manifest = ShotManifest(createdAt: Date(), triggerNs: trigger, preSeconds: 0, postSeconds: 1,
                                    cameras: Array(repeating: camera, count: cameras))
        try folder.write(manifest: manifest, records: times.map { FrameRecord(camID: "cam_1", frame: frame(0, at: $0)) })
        return try folder.tracks(manifest: manifest)
    }
    #expect(try tracks(trigger: 5, times: [5, 20]).map(\.timesNs) == [[0, 15]])
    #expect(throws: (any Error).self) { try tracks(cameras: 2, times: [0]) }
    #expect(throws: (any Error).self) { try tracks(trigger: -10, times: [0, .max]) }
    #expect(throws: (any Error).self) { try tracks(trigger: .min, times: [0]) }
    // The most distant times that are accepted.
    let edge = Int64.max / 16
    let track = try #require(try tracks(trigger: -edge, times: [-edge, edge]).first)
    _ = track.span(alignment: CameraAlignment(msOffset: -1e300))
    _ = track.fileTimeNs(ofFrame: track.frameIndex(at: 0, alignment: CameraAlignment(msOffset: 1e300)))
}

@Test func triggerModesPickDifferentMoments() {
    #expect(TriggerMode.onScreen.triggerTime(now: 100, onScreen: 40, reactionNs: 10) == 40)
    #expect(TriggerMode.justNow.triggerTime(now: 100, onScreen: 40, reactionNs: 10) == 90)
}

@Test func cameraNames() throws {
    #expect(CameraName.clean("  Side \n view ") == "Side view")
    #expect(CameraName.clean(" \n ") == nil)
    #expect(CameraName.clean(String(repeating: "a", count: 99))?.count == CameraName.longest)
    #expect(CameraName.title(camID: "cam_3", name: nil) == "Camera 3")
    #expect(CameraName.title(camID: "cam_3", name: "Side") == "Side")
    // Takes from before names existed.
    let old = #"{"cam_id":"cam_1","device_name":"iPhone","file":"cam_1.mov","width":1,"height":2,"orientation":"up","first_frame_ns":5}"#
    #expect(try JSONDecoder().decode(ShotManifest.Camera.self, from: Data(old.utf8)).name == nil)
}

@Suite struct GridTests {
    private let wide = 16.0 / 9, upright = 9.0 / 16

    /// Number of pictures in every row.
    private func rows(_ aspects: [Double], _ size: CGSize = CGSize(width: 1920, height: 1080)) -> [Int] {
        let frames = TileGrid.frames(aspects: aspects, in: CGRect(origin: .zero, size: size), spacing: 4)
        return Dictionary(grouping: frames) { $0.minY.rounded() }.sorted { $0.key < $1.key }.map(\.value.count)
    }

    @Test func gridSuitsPictureShapes() {
        #expect(rows(Array(repeating: upright, count: 5)) == [5])
        #expect(rows(Array(repeating: wide, count: 5)) == [3, 2])
        #expect(rows(Array(repeating: wide, count: 4)) == [2, 2])
        #expect(rows([wide]) == [1])
        #expect(rows([upright, wide]) == [2])
        // Wide pictures must not be squeezed into the columns of the upright one.
        #expect(rows([upright, wide, wide, wide, wide], CGSize(width: 880, height: 570)) == [3, 2])
        // In a tall window wide pictures go below each other.
        #expect(rows([wide, wide], CGSize(width: 600, height: 900)) == [1, 1])
    }

    @Test func tilesHaveTheShapeOfTheirPicturesAndDoNotOverlap() {
        let bounds = CGRect(x: 10, y: 20, width: 1600, height: 900)
        for count in 1...5 {
            for mask in 0..<(1 << count) {
                let aspects = (0..<count).map { mask & (1 << $0) == 0 ? wide : upright }
                let frames = TileGrid.frames(aspects: aspects, in: bounds, spacing: 4)
                #expect(frames.count == count)
                for (index, frame) in frames.enumerated() {
                    #expect(bounds.insetBy(dx: -0.01, dy: -0.01).contains(frame))
                    #expect(abs(frame.width / frame.height - aspects[index]) < 0.001)
                    #expect(!frames[..<index].contains { $0.insetBy(dx: 0.01, dy: 0.01).intersects(frame) })
                }
            }
        }
    }

    @Test func survivesNothingToShow() {
        #expect(TileGrid.frames(aspects: [], in: .zero, spacing: 4).isEmpty)
        #expect(TileGrid.frames(aspects: [wide, 0, .nan], in: .zero, spacing: 4).allSatisfy { $0.height == 0 })
    }
}

@Suite struct GuideGridTests {
    @Test func cellsAreSquareAndCentred() {
        let lines = GuideGrid.large.lines(in: CGSize(width: 400, height: 700))
        #expect(lines.vertical == [100, 200, 300])
        #expect(lines.horizontal == [50, 150, 250, 350, 450, 550, 650])
    }

    @Test(arguments: GuideGrid.allCases) func neverDrawsOnEdges(grid: GuideGrid) {
        let lines = grid.lines(in: CGSize(width: 333.3, height: 592.5))
        #expect(lines.vertical.allSatisfy { $0 > 0.01 && $0 < 333.29 })
        #expect(lines.horizontal.allSatisfy { $0 > 0.01 && $0 < 592.49 })
        #expect(lines.vertical.isEmpty == (grid == .off))
        #expect(grid.lines(in: .zero).vertical.isEmpty)
    }
}

@Suite struct WebProtocolTests {
    private func head(_ changes: [String: String] = [:]) throws -> HTTPRequestHead {
        var headers = ["Host": "192.168.1.2:8443", "Origin": "https://192.168.1.2:8443", "Upgrade": "websocket",
                       "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ=="]
        headers.merge(changes) { $1 }
        let text = "GET /socket?x=1 HTTP/1.1\r\n" + headers.map { "\($0): \($1)\r\n" }.joined() + "\r\n"
        return try #require(try HTTPRequestHead(Data(text.utf8)))
    }

    private func frame(_ first: UInt8, _ payload: [UInt8]) -> Data {
        let mask: [UInt8] = [1, 2, 3, 4]
        let length: [UInt8] = payload.count < 126 ? [0x80 | UInt8(payload.count)]
            : [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        return Data([first] + length + mask + payload.enumerated().map { $1 ^ mask[$0 & 3] })
    }

    @Test func socketOnlyForOwnPage() throws {
        #expect(try head().path == "/socket")
        #expect(try head().webSocketKey != nil)
        #expect(try head(["Origin": "https://example.com"]).webSocketKey == nil)
        #expect(try head(["Host": "a b; x"]).host == nil)
        #expect(try HTTPRequestHead(Data("GET / HTTP/1.1\r\nHost: a".utf8)) == nil)
        #expect(throws: WebProtocolError.self) { try HTTPRequestHead(Data("nonsense\r\n\r\n".utf8)) }
        #expect(throws: WebProtocolError.self) { try HTTPRequestHead(Data(repeating: 65, count: 20_000)) }
    }

    @Test func joinsBytesAndFragments() throws {
        let long = [UInt8](repeating: 7, count: 300)
        let stream = frame(0x01, Array("ti".utf8)) + frame(0x89, [5]) + frame(0x80, Array("me".utf8)) + frame(0x82, long)
        var parser = WebSocketParser(maxLength: 300)
        var messages: [WebSocketMessage] = []
        for byte in stream {
            parser.append(Data([byte]))
            while let message = try parser.next() { messages.append(message) }
        }
        #expect(messages == [.ping(Data([5])), .text("time"), .binary(Data(long))])
    }

    @Test func refusesBrokenFrames() {
        let bad: [Data] = [Data([0x81, 1, 65]), frame(0xC1, [65]), frame(0x80, [65]), frame(0x82, [UInt8](repeating: 0, count: 200)),
                           Data([0x82, 0xFF] + [UInt8](repeating: 0xFF, count: 12))]
        for data in bad {
            var parser = WebSocketParser(maxLength: 100)
            parser.append(data)
            #expect(throws: WebProtocolError.self) { try parser.next() }
        }
    }
}

@Suite struct PlannerTests {
    private func good(_ height: Int = 1080, _ fps: Double = 60) -> CameraLoad {
        CameraLoad(height: height, fps: fps, encodeMs: 8, drawMs: 5)
    }

    /// Plays seconds for one camera and returns every new target with its second.
    private func play(_ planner: inout StreamPlanner, _ id: String, from start: Int = 0, _ seconds: Int, isHeld: Bool = false,
                      _ sample: (StreamTarget, Int) -> StreamSample) -> [(Int, StreamTarget)] {
        var changes: [(Int, StreamTarget)] = []
        for time in start..<(start + seconds) {
            let changed = planner.advise(id, sample(planner.target(of: id)!, time), others: [], now: Int64(time) * second, isHeld: isHeld)
            if changed == [id] { changes.append((time, planner.target(of: id)!)) }
        }
        return changes
    }

    @Test func startsCarefullyAndReachesTheBest() {
        var planner = StreamPlanner()
        #expect(planner.connect("a", picture: .smooth, now: 0) == StreamTarget(height: 1080, fps: 60, bitrate: 6_000_000, picture: .smooth))
        let changes = play(&planner, "a", 60) { _, _ in StreamSample(load: good()) }
        #expect(changes.map(\.1.bitrate) == [8_400_000, 12_000_000])
        #expect(planner.limit(of: "a") == nil)
    }

    @Test func overloadedPhoneGetsFewerPixelsAndKeepsThem() {
        var planner = StreamPlanner()
        _ = planner.connect("a", picture: .smooth, now: 0)
        // The numbers of a real phone: 1080p60 is too much for it, 720p60 is not.
        let changes = play(&planner, "a", 3600) { target, time in
            target.height == 1080 ? StreamSample(load: CameraLoad(height: 1080, fps: 60, encodeMs: 120, drawMs: 17, skippedBusy: time * 5))
                : StreamSample(load: good(720))
        }
        #expect(changes[0].0 < 12 && changes[0].1.height == 720 && changes[0].1.fps == 60)
        // In an hour it is tried again only a few times, each after a longer wait.
        #expect(changes.count { $0.1.height == 1080 } <= 3)
        #expect(planner.target(of: "a")!.height == 720)
        #expect(planner.limit(of: "a") == .overload)
    }

    @Test func singleHiccupsChangeNothing() {
        var planner = StreamPlanner()
        _ = planner.connect("a", picture: .smooth, now: 0)
        let changes = play(&planner, "a", 300) { _, time in
            StreamSample(load: good(), queueNs: time % 5 == 0 ? 3 * second : 0)
        }
        #expect(changes.isEmpty)
    }

    @Test func slowNetworkCostsBitrateFirst() {
        var planner = StreamPlanner()
        _ = planner.connect("a", picture: .smooth, now: 0)
        let changes = play(&planner, "a", 120) { _, _ in StreamSample(load: good(), queueNs: second) }
        #expect(changes.map { [$0.1.height, $0.1.fps] } == [[1080, 60], [720, 60], [720, 30]])
        #expect(changes[0].1.bitrate < 6_000_000)
        #expect(planner.target(of: "a")!.bitrate < 2_500_000)
    }

    @Test func cameraLimitIsNotAskedForAgain() {
        var planner = StreamPlanner()
        _ = planner.connect("smooth", picture: .smooth, now: 0)
        var changes = play(&planner, "smooth", 2000) { _, _ in StreamSample(load: good(720)) }
        #expect(changes.allSatisfy { $0.1.height == 720 && $0.1.fps == 60 })
        _ = planner.connect("slow", picture: .smooth, now: 2000 * second)
        changes = play(&planner, "slow", from: 2000, 2000) { _, _ in StreamSample(load: good(1080, 30)) }
        #expect(changes.allSatisfy { $0.1.height == 1080 && $0.1.fps == 30 })
        #expect(planner.limit(of: "slow") == .camera)
        // Nothing fits a very small camera, and it must not make the planner restless.
        _ = planner.connect("tiny", picture: .sharp, now: 4000 * second)
        changes = play(&planner, "tiny", from: 4000, 2000) { _, _ in StreamSample(load: good(480, 25)) }
        #expect(changes.count <= 3)
    }

    @Test func hotAppGetsFewerFramesButNotDuringATake() {
        var planner = StreamPlanner()
        _ = planner.connect("a", picture: nil, now: 0)
        #expect(play(&planner, "a", 30, isHeld: true) { _, _ in StreamSample(load: good(), thermalState: 2) }.isEmpty)
        let changes = play(&planner, "a", from: 30, 5) { _, _ in StreamSample(load: good(), thermalState: 2) }
        #expect(changes.map { [$0.1.height, $0.1.fps] } == [[1080, 30]])
        // The frame rate is at its lowest. Fewer bits would only spoil the picture.
        #expect(play(&planner, "a", from: 35, 5) { _, _ in StreamSample(load: good(), thermalState: 2) }.isEmpty)
        // Still warm: more frames would heat it again.
        #expect(play(&planner, "a", from: 40, 1200) { _, _ in StreamSample(load: good(), thermalState: 1) }.allSatisfy { $0.1.fps == 30 })
        #expect(!play(&planner, "a", from: 1300, 400) { _, _ in StreamSample(load: good()) }.filter { $0.1.fps == 60 }.isEmpty)
    }

    /// Fewer bits do not interrupt the video, while lost frames would spoil the take.
    @Test func onlyBitrateGoesDownDuringATake() {
        var planner = StreamPlanner()
        _ = planner.connect("a", picture: .smooth, now: 0)
        let changes = play(&planner, "a", 120, isHeld: true) { _, _ in StreamSample(load: good(), queueNs: second) }
        #expect(changes.map(\.1.bitrate) == [4_200_000])
        #expect(changes.allSatisfy { $0.0 < 10 && $0.1.height == 1080 && $0.1.fps == 60 })
        // Nothing goes up before the take is over.
        #expect(play(&planner, "a", from: 120, 300, isHeld: true) { _, _ in StreamSample(load: good()) }.isEmpty)
    }

    @Test func drainingQueueCostsNothingMore() {
        var planner = StreamPlanner()
        _ = planner.connect("a", picture: .smooth, now: 0)
        // Five seconds of video wait, and after the first change the queue gets shorter by 200 ms every second.
        var queue = 0.0
        let changes = play(&planner, "a", 45) { target, _ in
            queue = max(queue + (target.bitrate > 5_000_000 ? 0.7 : -0.2), 0)
            return StreamSample(load: good(), queueNs: Int64(queue * 1e9))
        }
        #expect(changes.map(\.1.bitrate).first == 4_200_000)
        #expect(changes.allSatisfy { $0.1.height == 1080 && $0.1.fps == 60 })
    }

    @Test func weakSignalOfOnePhoneDoesNotCostTheOthers() {
        var planner = StreamPlanner()
        for id in ["weak", "good"] { _ = planner.connect(id, picture: .smooth, now: 0) }
        for time in 0..<900 {
            _ = planner.advise("weak", StreamSample(load: good(planner.target(of: "weak")!.height), queueNs: 3 * second), others: ["good"], now: Int64(time) * second)
            _ = planner.advise("good", StreamSample(load: good()), others: ["weak"], now: Int64(time) * second)
        }
        #expect(planner.target(of: "good")!.bitrate == 12_000_000)
        #expect(planner.target(of: "weak")!.height == 720)
    }

    /// Three cameras on one network, as with old Wi-Fi. Everything that does not fit waits in the phones.
    @Test(arguments: [100, 25, 14, 8]) func camerasShareOneNetwork(megabits: Int) {
        var planner = StreamPlanner()
        let ids = ["a", "b", "c"], capacity = Double(megabits) * 1_000_000
        var waiting = [0.0, 0, 0], changes = 0, crowdedSeconds = 0
        for id in ids { _ = planner.connect(id, picture: .smooth, now: 0) }
        for time in 0..<1800 {
            for (number, id) in ids.enumerated() { waiting[number] += Double(planner.target(of: id)!.bitrate) }
            // The network serves all in turn.
            let total = waiting.reduce(0, +), served = min(capacity / max(total, 1), 1)
            for (number, id) in ids.enumerated() {
                waiting[number] *= 1 - served
                // Beyond a second and a half the phone skips frames.
                waiting[number] = min(waiting[number], Double(planner.target(of: id)!.bitrate) * 1.5)
            }
            let queueNs = Int64(waiting.reduce(0, +) / capacity * Double(second))
            if time > 60, queueNs > 400_000_000 { crowdedSeconds += 1 }
            for id in ids {
                changes += planner.advise(id, StreamSample(load: good(planner.target(of: id)!.height), queueNs: queueNs),
                                          others: ids.filter { $0 != id }, now: Int64(time) * second).count
            }
        }
        #expect(crowdedSeconds < 90, "\(crowdedSeconds) s crowded")
        #expect(changes < 40, "\(changes) changes")
        let sum = ids.reduce(0) { $0 + planner.target(of: $1)!.bitrate }
        #expect(Double(sum) <= capacity * 1.1)
        // No camera takes the whole network while another one starves. The nearest steps differ by 2.15 times (6 and 2.8).
        let rates = ids.map { planner.target(of: $0)!.bitrate }
        #expect(rates.max()! <= rates.min()! * 22 / 10, "\(rates)")
        if megabits == 100 { #expect(sum == 36_000_000 && changes == 6) }
        print("shared \(megabits): \(ids.map { planner.target(of: $0)! }) changes \(changes) crowded \(crowdedSeconds)")
    }
}

@Suite struct ActiveCamerasTests {
    private let second: Int64 = 1_000_000_000

    @Test func stoppedCameraLeavesAfterItsLastSeconds() {
        var active = ActiveCameras()
        active.update(sending: ["cam_1", "cam_2"], nowNs: 0, keepNs: 7 * second, isHeld: false)
        active.update(sending: ["cam_1"], nowNs: 7 * second, keepNs: 7 * second, isHeld: false)
        #expect(active.camIDs == ["cam_1", "cam_2"])
        active.update(sending: ["cam_1"], nowNs: 8 * second, keepNs: 7 * second, isHeld: false)
        #expect(active.camIDs == ["cam_1"])
        active.update(sending: ["cam_1", "cam_2"], nowNs: 9 * second, keepNs: 7 * second, isHeld: false)
        #expect(active.camIDs == ["cam_1", "cam_2"])
    }

    @Test func pausedPictureKeepsItsCameras() {
        var active = ActiveCameras()
        active.update(sending: ["cam_1"], nowNs: 0, keepNs: second, isHeld: false)
        active.update(sending: [], nowNs: 60 * second, keepNs: second, isHeld: true)
        #expect(active.camIDs == ["cam_1"])
        active.update(sending: [], nowNs: 61 * second, keepNs: second, isHeld: false)
        #expect(active.camIDs.isEmpty)
    }

    @Test func removedCameraLeavesAtOnce() {
        var active = ActiveCameras()
        active.update(sending: ["cam_1"], nowNs: 0, keepNs: second, isHeld: false)
        active.remove("cam_1")
        #expect(active.camIDs.isEmpty)
    }
}

@Suite struct PictureZoomTests {
    private let picture = CGSize(width: 1080, height: 1920), area = CGSize(width: 800, height: 960)

    private func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 1e-6 && abs(a.minY - b.minY) < 1e-6 && abs(a.width - b.width) < 1e-6 && abs(a.height - b.height) < 1e-6
    }

    @Test func pointUnderThePointerStays() {
        var zoom = PictureZoom()
        #expect(isClose(zoom.rect(picture: picture, area: area), CGRect(x: 130, y: 0, width: 540, height: 960)))
        let point = CGPoint(x: 400, y: 300)
        zoom.magnify(by: 4, at: point, picture: picture, area: area)
        let rect = zoom.rect(picture: picture, area: area)
        #expect(zoom.scale == 4)
        #expect(abs((point.x - rect.minX) / rect.width - 0.5) < 1e-9)
        #expect(abs((point.y - rect.minY) / rect.height - 300.0 / 960) < 1e-9)
    }

    @Test func edgesStayAtTheBorder() {
        var zoom = PictureZoom()
        // The whole picture cannot be pushed away.
        zoom.pan(by: CGSize(width: 500, height: 500), picture: picture, area: area)
        #expect(zoom == PictureZoom())
        zoom.magnify(by: 3, at: CGPoint(x: 400, y: 480), picture: picture, area: area)
        zoom.pan(by: CGSize(width: 9999, height: -9999), picture: picture, area: area)
        let rect = zoom.rect(picture: picture, area: area)
        #expect(abs(rect.minX) < 1e-6 && abs(rect.maxY - area.height) < 1e-6)
        // Going back must work at once, without first undoing what was pushed too far.
        zoom.pan(by: CGSize(width: -10, height: 10), picture: picture, area: area)
        #expect(isClose(zoom.rect(picture: picture, area: area), rect.offsetBy(dx: -10, dy: 10)))
    }

    @Test func scaleHasLimits() {
        var zoom = PictureZoom()
        zoom.magnify(by: 1000, at: .zero, picture: picture, area: area)
        #expect(zoom.scale == PictureZoom.highest)
        zoom.magnify(by: 0.0001, at: CGPoint(x: 700, y: 900), picture: picture, area: area)
        #expect(zoom == PictureZoom())
        zoom.magnify(by: .nan, at: .zero, picture: picture, area: area)
        zoom.magnify(by: 2, at: .zero, picture: .zero, area: area)
        #expect(zoom == PictureZoom())
    }
}
