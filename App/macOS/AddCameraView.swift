import FormGridCore
import FormGridMedia
import SwiftUI

/// Everything a new phone needs, and needs only once.
struct AddCameraView: View {
    @Bindable var model: StandModel
    @Environment(\.dismiss) private var dismiss
    @State private var way = Way.app
    /// Connected when the window opened, to notice the new one.
    @State private var before: Set<String>?

    private enum Way: String, CaseIterable { case app = "FormGrid App", browser = "Browser" }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Camera").font(.title2.bold())
            Picker("Connect with", selection: $way) {
                ForEach(Way.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            ScrollView {
                Group {
                    switch way {
                    case .app: app
                    case .browser: browser
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if let new = model.cameras.first(where: { $0.isOnline && before?.contains($0.camID) == false }) {
                    Label("\(model.title(new.camID)) is connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Waiting for a phone…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .onAppear { before = Set(model.cameras.filter(\.isOnline).map(\.camID)) }
    }

    private var app: some View {
        HStack(alignment: .top, spacing: 20) {
            QRImage(image: model.codeImage, size: 200)
            VStack(alignment: .leading, spacing: 10) {
                Text("Scan with the FormGrid app on iPhone").font(.headline)
                Text("Connect the iPhone to the Mac by cable, or use the same network, or keep them close to each other with Wi-Fi on.").foregroundStyle(.secondary)
                Text("Or type the code").foregroundStyle(.secondary)
                Text(model.code.formatted).font(.title2.monospaced().bold()).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var browser: some View {
        if model.allowsBrowsers {
            VStack(alignment: .leading, spacing: 16) {
                switch model.webState {
                case .running(let address):
                    HStack(alignment: .top, spacing: 20) {
                        QRImage(image: model.webImage, size: 200)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Scan with the camera of any phone").font(.headline)
                            Text("Phone and Mac must be on the same network. The browser warns about the address once: accept it.")
                                .foregroundStyle(.secondary)
                            Text("Or open this address and type the code \(model.code.formatted)").foregroundStyle(.secondary)
                            Text(address.page.absoluteString).font(.body.monospaced()).textSelection(.enabled)
                        }
                    }
                    CertificateGuide(address: address)
                case .failed(let error): Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                case .stopped: ProgressView()
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("Any phone can be a camera without the app").font(.headline)
                Text("The Mac then offers a page on the local network. Only phones with the code can send video.")
                    .foregroundStyle(.secondary)
                Button("Allow Browser Cameras") { model.allowsBrowsers = true }.buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct QRImage: View {
    let image: CGImage?
    let size: Double

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1)
                .interpolation(.none).resizable()
                .frame(width: size, height: size)
                .padding(10)
                .background(.white, in: .rect(cornerRadius: 8))
                .accessibilityLabel("QR code")
        }
    }
}

/// How to make a phone trust the page. Needed once per phone.
private struct CertificateGuide: View {
    let address: WebServer.Address

    var body: some View {
        DisclosureGroup("Remove the browser warning for good") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Accept the warning one time, open **Stop the certificate warning** at the bottom of the page and tap **Install Certificate**. It shows the remaining steps for that phone.")
                ShareLink("Send Certificate Another Way…", item: address.certificate)
                Text("A borrowed phone does not need it: accepting the warning is enough. The certificate is limited to local addresses and cannot vouch for sites on the internet. To be sure that the file is right, compare its SHA-256:")
                    .foregroundStyle(.secondary)
                Text(address.fingerprint).font(.callout.monospaced()).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
        }
    }
}
