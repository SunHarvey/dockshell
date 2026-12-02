import DockShellInfrastructure
import Foundation

enum ReleaseUpdateVerification {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func run() async throws {
        let name = "DockShell-0.10.0-arm64.dmg"
        let download = "https://github.com/SunHarvey/dockshell/releases/download/v0.10.0/" + name
        let asset = ["name": name, "state": "uploaded", "browser_download_url": download]
        let published = try release(assets: [asset])
        let checker = stub(published)
        guard try await checker.check(currentVersion: "0.9.12") == .available(version: "0.10.0", downloadURL: URL(string: download)),
              try await checker.check(currentVersion: "0.10.0") == .upToDate,
              try await checker.check(currentVersion: "1.0.0") == .upToDate else {
            throw Failure("Release checks must compare all version components numerically and offer upgrades only")
        }

        for overrides in [
            ["name": "unrelated.dmg"],
            ["state": "new"],
            ["browser_download_url": "https://example.invalid/" + name],
            ["browser_download_url": download.replacingOccurrences(of: "/v0.10.0/", with: "/v0.9.0/")]
        ] {
            let unavailable = asset.merging(overrides) { _, value in value }
            let response = try release(assets: [unavailable])
            guard try await stub(response).check(currentVersion: "0.9.0") == .available(version: "0.10.0", downloadURL: nil) else {
                throw Failure("An unusable release asset was offered for download")
            }
        }
        guard try await stub(release(assets: [])).check(currentVersion: "0.9.0") == .available(version: "0.10.0", downloadURL: nil) else {
            throw Failure("A published upgrade with no installer should still be reported")
        }

        try await expectFailure(checker, current: "unknown", reason: "invalid installed version")
        try await expectFailure(stub(release(tag: "v0.10", assets: [])), reason: "invalid release tag")
        try await expectFailure(stub(release(prerelease: true, assets: [])), reason: "prerelease")
        try await expectFailure(stub(release(draft: true, assets: [])), reason: "draft")
        try await expectFailure(stub(Data("not JSON".utf8)), reason: "malformed metadata")
        for status in [403, 404, 500] {
            try await expectFailure(stub(published, status: status), reason: "HTTP \(status)")
        }
        let offline = GitHubReleaseChecker { _ in throw URLError(.notConnectedToInternet) }
        try await expectFailure(offline, reason: "offline transport")
        print("PASS release updates: numeric stable versions, matching official arm64 installer, missing asset fallback and failed checks")
    }

    private static func release(tag: String = "v0.10.0", prerelease: Bool = false, draft: Bool = false,
                                assets: [[String: String]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["tag_name": tag, "prerelease": prerelease, "draft": draft, "assets": assets])
    }

    private static func stub(_ data: Data, status: Int = 200) -> GitHubReleaseChecker {
        GitHubReleaseChecker { request in
            guard let url = request.url,
                  url.absoluteString == "https://api.github.com/repos/SunHarvey/dockshell/releases/latest",
                  request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil,
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
                throw Failure("Expected an anonymous request to the DockShell latest Release API")
            }
            return (data, response)
        }
    }

    private static func expectFailure(_ checker: GitHubReleaseChecker, current: String = "0.9.0", reason: String) async throws {
        do { _ = try await checker.check(currentVersion: current) }
        catch { return }
        throw Failure("Update check unexpectedly succeeded for \(reason)")
    }
}
