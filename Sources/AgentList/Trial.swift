import Foundation

/// Installs an agent in a throwaway container, as seshd would on a machine, starts it and says
/// ACP's `initialize`. The container has no credentials, no files of ours and no privileges.
public struct Trial: Sendable {
    public static let image = "node:24-trixie"
    public static let uvImage = "ghcr.io/astral-sh/uv:python3.13-trixie"
    public var platform: String
    public var timeout: Int
    public init(platform: String, timeout: Int = 240) { (self.platform, self.timeout) = (platform, timeout) }

    public enum Result: Sendable, Equatable {
        case started(String)
        case failed(String)
        /// It has no Linux build, so a container can't run it.
        case untested
    }

    static let hello = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false},"clientInfo":{"name":"agent-list","version":"1"}}}"#

    /// The script and image for the way seshd would pick: its own build, then npm, then uv.
    static func script(_ entry: Entry, platform: String) -> (image: String, script: String)? {
        func quoted(_ words: [String]) -> String { words.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ") }
        func run(_ command: String, _ args: [String]?, _ env: [String: String]?) -> String {
            let variables = (env ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            return "(printf '%s\\n' \(quoted([hello])); sleep 60) | \(variables.isEmpty ? "" : "env \(quoted(variables)) ")\(command) \(quoted(args ?? []))"
        }
        if let build = entry.distribution.binary?[platform] {
            let name = URL(string: build.archive)?.lastPathComponent.lowercased() ?? ""
            let unpack = if name.hasSuffix(".zip") { "unzip -q ../a" } else if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") { "tar -xzf ../a" }
                else if name.hasSuffix(".tar.bz2") || name.hasSuffix(".tbz2") { "tar -xjf ../a" } else { "mkdir -p \"$(dirname \(quoted([build.cmd])))\" && cp ../a \(quoted([build.cmd]))" }
            return (image, """
                set -e; cd /tmp; curl -fsSL -o a \(quoted([build.archive])); echo \(quoted(["\(build.sha256 ?? "")  a"])) | sha256sum -c - >&2
                mkdir f; cd f; \(unpack); chmod +x \(quoted([build.cmd])); p="$PWD"/\(quoted([build.cmd])); mkdir /tmp/w; cd /tmp/w
                \(run("\"$p\"", build.args, build.env))
                """)
        }
        if let npx = entry.distribution.npx, let (name, _) = Names.npm(npx.package) {
            let unscoped = name.split(separator: "/").last.map(String.init) ?? name
            return (image, """
                set -e; mkdir /tmp/w; cd /tmp/w; npm install --global --prefix /tmp/a --no-fund --no-audit --loglevel=error \(quoted([npx.package])) >&2
                b=$(node -e 'const p=require(process.argv[1]),u=process.argv[2],b=p.bin;const k=typeof b==="string"?[p.name.split("/").pop()]:Object.keys(b||{});console.log(k.length===1?k[0]:k.includes(u)?u:k.sort()[0]||"")' \(quoted(["/tmp/a/lib/node_modules/\(name)/package.json", unscoped])))
                test -n "$b"; \(run("\"/tmp/a/bin/$b\"", npx.args, npx.env))
                """)
        }
        if let uvx = entry.distribution.uvx {
            return (uvImage, "set -e; mkdir /tmp/w; cd /tmp/w; \(run("uvx \(quoted([uvx.package]))", uvx.args, uvx.env))")
        }
        return nil
    }

    public func start(_ entry: Entry) async -> Result {
        // An agent with only the other architecture's build runs emulated.
        let other = platform == "linux-x86_64" ? "linux-aarch64" : "linux-x86_64"
        guard let (platform, image, script) = [platform, other].lazy.compactMap({ platform in Self.script(entry, platform: platform).map { (platform, $0.image, $0.script) } }).first else { return .untested }
        let name = "agent-trial-\(UUID().uuidString.lowercased())"
        let arguments = [
            "run", "--rm", "--name", name, "--platform", platform == "linux-x86_64" ? "linux/amd64" : "linux/arm64", "--user", "1000:1000", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
            "--memory", "2g", "--cpus", "2", "--pids-limit", "512", "--env", "HOME=/tmp/h", "--env", "CI=1", image, "sh", "-c", "mkdir -p /tmp/h; " + script,
        ]
        let timeout = self.timeout
        return await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: Self.converse(arguments, name: name, timeout: timeout)) }
        }
    }

    private static func converse(_ arguments: [String], name: String, timeout: Int) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["docker"] + arguments
        let (output, errors) = (Pipe(), Pipe())
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let heard = Heard()
        output.fileHandleForReading.readabilityHandler = { heard.output($0.availableData) }
        errors.fileHandleForReading.readabilityHandler = { heard.errors($0.availableData) }
        do { try process.run() } catch { return .failed("Couldn't run docker: \(error)") }
        let deadline = Date.now.addingTimeInterval(TimeInterval(timeout))
        while process.isRunning, heard.answer == nil, Date.now < deadline { usleep(100_000) }
        let ended = !process.isRunning
        if ended { usleep(200_000) }
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        // Only the container this trial made, by its own name.
        if !ended {
            let stop = Process()
            stop.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            stop.arguments = ["docker", "kill", name]
            stop.standardOutput = FileHandle.nullDevice
            stop.standardError = FileHandle.nullDevice
            try? stop.run()
            stop.waitUntilExit()
            process.waitUntilExit()
        }
        if let answer = heard.answer { return answer }
        return .failed((ended ? "It ended without answering. " : "It didn't answer in \(timeout) seconds. ") + heard.tail)
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var line = Data(), said = Data(), result: Result?
        var answer: Result? { lock.withLock { result } }
        var tail: String { lock.withLock { String(decoding: said.suffix(400), as: UTF8.self).split(whereSeparator: \.isNewline).suffix(4).joined(separator: " | ") } }
        func errors(_ data: Data) { lock.withLock { said.append(data); if said.count > 8192 { said = said.suffix(4096) } } }
        func output(_ data: Data) {
            lock.withLock {
                line.append(data)
                while let end = line.firstIndex(of: 0x0A) {
                    read(line[..<end])
                    line = Data(line[line.index(after: end)...])
                }
                if line.count > 4_000_000 { line = Data() }
            }
        }
        private func read(_ data: Data) {
            guard result == nil, let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any], (reply["id"] as? Int) == 0 else { return }
            if let answer = reply["result"] as? [String: Any], let version = answer["protocolVersion"] as? Int { result = .started("ACP \(version)") }
            else if let error = reply["error"] { result = .failed("It answered initialize with an error: \(error)") }
        }
    }
}
