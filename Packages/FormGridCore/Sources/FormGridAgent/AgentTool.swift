import Foundation

/// A tool as agents see it. What it does is in `AgentHost` of the Mac app: a new tool needs an entry in `all` and a case there.
public struct AgentTool: Sendable {
    enum Effect { case reads, changes, destroys }

    /// One argument. The schema that agents get and the check of what they send both come from here.
    struct Argument: Sendable {
        enum Kind: Sendable {
            case text
            case choice([String])
            case flag
            case number(ClosedRange<Double>)
            case whole(ClosedRange<Int>)
            /// `{"x": 1, "y": 2}`, up to this many.
            case points(Int)
            case names
        }
        let name: String
        let kind: Kind
        let about: String
        var isRequired = false

        var schema: JSONValue {
            let point: JSONValue = ["type": "object", "properties": ["x": ["type": "number"], "y": ["type": "number"]],
                                    "required": ["x", "y"], "additionalProperties": false]
            var schema: [String: JSONValue] = switch kind {
            case .text: ["type": "string"]
            case .choice(let values): ["type": "string", "enum": .array(values.map { .string($0) })]
            case .flag: ["type": "boolean"]
            case .number(let range): ["type": "number", "minimum": .double(range.lowerBound), "maximum": .double(range.upperBound)]
            case .whole(let range): ["type": "integer", "minimum": .int(range.lowerBound), "maximum": .int(range.upperBound)]
            case .points(let most): ["type": "array", "items": point, "minItems": 1, "maxItems": .int(most)]
            case .names: ["type": "array", "items": ["type": "string"], "minItems": 1]
            }
            schema["description"] = .string(about)
            return .object(schema)
        }

        func accepts(_ value: JSONValue) -> Bool {
            switch kind {
            case .text: value.string != nil
            case .choice(let values): value.string.map(values.contains) ?? false
            case .flag: value.bool != nil
            case .number(let range): value.double.map(range.contains) ?? false
            case .whole(let range): value.int.map(range.contains) ?? false
            case .points(let most): value.array.map { points in
                (1...most).contains(points.count) && points.allSatisfy { point in
                    ["x", "y"].allSatisfy { point[$0]?.double.map { abs($0) < 100_000 } ?? false }
                }
            } ?? false
            case .names: value.array.map { !$0.isEmpty && $0.allSatisfy { $0.string != nil } } ?? false
            }
        }

        var expected: String {
            switch kind {
            case .text: "a text"
            case .choice(let values): "one of: \(values.joined(separator: ", "))"
            case .flag: "true or false"
            case .number(let range): "a number from \(range.lowerBound.formatted(.number.grouping(.never))) to \(range.upperBound.formatted(.number.grouping(.never)))"
            case .whole(let range): "a whole number from \(range.lowerBound) to \(range.upperBound)"
            case .points(let most): "1 to \(most) points like {\"x\": 100, \"y\": 200}"
            case .names: "a list of texts"
            }
        }
    }

    public let name: String
    let about: String
    let effect: Effect
    let arguments: [Argument]

    var json: JSONValue {
        ["name": .string(name), "description": .string(about),
         "inputSchema": ["type": "object", "properties": .object(Dictionary(uniqueKeysWithValues: arguments.map { ($0.name, $0.schema) })),
                         "required": .array(arguments.filter(\.isRequired).map { .string($0.name) }), "additionalProperties": false],
         "annotations": ["readOnlyHint": .bool(effect == .reads), "destructiveHint": .bool(effect == .destroys), "openWorldHint": false]]
    }

    public static func named(_ name: String) -> AgentTool? { all.first { $0.name == name } }

    /// Throws with an explanation unless the arguments fit.
    public func check(_ values: JSONValue) throws {
        guard let values = values.object else { throw AgentError("The arguments must be an object") }
        for (name, value) in values where value != .null {
            guard let argument = arguments.first(where: { $0.name == name }) else {
                throw AgentError("\(self.name) has no argument “\(name)”. It takes: \(arguments.isEmpty ? "none" : arguments.map(\.name).joined(separator: ", "))")
            }
            guard argument.accepts(value) else { throw AgentError("“\(name)” must be \(argument.expected)") }
        }
        if let missing = arguments.first(where: { $0.isRequired && (values[$0.name] ?? .null) == .null }) {
            throw AgentError("“\(missing.name)” is missing: \(missing.about)")
        }
    }
}

extension AgentTool {
    static let instructions = """
        FormGrid films one athlete with up to five cameras (phones), shows them on this Mac with a delay, and saves takes to analyze. \
        These tools control the running app, the same one the user sees, and open it when it is closed.
        Start with get_state. Cameras are cam_1 to cam_5. A take is named by the time it was saved. Times in a take are milliseconds \
        from its trigger; negative ones are before it. Points are pixels of the recorded picture, origin at the top left; pictures \
        may be returned smaller, their text says the scale.
        Work on a take: list_takes, get_take, view_take_frame, then add_drawing, calibrate and align. Changes are saved at once. Angles \
        and lengths are only correct in the calibration plane, with the camera perpendicular to it.
        Without phones, start_test_cameras gives cameras that film a clock and a moving square. To test without touching the \
        user's own takes and settings, start the server with the environment variable FORMGRID_HOME set to an empty folder with a short path.
        """

    private static let camera = Argument(name: "camera", kind: .choice((1...5).map { "cam_\($0)" }), about: "The place of the camera", isRequired: true)
    private static let take = Argument(name: "take", kind: .text, about: "Name of the take, from list_takes", isRequired: true)
    private static let time = Argument(name: "time_ms", kind: .number(-120_000...120_000), about: "Time in the take, from its trigger")

    public static let all: [AgentTool] = [
        AgentTool(name: "get_state", about: "Everything about the live side: cameras and their health, delay, take settings, recording, messages, test cameras.",
                  effect: .reads, arguments: []),
        AgentTool(name: "change_settings", about: "Changes the settings that are named and leaves the others.", effect: .changes, arguments: [
            Argument(name: "delay_seconds", kind: .number(0...15), about: "Delay of Live View"),
            Argument(name: "guides", kind: .choice(["off", "large", "medium", "small"]), about: "Grid lines over Live View"),
            Argument(name: "take_mode", kind: .choice(["startStop", "around"]), about: "startStop: one press starts a take, the next ends it. around: one press saves the time around an action"),
            Argument(name: "trigger_mode", kind: .choice(["justNow", "onScreen"]), about: "What a press refers to: the present moment, or what Live View shows"),
            Argument(name: "longest_seconds", kind: .number(5...60), about: "startStop: the take ends by itself after this time"),
            Argument(name: "reaction_seconds", kind: .number(0...8), about: "around with justNow: time from the action to the press"),
            Argument(name: "seconds_before", kind: .number(1...10), about: "around: time kept before the action"),
            Argument(name: "seconds_after", kind: .number(1...10), about: "around: time kept after the action"),
            Argument(name: "lock_cameras", kind: .flag, about: "Fixes exposure, focus and white balance of all cameras"),
            Argument(name: "allow_browser_cameras", kind: .flag, about: "Offers the camera page for browsers on the local network"),
            Argument(name: "picture", kind: .choice(["smooth", "sharp"]), about: "Browser cameras: 60 fps, or 1080p, when they cannot do both")
        ]),
        AgentTool(name: "show", about: "Brings the app to the front and chooses what its window shows.", effect: .changes, arguments: [
            Argument(name: "screen", kind: .choice(["setup", "live_view", "record_analysis"]), about: "The screen to open"),
            Argument(name: "camera", kind: .choice(["all"] + (1...5).map { "cam_\($0)" }), about: "Live View: all cameras or only this one"),
            Argument(name: "second_screen", kind: .flag, about: "true opens the separate Live View window, full screen on a second display if there is one; false closes it")
        ]),
        AgentTool(name: "get_pairing", about: "What a phone needs to become a camera: the code, and the address of the page for browsers. Whoever has the code can connect a camera.",
                  effect: .reads, arguments: []),
        AgentTool(name: "change_camera", about: "Names a camera or sets its zoom. The zoom cannot change during a take.", effect: .changes, arguments: [
            camera,
            Argument(name: "name", kind: .text, about: "Up to 30 characters; an empty text removes the name"),
            Argument(name: "zoom", kind: .number(0.1...100), about: "Zoom factor, within the zoom_range of the camera in get_state")
        ]),
        AgentTool(name: "remove_camera", about: "Forgets an offline camera. Saved takes keep its video.", effect: .destroys, arguments: [camera]),
        AgentTool(name: "reload_browser_cameras", about: "Loads the camera page again on all phones that use a browser.", effect: .changes, arguments: []),
        AgentTool(name: "replay", about: "Controls the delayed picture.", effect: .changes, arguments: [
            Argument(name: "action", kind: .choice(["pause", "resume", "replay", "back_to_delay"]), about: "replay shows the last 6 seconds again", isRequired: true)
        ]),
        AgentTool(name: "view_live", about: "The picture that Live View shows of one camera at this moment, with the delay.", effect: .reads, arguments: [camera]),
        AgentTool(name: "start_take", about: "Starts a take of all cameras. In the mode around, saves the take and waits for it.", effect: .changes, arguments: []),
        AgentTool(name: "stop_take", about: "Ends the take that is being recorded, waits until it is saved and returns its name.", effect: .changes, arguments: []),
        AgentTool(name: "list_takes", about: "The saved takes, newest first.", effect: .reads, arguments: [
            Argument(name: "limit", kind: .whole(1...1000), about: "How many at most; 50 without it")
        ]),
        AgentTool(name: "get_take", about: "One take: cameras, frames, time range, offsets, calibration, drawings with their measurements.", effect: .reads, arguments: [take]),
        AgentTool(name: "trash_takes", about: "Moves takes to the Trash of the Mac.", effect: .destroys, arguments: [
            Argument(name: "takes", kind: .names, about: "Names of the takes", isRequired: true)
        ]),
        AgentTool(name: "review", about: "Controls Record Analysis, so that the user sees the same: opens a take, moves through it, plays it.", effect: .changes, arguments: [
            Argument(name: "take", kind: .text, about: "Opens this take. Without it: the one that is open"),
            Argument(name: "camera", kind: .choice((1...5).map { "cam_\($0)" }), about: "Makes this camera the active one"),
            Argument(name: "only_active", kind: .flag, about: "Shows only the active camera"),
            time,
            Argument(name: "step_frames", kind: .whole(-10_000...10_000), about: "Moves by frames of the active camera"),
            Argument(name: "speed", kind: .choice(["1", "1/2", "1/4", "1/8", "1/16"]), about: "Speed of playing"),
            Argument(name: "play", kind: .flag, about: "Plays or pauses")
        ]),
        AgentTool(name: "view_take_frame", about: "A frame of a take, with the drawings on it.", effect: .reads, arguments: [
            take, camera, time,
            Argument(name: "frame", kind: .whole(1...100_000), about: "Number of the frame, instead of time_ms"),
            Argument(name: "drawings", kind: .flag, about: "false leaves the drawings out")
        ]),
        AgentTool(name: "add_drawing", about: "Draws on a camera of a take and returns the ID and the measurements.", effect: .changes, arguments: [
            take, camera,
            Argument(name: "kind", kind: .choice(["line", "angle", "marker", "horizontal", "vertical"]), about: "line: 2 points; angle: 3, the second is the vertex; the others: 1", isRequired: true),
            Argument(name: "points", kind: .points(3), about: "In pixels of the recorded picture", isRequired: true)
        ]),
        AgentTool(name: "move_drawing", about: "Gives a drawing new points.", effect: .changes, arguments: [
            take,
            Argument(name: "id", kind: .text, about: "ID of the drawing, from get_take", isRequired: true),
            Argument(name: "points", kind: .points(3), about: "All of its points", isRequired: true)
        ]),
        AgentTool(name: "delete_drawing", about: "Deletes a drawing for good.", effect: .destroys, arguments: [
            take, Argument(name: "id", kind: .text, about: "ID of the drawing, from get_take", isRequired: true)
        ]),
        AgentTool(name: "calibrate", about: "Tells how long something in the picture is, so that lines are measured in centimetres.", effect: .changes, arguments: [
            take, camera,
            Argument(name: "points", kind: .points(2), about: "Both ends of the object", isRequired: true),
            Argument(name: "length_cm", kind: .number(0.1...100_000), about: "Its real length", isRequired: true)
        ]),
        AgentTool(name: "align", about: "Shifts a camera of a take in time against the others. Plus shows a later moment of this camera.", effect: .changes, arguments: [
            take, camera,
            Argument(name: "frame_offset", kind: .whole(-10_000...10_000), about: "In frames"),
            Argument(name: "ms_offset", kind: .number(-60_000...60_000), about: "In milliseconds")
        ]),
        AgentTool(name: "export", about: "Writes a file: a frame or the video of a camera with its drawings, or all measurements of a take.", effect: .changes, arguments: [
            take,
            Argument(name: "what", kind: .choice(["frame", "video", "measurements"]), about: "PNG, MOV or CSV", isRequired: true),
            Argument(name: "path", kind: .text, about: "Absolute path of the new file. An existing file is never replaced", isRequired: true),
            Argument(name: "camera", kind: .choice((1...5).map { "cam_\($0)" }), about: "Needed for frame and video"),
            time
        ]),
        AgentTool(name: "start_test_cameras", about: "Connects cameras that film a clock and a moving square, over the same network code as phones. They take free places.", effect: .changes, arguments: [
            Argument(name: "count", kind: .whole(1...5), about: "How many; 1 without it"),
            Argument(name: "height", kind: .choice(["360", "720", "1080"]), about: "Lines of the picture, 16:9; 720 without it"),
            Argument(name: "fps", kind: .whole(10...60), about: "Frames a second; 60 without it")
        ]),
        AgentTool(name: "stop_test_cameras", about: "Disconnects the test cameras and frees their places.", effect: .changes, arguments: [])
    ]
}
