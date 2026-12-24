import Foundation

/// The repo's `agents/` folder and the files beside it.
public struct Folder: Sendable {
    public var root: URL
    public init(root: URL) { self.root = root }

    public struct Agent: Sendable {
        public var entry: Entry
        public var notes: Notes
        /// `icon.svg`, when it has one.
        public var icon: Data?
        public init(entry: Entry, notes: Notes, icon: Data?) { (self.entry, self.notes, self.icon) = (entry, notes, icon) }
    }

    public var agents: URL { root.appendingPathComponent("agents", isDirectory: true) }

    public func ids() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: agents.path).filter { !$0.hasPrefix(".") }.sorted()
    }

    public func read(_ id: String) throws -> Agent {
        let folder = agents.appendingPathComponent(id)
        let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: folder.appendingPathComponent("agent.json")))
        let notes = try (try? Data(contentsOf: folder.appendingPathComponent("sesh.json"))).map { try JSONDecoder().decode(Notes.self, from: $0) }
        return Agent(entry: entry, notes: notes ?? Notes(), icon: try? Data(contentsOf: folder.appendingPathComponent("icon.svg")))
    }

    /// Leaves `sesh.json` as it is when it already says the same: people write it by hand, with their
    /// own spacing, and the publish job refuses an update that touches it.
    public func write(_ agent: Agent) throws {
        let known = (try? read(agent.entry.id))?.notes
        let folder = agents.appendingPathComponent(agent.entry.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.json(agent.entry).write(to: folder.appendingPathComponent("agent.json"))
        if agent.notes != known { try Self.json(agent.notes).write(to: folder.appendingPathComponent("sesh.json")) }
        if let icon = agent.icon { try icon.write(to: folder.appendingPathComponent("icon.svg")) }
    }

    /// Ids nobody is offered any more, with why: ours or the registry's (`withdrawn.json`).
    public func withdrawn() throws -> [String: String] { try table("withdrawn.json") ?? [:] }
    /// Agents a person decided against, with why (`refused.json`), so they aren't taken in again.
    public func refused() throws -> [String: String] { try table("refused.json") ?? [:] }
    /// Registry ids that are packaged by someone other than the agent's maker (`community.json`), with who.
    public func community() throws -> [String: String] { try table("community.json") ?? [:] }
    /// Words that name someone's agent, with the GitHub owners who may use them unlabeled (`makers.json`).
    public func makers() throws -> [String: [String]] { try table("makers.json") ?? [:] }

    /// Sesh's built-in adapters (`adapters/adapters.json`), by agent.
    public func adapters() throws -> [String: Adapter] { try table("adapters/adapters.json") ?? [:] }
    public func write(_ adapters: [String: Adapter]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try (encoder.encode(adapters) + Data("\n".utf8)).write(to: root.appendingPathComponent("adapters/adapters.json"))
    }
    /// The code Sesh changes in its own copy of an adapter (`adapters/<agent>.js`), if any.
    public func needs(_ agent: String) throws -> String? {
        guard Names.isPlain(agent), let code = try? String(contentsOf: root.appendingPathComponent("adapters/\(agent).js"), encoding: .utf8) else { return nil }
        return String(code.dropLast(code.hasSuffix("\n") ? 1 : 0))
    }

    private func table<T: Decodable>(_ name: String) throws -> T? {
        let file = root.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: file))
    }

    public static func json(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data("\n".utf8)
    }
}
