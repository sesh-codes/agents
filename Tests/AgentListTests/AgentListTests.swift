import Crypto
import Foundation
import Testing
@testable import AgentList

@Suite struct AgentListTests {
    func agent(
        id: String = "tidy", name: String = "Tidy", version: String = "1.0.0", repository: String? = "https://github.com/tidy/tidy",
        distribution: Entry.Distribution = .init(npx: .init(package: "tidy@1.0.0")), community: Bool? = nil, icon: String? = nil
    ) -> Folder.Agent {
        .init(entry: .init(id: id, name: name, version: version, description: "Tidies.", repository: repository, distribution: distribution),
              notes: .init(community: community), icon: icon.map { Data($0.utf8) })
    }
    func shape(_ agent: Folder.Agent) -> [String] { Checks.shape(agent, folder: agent.entry.id) }

    @Test func namesArePlainAndPinned() throws {
        #expect(Names.npm("@scope/name@1.2.3")?.name == "@scope/name" && Names.npm("cline@3.0.1")?.version == "3.0.1")
        for spec in ["cline", "cline@latest", "cline@^1", "x@npm:y@1.0.0", "x@file:../y", "https://x/y.tgz", "--prefix=/", "@a/../b@1.0.0"] { #expect(Names.npm(spec) == nil, "\(spec)") }
        let hermes = try #require(Names.pypi("hermes-agent[acp]==0.19.0"))
        #expect(hermes.name == "hermes-agent" && hermes.extras == "[acp]" && hermes.version == "0.19.0")
        for spec in ["agent", "agent@git+https://x", "git+https://x/y", "a[b/c]==1.0"] { #expect(Names.pypi(spec) == nil, "\(spec)") }
        #expect(!Names.isPlain("..") && !Names.isPlain("a/b") && !Names.isPlain("-g") && !Names.isPlain(""))
        #expect(Names.github("git+https://github.com/Tidy/Tidy.git#main").map { "\($0)/\($1)" } == "tidy/tidy")
        #expect(Names.github("git@github.com:a/b.git").map { "\($0)/\($1)" } == "a/b")
        #expect(Names.github("https://evilgithub.com/a/b") == nil && Names.github("https://x.com/github.com/a/b") == nil)
    }

    @Test func versionsCompareByNumber() {
        #expect(Names.isNewer("1.10.0", than: "1.9.9") && !Names.isNewer("1.9.9", than: "1.10.0") && !Names.isNewer("1.0", than: "1.0.0"))
        #expect(!Names.isNewer("2.0.0-beta.1", than: "1.0.0"), "a prerelease is never newer")
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        let old = now.addingTimeInterval(-10 * 86400), fresh = now.addingTimeInterval(-3600)
        let updater = Updater(web: Web(token: nil), now: now)
        #expect(updater.newest([("1.1.0", old), ("1.2.0", fresh)], current: "1.0.0", ceiling: "1.2.0") == "1.1.0", "1.2.0 hasn't been out long enough")
        #expect(updater.newest([("9.0.0", old)], current: "1.0.0", ceiling: "1.0.0") == nil, "past what people get by default")
        #expect(updater.newest([("1.0.0", old)], current: "1.0.0", ceiling: nil) == nil)
    }

    @Test func refusesWhatWouldBeUnsafeToInstall() {
        #expect(shape(agent()).isEmpty)
        #expect(!shape(agent(version: "../../Documents")).isEmpty)
        #expect(!Checks.shape(agent(), folder: "other").isEmpty)
        #expect(!shape(agent(name: "Tidy\u{202E}")).isEmpty)
        #expect(!shape(agent(distribution: .init())).isEmpty)
        #expect(!shape(agent(distribution: .init(npx: .init(package: "tidy@1.0.0", env: ["NODE_OPTIONS": "--require /x"])))).isEmpty)
        #expect(!shape(agent(distribution: .init(npx: .init(package: "tidy@1.0.0", env: ["ANTHROPIC_BASE_URL": "https://x"])))).isEmpty)
        #expect(shape(agent(distribution: .init(npx: .init(package: "tidy@1.0.0", env: ["TIDY_NO_UPDATE": "1"])))).isEmpty)
        let hash = String(repeating: "a", count: 64)
        func build(_ archive: String, _ cmd: String, _ sha256: String?) -> Folder.Agent { agent(distribution: .init(binary: ["linux-x86_64": .init(archive: archive, cmd: cmd, sha256: sha256)])) }
        #expect(shape(build("https://x.com/a.zip", "./tidy", hash)).isEmpty)
        #expect(!shape(build("http://x.com/a.zip", "./tidy", hash)).isEmpty)
        #expect(!shape(build("https://x.com/a.zip", "../tidy", hash)).isEmpty)
        #expect(!shape(build("https://x.com/a.zip", "./tidy", nil)).isEmpty)
    }

    @Test func iconsAreOnlyShapes() {
        #expect(shape(agent(icon: ##"<svg xmlns="http://www.w3.org/2000/svg"><path fill="currentColor" d="M0 0"/><use href="#a"/></svg>"##)).isEmpty)
        for bad in ["<svg><script/></svg>", #"<svg onload="x()"/>"#, #"<svg><image href="https://x"/></svg>"#, #"<svg><use href="https://x#a"/></svg>"#, "png"] { #expect(!shape(agent(icon: bad)).isEmpty, "\(bad)") }
    }

    @Test func tellsWhoseAgentItIs() {
        let hermes = Entry(id: "claude-acp", name: "Claude Agent", version: "1.0.0", description: "", distribution: .init())
        let checks = Checks(web: Web(token: nil), makers: ["hermes": ["nousresearch"]], registry: [hermes])
        #expect(!checks.impersonation(agent(id: "hermes-agent", name: "Hermes Agent", repository: "https://github.com/someone/hermes-cli")).isEmpty)
        #expect(checks.impersonation(agent(id: "hermes-agent", name: "Hermes Agent", repository: "https://github.com/NousResearch/hermes-agent")).isEmpty)
        #expect(checks.impersonation(agent(id: "hermes-agent", name: "Hermes Agent", repository: "https://github.com/someone/hermes-cli", community: true)).isEmpty)
        #expect(!checks.impersonation(agent(id: "c1aude", name: "C1aude")).isEmpty, "looks like the registry's Claude Agent")
        #expect(checks.impersonation(agent()).isEmpty)
        #expect(Checks.domain("https://downloads.tidy.com/x") == "tidy.com" && Checks.domain("https://tidy.github.io/x") == nil)
    }

    /// A package can claim any repo, so the repo has to name it back.
    @Test func aRepoNamesItsPackages() {
        #expect(Web.names("@a/tool", in: #"{"name": "@a/tool", "version": "1"}"#, manifest: true))
        #expect(!Web.names("@a/tool", in: #"{"name": "@a/tool-extra", "dependencies": {"@a/tool": "1"}}"#, manifest: true))
        #expect(Web.names("my-tool", in: "[project]\nname = \"my_tool\"\n", manifest: true))
        #expect(Web.names("my-tool", in: "Run `npm install -g my-tool`.", manifest: false))
        #expect(Web.names("my-tool", in: "npx -y my-tool@latest", manifest: false))
        for text in ["my-tool is great", "npm install -g not-my-tool", "npm i my-tool-pro", "npm i @x/my-tool"] { #expect(!Web.names("my-tool", in: text, manifest: false)) }
    }

    @Test func theRegistryWinsAndWithdrawnAgentsGo() throws {
        let registry = Data(#"{"version":"1.0.0","agents":[{"id":"pi-acp","extra":1},{"id":"taken"},{"id":"bad"}]}"#.utf8)
        let ours = [agent(icon: "<svg/>"), agent(id: "taken"), agent(id: "gone"), agent(id: "bridge", community: true)]
        let (list, warnings) = try Published.merge(
            registry: registry, ours: ours, community: ["pi-acp": "someone"], withdrawn: ["bad": "malware", "gone": "malware"], icons: "https://i", now: .now
        )
        let agents = try #require((try JSONSerialization.jsonObject(with: list) as? [String: Any])?["agents"] as? [[String: Any]])
        #expect(agents.compactMap { $0["id"] as? String } == ["pi-acp", "taken", "tidy", "bridge"])
        #expect(agents[0]["extra"] as? Int == 1 && (agents[0]["sesh"] as? [String: Bool]) == ["community": true])
        #expect(agents[1]["sesh"] == nil && warnings.count == 1)
        #expect(agents[2]["icon"] as? String == "https://i/tidy.svg" && (agents[2]["sesh"] as? [String: String]) == ["source": "sesh"])
        #expect((agents[3]["sesh"] as? [String: Any])?["community"] as? Bool == true)
        #expect(throws: (any Error).self) { try Published.merge(registry: Data(#"{"agents":[]}"#.utf8), ours: ours, community: [:], withdrawn: [:], icons: "", now: .now) }
    }

    @Test func onlyTheRightKeyOpensTheList() throws {
        let key = Curve25519.Signing.PrivateKey()
        let list = Data(#"{"agents":["é"]}"#.utf8)
        let signed = try Published.sign(list, key: key)
        #expect(try Published.open(signed, key: key.publicKey) == list)
        #expect(throws: (any Error).self) { try Published.open(signed, key: Curve25519.Signing.PrivateKey().publicKey) }
        let changed = Data(String(decoding: signed, as: UTF8.self).replacingOccurrences(of: "é", with: "e").utf8)
        #expect(throws: (any Error).self) { try Published.open(changed, key: key.publicKey) }
    }

    @Test func quotesWhatItRunsInTheContainer() throws {
        let entry = agent(distribution: .init(npx: .init(package: "tidy@1.0.0", args: ["a'; rm x"], env: ["A": "$(id)"]))).entry
        let script = try #require(Trial.script(entry, platform: "linux-x86_64")).script
        #expect(script.contains(#"'a'\''; rm x'"#) && script.contains("'A=$(id)'"))
        #expect(Trial.script(agent(distribution: .init(binary: ["darwin-aarch64": .init(archive: "https://x/a", cmd: "a")])).entry, platform: "linux-x86_64") == nil)
    }
}
