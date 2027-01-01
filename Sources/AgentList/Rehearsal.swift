import Foundation

/// One of the ACP adapters built in to Sesh, as `adapters.json` has it. `version` is
/// the newest that behaves like `baseline` (SES-1882).
public struct Adapter: Codable, Sendable, Equatable {
    public var package: String
    /// The release Sesh is known to understand, which newer ones are compared with.
    public var baseline: String
    public var version: String
    /// The Claude Code inside `version`.
    public var bundles: String?
    /// The oldest seshd that understands `version`.
    public var seshd: String
    /// The SHA-256 of `version`'s own builds on GitHub, by platform (`linux-x64`): what Sesh runs, so
    /// Claude Code needs no Node. Nil for one Sesh runs with npx.
    public var checksums: [String: String]?

    /// Every platform Sesh has builds for. A release without one of them waits for the next.
    static let platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-arm64-musl", "linux-x64", "linux-x64-musl", "windows-arm64", "windows-x64"]

    /// What GitHub says the builds in `assets` are (`claude-agent-acp-linux-x64.tar.gz`).
    static func checksums(_ assets: [Web.Release.Asset], of name: String) throws -> [String: String] {
        var found: [String: String] = [:]
        for platform in platforms {
            let file = "\(name)-\(platform).\(platform.hasPrefix("linux") ? "tar.gz" : "zip")"
            guard let digest = assets.first(where: { $0.name == file })?.digest, digest.hasPrefix("sha256:") else {
                throw Web.Failure(description: "The release has no \(file), or GitHub has no checksum of it")
            }
            let sum = digest.dropFirst("sha256:".count).lowercased()
            guard sum.count == 64, sum.allSatisfy(\.isHexDigit) else { throw Web.Failure(description: "\(file)'s checksum isn't one") }
            found[platform] = sum
        }
        return found
    }
}

/// Puts an adapter through a session in a throwaway container, with a stand-in for its model, and
/// notes the shape of everything it says. No account, no key: the container has nothing of ours.
public struct Rehearsal: Sendable {
    /// `claude` or `codex`.
    public var kind: String
    public var package: String
    public var version: String
    /// Code its script has to contain: what Sesh changes in its own copy.
    public var needs: String?

    public init(kind: String, package: String, version: String, needs: String?) {
        (self.kind, self.package, self.version, self.needs) = (kind, package, version, needs)
    }

    /// The scenes Sesh shows something for, in order: the file one writes, the next reads.
    static let scenes = ["text", "shell", "failing", "write", "read", "edit", "question", "agent", "plan"]

    private var environment: [String: String] {
        kind == "claude"
            ? ["ANTHROPIC_API_KEY": "sk-ant-none", "CLAUDE_CODE_ENABLE_TODO_TOOLS": "1", "DISABLE_TELEMETRY": "1", "DISABLE_AUTOUPDATER": "1", "ENABLE_TOOL_SEARCH": "false"]
            : ["STAND_IN_KEY": "none", "CODEX_HOME": "/tmp/h/.codex"]
    }

    private func script(port: UInt16) -> String {
        let model = "http://host.docker.internal:\(port)"
        let setUp = kind == "claude" ? "export ANTHROPIC_BASE_URL=\(model)" : """
            mkdir -p /tmp/h/.codex; cat > /tmp/h/.codex/config.toml <<END
            model_provider = "standin"
            [model_providers.standin]
            name = "Stand-in"
            base_url = "\(model)/v1"
            env_key = "STAND_IN_KEY"
            wire_api = "responses"
            supports_websockets = false
            END
            """
        let check = needs == nil ? "" : """
            node -e 'process.exit(require("fs").readFileSync(process.argv[1],"utf8").includes(Buffer.from(process.argv[2],"base64").toString())?0:1)' "$s" \(Data(needs!.utf8).base64EncodedString()) || { echo "REHEARSAL: the code Sesh changes isn't in it" >&2; exit 3; }
            """
        // Claude's is its own build, as Sesh runs it; GitHub's checksum is looked at when it's approved.
        if kind == "claude" {
            return """
                set -e; mkdir -p /tmp/h /tmp/w /tmp/a; cd /tmp/w; git init -q
                case "$(uname -m)" in aarch64|arm64) p=linux-arm64;; *) p=linux-x64;; esac
                curl -fsSL --retry 3 "https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v\(version)/claude-agent-acp-$p.tar.gz" | tar -xz -C /tmp/a
                \(setUp)
                exec /tmp/a/claude-agent-acp
                """
        }
        return """
            set -e; mkdir -p /tmp/h /tmp/w; cd /tmp/w; git init -q
            npm install --global --prefix /tmp/a --no-fund --no-audit --loglevel=error \(package)@\(version) >&2
            s=/tmp/a/lib/node_modules/\(package)/dist/index.js
            \(check)
            \(setUp)
            exec node "$s"
            """
    }

    /// The shape of a whole session. Throws what stopped it.
    public func perform(log: URL? = nil) throws -> Shape {
        let log = try log.map(Log.init)
        let answer = kind == "claude" ? StandInModel.anthropic : StandInModel.openAI
        let server = try ModelServer { method, path, body in
            log?.note("⇢ \(path)", body)
            return answer(method, path, body)
        }
        defer { server.stop() }
        let name = "adapter-rehearsal-\(UUID().uuidString.lowercased())"
        var arguments = [
            "docker", "run", "--rm", "-i", "--name", name, "--user", "1000:1000", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
            "--memory", "3g", "--cpus", "2", "--pids-limit", "512", "--add-host", "host.docker.internal:host-gateway", "--env", "HOME=/tmp/h",
        ]
        for (key, value) in environment { arguments += ["--env", "\(key)=\(value)"] }
        let line = try Line(arguments + [Trial.image, "sh", "-c", script(port: server.port)], container: name, log: log)
        defer { line.stop() }

        // What seshd says of itself (SeshACP's `ACPAgent.start`).
        let hello = try line.ask("initialize", [
            "protocolVersion": 1, "clientInfo": ["name": "sesh", "version": "0.2.0"],
            "clientCapabilities": [
                "fs": ["readTextFile": false, "writeTextFile": false], "terminal": false, "elicitation": ["form": [:], "url": [:]],
                "session": ["notices": [:], "compaction": [:], "configOptions": ["boolean": [:]]], "subagents": [:], "plan": [:],
                "auth": ["terminal": true], "_meta": ["terminal_output": true, "subagent-transcript": true],
            ],
        ], timeout: 300)
        let place: [String: JSON] = ["cwd": "/tmp/w", "mcpServers": []]
        let opened = try line.ask("session/new", .object(place))
        guard let session = opened["sessionId"] else { throw Web.Failure(description: "session/new gave no sessionId") }
        func prompt(_ scene: String) throws { _ = try line.ask("session/prompt", ["sessionId": session, "prompt": [["type": "text", "text": .string("REHEARSE-\(scene)")]]], timeout: 120) }
        let models = opened["configOptions"]?.array?.first { $0["category"]?.string == "model" }?["options"]?.array?.compactMap { $0["value"] } ?? []
        // Each model has settings of its own (Claude Code's Fast mode isn't on all of them), and which
        // is the default changes: looked at on every one, then back.
        if kind == "claude", let first = opened["configOptions"]?.array?.first(where: { $0["category"]?.string == "model" })?["currentValue"] {
            for model in models + [first] { _ = try line.ask("session/set_config_option", ["sessionId": session, "configId": "model", "value": model]) }
        }
        for scene in Self.scenes {
            // Codex asks before the first ones; the rest would need its sandbox, which a container has no room for.
            if kind == "codex", let mode = ["shell": "workspace-write", "write": "agent-full-access"][scene] {
                _ = try line.ask("session/set_config_option", ["sessionId": session, "configId": "mode", "value": .string(mode)])
            }
            // Its oldest model takes its tools another way than the newest, and changing over compacts.
            if kind == "codex", scene == "plan", let oldest = models.last { _ = try line.ask("session/set_config_option", ["sessionId": session, "configId": "model", "value": oldest]) }
            try prompt(scene)
            // Codex's subagents go on after the turn.
            if scene == "agent" { Thread.sleep(forTimeInterval: 4) }
        }
        // Stopped halfway.
        let slow = line.send("session/prompt", ["sessionId": session, "prompt": [["type": "text", "text": "REHEARSE-slow"]]])
        Thread.sleep(forTimeInterval: 3)
        line.notify("session/cancel", ["sessionId": session])
        _ = try line.reply(to: slow, "session/prompt", timeout: 60)
        // Put away, listed, and taken up again, both ways.
        let can = hello["agentCapabilities"]?["sessionCapabilities"]
        if can?["list"] != nil { _ = try line.ask("session/list", ["cwd": "/tmp/w"]) }
        if can?["close"] != nil { _ = try line.ask("session/close", ["sessionId": session]) }
        if can?["resume"] != nil {
            _ = try line.ask("session/resume", .object(place.merging(["sessionId": session]) { $1 }))
            try prompt("text")
            if can?["close"] != nil { _ = try line.ask("session/close", ["sessionId": session]) }
        }
        if hello["agentCapabilities"]?["loadSession"] == .bool(true) { _ = try line.ask("session/load", .object(place.merging(["sessionId": session]) { $1 })) }
        Thread.sleep(forTimeInterval: 1)
        return line.shape
    }

    /// Everything said, a message a line, for a look by hand.
    private final class Log: @unchecked Sendable {
        private let file: FileHandle
        private let lock = NSLock()
        init(_ url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            file = try FileHandle(forWritingTo: url)
        }
        func note(_ who: String, _ message: Data) { lock.withLock { try? file.write(contentsOf: Data("\(who) ".utf8) + message + Data("\n".utf8)) } }
    }

    /// The conversation with the adapter: JSON-RPC, a message a line.
    private final class Line: @unchecked Sendable {
        private let process = Process()
        private let input = Pipe()
        private let container: String
        private let log: Log?
        private let lock = NSCondition()
        private var next = 0, waiting: [Int: String] = [:], replies: [Int: JSON] = [:], errors = "", ended = false
        private var noted = Shape()
        var shape: Shape { lock.withLock { noted } }

        init(_ arguments: [String], container: String, log: Log?) throws {
            self.container = container
            self.log = log
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = arguments
            let (output, errors) = (Pipe(), Pipe())
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            Thread.detachNewThread { [self] in
                var line = Data()
                while true {
                    let data = output.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    line.append(data)
                    while let end = line.firstIndex(of: 0x0A) {
                        if let message = JSON(Data(line[..<end])) { hear(message) }
                        line = Data(line[line.index(after: end)...])
                    }
                }
                lock.withLock { ended = true; lock.broadcast() }
            }
            Thread.detachNewThread { [self] in
                while true {
                    let data = errors.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    lock.withLock { self.errors = String((self.errors + String(decoding: data, as: UTF8.self)).suffix(4000)) }
                }
            }
        }

        private func write(_ message: JSON) {
            log?.note("→", message.data)
            try? input.fileHandleForWriting.write(contentsOf: message.data + Data("\n".utf8))
        }

        func notify(_ method: String, _ params: JSON) { write(["jsonrpc": "2.0", "method": .string(method), "params": params]) }

        func send(_ method: String, _ params: JSON) -> Int {
            let id = lock.withLock { next += 1; waiting[next] = method; return next }
            write(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params])
            return id
        }

        func ask(_ method: String, _ params: JSON, timeout: TimeInterval = 60) throws -> JSON { try reply(to: send(method, params), method, timeout: timeout) }

        func reply(to id: Int, _ method: String, timeout: TimeInterval) throws -> JSON {
            lock.lock()
            defer { lock.unlock() }
            let deadline = Date(timeIntervalSinceNow: timeout)
            while replies[id] == nil {
                guard !ended else { throw Web.Failure(description: "It ended during \(method): \(errors.suffix(600))") }
                guard lock.wait(until: deadline) else { throw Web.Failure(description: "It didn't answer \(method) in \(Int(timeout)) seconds: \(errors.suffix(600))") }
            }
            let reply = replies[id]!
            if let error = reply["error"] { throw Web.Failure(description: "It answered \(method) with \(String(decoding: error.data, as: UTF8.self))") }
            return reply["result"] ?? .null
        }

        private func hear(_ message: JSON) {
            log?.note("←", message.data)
            guard let method = message["method"]?.string else {
                guard let id = message["id"]?.int else { return }
                lock.withLock {
                    if let result = message["result"], let method = waiting[id] { noted.add(result, at: method) }
                    replies[id] = message
                    lock.broadcast()
                }
                return
            }
            let params = message["params"] ?? .null
            let update = params["update"]?["sessionUpdate"]?.string
            lock.withLock {
                noted.add(update == nil ? params : params["update"]!, at: update.map { "\(method) \($0) " } ?? "\(method) ")
                if message["id"] != nil { noted.requests.insert(method) }
            }
            guard let id = message["id"] else { return }
            switch method {
            case "session/request_permission":
                let options = params["options"]?.array ?? []
                let allow = options.first { $0["kind"]?.string == "allow_once" } ?? options.first
                write(["jsonrpc": "2.0", "id": id, "result": ["outcome": ["outcome": "selected", "optionId": allow?["optionId"] ?? "allow"]]])
            case "elicitation/create":
                var content: [String: JSON] = [:]
                for (name, field) in params["requestedSchema"]?["properties"]?.object ?? [:] {
                    let choices = field["enum"]?.array ?? field["oneOf"]?.array?.compactMap { $0["const"] } ?? []
                    if let first = choices.first { content[name] = first }
                }
                write(["jsonrpc": "2.0", "id": id, "result": ["action": "accept", "content": .object(content)]])
            default:
                write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
            }
        }

        /// Ends the container this rehearsal made, by its own name.
        func stop() {
            try? input.fileHandleForWriting.close()
            let kill = Process()
            kill.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            kill.arguments = ["docker", "kill", container]
            kill.standardOutput = FileHandle.nullDevice
            kill.standardError = FileHandle.nullDevice
            if (try? kill.run()) != nil { kill.waitUntilExit() }
            process.waitUntilExit()
        }
    }
}
