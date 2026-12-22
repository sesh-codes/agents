import AgentList
import Crypto
import Foundation

let usage = """
    agent-list: the agents Sesh offers beyond the ACP registry's.

      agent-list check [id…]         what keeps an agent off the list, without running it
      agent-list try [id…]           start each in a throwaway container and say ACP's initialize
      agent-list update [id…]        move each to its newest release that's been out 2 days
      agent-list intake <pr>…        take agents from pull requests on the ACP registry
      agent-list build <folder>      write the signed list and icons (key in AGENT_LIST_KEY)
      agent-list verify <file> <key> check a built list against a public key
      agent-list adapters            try newer Claude and Codex adapters against the ones Sesh pins
      agent-list approve <claude|codex> <version>   take that one, once npm says it's theirs
      agent-list keygen              a new signing key: the private half on stdout, public on stderr

    --root <folder>  the repo (default: here)      --jobs <n>  at once (default 4)
    --drop           check and try: remove the agents that fail; update: put them back as they were
    --new            intake: every open pull request whose agent isn't here, refused or in the registry
    --report <file>  adapters: write what's different here, for a person
    --changed        check, try and update: only agents that differ from the last commit
    """

/// A line now, even into a file or a pipe, where `print` would hold it back.
func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("agent-list: \(message)\n".utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}
@MainActor func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    defer { arguments.removeSubrange(index...index + 1) }
    return arguments[index + 1]
}
let folder = Folder(root: URL(fileURLWithPath: option("--root") ?? FileManager.default.currentDirectoryPath))
let jobs = option("--jobs").flatMap(Int.init) ?? 4
let (drop, changedOnly, new) = (flag("--drop"), flag("--changed"), flag("--new"))
let reportFile = option("--report")
guard let command = arguments.first else { fail("\n" + usage) }
let operands = Array(arguments.dropFirst())
let web = Web()

/// Runs `body` on each item, `jobs` at once, printing as they finish.
func each<Item: Sendable, Output: Sendable>(_ items: [Item], _ body: @escaping @Sendable (Item) async -> Output) async -> [(Item, Output)] {
    await withTaskGroup(of: (Int, Output).self) { group in
        var (next, results) = (0, [Int: Output]())
        func add() {
            guard next < items.count else { return }
            let (index, item) = (next, items[next])
            next += 1
            group.addTask { (index, await body(item)) }
        }
        for _ in 0..<jobs { add() }
        for await (index, output) in group {
            results[index] = output
            add()
        }
        return items.indices.map { (items[$0], results[$0]!) }
    }
}

@MainActor func git(_ arguments: [String]) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "-C", folder.root.path] + arguments
    let output = Pipe()
    process.standardOutput = output
    do { try process.run() } catch { fail("can't run git: \(error)") }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

@MainActor func chosen() throws -> [String] {
    var ids = operands.isEmpty ? try folder.ids() : operands
    if changedOnly {
        let changed = Set(git(["status", "--porcelain", "--untracked-files=all", "--", "agents"]).split(separator: "\n").compactMap { line in
            let parts = line.dropFirst(3).split(separator: "/")
            return parts.count > 1 ? String(parts[1]) : nil
        })
        ids = ids.filter(changed.contains)
    }
    return ids
}

func registry() async throws -> (data: Data, entries: [Entry]) {
    struct Index: Decodable { var agents: [Lenient] }
    struct Lenient: Decodable {
        var entry: Entry?
        init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
    }
    let data = try await web.data(Published.registry)
    return (data, try JSONDecoder().decode(Index.self, from: data).agents.compactMap(\.entry))
}

/// Takes `id` off the list, or back to its last commit when it was on it.
@MainActor func putBack(_ id: String) {
    guard Names.isPlain(id) else { return }
    if git(["ls-files", "--", "agents/\(id)/agent.json"]).isEmpty {
        try? FileManager.default.removeItem(at: folder.agents.appendingPathComponent(id))
    } else {
        _ = git(["checkout", "--quiet", "--", "agents/\(id)"])
    }
}

do {
    switch command {
    case "check":
        let checks = Checks(web: web, makers: try folder.makers(), registry: try await registry().entries)
        let results = await each(try chosen()) { id -> [String] in
            do { return await checks.problems(try folder.read(id), folder: id) } catch { return ["Can't be read: \(error)"] }
        }
        for (id, problems) in results where !problems.isEmpty {
            say("✗ \(id)")
            for problem in problems { say("    \(problem)") }
            if drop { putBack(id) }
        }
        let failed = results.count { !$0.1.isEmpty }
        say("\(results.count - failed) of \(results.count) pass")
        if failed > 0, !drop { exit(1) }

    case "try":
        #if arch(arm64)
        let trial = Trial(platform: "linux-aarch64")
        #else
        let trial = Trial(platform: "linux-x86_64")
        #endif
        let results = await each(try chosen()) { id -> Trial.Result in
            guard let agent = try? folder.read(id) else { return .failed("Can't be read") }
            let result = await trial.start(agent.entry)
            switch result {
            case .started(let how): say("✓ \(id) \(agent.entry.version): \(how)")
            case .failed(let why): say("✗ \(id) \(agent.entry.version): \(why)")
            case .untested: say("– \(id) \(agent.entry.version): no Linux build to start")
            }
            return result
        }
        let failed = results.filter { if case .failed = $0.1 { return true }; return false }
        let untested = results.count { $0.1 == .untested }
        if drop { for (id, _) in failed { putBack(id) } }
        say("\(results.count - failed.count - untested) of \(results.count) start, \(untested) have no Linux build")
        if !failed.isEmpty, !drop { exit(1) }

    case "update":
        let updater = Updater(web: web)
        let results = await each(try chosen()) { id -> String? in
            do {
                var agent = try folder.read(id)
                let updated = try await updater.updated(try await updater.tidied(agent.entry))
                guard updated != agent.entry else { return nil }
                let old = agent.entry.version
                agent.entry = updated
                try folder.write(agent)
                return "\(id) \(old) → \(updated.version)"
            } catch { return "✗ \(id): \(error)" }
        }
        for line in results.compactMap(\.1) { say(line) }

    case "intake":
        let updater = Updater(web: web)
        let pulls = "https://api.github.com/repos/agentclientprotocol/registry/pulls"
        var numbers = operands
        var known = Set<String>()
        if new {
            struct Pull: Decodable { var number: Int }
            for page in 1...20 {
                let found = try await web.json([Pull].self, "\(pulls)?state=open&per_page=100&page=\(page)")
                numbers += found.map { String($0.number) }
                if found.count < 100 { break }
            }
            known = Set(try folder.ids()).union(try folder.refused().keys).union(try folder.withdrawn().keys).union(try await registry().entries.map(\.id))
        }
        guard !numbers.isEmpty else { fail("intake which pull requests?") }
        struct File: Decodable { var filename: String }
        let files = await each(numbers) { number -> [String] in
            do { return try await web.json([File].self, "\(pulls)/\(number)/files?per_page=100").map(\.filename) } catch { say("✗ \(number): \(error)"); return [] }
        }
        // Where several pull requests add the same agent, the newest.
        var newest: [String: (number: String, icon: Bool)] = [:]
        for (number, names) in files.sorted(by: { (Int($0.0) ?? 0) < (Int($1.0) ?? 0) }) {
            for name in names {
                let parts = name.split(separator: "/")
                guard parts.count == 2, parts[1] == "agent.json", Names.isPlain(parts[0]), !known.contains(String(parts[0])) else { continue }
                newest[String(parts[0])] = (number, names.contains("\(parts[0])/icon.svg"))
            }
        }
        _ = await each(newest.sorted { $0.key < $1.key }) { id, pull -> Void in
            do {
                let base = "https://raw.githubusercontent.com/agentclientprotocol/registry/refs/pull/\(pull.number)/head/\(id)"
                var entry = try await web.json(Entry.self, "\(base)/agent.json")
                let icon = pull.icon ? try await web.data("\(base)/icon.svg") : nil
                guard entry.id == id else { throw Web.Failure(description: "its id is \(entry.id), in \(id)/") }
                entry.icon = nil
                entry = try await updater.updated(try await updater.tidied(entry))
                entry = try await updater.withChecksums(entry)
                try folder.write(.init(entry: entry, notes: Notes(from: "https://github.com/agentclientprotocol/registry/pull/\(pull.number)"), icon: icon))
                say("✓ \(pull.number) \(id) \(entry.version)")
            } catch { say("✗ \(pull.number) \(id): \(error)") }
        }

    case "build":
        guard let target = operands.first.map({ URL(fileURLWithPath: $0) }) else { fail("build into which folder?") }
        guard let raw = ProcessInfo.processInfo.environment["AGENT_LIST_KEY"].flatMap({ Data(base64Encoded: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { fail("AGENT_LIST_KEY isn't a signing key") }
        let icons = target.appendingPathComponent("icons")
        try FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true)
        let ours = try folder.ids().map(folder.read)
        for agent in ours { if let icon = agent.icon { try icon.write(to: icons.appendingPathComponent("\(agent.entry.id).svg")) } }
        let (list, warnings) = try Published.merge(
            registry: try await registry().data, ours: ours, community: folder.community(), withdrawn: folder.withdrawn(), adapters: folder.adapters(),
            icons: "https://sesh-codes.github.io/agents/icons", now: .now
        )
        let signed = try Published.sign(list, key: key)
        _ = try Published.open(signed, key: key.publicKey)
        try signed.write(to: target.appendingPathComponent("list.json"))
        for warning in warnings { say(warning) }
        say("\(ours.count) of ours, \(list.count / 1024) KB")

    case "verify":
        guard operands.count == 2, let raw = Data(base64Encoded: operands[1]) else { fail("verify <file> <public key>") }
        let list = try Published.open(Data(contentsOf: URL(fileURLWithPath: operands[0])), key: .init(rawRepresentation: raw))
        say("Signed by this key, \(list.count / 1024) KB")

    case "adapters":
        let updates = AdapterUpdates(web: web)
        var adapters = try folder.adapters()
        var report: [String] = []
        for (kind, adapter) in adapters.sorted(by: { $0.key < $1.key }) where operands.isEmpty || operands.contains(kind) {
            do {
                guard let next = try await updates.candidate(adapter) else { say("– \(kind) \(adapter.version) is the newest that's been out 2 days"); continue }
                let result = try await updates.compare(kind, adapter, with: next.version, needs: try folder.needs(kind))
                if result.problems.isEmpty {
                    adapters[kind] = next
                    say("✓ \(kind) \(adapter.version) → \(next.version)")
                } else {
                    say("✗ \(kind) \(next.version) differs from \(adapter.baseline)")
                    report += ["## \(kind) \(next.version) differs from \(adapter.baseline)", ""] + result.problems.map { "- `\($0)`" } + [""]
                }
                for line in result.problems { say("    \(line)") }
                for line in result.news { say("    new: \(line)") }
            } catch {
                say("✗ \(kind): \(error)")
                report += ["## \(kind) couldn't be tried", "", "```", "\(error)", "```", ""]
            }
        }
        try folder.write(adapters)
        if let reportFile, !report.isEmpty { try report.joined(separator: "\n").write(toFile: reportFile, atomically: true, encoding: .utf8) }

    case "approve":
        // approve <claude|codex> <version>: never an older one, and only what npm says is theirs.
        var adapters = try folder.adapters()
        guard operands.count == 2, var adapter = adapters[operands[0]] else { fail("approve <claude|codex> <version>") }
        let version = operands[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard version != adapter.version else { say("– \(operands[0]) stays on \(version)"); break }
        guard Names.isNewer(version, than: adapter.version) else { fail("\(operands[0]) has \(adapter.version), which is newer") }
        adapter.version = version
        try await AdapterUpdates(web: web).verify(&adapter)
        adapters[operands[0]] = adapter
        try folder.write(adapters)
        say("✓ \(operands[0]) \(version)")

    case "rehearse":
        // One adapter by hand, keeping what was said: rehearse <claude|codex> <version> <log>
        guard operands.count == 3, let adapter = try folder.adapters()[operands[0]] else { fail("rehearse <claude|codex> <version> <log file>") }
        let shape = try Rehearsal(kind: operands[0], package: adapter.package, version: operands[1], needs: try folder.needs(operands[0]))
            .perform(log: URL(fileURLWithPath: operands[2]))
        say("\(shape.fields.count) fields; asks for \(shape.requests.sorted())")

    case "keygen":
        let key = Curve25519.Signing.PrivateKey()
        FileHandle.standardError.write(Data("\(key.publicKey.rawRepresentation.base64EncodedString())\n".utf8))
        say(key.rawRepresentation.base64EncodedString())

    default: fail("\n" + usage)
    }
} catch { fail("\(error)") }
