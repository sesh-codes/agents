import Foundation

/// Moves Sesh's built-in adapters to releases that behave like the ones Sesh was written against.
public struct AdapterUpdates: Sendable {
    public var web: Web
    public var now: Date
    public init(web: Web, now: Date = .now) { (self.web, self.now) = (web, now) }

    /// Both come from this GitHub owner's repos, built there: npm's own attestation says so.
    static let owner = "agentclientprotocol"

    /// The newest release after `adapter.version` that's been out long enough, and the Claude Code
    /// inside it.
    public func candidate(_ adapter: Adapter) async throws -> Adapter? {
        guard let name = Names.npm("\(adapter.package)@\(adapter.version)")?.name else { throw Web.Failure(description: "\(adapter.package) isn't an npm package") }
        let package = try await web.npm(name)
        guard let version = Updater(web: web, now: now).newest(
            package.versions.keys.filter { Names.release($0) != nil }.map { ($0, package.time[$0].flatMap(Web.date)) }, current: adapter.version, ceiling: package.tags["latest"]
        ), Names.release(version) != nil else { return nil }
        var next = adapter
        next.version = version
        try await verify(&next)
        return next
    }

    /// Checks what can be checked without running it, and fills in `bundles` and `checksums`.
    public func verify(_ adapter: inout Adapter) async throws {
        guard Names.release(adapter.version) != nil else { throw Web.Failure(description: "\(adapter.version) isn't a plain release") }
        let published = try await web.npm(adapter.package).time[adapter.version].flatMap(Web.date)
        guard let published, now.timeIntervalSince(published) >= Checks.versionAge else { throw Web.Failure(description: "\(adapter.package) \(adapter.version) hasn't been out 2 days") }
        guard try await web.hasProvenance(adapter.package, version: adapter.version, owner: Self.owner) else {
            throw Web.Failure(description: "npm doesn't attest that \(adapter.package) \(adapter.version) was built in \(Self.owner)'s repo")
        }
        if adapter.checksums != nil {
            let name = adapter.package.split(separator: "/").last.map(String.init) ?? adapter.package
            adapter.checksums = try Adapter.checksums(try await web.release(Self.owner, name, tag: "v\(adapter.version)").assets, of: name)
        }
        guard adapter.bundles != nil else { return }
        struct Manifest: Decodable { var dependencies: [String: String]?; var claudeCodeVersion: String? }
        func manifest(_ name: String, _ version: String) async throws -> Manifest {
            try await web.json(Manifest.self, "https://registry.npmjs.org/\(name.replacingOccurrences(of: "/", with: "%2f"))/\(version)")
        }
        let sdk = "@anthropic-ai/claude-agent-sdk"
        guard let version = try await manifest(adapter.package, adapter.version).dependencies?[sdk], Names.release(version) != nil,
              let bundles = try await manifest(sdk, version).claudeCodeVersion, Names.release(bundles) != nil else {
            throw Web.Failure(description: "Can't tell which Claude Code is in \(adapter.package) \(adapter.version)")
        }
        adapter.bundles = bundles
    }

    public struct Comparison: Sendable {
        public var problems: [String]
        public var news: [String]
    }

    /// Both versions through the same session, twice each: what differs between two runs of the
    /// same one is chance, and doesn't count.
    public func compare(_ kind: String, _ adapter: Adapter, with version: String, needs: String?) async throws -> Comparison {
        func run(_ version: String, needs: String?) async throws -> Shape {
            let rehearsal = Rehearsal(kind: kind, package: adapter.package, version: version, needs: needs)
            return try await withCheckedThrowingContinuation { done in
                Thread.detachNewThread { done.resume(with: Result { try rehearsal.perform() }) }
            }
        }
        async let runs = (run(adapter.baseline, needs: nil), run(adapter.baseline, needs: nil))
        async let newRuns = (run(version, needs: needs), run(version, needs: needs))
        let ((old, again), (new, newAgain)) = try await (runs, newRuns)
        let both = new.union(newAgain)
        return .init(problems: Shape.problems(old: old, also: again, new: both), news: Shape.news(old: old, also: again, new: both))
    }
}
