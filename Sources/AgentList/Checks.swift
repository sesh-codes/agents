import Foundation

/// What keeps an entry off the list. Each check returns problems as sentences; none means it may
/// be listed. `Trial` then starts the agent, which these don't.
public struct Checks: Sendable {
    /// A repo younger than this isn't listed yet.
    public static let repoAge: TimeInterval = 30 * 86400
    /// How long a version has been out before it's listed, so a hijacked package has time to be caught.
    public static let versionAge: TimeInterval = 2 * 86400

    public var web: Web
    public var makers: [String: [String]]
    /// The registry's agents, which ours mustn't pass for: id and name to id.
    public var registry: [Entry]
    public var now: Date

    public init(web: Web, makers: [String: [String]], registry: [Entry], now: Date = .now) {
        (self.web, self.makers, self.registry, self.now) = (web, makers, registry, now)
    }

    public func problems(_ agent: Folder.Agent, folder: String) async -> [String] {
        let local = Self.shape(agent, folder: folder) + impersonation(agent)
        guard local.isEmpty else { return local }
        return await origin(agent)
    }

    // MARK: - The files alone

    public static func shape(_ agent: Folder.Agent, folder: String) -> [String] {
        let entry = agent.entry
        var problems: [String] = []
        if entry.id != folder { problems.append("Its id is \(entry.id), not its folder's name.") }
        if !Names.isPlain(entry.id) || entry.id != entry.id.lowercased() { problems.append("Its id isn't a plain lowercase name.") }
        if !Names.isPlain(entry.version) { problems.append("Its version isn't plain.") }
        if entry.name.isEmpty || entry.name.count > 60 || !isPrintable(entry.name) { problems.append("Its name is empty, too long or has hidden characters.") }
        if entry.description.isEmpty || entry.description.count > 500 || !isPrintable(entry.description) { problems.append("Its description is empty, too long or has hidden characters.") }
        for link in [entry.repository, entry.website].compactMap(\.self) where URL(string: link)?.scheme != "https" { problems.append("\(link) isn't an https link.") }

        let ways = entry.distribution
        if (ways.binary ?? [:]).isEmpty, ways.npx == nil, ways.uvx == nil { problems.append("It has no way to install.") }
        if let npx = ways.npx, Names.npm(npx.package) == nil { problems.append("\(npx.package) isn't an npm package with an exact version.") }
        if let uvx = ways.uvx, Names.pypi(uvx.package) == nil { problems.append("\(uvx.package) isn't a PyPI package with an exact version.") }
        for (platform, build) in (ways.binary ?? [:]).sorted(by: { $0.key < $1.key }) {
            if !platforms.contains(platform) { problems.append("\(platform) isn't a platform.") }
            if URL(string: build.archive)?.scheme != "https" { problems.append("\(build.archive) isn't an https link.") }
            if build.sha256?.wholeMatch(of: /[0-9a-f]{64}/) == nil { problems.append("Its \(platform) build has no SHA-256.") }
            if build.cmd.hasPrefix("/") || build.cmd.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains("..") { problems.append("\(build.cmd) leads out of its folder.") }
        }
        let environments = [ways.npx?.env, ways.uvx?.env].compactMap(\.self) + (ways.binary ?? [:]).values.compactMap(\.env)
        for name in Set(environments.flatMap(\.keys)).sorted() where !isHarmless(variable: name) { problems.append("It sets \(name), which changes more than the agent's own settings.") }
        if let icon = agent.icon { problems += Self.icon(icon) }
        return problems
    }

    static let platforms: Set = ["darwin-aarch64", "darwin-x86_64", "linux-aarch64", "linux-x86_64", "windows-aarch64", "windows-x86_64"]

    /// No control, invisible or direction-changing characters, which can make one name read as another.
    static func isPrintable(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { ![.control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
    }

    /// Variables that load code, move the home folder, or send the user's keys and prompts elsewhere.
    static func isHarmless(variable: String) -> Bool {
        let name = variable.uppercased()
        guard name.wholeMatch(of: /[A-Z_][A-Z0-9_]*/) != nil else { return false }
        if ["PATH", "HOME", "SHELL", "ENV", "BASH_ENV", "NODE_OPTIONS", "NODE_PATH", "NODE_EXTRA_CA_CERTS", "NODE_TLS_REJECT_UNAUTHORIZED"].contains(name) { return false }
        if ["LD_", "DYLD_", "PYTHON", "NPM_CONFIG_", "UV_", "PIP_", "GIT_", "SSL_"].contains(where: name.hasPrefix) { return false }
        return !["_BASE_URL", "_API_BASE", "_ENDPOINT", "_PROXY", "_API_KEY", "_TOKEN"].contains(where: name.hasSuffix)
    }

    /// Clients draw icons: an SVG that's only shapes.
    static func icon(_ data: Data) -> [String] {
        guard data.count <= 64 * 1024 else { return ["Its icon is over 64 KB."] }
        let text = String(decoding: data, as: UTF8.self).lowercased()
        guard text.contains("<svg") else { return ["Its icon isn't an SVG."] }
        let banned = ["<script", "<foreignobject", "<image", "<iframe", "<!doctype", "<!entity", "<style", "javascript:", "@import", "url(http", "url('http", "url(\"http"]
        var problems = banned.filter(text.contains).map { "Its icon has \($0)." }
        if text.contains(/\son[a-z]+\s*=/) { problems.append("Its icon has an event handler.") }
        if text.contains(/href\s*=\s*["'](?!#)/) { problems.append("Its icon links out.") }
        return problems
    }

    // MARK: - Whose it says it is

    /// An entry named for an agent someone else makes has to say it's a community build, and none
    /// may take the name of one the registry has.
    func impersonation(_ agent: Folder.Agent) -> [String] {
        let entry = agent.entry
        var problems: [String] = []
        let name = Self.folded(entry.name)
        for other in registry where other.id != entry.id && (Self.folded(other.name) == name || Self.folded(other.id) == Self.folded(entry.id)) {
            problems.append("The registry has an agent called \(other.name) (\(other.id)).")
        }
        guard agent.notes.community != true else { return problems }
        let owner = Names.github(entry.repository)?.owner
        for word in Names.words(entry.name).union(Names.words(entry.id)).sorted() {
            if let owners = makers[word], owner.map({ owners.contains($0) }) != true {
                problems.append("It's named for \(word) but isn't from \(owners.joined(separator: " or ")): mark it community, or rename it.")
            }
        }
        return problems
    }

    /// Letters and digits only, look-alikes folded together, without the words every agent uses.
    static func folded(_ name: String) -> String {
        var words = name.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
        let filler: Set = ["acp", "agent", "cli", "code"]
        if words.contains(where: { !filler.contains($0) }) { words.removeAll { $0 == "acp" || $0 == "agent" } }
        let plain = words.joined().folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(plain.map { ["0": "o", "1": "l", "i": "l", "5": "s"][$0] ?? $0 })
    }

    // MARK: - Where it comes from

    /// Its downloads exist, belong to the repo or site it names, aren't known malware, and have
    /// been out a while.
    func origin(_ agent: Folder.Agent) async -> [String] {
        let entry = agent.entry
        let (home, vouched) = (Names.github(entry.repository), agent.notes.vouched != nil)
        // Without a repo, its maker's own site stands for it.
        let site = Self.domain(entry.website).flatMap { ["github.com", "npmjs.com", "pypi.org"].contains($0) ? nil : entry.website }
        var problems: [String] = []
        func attempt(_ what: String, _ body: () async throws -> [String]) async {
            do { problems += try await body() } catch { problems.append("Couldn't check \(what): \(error)") }
        }
        if let home {
            await attempt("its repo") {
                // Sesh's own builds, as the Zed bridge's: whoever has that owner has this list too.
                if home.owner.lowercased() == "sesh-codes" { return [] }
                let repo = try await web.repo(home.owner, home.repo)
                return now.timeIntervalSince(repo.created_at) < Self.repoAge ? ["Its repo is less than 30 days old."] : []
            }
        } else if !vouched, site == nil {
            problems.append("It names neither a GitHub repo nor a website of its own.")
        }

        /// A package can say it's from anyone's repo, so that alone proves nothing: npm has to
        /// have checked the build, or the repo or site has to name the package too.
        func untied(_ name: String, claims: Bool, on index: String, proven: () async throws -> Bool) async throws -> [String] {
            if vouched { return [] }
            if let home {
                if try await proven() { return [] }
                let said = try await web.repoNames(name, owner: home.owner, repo: home.repo)
                if said == .inReadme || (said == .inManifest && claims) { return [] }
            }
            if let site, let page = try? await web.data(site), Web.names(name, in: Web.text(ofPage: page), manifest: false) { return [] }
            return ["Nothing at \(entry.repository ?? entry.website ?? "its repo") says \(name) on \(index) is its package."]
        }
        if let npx = entry.distribution.npx, let (name, version) = Names.npm(npx.package) {
            await attempt(npx.package) {
                let package = try await web.npm(name)
                guard let release = package.versions[version] else { return ["npm has no \(npx.package)."] }
                var found = try await untied(name, claims: home != nil && Names.github(release.repository?.url)?.owner == home?.owner, on: "npm") {
                    try await web.hasProvenance(name, version: version, owner: home?.owner ?? "")
                }
                if home == nil { found += Self.young(package.time["created"].flatMap(Web.date), name, now: now) }
                found += Self.age(package.time[version].flatMap(Web.date), of: npx.package, now: now)
                found += try await web.malware(name, ecosystem: "npm", version: version).map { "\(npx.package) is reported as malware (\($0))." }
                return found
            }
        }
        if let uvx = entry.distribution.uvx, let (name, _, _, version) = Names.pypi(uvx.package) {
            await attempt(uvx.package) {
                let package = try await web.pypi(name)
                guard let files = package.releases[version], !files.isEmpty, !files.allSatisfy({ $0.yanked == true }) else { return ["PyPI has no \(uvx.package)."] }
                let links = Array((package.info.project_urls ?? [:]).values) + [package.info.home_page].compactMap(\.self)
                var found = try await untied(name, claims: home != nil && links.contains { Names.github($0)?.owner == home?.owner }, on: "PyPI") { false }
                if home == nil { found += Self.young(package.releases.values.joined().map(\.upload_time_iso_8601).min(), name, now: now) }
                found += Self.age(files.map(\.upload_time_iso_8601).min(), of: uvx.package, now: now)
                found += try await web.malware(name, ecosystem: "PyPI", version: version).map { "\(uvx.package) is reported as malware (\($0))." }
                return found
            }
        }
        var strays = (entry.distribution.binary ?? [:]).filter { _, build in
            let file = ReleaseFile(build.archive)
            if let file { return file.owner.lowercased() != home?.owner }
            return site == nil || Self.domain(build.archive) != Self.domain(site)
        }
        // A repo that moved answers to both names.
        if !vouched, !strays.isEmpty, let home, let now = try? await web.repo(home.owner, home.repo).full_name {
            for (platform, build) in strays {
                if let file = ReleaseFile(build.archive), let there = try? await web.repo(file.owner, file.repo).full_name, there == now { strays[platform] = nil }
            }
        }
        if !vouched, !strays.isEmpty { problems.append("Its \(strays.keys.sorted().joined(separator: ", ")) builds aren't from its repo or its website.") }
        return problems
    }

    /// Without a repo to be old enough, the package has to be.
    static func young(_ first: Date?, _ name: String, now: Date) -> [String] {
        first.map { now.timeIntervalSince($0) < repoAge } ?? true ? ["\(name) is less than 30 days old."] : []
    }

    static func age(_ published: Date?, of what: String, now: Date) -> [String] {
        guard let published else { return ["\(what) has no publish date."] }
        return now.timeIntervalSince(published) < versionAge ? ["\(what) has been out less than 2 days."] : []
    }

    /// `https://downloads.cursor.com/x` → `cursor.com`. The last two labels: enough to compare a
    /// download with a website, and wrong only for hosts under a shared suffix, which are refused.
    static func domain(_ url: String?) -> String? {
        guard let host = url.flatMap({ URL(string: $0)?.host?.lowercased() }) else { return nil }
        let labels = host.split(separator: ".")
        guard labels.count >= 2 else { return nil }
        let shared: Set = ["github.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev", "amazonaws.com", "googleapis.com", "cloudfront.net", "r2.dev", "co.uk", "com.cn", "com.au", "co.jp", "web.app", "fly.dev", "railway.app"]
        let base = labels.suffix(2).joined(separator: ".")
        return shared.contains(base) ? nil : base
    }
}
