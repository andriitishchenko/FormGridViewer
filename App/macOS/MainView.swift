import SwiftUI

/// The operator's window. The switch in the toolbar leads to every part of the app.
struct MainView: View {
    enum Screen: String, CaseIterable, Identifiable {
        case setup = "Setup", monitor = "Live View", review = "Record Analysis"

        var id: Self { self }
        var icon: String {
            switch self {
            case .setup: "iphone.gen3"
            case .monitor: "play.rectangle"
            case .review: "film.stack"
            }
        }
    }

    @Bindable var stand: StandModel
    let review: ReviewModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            switch stand.screen {
            case .setup: SetupView(model: stand)
            case .monitor: MonitorPane(model: stand)
            case .review: ReviewView(model: review, root: stand.shotsFolder, lastShot: stand.lastShot)
            }
        }
        .frame(minWidth: 980, minHeight: 600)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $stand.screen) {
                    ForEach(Screen.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleAndIcon)
            }
            ToolbarItem(placement: .primaryAction) { SupportButton() }
            if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
            ToolbarItem(placement: .primaryAction) {
                Button(stand.takeButton.title, systemImage: stand.takeButton.icon, action: stand.trigger)
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(stand.recording == nil ? Color.primary : .red)
                    .help("A take from all cameras (Space in Setup and Live View, ⌘S anywhere)")
            }
        }
        .onAppear {
            stand.windows = .init(openMain: { openWindow(id: WindowID.main.rawValue) }, openMonitor: { MonitorPane.openMonitor(openWindow) },
                                  closeMonitor: { dismissWindow(id: WindowID.monitor.rawValue) })
        }
        // Floats over the content: controls must not move under the pointer when a take is saved.
        .overlay(alignment: .topTrailing) { TakeStatus(stand: stand, review: review).padding(.top, 52).padding(.trailing, 12) }
    }
}

/// Opens the Ko-fi page of the author in the browser.
private struct SupportButton: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        // Not a `Link`: in the toolbar it gets no padding and a blue title.
        Button {
            // The address with the ID of the page stays the same when the page is renamed.
            openURL(URL(string: "https://ko-fi.com/W3R22DEK1W")!)
        } label: {
            Label {
                Text("Support me on Ko-fi")
            } icon: {
                Image(systemName: "cup.and.saucer.fill").foregroundStyle(Color(red: 1, green: 0.35, blue: 0.09))
            }
        }
        .labelStyle(.titleAndIcon)
        .help("Opens ko-fi.com in the browser")
    }
}

/// How long the take is already, and when it stops by itself.
struct RecordingTime: View {
    let recording: StandModel.Recording

    var body: some View {
        TimelineView(.periodic(from: recording.pressed, by: 1)) { context in
            let seconds = min(max(context.date.timeIntervalSince(recording.pressed), 0), recording.longest)
            Label("Recording \(Int(seconds)) s of \(Int(recording.longest)) s", systemImage: "record.circle.fill")
                .monospacedDigit()
        }
    }
}

/// Result of the last trigger, with a direct way to the saved take.
private struct TakeStatus: View {
    let stand: StandModel
    let review: ReviewModel

    var body: some View {
        if let recording = stand.recording {
            RecordingTime(recording: recording)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(.regularMaterial, in: .rect(cornerRadius: 10))
                .shadow(radius: 6)
        } else if stand.pendingShots > 0 || stand.message != nil {
            HStack {
                if stand.pendingShots > 0 {
                    ProgressView().controlSize(.small)
                    Text("Saving take…")
                } else if let message = stand.message {
                    Text(message).lineLimit(2)
                    if let shot = stand.savedShot {
                        Button("Analyze Take") {
                            review.open(shot)
                            stand.screen = .review
                            stand.dismissMessage()
                        }
                    }
                }
                if stand.pendingShots == 0 {
                    Button("Dismiss", systemImage: "xmark", action: stand.dismissMessage)
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.regularMaterial, in: .rect(cornerRadius: 10))
            .shadow(radius: 6)
            .frame(maxWidth: 480, alignment: .trailing)
        }
    }
}
