import Foundation

/// What an adapter's messages look like, without what they say: each field's path and the types
/// it held, and the words Sesh reads in some of them (a tool call's `kind`, a mode's id).
public struct Shape: Codable, Sendable, Equatable {
    /// `session/update tool_call .content[content].content.text` → `["string"]`.
    public var fields: [String: Set<String>] = [:]
    /// What the adapter asks of its client (`session/request_permission`).
    public var requests: Set<String> = []

    public init() {}

    /// Fields whose words Sesh acts on.
    private static let words: Set<String> = ["kind", "status", "stopReason", "category", "action", "outcome", "priority", "mode"]
    /// Lists whose items' ids it does.
    private static let lists: Set<String> = ["availableModes", "configOptions", "authMethods"]

    public mutating func add(_ value: JSON, at path: String) {
        switch value {
        case .null: note("null", path)
        case .bool: note("bool", path)
        case .number: note("number", path)
        case .string(let word):
            note("string", path)
            if let field = path.split(separator: ".").last, Self.words.contains(String(field)), !path.contains(".rawInput"), !path.contains(".rawOutput") { fields["\(path) = \(word)"] = [] }
        case .array(let items):
            note("array", path)
            for item in items {
                add(item, at: path + "[]")
                if let list = path.split(separator: ".").last, Self.lists.contains(String(list)), let id = item["id"]?.string { fields["\(path) has \(id)"] = [] }
                // The permission modes, however they're offered.
                if item["category"]?.string == "mode" { for mode in item["options"]?.array ?? [] { if let id = mode["value"]?.string { fields["\(path) has mode \(id)"] = [] } } }
            }
        case .object(let object):
            // Different kinds of the same thing have fields of their own.
            let path = object["type"]?.string.map { "\(path)<\($0)>" } ?? path
            note("object", path)
            for (key, value) in object { add(value, at: "\(path).\(Self.isName(key) ? key : "*")") }
        }
    }

    private mutating func note(_ type: String, _ path: String) { fields[path, default: []].insert(type) }

    func union(_ other: Shape) -> Shape {
        var both = self
        both.fields.merge(other.fields) { $0.union($1) }
        both.requests.formUnion(other.requests)
        return both
    }

    /// A field's name, rather than an id, a path or a sentence used as a key.
    static func isName(_ key: String) -> Bool {
        key.count <= 40 && !key.isEmpty && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-/".contains($0)) } && key.count(where: \.isNumber) <= 3
    }

    /// What `new` changes that a client of `old` could trip on: something it had is gone, holds
    /// another type, or the adapter asks its client for something else. `also` is the old one a
    /// second time: only what both had counts.
    public static func problems(old: Shape, also: Shape, new: Shape) -> [String] {
        var problems: [String] = []
        for (path, types) in old.fields.sorted(by: { $0.key < $1.key }) {
            guard let again = also.fields[path] else { continue }
            guard let now = new.fields[path] else {
                // One line for a lost object, not one for each field in it.
                let isInLost = old.fields.keys.contains { parent in
                    parent.count < path.count && path.hasPrefix(parent) && ".[<".contains(path[path.index(path.startIndex, offsetBy: parent.count)]) && also.fields[parent] != nil && new.fields[parent] == nil
                }
                if !isInLost { problems.append("gone: \(path)") }
                continue
            }
            let extra = now.subtracting(types.union(again)).subtracting(["null"])
            if !extra.isEmpty { problems.append("changed: \(path) was \(types.union(again).sorted().joined(separator: "/")), is \(extra.sorted().joined(separator: "/")) too") }
        }
        for request in new.requests.subtracting(old.requests.union(also.requests)).sorted() { problems.append("asks its client for \(request)") }
        return problems
    }

    /// What `new` adds, for whoever reads the report.
    public static func news(old: Shape, also: Shape, new: Shape) -> [String] {
        let known = Set(old.fields.keys).union(also.fields.keys)
        return new.fields.keys.filter { path in
            !known.contains(path) && !new.fields.keys.contains { parent in
                parent.count < path.count && path.hasPrefix(parent) && ".[<".contains(path[path.index(path.startIndex, offsetBy: parent.count)]) && !known.contains(parent)
            }
        }.sorted()
    }
}
