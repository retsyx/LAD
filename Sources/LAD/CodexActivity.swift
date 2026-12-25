import Foundation

/// Convert public app-server items into audit facts. Agent messages and
/// reasoning are deliberately handled elsewhere, never copied into this log.
enum CodexActivity {
    /// `id` is unique within the task; `completed` marks the item's final
    /// update. Updates keep the item's original start time.
    static func event(item: [String: Any], id rawID: String, completed: Bool, ownServer: String = "lad",
                      starts: inout [String: Date]) -> ProjectActivityEvent? {
        guard let kind = item["type"] as? String, !rawID.isEmpty, rawID.utf8.count <= 900,
              rawID.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let category: String
        let title: String
        let input: String?
        let output: String?
        switch kind {
        case "commandExecution":
            category = "command"
            title = String((item["command"] as? String ?? "Command").prefix(180))
            input = item["command"] as? String
            output = item["aggregatedOutput"] as? String
        case "mcpToolCall":
            let server = item["server"] as? String ?? "MCP"
            // Native LAD calls are logged by the trusted host with exact
            // results and timing; the agent's copy can contain PNG base64.
            guard server != ownServer else { return nil }
            category = "tool"
            title = "\(server) · \(item["tool"] as? String ?? "Tool")"
            input = value(item["arguments"]).map { json(sanitize($0)) }
            output = (value(item["result"]) ?? value(item["error"])).map { json(sanitize($0)) }
        case "fileChange":
            category = "file_change"; title = "Workspace file changes"
            input = value(item["changes"]).map { json(sanitize($0)) }; output = nil
        case "webSearch":
            // Codex searches the web and reads its pages with one tool.
            let page = (item["action"] as? [String: Any])?["url"] as? String
            category = "web_search"; title = page == nil ? "Web search" : "Web page"
            input = page ?? item["query"] as? String
            output = json(sanitize(item))
        case "plan":
            category = "plan"; title = "Task plan"
            input = nil; output = json(sanitize(item))
        default: return nil
        }
        let id = "cli:\(rawID)"
        let now = Date()
        let started = starts[id] ?? now
        starts[id] = started
        let status = status(of: item, completed: completed)
        let duration = (item["durationMs"] as? Double).map { $0 / 1_000 }
            ?? (completed ? now.timeIntervalSince(started) : nil)
        return ProjectActivityEvent(id: id, date: started, category: category, title: title, status: status,
                                    input: input, output: output, durationSeconds: duration)
    }

    /// How an item stands, as it says itself. One without a state of its own
    /// only runs or has ended.
    static func status(of item: [String: Any], completed: Bool) -> String {
        // What another agent did is an item by itself, which has only a kind.
        let own = item["status"] as? String ?? (item["type"] as? String == "subAgentActivity" ? item["kind"] as? String : nil)
        switch own {
        case "canceled", "cancelled": return "canceled"
        case "interrupted": return "interrupted"
        case "failed", "declined": return "failed"
        default:
            if value(item["error"]) != nil || (item["exitCode"] as? Int).map({ $0 != 0 }) == true || item["success"] as? Bool == false { return "failed" }
            return completed ? "completed" : "running"
        }
    }

    /// A field's value. Agents send a field without one as null.
    static func value(_ field: Any?) -> Any? { field is NSNull ? nil : field }

    static func sanitize(_ value: Any) -> Any {
        if let text = value as? String, text.hasPrefix("data:image/") || text.hasPrefix("data:audio/") {
            return "Derived media attachment (not stored)"
        }
        if let values = value as? [Any] { return values.map(sanitize) }
        guard var object = value as? [String: Any] else { return value }
        let mediaType = object["type"] as? String ?? ""
        let mimeType = object["mimeType"] as? String ?? ""
        if ["image", "audio", "image_url", "input_image"].contains(mediaType) || mimeType.hasPrefix("image/") || mimeType.hasPrefix("audio/") {
            if let data = object.removeValue(forKey: "data") as? String { object["encodedByteCount"] = data.utf8.count }
            if let data = object.removeValue(forKey: "blob") as? String { object["encodedByteCount"] = data.utf8.count }
            if let url = object["image_url"] as? String, url.hasPrefix("data:") { object["image_url"] = "Derived image attachment (not stored)" }
            if let url = object["url"] as? String, url.hasPrefix("data:") { object["url"] = "Derived image attachment (not stored)" }
        }
        return object.mapValues(sanitize)
    }

    static func json(_ value: Any) -> String {
        guard (try? CheckedJSON.check(value, named: "event")) != nil, let data = try? JSONSerialization.data(withJSONObject: value,
            options: [.sortedKeys, .prettyPrinted, .fragmentsAllowed, .withoutEscapingSlashes]) else { return String(describing: value) }
        return String(decoding: data, as: UTF8.self)
    }
}
