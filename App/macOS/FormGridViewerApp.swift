import FormGridCore
import SwiftUI

enum WindowID: String { case main, monitor }

/// Quitting while a take is being recorded saves it first.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var quitSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitWhenTold()
        if AppHome.test == nil { Updates.shared.check(atLaunch: true) }
    }

    /// The installer of an update sends SIGTERM (Tools/pkg/preinstall), which would end the app without saving a take.
    private func quitWhenTold() {
        // Not SIG_IGN: programs started from here would inherit that.
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // From the run loop: quitting waits for tasks of the main thread, which cannot run inside a block of its queue.
        source.setEventHandler { RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } } }
        source.resume()
        quitSignal = source
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let stand = StandModel.current, stand.isBusy else { return .terminateNow }
        Task {
            await stand.finishTakes()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct FormGridViewerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var stand: StandModel
    @State private var review: ReviewModel
    private let agents: AgentHost

    init() {
        let stand = StandModel(), review = ReviewModel()
        _stand = State(initialValue: stand)
        _review = State(initialValue: review)
        agents = AgentHost(stand: stand, review: review)
        agents.listen()
    }

    var body: some Scene {
        Window("FormGrid", id: WindowID.main.rawValue) {
            MainView(stand: stand, review: review)
        }
        .defaultSize(width: 1200, height: 800)
        .commands { StandCommands(model: stand) }

        Window("Live View", id: WindowID.monitor.rawValue) {
            MonitorView(model: stand).preferredColorScheme(.dark)
        }
        .defaultSize(width: 1280, height: 720)

        Settings { SettingsView(model: stand) }
    }
}

struct StandCommands: Commands {
    @Bindable var model: StandModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Updates.shared.check() }.disabled(Updates.shared.isBusy)
        }
        CommandGroup(before: .toolbar) {
            ForEach(Array(MainView.Screen.allCases.enumerated()), id: \.element) { index, screen in
                Button(screen.rawValue) {
                    model.screen = screen
                    openWindow(id: WindowID.main.rawValue)
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
            Divider()
            Picker("Grid Lines", selection: $model.guides) {
                ForEach(GuideGrid.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }
            Divider()
        }
        CommandMenu("Replay") {
            Button(model.takeButton.title) { model.trigger() }.keyboardShortcut("s")
            Divider()
            Button(model.isPaused ? "Resume" : "Pause") { model.togglePause() }.keyboardShortcut("p")
            Button("Replay Last 6 s") { model.restart() }.keyboardShortcut("r")
            Button("Back to Delay") { model.goLive() }.keyboardShortcut("l")
            Divider()
            Button("All Cameras") { model.focus = nil }.keyboardShortcut("0", modifiers: [.command, .option])
            ForEach(Array(model.camIDs.enumerated()), id: \.element) { index, camID in
                Button("Only \(model.title(camID))") { model.focus = camID }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .option])
                    .disabled(!model.activeCamIDs.contains(camID))
            }
        }
    }
}
