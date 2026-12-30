import Foundation
import Testing
@testable import FormGridCore

private func answer(tag: String, asset: String, digest: String? = "sha256:AB12") -> Data {
    let digest = digest.map { "\"\($0)\"" } ?? "null"
    return Data(#"{"tag_name":"\#(tag)","assets":[{"name":"\#(asset)","digest":\#(digest),"browser_download_url":"https://example.com/a.pkg"}]}"#.utf8)
}

@Test func readsReleaseWithItsInstaller() throws {
    let release = try AppRelease(github: answer(tag: "v1.10.0", asset: "FormGrid-1.10.0.pkg"))
    #expect(release.version == "1.10.0" && release.sha256 == "ab12")
    #expect(release.isNewer(than: "1.9.9") && release.isNewer(than: "1.9"))
    #expect(!release.isNewer(than: "1.10") && !release.isNewer(than: "2") && !release.isNewer(than: ""))
    for bad in [answer(tag: "v1.0", asset: "FormGrid-1.1.pkg"), answer(tag: "v1.0", asset: "FormGrid-1.0.pkg", digest: nil),
                answer(tag: "../1", asset: "FormGrid-../1.pkg"), Data("[]".utf8)] {
        #expect(throws: AppRelease.Problem.self) { _ = try AppRelease(github: bad) }
    }
}

@Test func acceptsInstallersOnlyOfTheSameTeam() {
    let report = """
        Package "a.pkg":
           Status: signed by a developer certificate issued by Apple for distribution
           Certificate Chain:
            1. Developer ID Installer: Example (ABCDE12345)
            2. Developer ID Certification Authority
        """
    #expect(AppRelease.isSigned(report, by: "ABCDE12345"))
    #expect(!AppRelease.isSigned(report, by: "OTHER") && !AppRelease.isSigned(report, by: ""))
    #expect(!AppRelease.isSigned(report.replacingOccurrences(of: "issued by Apple for distribution", with: "that is not trusted"), by: "ABCDE12345"))
}

@Test func refusesDamagedInstaller() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data("x".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let release = try AppRelease(github: answer(tag: "v1.0", asset: "FormGrid-1.0.pkg"))
    #expect(throws: AppRelease.Problem.self) { try release.check(file, team: "ABCDE12345") }
}
