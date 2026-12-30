import Foundation

/// What a camera is called on screen. Files keep the place, like `cam_3`, because it never changes.
public enum CameraName {
    public static let longest = 30

    /// The name as it is stored, or nil when there is nothing left of it.
    public static func clean(_ text: String) -> String? {
        let words = text.split { $0.isWhitespace || $0.isNewline }.joined(separator: " ")
        let name = words.prefix(longest).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// The given name, else "Camera 3" for `cam_3`.
    public static func title(camID: String, name: String?) -> String {
        if let name { return name }
        return camID.hasPrefix("cam_") ? "Camera \(camID.dropFirst(4))" : camID
    }
}
