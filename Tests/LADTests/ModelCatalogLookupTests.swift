import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import LAD

/// One lookup of an agent's models serves every window. The stand-in programs
/// answer only once the test releases them.
final class ModelCatalogLookupTests: XCTestCase {
    @MainActor
    func testAWindowThatStopsWaitingLeavesTheLookupToTheOthers() async throws {
        for vendor in AgentVendor.allCases {
            let program = try GatedCatalogProgram(vendor, models: ["model-a"])
            defer { program.remove() }
            let catalog = CodexModelCatalog(vendor: vendor)
            let first = Task { await catalog.refresh(executable: program.path) }
            try await program.waitForStart()
            let second = Task { await catalog.refresh(executable: program.path) }
            await Task.yield()
            first.cancel()
            await first.value
            XCTAssertTrue(catalog.isLoading, "A caller that stops waiting returns at once and leaves the lookup running")
            program.release()
            await second.value
            XCTAssertEqual(catalog.models.map(\.id), ["model-a"], "\(vendor)")
            XCTAssertNil(catalog.error)
            XCTAssertFalse(catalog.isLoading)
            XCTAssertEqual(try program.processIDs().count, 1, "Both windows share one lookup")
        }
    }

    @MainActor
    func testALookupNobodyWaitsForStillFillsTheListOrSaysWhyItCouldNot() async throws {
        for vendor in AgentVendor.allCases {
            for fails in [false, true] {
                let program = try GatedCatalogProgram(vendor, models: fails ? nil : ["model-a"])
                defer { program.remove() }
                let catalog = CodexModelCatalog(vendor: vendor)
                let only = Task { await catalog.refresh(executable: program.path) }
                try await program.waitForStart()
                only.cancel()
                await only.value
                program.release()
                try await waitUntil("the lookup to finish") { !catalog.isLoading }
                XCTAssertEqual(catalog.models.map(\.id), fails ? [] : ["model-a"], "\(vendor)")
                XCTAssertEqual(catalog.error?.contains("Sign in first"), fails ? true : nil, "\(vendor): \(catalog.error ?? "no error")")
            }
        }
    }

    @MainActor
    func testARefreshReplacesTheRunningLookupAndEndsItsProcess() async throws {
        for vendor in AgentVendor.allCases {
            let program = try GatedCatalogProgram(vendor, models: ["model-a"], ignoresTermination: true)
            defer { program.remove() }
            let catalog = CodexModelCatalog(vendor: vendor)
            let first = Task { await catalog.refresh(executable: program.path) }
            try await program.waitForStart()
            let refresh = Task { await catalog.refresh(executable: program.path, force: true) }
            try await program.waitForStart(2)
            let replaced = try XCTUnwrap(program.processIDs().first)
            try await waitUntil("the replaced lookup's process to end") { kill(replaced, 0) != 0 }
            await first.value
            XCTAssertTrue(catalog.isLoading)
            XCTAssertNil(catalog.error)
            program.release()
            await refresh.value
            XCTAssertEqual(catalog.models.map(\.id), ["model-a"])
            XCTAssertNil(catalog.error)
            XCTAssertFalse(catalog.isLoading)
        }
    }

    /// The first program's answer is on its way when the second is chosen.
    @MainActor
    func testAnOutdatedAnswerNeverReplacesTheListOfTheProgramChosenSince() async throws {
        for vendor in AgentVendor.allCases {
            let old = try GatedCatalogProgram(vendor, models: ["old"]), new = try GatedCatalogProgram(vendor, models: ["new"])
            defer { old.remove(); new.remove() }
            let catalog = CodexModelCatalog(vendor: vendor)
            let first = Task { await catalog.refresh(executable: old.path) }
            try await old.waitForStart()
            // Hold the main actor until the answer waits for it.
            old.release()
            let process = try XCTUnwrap(old.processIDs().first), deadline = Date().addingTimeInterval(10)
            while kill(process, 0) == 0, Date() < deadline { usleep(5_000) }
            usleep(100_000)
            XCTAssertTrue(catalog.models.isEmpty)
            let second = Task { await catalog.refresh(executable: new.path) }
            await first.value
            try await new.waitForStart()
            XCTAssertTrue(catalog.models.isEmpty, "\(vendor)")
            XCTAssertTrue(catalog.isLoading)
            XCTAssertTrue(catalog.matches(executable: new.path))
            new.release()
            await second.value
            XCTAssertEqual(catalog.models.map(\.id), ["new"])
            XCTAssertFalse(catalog.isLoading)
        }
    }

    /// Opening a design replaces its window's workspace, and so its picker.
    @MainActor
    func testTheModelPickerOfADesignOpenedDuringTheLookupListsTheModels() async throws {
        TestScreen.hold()
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show the model picker.") }
        _ = NSApplication.shared
        let program = try GatedCatalogProgram(.codex, models: ["model-a"])
        defer { program.remove() }
        let preferences = TestPreferences(codex: program.path)
        struct Composer: View {
            let state: AppState
            var body: some View { CodexModelMenu(state: state).id(ObjectIdentifier(state)).padding(30) }
        }
        let host = NSHostingView(rootView: Composer(state: AppState(defaults: preferences.defaults)))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        window.orderFrontRegardless()
        try await program.waitForStart()
        host.rootView = Composer(state: AppState(defaults: preferences.defaults))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        program.release()
        let catalog = CodexModelCatalog.shared
        try await waitUntil("the lookup to finish") { !catalog.isLoading }
        XCTAssertEqual(catalog.models.map(\.id), ["model-a"])
        XCTAssertNil(catalog.error)
        XCTAssertEqual(try program.processIDs().count, 1)
    }
}

@MainActor
private func waitUntil(_ expected: String, until condition: () throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(20)
    while try !condition() {
        guard Date() < deadline else { throw LADError.message("Timed out waiting for \(expected).") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Stands in for an agent's program: it lists `models`, or reports a failure
/// when there are none, after `release()`.
private struct GatedCatalogProgram {
    private let directory: URL
    var path: String { directory.appendingPathComponent("agent").path }

    init(_ vendor: AgentVendor, models: [String]?, ignoresTermination: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-gated-catalog-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let answers: [String]
        switch vendor {
        case .codex:
            let listed = models.map { "\"result\":{\"data\":[" + $0.map { "{\"id\":\"\($0)\"}" }.joined(separator: ",") + "]}" }
            answers = [#"{"id":1,"result":{}}"#, "{\"id\":2,\(listed ?? #""error":{"code":1,"message":"Sign in first"}"#)}",
                       #"{"id":3,"result":{"config":{}}}"#]
        case .claude:
            let listed = models.map { "\"subtype\":\"success\",\"response\":{\"models\":[" + $0.map { "{\"value\":\"\($0)\"}" }.joined(separator: ",") + "]}" }
            answers = ["{\"type\":\"control_response\",\"response\":{\"request_id\":\"lad-initialize\",\(listed ?? #""subtype":"error","error":"Sign in first""#)}}",
                       #"{"type":"control_response","response":{"request_id":"lad-settings","subtype":"success","response":{}}}"#]
        }
        let script = """
        #!/bin/sh
        \(ignoresTermination ? "trap '' TERM" : "")
        echo $$ >> '\(directory.path)/started'
        while [ ! -e '\(directory.path)/released' ]; do /bin/sleep 0.02; done
        \(answers.map { "printf '%s\\n' '\($0)'" }.joined(separator: "\n"))
        while IFS= read -r request; do :; done
        """
        try Data(script.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    }

    func processIDs() throws -> [Int32] {
        guard let started = try? String(contentsOf: directory.appendingPathComponent("started"), encoding: .utf8) else { return [] }
        return started.split(separator: "\n").compactMap { Int32($0) }
    }

    @MainActor
    func waitForStart(_ count: Int = 1) async throws {
        try await waitUntil("the agent's program to start") { try processIDs().count >= count }
    }

    func release() { FileManager.default.createFile(atPath: directory.appendingPathComponent("released").path, contents: nil) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
