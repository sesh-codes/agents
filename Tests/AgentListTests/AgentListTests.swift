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

    @Test func anUpdateLeavesHandWrittenNotesAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = Folder(root: root)
        try folder.write(agent(community: true))
        let notes = root.appendingPathComponent("agents/tidy/sesh.json")
        let byHand = Data("{\n  \"community\": true\n}\n".utf8)
        try byHand.write(to: notes)

        var updated = try folder.read("tidy")
        updated.entry.version = "1.1.0"
        try folder.write(updated)
        #expect(try folder.read("tidy").entry.version == "1.1.0" && Data(contentsOf: notes) == byHand)
        updated.notes.program = "tidy"
        try folder.write(updated)
        #expect(try folder.read("tidy").notes == updated.notes)
    }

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

    @Test func tellsWhatAClientWouldTripOn() throws {
        func shape(_ messages: String..., asks: Set<String> = []) throws -> Shape {
            var shape = Shape()
            for message in messages { shape.add(try #require(JSON(Data(message.utf8))), at: "session/new") }
            shape.requests = asks
            return shape
        }
        let old = try shape(#"{"configOptions":[{"id":"fast-mode","type":"boolean","currentValue":false}],"title":"Hi","kind":"edit"}"#)
        #expect(Shape.problems(old: old, also: old, new: old).isEmpty)
        // Added fields, a word changed that nobody reads, a null: fine.
        let more = try shape(#"{"configOptions":[{"id":"fast-mode","type":"boolean","currentValue":true,"x":1}],"title":"Bye","kind":"edit","extra":{"a":1}}"#, #"{"title":null}"#)
        #expect(Shape.problems(old: old, also: old, new: more).isEmpty)
        #expect(Shape.news(old: old, also: old, new: more).filter { $0.contains("extra") } == ["session/new.extra"], "one line for the whole of it")
        // Codex's Fast mode, a switch that became a list.
        let list = try shape(#"{"configOptions":[{"id":"fast-mode","type":"select","currentValue":"off"}],"title":"Hi","kind":"edit"}"#)
        #expect(Shape.problems(old: old, also: old, new: list) == ["gone: session/new.configOptions[]<boolean>"])
        // Another type, a tool kind that's gone, and a new question for the client.
        #expect(Shape.problems(old: old, also: old, new: try shape(#"{"configOptions":[{"id":"fast-mode","type":"boolean","currentValue":false}],"title":7,"kind":"other"}"#, asks: ["fs/read"]))
            == ["gone: session/new.kind = edit", "changed: session/new.title was string, is number too", "asks its client for fs/read"])
        // What only one of two runs of the old one had is chance.
        #expect(Shape.problems(old: old, also: list, new: list).isEmpty)
        // Ids as keys don't count.
        #expect(!Shape.isName("toolu_01AbC345") && !Shape.isName("/tmp/w/note.txt") && Shape.isName("claudeCode"))
    }

    @Test func theListNamesAdapterVersionsOnly() throws {
        let adapter = Adapter(package: "@a/b", baseline: "1.0.0", version: "1.2.0", bundles: "2.0.0", seshd: "0.74.0")
        let (list, _) = try Published.merge(registry: Data(#"{"agents":[{"id":"a"}]}"#.utf8), ours: [], community: [:], withdrawn: [:], adapters: ["claude": adapter], icons: "", now: .now)
        #expect(JSON(list)?["adapters"] == ["claude": ["version": "1.2.0", "bundles": "2.0.0", "seshd": "0.74.0"]])
        var built = adapter
        built.checksums = ["linux-x64": "ab"]
        let (with, _) = try Published.merge(registry: Data(#"{"agents":[{"id":"a"}]}"#.utf8), ours: [], community: [:], withdrawn: [:], adapters: ["claude": built], icons: "", now: .now)
        #expect(JSON(with)?["adapters"]?["claude"]?["checksums"] == ["linux-x64": "ab"])
    }

    @Test func anAdapterNeedsEveryPlatformsBuild() throws {
        let sum = String(repeating: "a", count: 64)
        var assets = Adapter.platforms.map { Web.Release.Asset(name: "x-\($0).\($0.hasPrefix("linux") ? "tar.gz" : "zip")", digest: "sha256:\(sum)", browser_download_url: "") }
        #expect(try Adapter.checksums(assets, of: "x") == Dictionary(uniqueKeysWithValues: Adapter.platforms.map { ($0, sum) }))
        #expect(throws: Web.Failure.self) { try Adapter.checksums(assets, of: "y") }
        assets[0].digest = nil
        #expect(throws: Web.Failure.self) { try Adapter.checksums(assets, of: "x") }
        // As 0.120.0 was.
        #expect(throws: Web.Failure.self) { try Adapter.checksums(Array(assets.dropFirst()), of: "x") }
    }

    /// The stand-in for the model, over HTTP as an adapter calls it.
    @Test func theStandInAnswersLikeTheModels() async throws {
        let server = try ModelServer(StandInModel.anthropic)
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/v1/messages?beta=true")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"m","stream":true,"tools":[{"name":"Bash"}],"messages":[{"role":"user","content":[{"type":"text","text":"REHEARSE-shell"}]}]}"#.utf8)
        let reply = String(decoding: try await URLSession.shared.data(for: request).0, as: UTF8.self)
        #expect(reply.contains("event: message_start") && reply.contains(#""name":"Bash""#) && reply.contains(#""stop_reason":"tool_use""#))
        let done = StandInModel.anthropic("POST", "/v1/messages", Data(#"{"tools":[{"name":"Bash"}],"messages":[{"role":"user","content":[{"type":"tool_result"}]}]}"#.utf8))
        #expect(done.parts.joined().contains("It is done"))
        let codex = StandInModel.openAI("POST", "/v1/responses", Data(#"{"input":[{"type":"additional_tools","tools":[{"type":"namespace","name":"functions","tools":[{"type":"custom","name":"exec"}]}]},{"role":"user","content":[{"text":"REHEARSE-shell"}]}]}"#.utf8))
        #expect(codex.parts.joined().contains("tools.exec_command(") && codex.parts.joined().contains(#""namespace":"functions""#))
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
