import Crypto
import Foundation

/// The list as seshd reads it: the ACP registry's index with our agents added, and one file
/// holding it and its signature, so the two can't get out of step.
public enum Published {
    public static let registry = "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json"

    /// `list` is signed as it stands, byte for byte.
    public struct Envelope: Codable, Sendable {
        public var format = 1
        public var list: String
        /// Base64 of the Ed25519 signature over `list`'s UTF-8 bytes.
        public var signature: String
    }

    /// The registry's index and ours as one. An id the registry has is the registry's, and
    /// anything withdrawn is gone, theirs included. An entry of theirs goes through as it is, with
    /// `sesh` beside it when we know more: `community`, and `source` on ours.
    public static func merge(
        registry: Data, ours: [Folder.Agent], community: [String: String], withdrawn: [String: String], adapters: [String: Adapter] = [:], icons: String, now: Date
    ) throws -> (list: Data, warnings: [String]) {
        guard var index = try JSONSerialization.jsonObject(with: registry) as? [String: Any], let theirs = index["agents"] as? [[String: Any]], !theirs.isEmpty else {
            throw Web.Failure(description: "The registry's index has no agents")
        }
        var warnings: [String] = []
        var taken = Set<String>()
        var agents: [[String: Any]] = []
        for var agent in theirs {
            guard let id = agent["id"] as? String else { continue }
            taken.insert(id)
            guard withdrawn[id] == nil else { continue }
            agent["sesh"] = community[id] == nil ? nil : ["community": true]
            agents.append(agent)
        }
        for agent in ours where withdrawn[agent.entry.id] == nil {
            let id = agent.entry.id
            guard !taken.contains(id) else {
                warnings.append("\(id) is in the registry now, so ours is left out.")
                continue
            }
            guard var entry = try JSONSerialization.jsonObject(with: Folder.json(agent.entry)) as? [String: Any] else { continue }
            entry["icon"] = agent.icon == nil ? nil : "\(icons)/\(id).svg"
            var notes: [String: Any] = ["source": "sesh"]
            if agent.notes.community == true { notes["community"] = true }
            notes["program"] = agent.notes.program
            entry["sesh"] = notes
            agents.append(entry)
        }
        index["agents"] = agents
        // Newer Claude and Codex adapters than seshd came with. It knows the packages; this names versions, and what their own builds' checksums are.
        index["adapters"] = adapters.mapValues { adapter in
            var entry: [String: Any] = ["version": adapter.version, "seshd": adapter.seshd]
            entry["bundles"] = adapter.bundles
            entry["checksums"] = adapter.checksums
            return entry
        }
        // seshd never goes back to an older list than it has.
        index["published"] = now.formatted(.iso8601)
        return (try JSONSerialization.data(withJSONObject: index, options: [.sortedKeys, .withoutEscapingSlashes]), warnings)
    }

    public static func sign(_ list: Data, key: Curve25519.Signing.PrivateKey) throws -> Data {
        let envelope = Envelope(list: String(decoding: list, as: UTF8.self), signature: try key.signature(for: list).base64EncodedString())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(envelope)
    }

    public static func open(_ data: Data, key: Curve25519.Signing.PublicKey) throws -> Data {
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        let list = Data(envelope.list.utf8)
        guard let signature = Data(base64Encoded: envelope.signature), key.isValidSignature(signature, for: list) else {
            throw Web.Failure(description: "The signature doesn't match")
        }
        return list
    }
}
