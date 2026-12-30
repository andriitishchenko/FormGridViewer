import AppKit
import FormGridCore
import Security

/// Looks for a newer release when the app opens and when the user asks, and hands its installer to macOS.
@MainActor @Observable
final class Updates {
    static let shared = Updates()
    nonisolated static var installed: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    private(set) var isBusy = false

    /// Without `atLaunch` it answers in any case; with it, only when there is a newer release.
    func check(atLaunch: Bool = false) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do { try await run(atLaunch: atLaunch) } catch { await Self.ask("The update did not work", error.localizedDescription, ["OK"]) }
        }
    }

    private func run(atLaunch: Bool) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }

        let team: String, release: AppRelease
        do { (team, release) = try await Self.latest(session) } catch {
            guard atLaunch else { throw error }
            NSLog("No check for updates: %@", error.localizedDescription)
            return
        }
        guard release.isNewer(than: Self.installed) else {
            if !atLaunch { await Self.ask("No update available", "The latest release is \(release.version). You have \(Self.installed).", ["OK"]) }
            return
        }
        guard await Self.ask("FormGrid \(release.version) is available",
                             "You have \(Self.installed). The Installer opens after the download. It closes FormGrid and opens it again when it has finished.",
                             ["Download", "Cancel"]) else { return }

        let (download, downloaded) = try await session.download(from: release.installer)
        defer { try? FileManager.default.removeItem(at: download) }
        try Self.expectSuccess(downloaded)
        // The Installer still needs it after the app has quit. macOS empties this folder.
        let folder = FileManager.default.temporaryDirectory.appending(path: "FormGridUpdate")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appending(path: "FormGrid-\(release.version).pkg")
        try FileManager.default.moveItem(at: download, to: file)
        do { try await Task.detached { try release.check(file, team: team) }.value } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        guard NSWorkspace.shared.open(file) else { throw AppRelease.Problem("The Installer could not be opened. The file is \(file.path).") }
    }

    private static func latest(_ session: URLSession) async throws -> (team: String, release: AppRelease) {
        // Without it nothing tells whether an installer comes from the same developer.
        guard let team else { throw AppRelease.Problem("This copy of the app is not signed by a developer, so it cannot check where an update comes from.") }
        let (answer, response) = try await session.data(from: AppRelease.latest)
        try expectSuccess(response)
        return (team, try AppRelease(github: answer))
    }

    private static func expectSuccess(_ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw AppRelease.Problem("GitHub answered with status \(status).") }
    }

    /// Who signed this copy of the app.
    private static var team: String? {
        var code: SecCode?, file: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String
    }

    /// True for the first button. Shown from the run loop: inside a task it would hold up all others of the main thread.
    @discardableResult private static func ask(_ title: String, _ text: String, _ buttons: [String]) async -> Bool {
        await withCheckedContinuation { answer in
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let alert = NSAlert()
                    alert.messageText = title
                    alert.informativeText = text
                    for button in buttons { alert.addButton(withTitle: button) }
                    NSApp.activate()
                    answer.resume(returning: alert.runModal() == .alertFirstButtonReturn)
                }
            }
        }
    }
}
