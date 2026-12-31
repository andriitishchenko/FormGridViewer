import CryptoKit
import Foundation
import Network
import Security

/// Short code shown on the Mac and typed on each iPhone. It keys TLS, so other devices on the same
/// Wi-Fi can neither watch the video nor feed their own.
public struct PairingCode: Equatable, Sendable {
    // No characters that look alike.
    private static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    public static let length = 8
    public let value: String

    public init?(_ text: String) {
        let cleaned = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard cleaned.count == Self.length, cleaned.allSatisfy(Self.alphabet.contains) else { return nil }
        value = cleaned
    }

    public static func random() -> PairingCode {
        PairingCode(String((0..<length).map { _ in alphabet.randomElement()! }))!
    }

    public var formatted: String { "\(value.prefix(4))-\(value.suffix(4))" }

    /// Checks a browser's answer to `challenge`: HMAC-SHA256 in hex, keyed with the code. The code itself is never sent.
    func verifies(_ proof: String, of challenge: String) -> Bool {
        guard proof.utf8.count == 64 else { return false }
        var bytes: [UInt8] = []
        var rest = Substring(proof)
        while !rest.isEmpty {
            guard let byte = UInt8(rest.prefix(2), radix: 16) else { return false }
            bytes.append(byte)
            rest = rest.dropFirst(2)
        }
        return HMAC<SHA256>.isValidAuthenticationCode(bytes, authenticating: Data(challenge.utf8),
                                                      using: SymmetricKey(data: Data(value.utf8)))
    }

    static let serviceType = "_formgrid._tcp"

    func makeParameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let identity = Data("formgrid".utf8)
        let key = HMAC<SHA256>.authenticationCode(for: identity, using: SymmetricKey(data: Data(value.utf8)))
        let options = tls.securityProtocolOptions
        sec_protocol_options_add_pre_shared_key(options, Data(key).dispatchData, identity.dispatchData)
        sec_protocol_options_append_tls_ciphersuite(
            options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        // Lets a nearby iPhone connect directly over Wi-Fi when it shares no network with the Mac.
        parameters.includePeerToPeer = true
        return parameters
    }
}

private extension Data {
    var dispatchData: dispatch_data_t {
        withUnsafeBytes { DispatchData(bytes: $0) } as dispatch_data_t
    }
}
