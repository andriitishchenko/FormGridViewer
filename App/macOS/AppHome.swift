import Foundation

/// Where the app keeps its files and settings. `FORMGRID_HOME` puts all of it into one folder: for tests that must not
/// touch the takes and settings of the user.
enum AppHome {
    static let test = ProcessInfo.processInfo.environment["FORMGRID_HOME"].flatMap { $0.hasPrefix("/") ? URL(filePath: $0, directoryHint: .isDirectory) : nil }
    static let media = test ?? URL.moviesDirectory.appending(path: "FormGrid")
    static let support = test ?? URL.applicationSupportDirectory.appending(path: "FormGridViewer")
    /// With a path as its name, a suite is a file at this place.
    nonisolated(unsafe) static let defaults = test.flatMap { UserDefaults(suiteName: $0.appending(path: "settings").path) } ?? .standard
    static var agentSocket: URL { support.appending(path: "agent.sock") }
}
