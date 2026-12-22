import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Fetches from npm, PyPI, GitHub and OSV.
public struct Web: Sendable {
    /// For GitHub's API only (`GITHUB_TOKEN`), which allows few requests without one.
    var token: String?
    public init(token: String? = ProcessInfo.processInfo.environment["GITHUB_TOKEN"]) { self.token = token }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
        public init(description: String) { self.description = description }
    }

    public func data(_ url: String, body: Data? = nil) async throws -> Data {
        guard let address = URL(string: url), address.scheme == "https" else { throw Failure(description: "\(url) isn't an https URL") }
        var last: any Error = Failure(description: url)
        var wait = 0
        for attempt in 0..<4 {
            if attempt > 0 { try await Task.sleep(for: .seconds(max(wait, 2 * attempt))) }
            var request = URLRequest(url: address, timeoutInterval: 120)
            request.setValue("agent-list", forHTTPHeaderField: "User-Agent")
            if let body {
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            if let token, address.host == "api.github.com" { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            do {
                let (data, response) = try await URLSession.shared.data(for: request, delegate: StaysSignedIn())
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { return data }
                last = Failure(description: "\(url): HTTP \(status)")
                // GitHub says 403 to many requests at once, and when to come back.
                let isBusy = status == 429 || (status == 403 && address.host == "api.github.com")
                guard status >= 500 || isBusy else { throw last }
                if isBusy { wait = min((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? 30, 90) }
            } catch let failure as Failure {
                throw failure
            } catch {
                last = error
            }
        }
        throw last
    }

    public func json<T: Decodable>(_ type: T.Type, _ url: String, body: Data? = nil) async throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = Web.date(text) else { throw Failure(description: "\(text) isn't a date") }
            return date
        }
        return try decoder.decode(type, from: try await data(url, body: body))
    }

    static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // MARK: - What each answers

    struct Npm: Decodable {
        struct Version: Decodable {
            struct Repository: Decodable {
                var url: String?
                init(from decoder: Decoder) throws {
                    if let text = try? decoder.singleValueContainer().decode(String.self) { url = text; return }
                    enum Key: CodingKey { case url }
                    url = try? decoder.container(keyedBy: Key.self).decodeIfPresent(String.self, forKey: .url)
                }
            }
            var repository: Repository?
            var hasInstallScript: Bool?
        }
        /// Each version, with its deprecation notice dropped.
        var versions: [String: Version]
        var time: [String: String]
        var tags: [String: String]
        enum CodingKeys: String, CodingKey { case versions, time, tags = "dist-tags" }
    }

    func npm(_ name: String) async throws -> Npm {
        try await json(Npm.self, "https://registry.npmjs.org/" + name.replacingOccurrences(of: "/", with: "%2f"))
    }

    struct PyPI: Decodable {
        struct Info: Decodable {
            var version: String
            var home_page: String?
            var project_urls: [String: String]?
        }
        struct File: Decodable {
            var upload_time_iso_8601: Date
            var yanked: Bool?
        }
        var info: Info
        var releases: [String: [File]]
    }

    func pypi(_ name: String) async throws -> PyPI { try await json(PyPI.self, "https://pypi.org/pypi/\(name)/json") }

    struct Repo: Decodable {
        var full_name: String
        var created_at: Date
        var stargazers_count: Int
        var archived: Bool
        var fork: Bool
    }

    func repo(_ owner: String, _ name: String) async throws -> Repo { try await json(Repo.self, "https://api.github.com/repos/\(owner)/\(name)") }

    struct Release: Decodable {
        struct Asset: Decodable {
            var name: String
            var digest: String?
            var browser_download_url: String
        }
        var tag_name: String
        var draft: Bool
        var prerelease: Bool
        var published_at: Date?
        var assets: [Asset]
    }

    func releases(_ owner: String, _ name: String) async throws -> [Release] {
        try await json([Release].self, "https://api.github.com/repos/\(owner)/\(name)/releases?per_page=40")
    }

    func release(_ owner: String, _ name: String, tag: String) async throws -> Release {
        let tag = tag.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? tag
        return try await json(Release.self, "https://api.github.com/repos/\(owner)/\(name)/releases/tags/\(tag)")
    }

    /// Whether npm itself checked that this version was built from `owner`'s repo (a provenance attestation).
    func hasProvenance(_ name: String, version: String, owner: String) async throws -> Bool {
        struct Reply: Decodable {
            struct Attestation: Decodable {
                struct Bundle: Decodable { struct Envelope: Decodable { var payload: String }; var dsseEnvelope: Envelope? }
                var predicateType: String
                var bundle: Bundle
            }
            var attestations: [Attestation]
        }
        let reply: Reply
        do { reply = try await json(Reply.self, "https://registry.npmjs.org/-/npm/v1/attestations/\(name.replacingOccurrences(of: "/", with: "%2f"))@\(version)") }
        catch let failure as Failure where failure.description.hasSuffix("HTTP 404") { return false }
        return reply.attestations.contains { attestation in
            guard attestation.predicateType.hasPrefix("https://slsa.dev/provenance"), let payload = attestation.bundle.dsseEnvelope.flatMap({ Data(base64Encoded: $0.payload) }) else { return false }
            return String(decoding: payload, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/").lowercased().contains("https://github.com/\(owner)/")
        }
    }

    /// Whether the repo itself names the package: in a manifest (`package.json`, `pyproject.toml`, …)
    /// or a command in its README. A package says whose it is; only this says the repo agrees.
    enum Said { case inReadme, inManifest, no }
    func repoNames(_ package: String, owner: String, repo: String) async throws -> Said {
        struct Tree: Decodable { struct Item: Decodable { var path: String; var type: String }; var tree: [Item] }
        let tree = try await json(Tree.self, "https://api.github.com/repos/\(owner)/\(repo)/git/trees/HEAD?recursive=1").tree.filter { $0.type == "blob" }
        let manifests: Set = ["package.json", "pyproject.toml", "setup.py", "setup.cfg"]
        func file(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }
        let paths = tree.map(\.path).filter { !$0.contains("node_modules/") }
        // The shallowest first, and those in a folder named like the package.
        let short = package.split(separator: "/").last.map { $0.lowercased() } ?? package
        func rank(_ path: String) -> Int { path.split(separator: "/").count - (path.lowercased().contains(short) ? 10 : 0) }
        let candidates = paths.filter { manifests.contains(file($0)) }.sorted { (rank($0), $0) < (rank($1), $1) }.prefix(40)
        for path in paths.filter({ !$0.contains("/") && $0.lowercased().hasPrefix("readme") }).prefix(3) + candidates {
            let escaped = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            guard let text = try? await data("https://raw.githubusercontent.com/\(owner)/\(repo)/HEAD/\(escaped)") else { continue }
            if Self.names(package, in: String(decoding: text, as: UTF8.self), manifest: manifests.contains(file(path))) { return manifests.contains(file(path)) ? .inManifest : .inReadme }
        }
        return .no
    }

    /// What a page shows, tags dropped, so an install command split over spans still reads as one.
    static func text(ofPage page: Data) -> String {
        String(decoding: page, as: UTF8.self).replacingOccurrences(of: "<(/?(p|div|li|pre|br|tr|h[1-6])\\b)[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&#x40;", with: "@").replacingOccurrences(of: "&#64;", with: "@")
    }

    /// A manifest's own `name`, or a README's install command.
    static func names(_ package: String, in text: String, manifest: Bool) -> Bool {
        // PyPI reads `-`, `_` and `.` as the same.
        let name = NSRegularExpression.escapedPattern(for: package.lowercased()).replacingOccurrences(of: "\\-", with: "-")
            .replacingOccurrences(of: "[-_]|\\\\\\.", with: "[-_.]", options: .regularExpression)
        let pattern = manifest
            ? "(^|[\\s{,(])[\"']?name[\"']?\\s*[:=]\\s*[\"']?\(name)[\"'\\s,)]"
            : "(npm|npx|pnpm|bun|bunx|yarn|pip|pip3|pipx|uv|uvx)\\s[^\\n`]*(?<![\\w./@-])\(name)(?![\\w./-])"
        return (text.lowercased() + "\n").range(of: pattern, options: .regularExpression) != nil
    }

    /// Known-malicious reports for a package version (OSV's `MAL-…`).
    func malware(_ name: String, ecosystem: String, version: String) async throws -> [String] {
        struct Reply: Decodable {
            struct Report: Decodable { var id: String }
            var vulns: [Report]?
        }
        let body = try JSONSerialization.data(withJSONObject: ["version": version, "package": ["name": name, "ecosystem": ecosystem]])
        return try await json(Reply.self, "https://api.osv.dev/v1/query", body: body).vulns?.map(\.id).filter { $0.hasPrefix("MAL-") } ?? []
    }
}

/// A renamed repo's API address redirects, and the redirect would leave the token behind. It goes
/// along only within GitHub's API; nothing is followed off https.
private final class StaysSignedIn: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard request.url?.scheme == "https" else { return completionHandler(nil) }
        var request = request
        let sameHost = request.url?.host == "api.github.com" && task.originalRequest?.url?.host == "api.github.com"
        request.setValue(sameHost ? task.originalRequest?.value(forHTTPHeaderField: "Authorization") : nil, forHTTPHeaderField: "Authorization")
        completionHandler(request)
    }
}

/// A GitHub release's file: `https://github.com/<owner>/<repo>/releases/download/<tag>/<file>`.
public struct ReleaseFile: Equatable, Sendable {
    public var owner: String, repo: String, tag: String, file: String
    public init?(_ url: String) {
        let parts = url.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // https: github.com owner repo releases download tag file
        guard parts.count == 8, parts[0] == "https:", parts[1] == "github.com", parts[4] == "releases", parts[5] == "download" else { return nil }
        (owner, repo, tag, file) = (parts[2], parts[3], parts[6].removingPercentEncoding ?? parts[6], parts[7])
    }
}
