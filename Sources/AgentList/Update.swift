import Foundation

/// Moves an entry to its newest release that has been out long enough, with fresh checksums.
public struct Updater: Sendable {
    public var web: Web
    public var now: Date
    public init(web: Web, now: Date = .now) { (self.web, self.now) = (web, now) }

    /// `entry` at its newest version, or as it is.
    public func updated(_ entry: Entry) async throws -> Entry {
        var entry = entry
        let ways = entry.distribution
        let old = entry.version
        if let npx = ways.npx, let (name, current) = Names.npm(npx.package) {
            let package = try await web.npm(name)
            let ceiling = package.tags["latest"]
            let version = newest(package.versions.keys.map { ($0, package.time[$0].flatMap(Web.date)) }, current: current, ceiling: ceiling)
            if let version {
                entry.distribution.npx?.package = "\(name)@\(version)"
                entry.version = version
            }
        }
        if let uvx = ways.uvx, let (name, extras, separator, current) = Names.pypi(uvx.package) {
            let package = try await web.pypi(name)
            let versions = package.releases.filter { !$0.value.isEmpty && !$0.value.contains { $0.yanked == true } }
            if let version = newest(versions.map { ($0.key, $0.value.map(\.upload_time_iso_8601).min()) }, current: current, ceiling: package.info.version) {
                entry.distribution.uvx?.package = "\(name)\(extras)\(separator)\(version)"
                if ways.npx == nil { entry.version = version }
            }
        }
        if let builds = ways.binary, !builds.isEmpty {
            // A package beside the builds decides the version; the builds follow it or go.
            let target = ways.npx != nil || ways.uvx != nil ? entry.version : nil
            if let (version, moved) = try await release(builds, from: old, to: target) {
                entry.distribution.binary = moved
                entry.version = version
            } else if entry.version != old {
                entry.distribution.binary = nil
            }
        }
        return entry
    }

    /// The newest plain release that's old enough, at most `ceiling` (the tag people get by default).
    func newest(_ versions: [(version: String, published: Date?)], current: String, ceiling: String?) -> String? {
        var best = current
        // Where the default is itself a prerelease, that's what people run.
        if let ceiling, Names.release(ceiling) == nil, Names.isPlain(ceiling), let published = versions.first(where: { $0.version == ceiling })?.published,
           now.timeIntervalSince(published) >= Checks.versionAge { return ceiling == current ? nil : ceiling }
        for (version, published) in versions {
            guard Names.isPlain(version), let published, now.timeIntervalSince(published) >= Checks.versionAge, Names.isNewer(version, than: best) else { continue }
            if let ceiling, Names.isNewer(version, than: ceiling) { continue }
            best = version
        }
        return best == current ? nil : best
    }

    /// The same files in a newer release of the same repo, each with its checksum.
    private func release(_ builds: [String: Entry.Build], from old: String, to target: String?) async throws -> (String, [String: Entry.Build])? {
        let files = builds.mapValues { ReleaseFile($0.archive) }
        guard let first = files.values.compactMap(\.self).first, files.values.allSatisfy({ $0?.owner == first.owner && $0?.repo == first.repo && $0?.tag == first.tag }),
              let versionInTag = first.tag.range(of: old) else { return nil }
        let (prefix, suffix) = (first.tag[..<versionInTag.lowerBound], first.tag[versionInTag.upperBound...])
        var best: (version: String, release: Web.Release)?
        for release in try await web.releases(first.owner, first.repo) where !release.draft && !release.prerelease {
            guard release.tag_name.hasPrefix(prefix), release.tag_name.hasSuffix(suffix), release.tag_name.count > prefix.count + suffix.count else { continue }
            let version = String(release.tag_name.dropFirst(prefix.count).dropLast(suffix.count))
            guard let published = release.published_at, now.timeIntervalSince(published) >= Checks.versionAge, Names.isPlain(version) else { continue }
            if let target { if version != target { continue } } else if !Names.isNewer(version, than: best?.version ?? old) { continue }
            best = (version, release)
        }
        guard let best else { return nil }
        var moved: [String: Entry.Build] = [:]
        for (platform, build) in builds {
            guard let file = files[platform] ?? nil else { return nil }
            let name = file.file.replacingOccurrences(of: old, with: best.version)
            guard let asset = best.release.assets.first(where: { $0.name == name }) else { return nil }
            var build = build
            build.archive = asset.browser_download_url
            build.cmd = build.cmd.replacingOccurrences(of: old, with: best.version)
            build.sha256 = try await checksum(asset)
            moved[platform] = build
        }
        return (best.version, moved)
    }

    /// GitHub's own checksum of a release file, or ours of the download.
    private func checksum(_ asset: Web.Release.Asset) async throws -> String {
        if let digest = asset.digest, digest.hasPrefix("sha256:") { return String(digest.dropFirst(7)) }
        return Web.sha256(try await web.data(asset.browser_download_url))
    }

    /// `entry` as Sesh reads it: a static Linux build stands in for a missing ordinary one, builds
    /// for no platform go, and a package without a version gets its newest.
    public func tidied(_ entry: Entry) async throws -> Entry {
        var entry = entry
        for (platform, build) in entry.distribution.binary ?? [:] where !Checks.platforms.contains(platform) {
            entry.distribution.binary?[platform] = nil
            let plain = platform.replacingOccurrences(of: "-musl", with: "")
            if Checks.platforms.contains(plain), entry.distribution.binary?[plain] == nil { entry.distribution.binary?[plain] = build }
        }
        if let name = entry.distribution.npx?.package, Names.npm(name) == nil, Names.npm(name + "@1") != nil {
            entry.distribution.npx?.package = "\(name)@0"
        }
        if let name = entry.distribution.uvx?.package, Names.pypi(name) == nil, Names.pypi(name + "==1") != nil {
            entry.distribution.uvx?.package = "\(name)==0"
        }
        return entry
    }

    /// `entry` with every build's checksum filled in from where it's downloaded.
    public func withChecksums(_ entry: Entry) async throws -> Entry {
        var entry = entry
        var releases: [String: Web.Release] = [:]
        for (platform, build) in entry.distribution.binary ?? [:] {
            var digest: String?
            if let file = ReleaseFile(build.archive) {
                let key = "\(file.owner)/\(file.repo)/\(file.tag)"
                if releases[key] == nil { releases[key] = try await web.release(file.owner, file.repo, tag: file.tag) }
                let name = file.file.removingPercentEncoding ?? file.file
                guard let asset = releases[key]?.assets.first(where: { $0.name == name }) else { throw Web.Failure(description: "\(build.archive) isn't in its release") }
                digest = try await checksum(asset)
            } else {
                digest = Web.sha256(try await web.data(build.archive))
            }
            if let given = build.sha256?.lowercased(), given != digest { throw Web.Failure(description: "\(build.archive) doesn't match the checksum its entry gives") }
            entry.distribution.binary?[platform]?.sha256 = digest
        }
        return entry
    }
}
