import FormGridCore
import SwiftUI

/// What is chosen once and then rarely changed.
struct SettingsView: View {
    @Bindable var model: StandModel
    @AppStorage(AgentHost.settingKey, store: AppHome.defaults) private var allowsAgents = false

    /// What programs with MCP want to know, in the form that most of them take.
    private var agentServer: String {
        """
        {"mcpServers": {"formgrid": {"command": "\(Bundle.main.executablePath ?? "")", "args": ["mcp"]}}}
        """
    }

    var body: some View {
        Form {
            Section("Take") {
                Picker("The button", selection: $model.takeMode) {
                    Text("starts and stops a take").tag(TakeMode.startStop)
                    Text("saves the time around an action").tag(TakeMode.around)
                }
                Picker("A press refers to", selection: $model.triggerMode) {
                    Text(model.takeMode == .startStop ? "this very moment" : "the action just finished").tag(TriggerMode.justNow)
                    Text("what Live View shows").tag(TriggerMode.onScreen)
                }
                if model.takeMode == .startStop {
                    Stepper(value: $model.longestSeconds, in: StandModel.longestRange, step: 5) {
                        LabeledContent("Stop by itself after") { Text("\(model.longestSeconds, format: .number) s") }
                    }
                }
                if model.takeMode == .around, model.triggerMode == .justNow {
                    Stepper(value: $model.reactionSeconds, in: 0...8, step: 0.5) {
                        LabeledContent("From action to button press") {
                            Text("\(model.reactionSeconds, format: .number.precision(.fractionLength(1))) s")
                        }
                    }
                }
                if model.takeMode == .around {
                    Stepper(value: $model.preSeconds, in: StandModel.windowRange, step: 1) {
                        LabeledContent("Keep before the action") { Text("\(model.preSeconds, format: .number) s") }
                    }
                    Stepper(value: $model.postSeconds, in: StandModel.windowRange, step: 1) {
                        LabeledContent("Keep after the action") { Text("\(model.postSeconds, format: .number) s") }
                    }
                }
            }
            Section {
                Toggle("Allow browser cameras", isOn: $model.allowsBrowsers)
                if model.allowsBrowsers {
                    Picker("Picture", selection: $model.picture) {
                        Text("Smooth: 60 fps, 720p if needed").tag(PictureMode.smooth)
                        Text("Sharp: 1080p, 30 fps if needed").tag(PictureMode.sharp)
                    }
                    Button("Reload Pages on All Phones", action: model.reloadBrowsers)
                        .help("Pages also reload by themselves when they are out of date or stop sending video")
                }
            } header: {
                Text("Browser Cameras")
            } footer: {
                Text("The Mac lowers size, frame rate and bitrate by itself when the network or a phone cannot keep up. The picture setting is for browsers: the FormGrid app on iPhone always sends 1080p and is more exact.")
            }
            Section {
                Toggle("Allow agents to control FormGrid", isOn: $allowsAgents)
                if allowsAgents {
                    LabeledContent("Add to the settings of the agent") {
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(agentServer, forType: .string)
                        }
                    }
                    Text(agentServer).font(.callout.monospaced()).textSelection(.enabled)
                }
            } header: {
                Text("Agents")
            } footer: {
                Text("A program on this Mac that speaks MCP can then see your cameras and takes, record, change drawings and settings, and move takes to the Trash. What it sees may leave this Mac: that depends on the program.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
    }
}
