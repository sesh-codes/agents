import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A stand-in for Anthropic's and OpenAI's APIs, so an adapter can be put through its paces
/// without an account: `StandInModel` says what the model answers. HTTP/1.1, one reply a connection.
public final class ModelServer: Sendable {
    /// A reply: its type and its parts, each sent after a pause.
    public struct Reply: Sendable {
        var status = "200 OK"
        var type = "application/json"
        var parts: [String]
        var pause: TimeInterval = 0
    }

    public let port: UInt16
    private let listener: Int32
    private let answer: @Sendable (_ method: String, _ path: String, _ body: Data) -> Reply

    /// Listens on every address, as a container reaches it on the host's.
    public init(_ answer: @escaping @Sendable (String, String, Data) -> Reply) throws {
        signal(SIGPIPE, SIG_IGN)
        #if canImport(Glibc)
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_ANY
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) == 0 && listen(listener, 64) == 0 && getsockname(listener, $0, &length) == 0 }
        }
        guard listener >= 0, bound else { throw Web.Failure(description: "Can't listen: \(String(cString: strerror(errno)))") }
        self.listener = listener
        self.answer = answer
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { if errno == EINTR || errno == ECONNABORTED { continue } else { return } }
                Thread.detachNewThread { [self] in
                    serve(connection)
                    close(connection)
                }
            }
        }
    }

    public func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private func serve(_ connection: Int32) {
        var received = Data()
        func more() -> Bool {
            var buffer = [UInt8](repeating: 0, count: 65536)
            let count = recv(connection, &buffer, buffer.count, 0)
            if count > 0 { received.append(contentsOf: buffer[..<count]) }
            return count > 0
        }
        func send(_ text: String) -> Bool {
            var data = Data(text.utf8)
            while !data.isEmpty {
                let sent = data.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
                guard sent > 0 else { return false }
                data = Data(data.dropFirst(sent))
            }
            return true
        }
        let blank = Data("\r\n\r\n".utf8)
        while received.range(of: blank) == nil { guard received.count < 1 << 20, more() else { return } }
        let end = received.range(of: blank)!
        let lines = String(decoding: received[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["expect"] != nil, !send("HTTP/1.1 100 Continue\r\n\r\n") { return }
        var body = Data()
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            var at = end.upperBound
            while true {
                var line = received[at...].range(of: Data("\r\n".utf8))
                while line == nil { guard more() else { return }; line = received[at...].range(of: Data("\r\n".utf8)) }
                guard let size = Int(String(decoding: received[at..<line!.lowerBound], as: UTF8.self).split(separator: ";").first ?? "", radix: 16) else { return }
                while received.count < line!.upperBound + size + 2 { guard more() else { return } }
                if size == 0 { break }
                body.append(received[line!.upperBound..<line!.upperBound + size])
                at = line!.upperBound + size + 2
            }
        } else {
            let length = headers["content-length"].flatMap(Int.init) ?? 0
            while received.count < end.upperBound + length { guard more() else { return } }
            body = Data(received[end.upperBound..<end.upperBound + length])
        }
        let reply = answer(String(first[0]), String(first[1]), body)
        guard send("HTTP/1.1 \(reply.status)\r\nContent-Type: \(reply.type)\r\nConnection: close\r\n\r\n") else { return }
        for part in reply.parts {
            guard send(part) else { return }
            if reply.pause > 0 { Thread.sleep(forTimeInterval: reply.pause) }
        }
    }
}

/// What the stand-in model says. The prompt names what it should do (`REHEARSE-shell`), and once
/// its tool has answered it's done.
public enum StandInModel {
    /// The last thing asked for in `text`.
    static func scene(_ text: String) -> String? {
        guard let mark = text.range(of: "REHEARSE-", options: .backwards) else { return nil }
        let word = text[mark.upperBound...].prefix { $0.isLetter }
        return word.isEmpty ? nil : String(word)
    }

    /// Every string in `json`, joined.
    static func text(_ json: JSON?) -> String {
        switch json {
        case .string(let string): string
        case .array(let array): array.map { text($0) }.joined(separator: "\n")
        case .object(let object): object.sorted { $0.key < $1.key }.map { text($0.value) }.joined(separator: "\n")
        default: ""
        }
    }

    static func events(_ events: [JSON], pause: TimeInterval = 0) -> ModelServer.Reply {
        .init(type: "text/event-stream", parts: events.map { "event: \($0["type"]?.string ?? "")\ndata: \(String(decoding: $0.data, as: UTF8.self))\n\n" }, pause: pause)
    }

    // MARK: - Anthropic

    public static func anthropic(_ method: String, _ path: String, _ body: Data) -> ModelServer.Reply {
        let path = path.split(separator: "?").first.map(String.init) ?? path
        guard path.hasSuffix("/v1/messages"), let request = JSON(body) else {
            if path.hasSuffix("/count_tokens") { return .init(parts: [#"{"input_tokens":100}"#]) }
            return .init(status: "404 Not Found", parts: [#"{"type":"error","error":{"type":"not_found_error","message":"Not here"}}"#])
        }
        let tools = Set(request["tools"]?.array?.compactMap { $0["name"]?.string } ?? [])
        let last = request["messages"]?.array?.last { $0["role"]?.string == "user" }
        let answered = last?["content"]?.array?.contains { $0["type"]?.string == "tool_result" } == true
        let scene = answered || tools.isEmpty ? nil : scene(text(last?["content"]))
        let model = request["model"]?.string ?? "claude"
        var blocks: [JSON] = [["type": "text", "text": "It is done, as you asked."]]
        func use(_ names: [String], _ input: JSON) {
            guard let name = names.first(where: tools.contains) else { return blocks = [["type": "text", "text": .string("There's no \(names[0]) here, only \(tools.sorted().joined(separator: ", ")).")]] }
            blocks = [["type": "text", "text": "I'll do that."], ["type": "tool_use", "id": .string("toolu_\(UUID().uuidString.prefix(12))"), "name": .string(name), "input": input]]
        }
        switch scene {
        case "text": blocks = [["type": "thinking", "thinking": "They want a few words."], ["type": "text", "text": "Here are **a few** words.\n\n- One\n- Two"]]
        case "slow": blocks = [["type": "text", "text": .string(String(repeating: "Still going. ", count: 400))]]
        case "shell": use(["Bash"], ["command": "touch made && echo made it", "description": "Make a file"])
        case "failing": use(["Bash"], ["command": "echo no >&2; mkdir /proc/no", "description": "Fail"])
        case "write": use(["Write"], ["file_path": "/tmp/w/note.txt", "content": "one\ntwo\n"])
        case "read": use(["Read"], ["file_path": "/tmp/w/note.txt"])
        case "edit": use(["Edit"], ["file_path": "/tmp/w/note.txt", "old_string": "two", "new_string": "three"])
        case "plan": use(["TaskCreate"], ["subject": "First thing", "description": "Do the first thing", "activeForm": "Doing the first thing"])
        case "agent": use(["Agent", "Task"], ["description": "Look around", "prompt": "REHEARSE-shell", "subagent_type": "general-purpose", "run_in_background": false])
        case "question": use(["AskUserQuestion"], ["questions": [["question": "Which one?", "header": "One", "multiSelect": false, "options": [["label": "A", "description": "The first"], ["label": "B", "description": "The second"]]]]])
        default: break
        }
        let usage: JSON = ["input_tokens": 100, "output_tokens": 20, "cache_creation_input_tokens": 10, "cache_read_input_tokens": 10]
        let id = JSON.string("msg_\(UUID().uuidString.prefix(12))")
        let stop: JSON = blocks.last?["type"]?.string == "tool_use" ? "tool_use" : "end_turn"
        if request["stream"] != .bool(true) {
            return .init(parts: [String(decoding: (["id": id, "type": "message", "role": "assistant", "model": .string(model), "content": .array(blocks), "stop_reason": stop, "stop_sequence": nil, "usage": usage] as JSON).data, as: UTF8.self)])
        }
        var events: [JSON] = [["type": "message_start", "message": ["id": id, "type": "message", "role": "assistant", "model": .string(model), "content": [], "stop_reason": nil, "stop_sequence": nil, "usage": usage]]]
        for (number, block) in blocks.enumerated() {
            let index = JSON.number(Double(number))
            func delta(_ delta: JSON) { events.append(["type": "content_block_delta", "index": index, "delta": delta]) }
            switch block["type"]?.string {
            case "thinking":
                events.append(["type": "content_block_start", "index": index, "content_block": ["type": "thinking", "thinking": "", "signature": ""]])
                delta(["type": "thinking_delta", "thinking": block["thinking"]!])
                delta(["type": "signature_delta", "signature": "c2lnbmVk"])
            case "tool_use":
                events.append(["type": "content_block_start", "index": index, "content_block": ["type": "tool_use", "id": block["id"]!, "name": block["name"]!, "input": [:]]])
                delta(["type": "input_json_delta", "partial_json": .string(String(decoding: block["input"]!.data, as: UTF8.self))])
            default:
                events.append(["type": "content_block_start", "index": index, "content_block": ["type": "text", "text": ""]])
                for piece in pieces(block["text"]?.string ?? "") { delta(["type": "text_delta", "text": .string(piece)]) }
            }
            events.append(["type": "content_block_stop", "index": index])
        }
        events.append(["type": "message_delta", "delta": ["stop_reason": stop, "stop_sequence": nil], "usage": usage])
        events.append(["type": "message_stop"])
        return self.events(events, pause: scene == "slow" ? 0.2 : 0)
    }

    static func pieces(_ text: String) -> [String] {
        stride(from: 0, to: text.count, by: 13).map { String(text.dropFirst($0).prefix(13)) }
    }

    // MARK: - OpenAI

    public static func openAI(_ method: String, _ path: String, _ body: Data) -> ModelServer.Reply {
        guard path.hasSuffix("/responses"), let request = JSON(body) else {
            return .init(status: "404 Not Found", parts: [#"{"error":{"message":"Not here","type":"invalid_request_error"}}"#])
        }
        // Newer models get theirs as a message, in namespaces, most behind one that runs JavaScript.
        let items = request["input"]?.array ?? []
        var tools: [String: (type: String, namespace: JSON?)] = [:]
        func add(_ list: [JSON], in namespace: JSON?) {
            for tool in list {
                guard let name = tool["name"]?.string, let type = tool["type"]?.string else { continue }
                if type == "namespace" { add(tool["tools"]?.array ?? [], in: .string(name)) } else { tools[name] = (type, namespace) }
            }
        }
        add(request["tools"]?.array ?? [], in: nil)
        for item in items where item["type"]?.string == "additional_tools" { add(item["tools"]?.array ?? [], in: nil) }
        let answered = items.last?["type"]?.string?.hasSuffix("_output") == true
        let asked = items.last { $0["role"]?.string != "assistant" && $0["type"]?.string != "additional_tools" && text($0).contains("REHEARSE-") }
        let scene = answered || tools.isEmpty ? nil : scene(text(asked))
        var output: [JSON] = []
        func say(_ text: String) { output.append(["type": "message", "role": "assistant", "id": .string("msg_\(UUID().uuidString.prefix(12))"), "content": [["type": "output_text", "text": .string(text), "annotations": []]]]) }
        func call(_ wanted: [String], _ input: JSON) {
            // `apply_patch` takes its text as it is, the others JSON.
            let raw = input["input"]?.string
            let id = JSON.string("call_\(UUID().uuidString.prefix(12))")
            func item(_ name: String, _ tool: (type: String, namespace: JSON?), _ input: String) {
                var item: [String: JSON] = ["call_id": id, "name": .string(name)]
                item["namespace"] = tool.namespace
                item.merge(tool.type == "custom"
                    ? ["type": "custom_tool_call", "id": .string("ctc_\(UUID().uuidString.prefix(12))"), "input": .string(input)]
                    : ["type": "function_call", "id": .string("fc_\(UUID().uuidString.prefix(12))"), "arguments": .string(input)]) { $1 }
                output.append(.object(item))
            }
            let json = String(decoding: input.data, as: UTF8.self)
            if let name = wanted.first(where: { tools[$0] != nil }), let tool = tools[name] {
                item(name, tool, tool.type == "custom" ? raw ?? json : json)
            } else if let exec = tools["exec"], exec.type == "custom" {
                item("exec", exec, "text(await tools.\(wanted[0])(\(raw.map { String(decoding: JSON.string($0).data, as: UTF8.self) } ?? json)))")
            } else { say("There's no \(wanted[0]) here, only \(tools.keys.sorted().joined(separator: ", ")).") }
        }
        func shell(_ command: String, asking: Bool = false) {
            let ask: [String: JSON] = asking ? ["sandbox_permissions": "require_escalated", "justification": "May I make a file?"] : [:]
            if tools["shell_command"] != nil { call(["shell_command"], .object(["command": .string(command)].merging(ask) { $1 })) }
            else if tools["shell"] != nil { call(["shell"], .object(["command": ["sh", "-c", .string(command)]].merging(ask) { $1 })) }
            else { call(["exec_command"], .object(["cmd": .string(command)].merging(ask) { $1 })) }
        }
        switch scene {
        case "text":
            output.append(["type": "reasoning", "id": .string("rs_\(UUID().uuidString.prefix(12))"), "summary": [["type": "summary_text", "text": "**Thinking**\n\nThey want a few words."]], "encrypted_content": "c2VhbGVk"])
            say("Here are **a few** words.\n\n- One\n- Two")
        case "slow": say(String(repeating: "Still going. ", count: 400))
        case "shell": shell("touch made && echo made it", asking: true)
        case "failing": shell("echo no >&2; mkdir /proc/no", asking: true)
        case "read": shell("cat /tmp/w/note.txt")
        case "write": call(["apply_patch"], ["input": "*** Begin Patch\n*** Add File: note.txt\n+one\n+two\n*** End Patch\n"])
        case "edit": call(["apply_patch"], ["input": "*** Begin Patch\n*** Update File: note.txt\n@@\n one\n-two\n+three\n*** End Patch\n"])
        case "plan": call(["update_plan"], ["plan": [["step": "First thing", "status": "in_progress"], ["step": "Second thing", "status": "pending"]]])
        case "agent": call(["spawn_agent"], ["message": "REHEARSE-shell", "task_name": "look_around", "fork_turns": "none"])
        case "question": call([tools["request_user_input"] == nil ? "request_user_input_async" : "request_user_input"], ["questions": [["id": "one", "header": "One", "question": "Which one?", "options": [["label": "A", "description": "The first"], ["label": "B", "description": "The second"]]]]])
        default: say("It is done, as you asked.")
        }
        let id = JSON.string("resp_\(UUID().uuidString.prefix(12))")
        var events: [JSON] = [["type": "response.created", "response": ["id": id]]]
        for (number, item) in output.enumerated() {
            let index = JSON.number(Double(number))
            switch item["type"]?.string {
            case "message":
                events.append(["type": "response.output_item.added", "output_index": index, "item": ["type": "message", "role": "assistant", "id": item["id"]!, "content": []]])
                for piece in pieces(item["content"]?.array?.first?["text"]?.string ?? "") {
                    events.append(["type": "response.output_text.delta", "item_id": item["id"]!, "output_index": index, "content_index": 0, "delta": .string(piece)])
                }
            case "reasoning":
                events.append(["type": "response.output_item.added", "output_index": index, "item": ["type": "reasoning", "id": item["id"]!, "summary": []]])
                events.append(["type": "response.reasoning_summary_part.added", "item_id": item["id"]!, "output_index": index, "summary_index": 0])
                events.append(["type": "response.reasoning_summary_text.delta", "item_id": item["id"]!, "output_index": index, "summary_index": 0, "delta": item["summary"]!.array![0]["text"]!])
            default: break
            }
            events.append(["type": "response.output_item.done", "output_index": index, "item": item])
        }
        let usage: JSON = ["input_tokens": 100, "input_tokens_details": ["cached_tokens": 10], "output_tokens": 20, "output_tokens_details": ["reasoning_tokens": 5], "total_tokens": 120]
        events.append(["type": "response.completed", "response": ["id": id, "status": "completed", "output": .array(output), "usage": usage]])
        return self.events(events, pause: scene == "slow" ? 0.2 : 0)
    }
}
