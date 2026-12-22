import Foundation

/// One agent, as `agents/<id>/agent.json` has it: the ACP registry's own format
/// (github.com/agentclientprotocol/registry), with only the fields Sesh reads.
public struct Entry: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var version: String
    public var description: String
    public var repository: String?
    public var website: String?
    public var authors: [String]?
    public var license: String?
    public var icon: String?
    public var distribution: Distribution

    public struct Distribution: Codable, Sendable, Equatable {
        /// By platform: `darwin-aarch64`, `linux-x86_64`, …
        public var binary: [String: Build]?
        public var npx: Package?
        public var uvx: Package?
        public init(binary: [String: Build]? = nil, npx: Package? = nil, uvx: Package? = nil) {
            (self.binary, self.npx, self.uvx) = (binary, npx, uvx)
        }
    }

    public struct Build: Codable, Sendable, Equatable {
        public var archive: String
        public var cmd: String
        public var args: [String]?
        public var env: [String: String]?
        public var sha256: String?
        public init(archive: String, cmd: String, args: [String]? = nil, env: [String: String]? = nil, sha256: String? = nil) {
            (self.archive, self.cmd, self.args, self.env, self.sha256) = (archive, cmd, args, env, sha256)
        }
    }

    public struct Package: Codable, Sendable, Equatable {
        /// With its version: `@scope/name@1.2.3`, `name==1.2.3`.
        public var package: String
        public var args: [String]?
        public var env: [String: String]?
        public init(package: String, args: [String]? = nil, env: [String: String]? = nil) {
            (self.package, self.args, self.env) = (package, args, env)
        }
    }

    public init(
        id: String, name: String, version: String, description: String, repository: String? = nil, website: String? = nil,
        authors: [String]? = nil, license: String? = nil, icon: String? = nil, distribution: Distribution
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.repository = repository
        self.website = website
        self.authors = authors
        self.license = license
        self.icon = icon
        self.distribution = distribution
    }
}

/// What we know about an entry that the registry's format has no place for (`sesh.json`).
public struct Notes: Codable, Sendable, Equatable {
    /// Packaged by someone other than the agent's maker. Sesh says so, and asks before installing it.
    public var community: Bool?
    /// Where the entry came from: usually a pull request on the ACP registry.
    public var from: String?
    /// Why a person let in an entry whose download can't be tied to its repo or site by itself.
    public var vouched: String?
    /// The program it drives, when neither its id nor its build says: a machine that has it offers this agent.
    public var program: String?
    public init(community: Bool? = nil, from: String? = nil, vouched: String? = nil, program: String? = nil) {
        (self.community, self.from, self.vouched, self.program) = (community, from, vouched, program)
    }
}

/// The names an entry gives, which become folders and arguments on people's machines. seshd
/// has the same rules (`ACPRegistry.isPlainName`) and skips what breaks them.
public enum Names {
    /// Letters, digits, `.`, `_`, `+` and `-`, starting with a letter or digit.
    public static func isPlain(_ name: some StringProtocol) -> Bool {
        guard let first = name.first, first.isASCII, first.isLetter || first.isNumber else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._+-".contains($0)) }
    }

    /// `@scope/name@1.2.3` → `@scope/name`, `1.2.3`. Nil for anything that isn't exactly that.
    public static func npm(_ spec: String) -> (name: String, version: String)? {
        let start = spec.hasPrefix("@") ? spec.index(after: spec.startIndex) : spec.startIndex
        guard let at = spec[start...].firstIndex(of: "@") else { return nil }
        let (name, version) = (String(spec[..<at]), String(spec[spec.index(after: at)...]))
        guard isPlain(version), version.first?.isNumber == true else { return nil }
        if name.hasPrefix("@") {
            let parts = name.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ isPlain($0) }) else { return nil }
        } else if !isPlain(name) {
            return nil
        }
        return (name, version)
    }

    /// `name[extra]==1.2.3` or `name@1.2.3` → `name`, `[extra]`, `1.2.3`.
    public static func pypi(_ spec: String) -> (name: String, extras: String, separator: String, version: String)? {
        guard let mark = spec.range(of: "==") ?? spec.range(of: "@") else { return nil }
        var name = spec[..<mark.lowerBound]
        let version = String(spec[mark.upperBound...])
        guard isPlain(version), version.first?.isNumber == true else { return nil }
        var extras = ""
        if let open = name.firstIndex(of: "[") {
            extras = String(name[open...])
            guard extras.hasSuffix("]") else { return nil }
            guard extras.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false).allSatisfy({ isPlain($0) }) else { return nil }
            name = name[..<open]
        }
        return isPlain(name) ? (String(name), extras, String(spec[mark]), version) : nil
    }

    /// `https://github.com/Owner/repo.git` → `owner`, `repo`.
    public static func github(_ url: String?) -> (owner: String, repo: String)? {
        guard let url, let host = url.range(of: "github.com", options: .caseInsensitive) else { return nil }
        let before = url[..<host.lowerBound]
        guard before.isEmpty || before.hasSuffix("//") || before.hasSuffix("@") || before.hasSuffix("www.") else { return nil }
        let parts = url[host.upperBound...].drop { $0 == "/" || $0 == ":" }.split(whereSeparator: { "/#?".contains($0) })
        guard parts.count >= 2 else { return nil }
        let repo = parts[1].hasSuffix(".git") ? parts[1].dropLast(4) : parts[1]
        return (parts[0].lowercased(), repo.lowercased())
    }

    /// The words of a name, for telling whose agent it says it is: `Hermes-Agent` → `hermes`, `agent`.
    public static func words(_ name: String) -> Set<String> {
        Set(name.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init))
    }

    /// `1.2.3` by its numbers; nil for a prerelease or anything else.
    public static func release(_ version: String) -> [Int]? {
        let core = version.hasPrefix("v") ? version.dropFirst() : version[...]
        let numbers = core.split(separator: "+", maxSplits: 1)[0].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        return numbers.isEmpty || numbers.contains(nil) ? nil : numbers.compactMap(\.self)
    }

    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let a = release(candidate) else { return false }
        guard let b = release(current) else { return true }
        for index in 0..<max(a.count, b.count) {
            let (x, y) = (index < a.count ? a[index] : 0, index < b.count ? b[index] : 0)
            if x != y { return x > y }
        }
        return false
    }
}
