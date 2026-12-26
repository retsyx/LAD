import CryptoKit
import Foundation
import XCTest
@testable import LAD

/// A design saved as a package in a temporary folder, which goes when this does.
final class SavedProject {
    private let folder: URL
    let url: URL

    private init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-saved-project-\(UUID())", isDirectory: true)
        url = folder.appendingPathComponent("Design.lad", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    /// Saves a design as LAD does.
    convenience init(_ project: LADProject) throws {
        try self.init()
        try ProjectStore.write(project, to: url)
        ProjectStore.releaseCache(for: url)
    }

    /// Writes a package that holds these records, in the shape `records()`
    /// returns. Every name, size and hash fits what is written, so LAD refuses
    /// the package only for what the records say. An asset is written as it is
    /// given, also under a key that isn't its hash.
    convenience init(records: [String: Any]) throws {
        try self.init()
        var root = records
        let revisions = try XCTUnwrap(root.removeValue(forKey: "revisions") as? [[String: Any]])
        let messages = try XCTUnwrap(root.removeValue(forKey: "messages") as? [[String: Any]])
        let tasks = try root.removeValue(forKey: "taskAudits").map { try XCTUnwrap($0 as? [[String: Any]]) } ?? []
        let assets = try XCTUnwrap(root.removeValue(forKey: "assets") as? [String: Data])

        let partsFields: Set = ["parts", "partLayout", "hiddenSolids", "partColors", "partMaterials", "jointPositions"]
        let entries = try revisions.map { revision in
            let id = try XCTUnwrap(revision["id"] as? String)
            var recipe = revision.filter { !partsFields.contains($0.key) }
            var entry: [String: Any] = ["id": id]
            entry["name"] = recipe.removeValue(forKey: "name")
            entry["recipe"] = try file("revisions/\(id)/recipe", recipe)
            entry["parts"] = try file("revisions/\(id)/parts", revision.filter { partsFields.contains($0.key) })
            return entry
        }
        root["revisions"] = try index("revisions", ["entries": entries])

        root["conversation"] = try index("conversation", ["chunks": chunks("conversation/messages", messages)])

        let taskFiles = try tasks.map { record in
            var task = record
            let folder = "activity/\(try XCTUnwrap(task["id"] as? String))"
            task["eventChunks"] = try chunks("\(folder)/events", XCTUnwrap(task.removeValue(forKey: "events") as? [[String: Any]]))
            return try file("\(folder)/task", task)
        }
        root["activity"] = try index("activity", ["tasks": taskFiles])

        var descriptors = [String: [String: Any]]()
        for (key, bytes) in assets {
            let path = "assets/sha256/\(key.prefix(2))/\(key)"
            try write(bytes, to: path)
            descriptors[String(key.prefix(2)).lowercased(), default: [:]][key] =
                ["path": path, "sha256": key, "byteCount": bytes.count, "storedByteCount": bytes.count, "codec": "raw"] as [String: Any]
        }
        let buckets = try Dictionary(uniqueKeysWithValues: descriptors.map { ($0.key, try file("catalog/assets-\($0.key)", $0.value)) })
        root["catalog"] = try index("catalog", ["buckets": buckets])
        try write(JSONSerialization.data(withJSONObject: root), to: "project.json")
    }

    deinit {
        ProjectStore.releaseCache(for: url)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Opens the design from its files alone.
    func read() throws -> LADProject { try ProjectStore.read(from: url, caching: false) }

    /// What the package's files hold: the fields of project.json, with every
    /// version, message, task and asset in place of the reference to its file.
    func records() throws -> [String: Any] {
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: ProjectStore.readArchive(from: url)) as? [String: Any])
        func section(_ name: String, _ list: String) throws -> [Any] {
            try XCTUnwrap(record(XCTUnwrap(records.removeValue(forKey: name)))[list] as? [Any])
        }
        records["revisions"] = try section("revisions", "entries").map { entry in
            let entry = try XCTUnwrap(entry as? [String: Any])
            var revision = try record(XCTUnwrap(entry["recipe"])).merging(record(XCTUnwrap(entry["parts"]))) { $1 }
            revision["name"] = entry["name"]
            return revision
        }
        records["messages"] = try section("conversation", "chunks").flatMap(chunk)
        let tasks = try section("activity", "tasks").map { reference in
            var task = try record(reference)
            task["events"] = try XCTUnwrap(task.removeValue(forKey: "eventChunks") as? [Any]).flatMap(chunk)
            return task
        }
        records["taskAudits"] = tasks.isEmpty ? nil : tasks
        records["assets"] = try assetCatalog(url).mapValues { descriptor in
            let stored = try Data(contentsOf: url.appendingPathComponent(XCTUnwrap(descriptor["path"] as? String)))
            return try ProjectPackage.expandedAsset(stored, codec: XCTUnwrap(descriptor["codec"] as? String),
                                                    byteCount: XCTUnwrap(descriptor["byteCount"] as? Int))
        }
        records["catalog"] = nil
        return records
    }

    /// The text of every file but the assets.
    func text() throws -> String {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil))
        return try files.compactMap { $0 as? URL }.filter { $0.pathExtension == "json" }
            .map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    private func object(_ reference: Any) throws -> Any {
        let path = try XCTUnwrap((reference as? [String: Any])?["path"] as? String)
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url.appendingPathComponent(path)))
    }

    private func record(_ reference: Any) throws -> [String: Any] { try XCTUnwrap(object(reference) as? [String: Any]) }
    private func chunk(_ reference: Any) throws -> [[String: Any]] { try XCTUnwrap(object(reference) as? [[String: Any]]) }

    private func write(_ data: Data, to path: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    private func file(_ name: String, _ record: Any, index: Bool = false) throws -> [String: String] {
        let data = try JSONSerialization.data(withJSONObject: record)
        let hash = SHA256.hexDigest(data), path = "\(name)-\(index ? "1" : hash).json"
        try write(data, to: path)
        return ["path": path, "sha256": hash]
    }

    private func index(_ section: String, _ record: Any) throws -> [String: String] {
        try file("\(section)/index", record, index: true)
    }

    private func chunks(_ name: String, _ records: [[String: Any]]) throws -> [[String: String]] {
        try stride(from: 0, to: records.count, by: ProjectPackage.maximumChunkRecords).map {
            try file(name, Array(records[$0..<min($0 + ProjectPackage.maximumChunkRecords, records.count)]))
        }
    }
}

/// Fails unless LAD refuses to open a package that holds these records.
func assertRefused(_ records: [String: Any], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
    let saved = try SavedProject(records: records)
    XCTAssertThrowsError(try saved.read(), message, file: file, line: line)
}
