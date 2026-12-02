import Foundation

/// Reads the public release metadata used by DockShell's manual update command.
public struct GitHubReleaseChecker: Sendable {
    public enum Result: Equatable, Sendable {
        case upToDate
        case available(version: String, downloadURL: URL?)
    }

    public static let releasesURL = URL(string: "https://github.com/SunHarvey/dockshell/releases/latest")!
    private static let endpoint = URL(string: "https://api.github.com/repos/SunHarvey/dockshell/releases/latest")!
    private let load: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public init() {
        self.init { request in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            configuration.timeoutIntervalForResource = 20
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            return try await session.data(for: request)
        }
    }

    public init(load: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.load = load
    }

    public func check(currentVersion: String) async throws -> Result {
        let installed = try Self.versionComponents(currentVersion)
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DockShell", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await load(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease, release.tagName.hasPrefix("v") else {
            throw URLError(.cannotParseResponse)
        }
        let version = String(release.tagName.dropFirst())
        let latest = try Self.versionComponents(version)
        guard installed.lexicographicallyPrecedes(latest) else { return .upToDate }

        let filename = "DockShell-\(version)-arm64.dmg"
        let installer = Self.releasesURL.deletingLastPathComponent()
            .appendingPathComponent("download").appendingPathComponent(release.tagName).appendingPathComponent(filename)
        let hasInstaller = release.assets.contains {
            $0.name == filename && $0.state == "uploaded" && $0.downloadURL == installer.absoluteString
        }
        return .available(version: version, downloadURL: hasInstaller ? installer : nil)
    }

    /// Matches the three canonical numeric components accepted by Scripts/dmg-name.sh.
    private static func versionComponents(_ version: String) throws -> [UInt] {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw URLError(.cannotParseResponse) }
        return try parts.map { part in
            guard part == "0" || part.first != "0",
                  part.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt(part) else {
                throw URLError(.cannotParseResponse)
            }
            return number
        }
    }

    private struct Release: Decodable {
        let tagName: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case draft, prerelease, assets
        }

        struct Asset: Decodable {
            let name: String
            let state: String
            let downloadURL: String

            enum CodingKeys: String, CodingKey {
                case name, state
                case downloadURL = "browser_download_url"
            }
        }
    }
}
