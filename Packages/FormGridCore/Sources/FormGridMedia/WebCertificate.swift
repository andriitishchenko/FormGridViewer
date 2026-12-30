#if os(macOS)
import CryptoKit
import Foundation
import Security

/// This Mac's own certificate authority. A phone that has installed its root certificate once accepts every later
/// certificate of the camera page without a warning, so those can be replaced unnoticed.
///
/// The root is limited to local names and private addresses. Even a stolen key cannot imitate a site on the internet.
struct WebAuthority: Codable, Equatable {
    static let validity: TimeInterval = 3650 * 24 * 3600
    /// Longer than a page certificate lives, so the root never ends before what it signed.
    static let renewalMargin: TimeInterval = 400 * 24 * 3600

    var version = 1
    var expiresAt: Date
    var keyPEM: String
    var certificate: Data

    enum CodingKeys: String, CodingKey {
        case version, expiresAt = "expires_at", keyPEM = "key_pem", certificate
    }

    /// SHA-256 as phones show it in the details of a certificate.
    var fingerprint: String {
        SHA256.hash(data: certificate).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    var secCertificate: SecCertificate? { SecCertificateCreateWithData(nil, certificate as CFData) }

    /// Reads the stored root. It is replaced only when it is missing, damaged or ends soon, because every phone then has
    /// to install the new one.
    static func load(from file: URL, now: Date) throws -> WebAuthority {
        if let stored: WebAuthority = PrivateFile.read(file), stored.expiresAt.timeIntervalSince(now) > renewalMargin,
           makeIdentity(keyPEM: stored.keyPEM, certificate: stored.certificate) != nil { return stored }

        let key = P256.Signing.PrivateKey()
        // The mark tells the roots of several Macs apart in the phone's settings.
        let mark = SHA256.hash(data: key.publicKey.x963Representation).prefix(2).map { String(format: "%02X", $0) }.joined()
        let certificate = try OpenSSL.withFile("""
        [req]
        distinguished_name = subject
        x509_extensions = extensions
        prompt = no
        [subject]
        CN = FormGrid \(mark)
        [extensions]
        basicConstraints = critical,CA:TRUE,pathlen:0
        keyUsage = critical,keyCertSign,cRLSign
        subjectKeyIdentifier = hash
        nameConstraints = critical,\(LocalScope.constraints)

        """) { configuration in
            try OpenSSL.run(["req", "-x509", "-new", "-key", "/dev/stdin", "-sha256", "-config", configuration,
                             "-days", "\(Int(validity / 86_400))", "-outform", "DER"], input: key.pemRepresentation)
        }
        let fresh = WebAuthority(expiresAt: now.addingTimeInterval(validity), keyPEM: key.pemRepresentation, certificate: certificate)
        guard makeIdentity(keyPEM: fresh.keyPEM, certificate: certificate) != nil else {
            throw MediaError("The new root certificate is not usable")
        }
        try PrivateFile.write(fresh, to: file)
        return fresh
    }
}

/// The HTTPS certificate of the camera page with its private key. Browsers give a page the camera only over HTTPS, and
/// no public authority issues certificates for `localhost` or addresses of a home network.
struct WebCertificate: Codable, Equatable {
    /// Apple accepts at most 825 days.
    static let validity: TimeInterval = 365 * 24 * 3600
    /// Replaced this long before the end, so an open page never meets an expired certificate.
    static let renewalMargin: TimeInterval = 30 * 24 * 3600
    static let loopback = ["localhost", "127.0.0.1", "::1"]
    private static let maxHosts = 16

    var version = 2
    var hosts: [String]
    var issuedAt: Date
    var expiresAt: Date
    var keyPEM: String
    var certificate: Data
    /// Fingerprint of the root that signed it.
    var authority: String

    enum CodingKeys: String, CodingKey {
        case version, hosts, issuedAt = "issued_at", expiresAt = "expires_at", keyPEM = "key_pem", certificate, authority
    }

    var identity: SecIdentity? { makeIdentity(keyPEM: keyPEM, certificate: certificate) }

    private func isGood(for needed: [String], authority root: WebAuthority, now: Date) -> Bool {
        authority == root.fingerprint
            && expiresAt.timeIntervalSince(now) > Self.renewalMargin
            // Otherwise the Mac's clock was moved back.
            && issuedAt.timeIntervalSince(now) < 24 * 3600
            && Set(needed).isSubset(of: hosts)
            && identity != nil
    }

    /// Reads the stored certificate and replaces it when it is missing, damaged, about to expire, signed by another root
    /// or does not cover `hosts`. Earlier addresses are kept, so moving between two networks does not replace it each time.
    static func load(from file: URL, authority: WebAuthority, hosts: [String], now: Date) throws -> WebCertificate {
        let stored: WebCertificate? = PrivateFile.read(file)
        // One address the root may not sign would spoil the certificate for all others.
        let needed = loopback + hosts.filter { !loopback.contains($0) && LocalScope.contains($0) }
        if let stored, stored.isGood(for: needed, authority: authority, now: now) { return stored }

        let earlier = (stored?.hosts ?? []).filter { !needed.contains($0) && LocalScope.contains($0) }
        let fresh = try make(hosts: Array((needed + earlier).prefix(max(maxHosts, needed.count))), authority: authority, now: now)
        guard fresh.identity != nil else { throw MediaError("The new certificate is not usable") }
        try PrivateFile.write(fresh, to: file)
        return fresh
    }

    private static func make(hosts: [String], authority: WebAuthority, now: Date) throws -> WebCertificate {
        guard let root = authority.secCertificate else { throw MediaError("The root certificate is not usable") }
        let rootPEM = "-----BEGIN CERTIFICATE-----\n"
            + (SecCertificateCopyData(root) as Data).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END CERTIFICATE-----\n"
        let names = hosts.map { (LocalScope.isAddress($0) ? "IP:" : "DNS:") + $0 }.joined(separator: ",")
        let key = P256.Signing.PrivateKey()
        let request = try OpenSSL.withFile("""
        [req]
        distinguished_name = subject
        prompt = no
        [subject]
        CN = FormGrid camera page

        """) { try OpenSSL.run(["req", "-new", "-key", "/dev/stdin", "-sha256", "-config", $0], input: key.pemRepresentation) }
        // Positive and without a leading zero byte.
        let serial = "4" + (0..<31).map { _ in String(Int.random(in: 0..<16), radix: 16) }.joined()

        let certificate = try OpenSSL.withFile(String(decoding: request, as: UTF8.self)) { request in
            try OpenSSL.withFile(rootPEM) { root in
                try OpenSSL.withFile("""
                basicConstraints = critical,CA:FALSE
                keyUsage = critical,digitalSignature
                extendedKeyUsage = serverAuth
                authorityKeyIdentifier = keyid
                subjectAltName = \(names)

                """) { extensions in
                    try OpenSSL.run(["x509", "-req", "-in", request, "-CA", root, "-CAkey", "/dev/stdin",
                                     "-set_serial", "0x\(serial)", "-sha256", "-days", "\(Int(validity / 86_400))",
                                     "-extfile", extensions, "-outform", "DER"], input: authority.keyPEM)
                }
            }
        }
        return WebCertificate(hosts: hosts, issuedAt: now, expiresAt: now.addingTimeInterval(validity),
                              keyPEM: key.pemRepresentation, certificate: certificate, authority: authority.fingerprint)
    }
}

/// Nil when the key does not belong to the certificate. Nothing is stored in the keychain, which would ask for permission
/// again after every rebuild of the app.
private func makeIdentity(keyPEM: String, certificate: Data) -> SecIdentity? {
    guard let key = try? P256.Signing.PrivateKey(pemRepresentation: keyPEM),
          let certificate = SecCertificateCreateWithData(nil, certificate as CFData),
          let secKey = SecKeyCreateWithData(key.x963Representation as CFData, [
              kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate
          ] as CFDictionary, nil) else { return nil }
    return SecIdentityCreate(nil, certificate, secKey)
}

/// What the root certificate may sign: this computer, `.local` names and private networks (RFC 1918).
enum LocalScope {
    static let constraints = [
        "DNS:localhost", "DNS:local", "IP:127.0.0.0/255.0.0.0", "IP:10.0.0.0/255.0.0.0", "IP:172.16.0.0/255.240.0.0",
        "IP:192.168.0.0/255.255.0.0", "IP:0:0:0:0:0:0:0:1/FFFF:FFFF:FFFF:FFFF:FFFF:FFFF:FFFF:FFFF"
    ].map { "permitted;\($0)" }.joined(separator: ",")

    static func isAddress(_ host: String) -> Bool { host == "::1" || octets(host) != nil }

    /// Also keeps anything but a plain name or address out of the `openssl` configuration.
    static func contains(_ host: String) -> Bool {
        if host == "::1" || host == "localhost" { return true }
        if let octets = octets(host) {
            return octets[0] == 127 || octets[0] == 10 || (octets[0] == 172 && 16...31 ~= octets[1])
                || (octets[0] == 192 && octets[1] == 168)
        }
        return host.hasSuffix(".local") && host.count > 6 && host.utf8.allSatisfy {
            UInt8(ascii: "a")...UInt8(ascii: "z") ~= $0 || UInt8(ascii: "A")...UInt8(ascii: "Z") ~= $0
                || UInt8(ascii: "0")...UInt8(ascii: "9") ~= $0 || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: ".")
        }
    }

    private static func octets(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        return parts.count == 4 && !parts.contains(nil) ? parts.compactMap { $0 } : nil
    }
}

/// JSON files with private keys that only this user can read.
private enum PrivateFile {
    static func read<T: Decodable>(_ file: URL) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: file)).flatMap { try? decoder.decode(T.self, from: $0) }
    }

    static func write(_ value: some Encodable, to file: URL) throws {
        let files = FileManager.default, folder = file.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Private from the first byte: the permissions are set before the key is written.
        let draft = folder.appending(path: ".\(UUID().uuidString)")
        guard files.createFile(atPath: draft.path, contents: try encoder.encode(value), attributes: [.posixPermissions: 0o600])
        else { throw MediaError("The certificate could not be saved") }
        do { _ = try files.replaceItemAt(file, withItemAt: draft) } catch {
            try? files.removeItem(at: draft)
            throw error
        }
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// The system has no public function that issues certificates, but macOS comes with `openssl`. Private keys go to it
/// through a pipe; only public parts are written to temporary files.
private enum OpenSSL {
    static func withFile<T>(_ text: String, _ body: (String) throws -> T) throws -> T {
        let file = FileManager.default.temporaryDirectory.appending(path: "formgrid-\(UUID().uuidString)")
        try Data(text.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try body(file.path)
    }

    static func run(_ arguments: [String], input text: String) throws -> Data {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try input.fileHandleForWriting.close()
        let result = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !result.isEmpty else {
            throw MediaError("The certificate could not be created", status: process.terminationStatus)
        }
        return result
    }
}
#endif
