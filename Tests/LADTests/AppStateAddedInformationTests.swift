import AppKit
import XCTest
@testable import LAD

/// Information the user sends while the agent completes its response starts more
/// work after that response. These tests cover what becomes of the response,
/// with the events in the order Claude Code sends them.
final class AppStateAddedInformationTests: XCTestCase {
    private static let red = PartColor(red: 0.9, green: 0.1, blue: 0.1)
    private static let green = PartColor(red: 0.1, green: 0.9, blue: 0.1)
    private static let blue = PartColor(red: 0.1, green: 0.1, blue: 0.9)

    @MainActor
    func testAnAnswerIsShownBeforeTheInformationThatFollowedItAndKeepsItsColors() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        ready(build(['base','lid']))
        """, """
        call('lad_set_part_colors', {'artifactID':'current','changes':[color('base',RED), color('lid',RED)]})
        call('lad_attach_image', {'path':image(),'title':'First view'})
        steer=added()
        answer('First answer.')
        go_on(steer)
        wait('continue')
        call('lad_set_part_colors', {'artifactID':'current','changes':[color('base',GREEN), color('lid',GREEN)]})
        answer('Second answer.')
        finished(steer)
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        try await fixture.run("Make a box.", in: state)
        state.prompt = "Which color is it?"; state.submit()
        try await fixture.sendNow("And the lid?", in: state)
        try await fixture.wait("The first answer is shown while the agent works on.") {
            state.messages.contains { $0.content == "First answer." }
        }
        XCTAssertTrue(state.isWorking)
        XCTAssertEqual(state.revisions.last?.partColors, ["base": Self.red, "lid": Self.red])
        state.setPartColor(Self.blue, for: "base")
        try await fixture.goOn(state, after: "First answer.")
        try await fixture.settle(state)

        XCTAssertNil(state.error)
        XCTAssertEqual(fixture.conversation(of: state).suffix(4),
                       ["user: Which color is it?", "response: First answer.", "user: And the lid?", "response: Second answer."])
        XCTAssertEqual(state.messages.filter { $0.phase == "response" }.map { $0.attachments?.count ?? 0 }, [1, 0],
                       "An image belongs to the answer it was attached for.")
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.revisions.last?.partColors, ["base": Self.blue, "lid": Self.green],
                       "The later answer's color replaces the earlier one's, but not the user's.")
        try await fixture.assertSaved(state)
    }

    /// The user recolors a part and says something about it while the agent works.
    @MainActor
    func testAScreenshotOfAddedInformationShowsTheColorsItWasSentWith() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        ready(build(['base']))
        """, """
        steer=added()
        wait('continue')
        call('lad_set_part_colors', {'artifactID':'current','changes':[color('base',GREEN)]})
        call('lad_screenshot', {'requestView':(ROOT/'continue').read_text()})
        answer('Seen.')
        go_on(steer)
        answer('Seen again.')
        finished(steer)
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        try await fixture.run("Make a box.", in: state)
        state.setPartColor(Self.red, for: "base")
        state.prompt = "Which color is it?"; state.submit()
        try await fixture.wait("The task accepts information.") { state.canSteerQueuedRequests }
        state.setPartColor(Self.blue, for: "base")
        try await fixture.sendNow("And now?", in: state)
        let view = try XCTUnwrap(state.messages.last { $0.content == "And now?" }?.requestView)
        try Data(view.id.uuidString.utf8).write(to: fixture.directory.appendingPathComponent("continue"), options: .atomic)
        try await fixture.settle(state)
        XCTAssertNil(state.error)

        let event = try XCTUnwrap(state.taskAudits.flatMap(\.events).first { $0.title == "lad_screenshot" })
        let image = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(event.imageData)))
        // Inside the left face: the box's edges meet in the middle of the image.
        let box = try XCTUnwrap(image.colorAt(x: image.pixelsWide * 3 / 8, y: image.pixelsHigh * 5 / 8)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(box.blueComponent, max(box.redComponent, box.greenComponent) + 0.2)
    }

    @MainActor
    func testADesignIsSavedWhenTheInformationAfterItOnlyGetsAnAnswer() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        ready(build(['base','lid']))
        """, """
        design=build(['base','lid','clip'])
        call('lad_set_part_colors', {'artifactID':design,'changes':[color('clip',RED)]})
        steer=added()
        ready(design, 'With a clip.')
        go_on(steer)
        say('Coloring the lid.')
        say('Checking the clip.')
        wait('continue')
        call('lad_set_part_colors', {'artifactID':'current','changes':[color('lid',GREEN)]})
        answer('The clip holds 2 kg, and the lid is green now.')
        finished(steer)
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        try await fixture.run("Make a box.", in: state)
        state.prompt = "Add a clip."; state.submit()
        try await fixture.sendNow("How much does it hold? Make the lid green.", in: state)
        state.prompt = "Add a knob."; state.submit()
        try await fixture.goOn(state, after: "Coloring the lid.")
        try await fixture.settle(state)

        XCTAssertNil(state.error)
        XCTAssertEqual(fixture.conversation(of: state).filter { !$0.hasPrefix("commentary") }.suffix(4),
                       ["user: Add a clip.", "final_answer: With a clip.", "user: How much does it hold? Make the lid green.",
                        "response: The clip holds 2 kg, and the lid is green now."])
        XCTAssertEqual(state.revisions.count, 2)
        let revision = try XCTUnwrap(state.revisions.last)
        XCTAssertEqual(revision.partColors, ["base": PartColorState.defaultFinish, "lid": Self.green, "clip": Self.red],
                       "What the answer staged belongs to the design it speaks of.")
        XCTAssertEqual(revision.responseMessageID, state.messages.first { $0.content.hasPrefix("With a clip.") }?.id)
        XCTAssertEqual(state.revisions.first?.partColors?["lid"], PartColorState.defaultFinish)
        XCTAssertTrue(state.queuePaused && state.awaitingResponse, "The answer can need a reply before queued work goes on.")
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Add a knob."])
        try await fixture.assertSaved(state)
    }

    @MainActor
    func testADesignIsSavedWhenTheAgentFailsOnTheInformationAfterIt() async throws {
        let failures = [
            ("fail('Usage limit reached.', steer)", "Usage limit reached."),
            ("full(steer)", "Prompt is too long"),
            ("sys.exit(3)", "The design task exited with status 3.")
        ]
        for (failure, reason) in failures {
            let fixture = try AddedInformationFixture(tasks: ["""
            steer=added()
            ready(build(['base']), 'A base.')
            go_on(steer)
            \(failure)
            """, "answer('A request in a new session.')"])
            defer { fixture.remove() }
            let state = fixture.state()
            defer { await state.prepareToQuit() }
            state.prompt = "Make a base."; state.submit()
            try await fixture.sendNow("Add a lid.", in: state)
            try await fixture.settle(state)

            XCTAssertEqual(state.revisions.count, 1, failure)
            let note = "The finished design was saved, but the information added after it could not be processed: \(reason)"
            XCTAssertTrue(state.error?.hasPrefix(note) == true, state.error ?? "No error for \(failure)")
            let conversation = fixture.conversation(of: state)
            XCTAssertEqual(conversation.prefix(3), ["user: Make a base.", "final_answer: A base.", "user: Add a lid."], failure)
            XCTAssertEqual(conversation.count, 4, failure)
            XCTAssertTrue(conversation.last?.hasPrefix("system: \(note)") == true, conversation.last ?? "")
            XCTAssertTrue(state.queuePaused)
            XCTAssertEqual(try fixture.launches(), 1, "The design is not made again.")
            try await fixture.assertSaved(state)
        }
    }

    @MainActor
    func testADesignLADCannotTakeAfterAnotherIsExplainedToTheUserAndToTheAgent() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        steer=added()
        ready(build(['base']), 'A base.')
        go_on(steer)
        ready('not-a-build')
        finished(steer)
        """, "ready('still-not-a-build')", """
        (ROOT/'request').write_text(request['message']['content'][0]['text'])
        answer('It was not built.')
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        state.prompt = "Make a base."; state.submit()
        try await fixture.sendNow("Add a lid.", in: state)
        try await fixture.settle(state)

        let note = "The finished design was saved, but the information added after it could not be processed: "
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.error, note + "The agent returned a design that it did not build.")
        XCTAssertEqual(state.queuePauseReason, state.error)
        XCTAssertEqual(state.messages.last?.content, state.error)
        XCTAssertEqual(state.taskAudits.flatMap(\.events).first { $0.title == "Added information not processed" }?.output,
                       "The agent returned a design that it did not build.")
        try await fixture.run("What happened?", in: state)
        let request = try String(contentsOf: fixture.directory.appendingPathComponent("request"), encoding: .utf8)
        XCTAssertTrue(request.contains("SYSTEM: \(note)Received an unreadable CAD design. This task has no build ‘still-not-a-build’."), request)
    }

    /// The process can end between the response and the turn that follows it.
    @MainActor
    func testADesignIsSavedWhenTheTaskEndsBeforeItTurnsToTheInformationAfterIt() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        steer=added()
        ready(build(['base']), 'A base.')
        sys.exit(3)
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        state.prompt = "Make a base."; state.submit()
        try await fixture.sendNow("Add a lid.", in: state)
        try await fixture.settle(state)

        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.error?.contains("could not be processed: The design task exited"), true, "The user learns that the lid was not added.")
        XCTAssertEqual(fixture.conversation(of: state).prefix(3), ["user: Make a base.", "final_answer: A base.", "user: Add a lid."])
    }

    @MainActor
    func testAnAnswerStaysWhenTheAgentFailsOnTheInformationAfterIt() async throws {
        let fixture = try AddedInformationFixture(tasks: ["fail('Overloaded.')", """
        steer=added()
        answer('It is 20 mm wide.')
        go_on(steer)
        fail('Usage limit reached.', steer)
        """, "answer('A request in a new session.')"])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        try await fixture.run("Hello.", in: state)
        state.prompt = "How wide is it?"; state.submit()
        try await fixture.sendNow("And how tall?", in: state)
        try await fixture.settle(state)

        XCTAssertEqual(state.error, "Usage limit reached.")
        XCTAssertEqual(fixture.conversation(of: state).suffix(4),
                       ["user: How wide is it?", "response: It is 20 mm wide.", "user: And how tall?",
                        "system: Design could not be completed: Usage limit reached."])
        XCTAssertEqual(try fixture.launches(), 2, "A session that completed a response has not failed twice in a row.")
    }

    @MainActor
    func testANewerDesignIsTheResultAndTheEarlierOneStaysInTheConversation() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        first=added()
        answer('It will be 4 mm wide.')
        go_on(first)
        wait('continue')
        second=added()
        call('lad_attach_image', {'path':image(),'title':'First view'})
        ready(build(['base']), 'A base.')
        finished(first)
        go_on(second)
        third=added()
        ready(build(['base','lid']), 'A base with a lid.')
        finished(second)
        go_on(third)
        answer('No, it is not watertight.')
        finished(third)
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        state.prompt = "How wide would it be?"; state.submit()
        try await fixture.sendNow("Make it.", in: state)
        try await fixture.goOn(state, after: "It will be 4 mm wide.")
        try await fixture.sendNow("Add a lid.", in: state)
        try await fixture.sendNow("Is it watertight?", in: state)
        try await fixture.settle(state)

        XCTAssertNil(state.error)
        XCTAssertEqual(fixture.conversation(of: state), [
            "user: How wide would it be?", "response: It will be 4 mm wide.",
            "user: Make it.", "response: A base.",
            "user: Add a lid.", "final_answer: A base with a lid.",
            "user: Is it watertight?", "response: No, it is not watertight."
        ])
        XCTAssertEqual(state.messages.map { $0.attachments?.count ?? 0 }, [0, 0, 0, 1, 0, 0, 0, 0])
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(state.revisions.last?.preview?.solids, 2)
        try await fixture.assertSaved(state)
    }

    @MainActor
    func testStopKeepsAFinishedDesignAndASecondStopCancelsIt() async throws {
        for stops in 1...2 {
            let fixture = try AddedInformationFixture(tasks: ["""
            steer=added()
            ready(build(['base']), 'A base.')
            go_on(steer)
            say('Adding the lid.')
            say('Still adding the lid.')
            interrupted(steer)
            """])
            defer { fixture.remove() }
            let state = fixture.state()
            defer { await state.prepareToQuit() }
            state.prompt = "Make a base."; state.submit()
            try await fixture.sendNow("Add a lid.", in: state)
            state.prompt = "Add a knob."; state.submit()
            try await fixture.wait("The agent works on the added information.") {
                state.messages.contains { $0.content == "Adding the lid." }
            }
            for _ in 0..<stops { state.stopGeneration() }
            try await fixture.settle(state)

            XCTAssertNil(state.error)
            XCTAssertTrue(state.queuePaused)
            XCTAssertEqual(state.queuedRequests.map(\.content), ["Add a knob."])
            let conversation = fixture.conversation(of: state).filter { !$0.hasPrefix("commentary") }
            if stops == 1 {
                XCTAssertEqual(state.revisions.count, 1)
                XCTAssertEqual(conversation, ["user: Make a base.", "final_answer: A base.", "user: Add a lid.",
                    "system: Generation canceled. The finished design was saved; the information added after it was not processed."])
                try await fixture.assertSaved(state)
            } else {
                XCTAssertEqual(state.revisions.count, 0)
                XCTAssertEqual(conversation, ["user: Make a base.", "user: Add a lid.",
                    "system: Generation canceled. The last validated design is still available."])
            }
        }
    }

    /// Stop can come before LAD has looked at a design it already received.
    @MainActor
    func testStopKeepsADesignFinishedAMomentBefore() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        steer=added()
        design=build(['base'])
        (ROOT/'built').touch()
        wait('continue')
        ready(design, 'A base.')
        go_on(steer)
        send({'type':'control_request','request_id':'received','request':{'subtype':'elicitation'}})
        while read().get('type')!='control_response': pass
        (ROOT/'received').touch()
        interrupted(steer)
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        func exists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(name).path)
        }
        state.prompt = "Make a base."; state.submit()
        try await fixture.sendNow("Add a lid.", in: state)
        try await fixture.wait("The base is built.") { exists("built") }
        try Data().write(to: fixture.directory.appendingPathComponent("continue"))
        // The main actor stays busy until the finished design has arrived.
        let deadline = ContinuousClock.now + .seconds(60)
        while !exists("received"), ContinuousClock.now < deadline { usleep(1_000) }
        XCTAssertTrue(exists("received"))
        state.stopGeneration()
        try await fixture.settle(state)

        XCTAssertNil(state.error)
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(fixture.conversation(of: state), ["user: Make a base.", "final_answer: A base.", "user: Add a lid.",
            "system: Generation canceled. The finished design was saved; the information added after it was not processed."])
        try await fixture.assertSaved(state)
    }

    @MainActor
    func testADesignLADCouldNotAcceptIsCorrectedAfterTheAnswerThatFollowedIt() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        steer=added()
        build(['base'])
        ready('unbuilt', 'A base.')
        go_on(steer)
        answer('It is 4 mm wide.')
        finished(steer)
        """, """
        ready(build(['base']), 'A corrected base.')
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        state.prompt = "Make a base."; state.submit()
        try await fixture.sendNow("How wide is it?", in: state)
        try await fixture.settle(state)

        XCTAssertNil(state.error)
        XCTAssertEqual(fixture.conversation(of: state), ["user: Make a base.", "user: How wide is it?",
                                                         "response: It is 4 mm wide.", "final_answer: A corrected base."])
        XCTAssertEqual(state.revisions.count, 1)
        XCTAssertEqual(try fixture.launches(), 2)
    }

    /// Each answer's images count once, both while the request goes on and after.
    @MainActor
    func testAnswersKeepTheirImagesInADesignWithJustRoomForThem() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        import struct, zlib
        def picture(name):
            side=600
            rows=b''.join(b'\\0'+os.urandom(side*3) for _ in range(side))
            def chunk(kind, data): return struct.pack('>I',len(data))+kind+data+struct.pack('>I',zlib.crc32(kind+data))
            header=struct.pack('>IIBBBBB',side,side,8,2,0,0,0)
            pathlib.Path(name).write_bytes(b'\\x89PNG\\r\\n\\x1a\\n'+chunk(b'IHDR',header)+chunk(b'IDAT',zlib.compress(rows,0))+chunk(b'IEND',b''))
            return name
        steer=added()
        wait('nearly-full')
        call('lad_attach_image', {'path':picture('first.png'),'title':'First view'})
        answer('First answer.')
        go_on(steer)
        wait('continue')
        call('lad_attach_image', {'path':picture('second.png'),'title':'Second view'})
        answer('Second answer.')
        finished(steer)
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        state.prompt = "What does it look like?"; state.submit()
        try await fixture.sendNow("And from behind?", in: state)
        let image = 600 * (600 * 3 + 1)
        state.maximumFileBytes = ProjectRoom.resultFileBytes + 2 * image + image / 2
        try Data().write(to: fixture.directory.appendingPathComponent("nearly-full"))
        try await fixture.goOn(state, after: "First answer.")
        try await fixture.settle(state)

        XCTAssertNil(state.error)
        XCTAssertEqual(fixture.conversation(of: state),
                       ["user: What does it look like?", "response: First answer.", "user: And from behind?", "response: Second answer."])
        XCTAssertEqual(state.messages.filter { $0.phase == "response" }.map { $0.attachments?.map(\.name) ?? [] },
                       [["First view.png"], ["Second view.png"]])
        try await fixture.assertSaved(state)
    }

    /// The agent answers instead, whether it turned to the information after a
    /// design the full design can't take with an answer or with another design.
    @MainActor
    func testADesignWithTheMostVersionsIsAnsweredAfterADesignItCannotTake() async throws {
        for (response, shown) in [("answer('It is 4 mm wide.')", ["response: It is 4 mm wide."]), ("ready(design, 'A wider base.')", [])] {
            let fixture = try AddedInformationFixture(tasks: ["""
            design=build(['base'])
            steer=added()
            ready(design, 'A base.')
            go_on(steer)
            \(response)
            finished(steer)
            """, "answer('Save New continues in a new design.')"])
            defer { fixture.remove() }
            let state = fixture.state()
            defer { await state.prepareToQuit() }
            state.revisions = (0..<ProjectStore.maximumRevisions).map { _ in ProjectRevision(model: .bracket) }
            state.prompt = "Make a base."; state.submit()
            try await fixture.sendNow("How wide is it?", in: state)
            try await fixture.settle(state)

            XCTAssertNil(state.error, response)
            XCTAssertEqual(fixture.conversation(of: state), ["user: Make a base.", "user: How wide is it?"] + shown
                           + ["response: Save New continues in a new design."])
            XCTAssertEqual(state.revisions.count, ProjectStore.maximumRevisions)
            XCTAssertEqual(try fixture.launches(), 2)
            try await fixture.assertSaved(state)
        }
    }

    @MainActor
    func testADesignThatNeedsARepairKeepsTheAnswerThatFollowedIt() async throws {
        let fixture = try AddedInformationFixture(tasks: ["""
        steer=added()
        ready(build(['base'], fails=True), 'A base.')
        go_on(steer)
        answer('It is 4 mm wide.')
        finished(steer)
        """, """
        steer=added()
        ready(build(['base','lid']), 'A repaired base.')
        go_on(steer)
        answer('It is 4 mm tall.')
        finished(steer)
        """])
        defer { fixture.remove() }
        let state = fixture.state()
        defer { await state.prepareToQuit() }
        state.prompt = "Make a base."; state.submit()
        try await fixture.sendNow("How wide is it?", in: state)
        try await fixture.wait("The design is repaired.") { state.messages.contains { $0.role == "system" } }
        try await fixture.sendNow("And how tall?", in: state)
        try await fixture.settle(state)

        XCTAssertNil(state.error)
        XCTAssertEqual(fixture.conversation(of: state).filter { !$0.hasPrefix("system") },
                       ["user: Make a base.", "user: How wide is it?", "response: It is 4 mm wide.",
                        "final_answer: A repaired base.", "user: And how tall?", "response: It is 4 mm tall."])
        XCTAssertEqual(state.revisions.last?.preview?.solids, 2)
        XCTAssertTrue(state.queuePaused)
        try await fixture.assertSaved(state)
    }
}

/// Claude Code processes, each a Python scenario using LAD's tools and sending
/// events in the order Claude Code 2.1 sends them.
private struct AddedInformationFixture {
    let directory: URL
    let preferences = TestPreferences()

    init(tasks: [String]) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AddedInformation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for (index, task) in tasks.enumerated() {
            try Data(task.utf8).write(to: directory.appendingPathComponent("task-\(index).py"))
        }
        let executable = directory.appendingPathComponent("claude")
        try Data(("#!/usr/bin/python3\n" + AgentScenario.tools + Self.protocolEvents).utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        preferences.defaults.set(executable.path, forKey: ClaudeExecutable.preferenceKey)
    }

    @MainActor
    func state() -> AppState {
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")),
                             defaults: preferences.defaults)
        state.newProject()
        state.selectAgentVendor(.claude)
        return state
    }

    @MainActor
    func run(_ request: String, in state: AppState) async throws {
        state.prompt = request; state.submit()
        try await settle(state)
    }

    /// Sends information to the running task, which it accepts before `added()` returns.
    @MainActor
    func sendNow(_ information: String, in state: AppState) async throws {
        try await wait("The task accepts information.") { state.canSteerQueuedRequests }
        state.prompt = information; state.submit()
        let id = try XCTUnwrap(state.queuedRequests.last?.id)
        state.sendQueuedRequestNow(id: id)
        try await wait("The task accepted “\(information)”.") { !state.queuedRequests.contains { $0.id == id } }
    }

    @MainActor
    func settle(_ state: AppState) async throws {
        do { try await wait("The request ends.") { !state.isWorking } }
        catch { throw LADError.message("\(error.localizedDescription) \(state.activity) \(conversation(of: state))") }
    }

    @MainActor
    func wait(_ reason: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(180)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LADError.message("Timed out: \(reason)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Lets the agent go on once LAD has shown a message. A real agent takes
    /// longer to go on than LAD takes to receive what it completed.
    @MainActor
    func goOn(_ state: AppState, after message: String) async throws {
        try await wait("LAD shows “\(message)”.") { state.messages.contains { $0.content == message } }
        try Data().write(to: directory.appendingPathComponent("continue"))
    }

    func launches() throws -> Int {
        try Int(String(contentsOf: directory.appendingPathComponent("launches"), encoding: .utf8)) ?? 0
    }

    @MainActor
    func conversation(of state: AppState) -> [String] {
        state.messages.map { "\($0.phase ?? $0.role): " + $0.content.replacingOccurrences(of: "\n\nDesign ready.", with: "") }
    }

    @MainActor
    func assertSaved(_ state: AppState, line: UInt = #line) async throws {
        let messages = state.messages.map(\.id), revisions = state.revisions.map(\.id)
        await state.prepareToQuit()
        let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL))
        XCTAssertEqual(saved.messages.map(\.id), messages, line: line)
        XCTAssertEqual(saved.revisions.map(\.id), revisions, line: line)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static let protocolEvents = #"""
    import base64, sys
    ROOT=pathlib.Path(__file__).resolve().parent
    def send(event): print(json.dumps(event), flush=True)
    def read():
        line=sys.stdin.readline()
        if not line: sys.exit(0)
        return json.loads(line)
    def lifecycle(message, state): send({'type':'command_lifecycle','command_uuid':message['uuid'],'state':state})
    def init(): send({'type':'system','subtype':'init','session_id':'session','model':'claude-test','mcp_servers':[{'name':'lad','status':'connected'}]})
    def say(text): send({'type':'assistant','uuid':str(uuid.uuid4()),'parent_tool_use_id':None,'message':{'content':[{'type':'text','text':text}]}})
    def wait(name):
        while not (ROOT/name).exists(): time.sleep(0.01)
    def image():
        pathlib.Path('view.png').write_bytes(base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='))
        return 'view.png'
    # Information that arrives while the agent writes its final response.
    def added():
        steer=read()
        assert steer['type']=='user', steer
        lifecycle(steer,'queued')
        return steer
    request=None
    def result(event):
        global request
        send({'type':'result','num_turns':2,**event})
        if request: lifecycle(request,'completed'); request=None
    def respond(value): result({'subtype':'success','is_error':False,'result':json.dumps(value),'structured_output':value})
    def ready(design, summary='A box.'): respond({'status':'ready','message':'','model':{'artifactID':design,'title':'Box','summary':summary,'reorganizePartIDs':[]}})
    def answer(text): respond({'status':'message','message':text,'model':None})
    # The turn for that information, after the response is complete.
    def go_on(steer):
        lifecycle(steer,'started'); init()
        send({'type':'user','isReplay':True,'uuid':steer['uuid'],'message':{'role':'user','content':[]}})
    def finished(steer): lifecycle(steer,'completed')
    def fail(text, steer=None):
        result({'subtype':'success','is_error':True,'result':text})
        if steer: lifecycle(steer,'cancelled')
    def full(steer):
        send({'type':'assistant','uuid':str(uuid.uuid4()),'parent_tool_use_id':None,'api_error':'prompt_too_long','message':{'content':[{'type':'text','text':'Prompt is too long'}]}})
        fail('Prompt is too long', steer)
    def interrupted(steer):
        while read().get('request',{}).get('subtype')!='interrupt': pass
        result({'subtype':'error_during_execution','is_error':True})
        lifecycle(steer,'cancelled')

    if '--json-schema' not in sys.argv: sys.exit(1)
    task=int((ROOT/'launches').read_text()) if (ROOT/'launches').exists() else 0
    (ROOT/'launches').write_text(str(task+1))
    request=read()
    lifecycle(request,'queued'); lifecycle(request,'started'); init()
    exec((ROOT/f'task-{task}.py').read_text())
    while True: read()
    """#
}
