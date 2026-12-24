import AppKit
import CryptoKit
import os
import SwiftUI
import XCTest
@testable import LAD

/// A design dropped on a window takes the place of the one shown there only
/// once everything in that one is in its file.
@MainActor
final class ProjectWindowReplacementTests: XCTestCase {
    private typealias Entry = (label: String, enter: @MainActor (AppState, URL) throws -> Void, isKept: @MainActor (AppState) -> Bool)

    // MARK: A new design that isn't saved yet

    func testADroppedDesignOpensElsewhereWhenTheWindowHoldsAnUnsentDraft() async throws {
        for (label, enter, isKept) in Self.drafts {
            // While the dropped design is read, the user can still enter something.
            for whileReading in [false, true] {
                let fixture = try Fixture(self), label = "\(label), \(whileReading ? "while reading" : "before")"
                let dropped = try fixture.design("Lid"), state = fixture.state()
                state.start(restoringRecent: false)
                let window = fixture.open(state)
                if whileReading { fixture.holdReading() } else { try enter(state, fixture.root) }
                fixture.coordinator.replaceProject(at: dropped, in: window.id)
                if whileReading { try enter(state, fixture.root); fixture.resumeReading() }
                try await fixture.waitUntil("the design opens: \(label)") { !fixture.requests.isEmpty || window.session.state !== state }

                XCTAssertTrue(window.session.state === state, label)
                XCTAssertEqual(fixture.requests.map(\.fileURL), [dropped], label)
                try await fixture.waitUntil("the draft is whole: \(label)") { !state.isReadingPromptAttachments }
                XCTAssertTrue(isKept(state), label)
                XCTAssertNil(state.error, label)
                XCTAssertTrue(state.canRenameProject, label)
                XCTAssertNil(state.projectURL, "A draft alone makes no file: \(label)")

                // The other window reads the design as any other.
                guard let request = fixture.requests.first else { continue }
                let other = ProjectWindowSession(state: fixture.state())
                XCTAssertTrue(fixture.coordinator.register(other, id: request.id, sourceURL: request.fileURL), label)
                other.state.start(restoringRecent: false, opening: request.fileURL)
                try await fixture.waitUntil("the design is open: \(label)") { other.state.projectURL != nil }
                XCTAssertEqual(other.state.messages.map(\.content), ["Make a Lid"], label)

                XCTAssertNotNil(state.saveTargetRefusal(dropped), label)

                // Without the draft, the window takes the design too.
                state.prompt = ""; state.pendingAttachments = []
                guard state.projectName == nil, state.library.holdsOnlyDefaultFolders else { continue }
                fixture.coordinator.replaceProject(at: dropped, in: window.id)
                try await fixture.waitUntil("both windows show the design: \(label)") { window.session.state === other.state }
            }
        }
    }

    func testAnUntouchedNewDesignIsReplacedInItsWindow() async throws {
        let untouched: [(String, @MainActor (AppState) -> Void)] = [
            ("nothing", { _ in }),
            // As in LAD's first window, which gives way to a design from Finder.
            ("view", { $0.showGrid = false; $0.projectionMode = .isometric; $0.setPartsPaneFraction(0.4) }),
            ("agent", { $0.selectAgentVendor(.claude); $0.selectCodexReasoningEffort("high") }),
            ("emptied", { $0.prompt = "Make a shelf"; $0.prompt = "" })
        ]
        for (label, touch) in untouched {
            for first in [false, true] {
                let fixture = try Fixture(self), dropped = try fixture.design("Lid"), state = fixture.state()
                state.start(restoringRecent: false)
                let window = fixture.open(state, isImplicitWindow: first)
                touch(state)
                if first { fixture.coordinator.openExternalProjects(at: [dropped]) }
                else { fixture.coordinator.replaceProject(at: dropped, in: window.id) }
                try await fixture.waitUntil("the design shows: \(label)") { window.session.state !== state }
                XCTAssertEqual(window.session.state.messages.map(\.content), ["Make a Lid"], label)
                XCTAssertTrue(fixture.requests.isEmpty, label)
            }
        }
    }

    func testADesignFromFinderOpensElsewhereWhenTheFirstWindowGetsADraftMeanwhile() async throws {
        let fixture = try Fixture(self), state = fixture.state()
        let lid = try fixture.design("Lid"), shelf = try fixture.design("Shelf")
        state.start(restoringRecent: false)
        let window = fixture.open(state, isImplicitWindow: true)
        fixture.holdReading()
        fixture.coordinator.openExternalProjects(at: [lid, shelf])
        XCTAssertEqual(fixture.requests.map(\.fileURL), [shelf], "The first design is to open in the first window")
        state.prompt = "Make a box"
        fixture.resumeReading()
        try await fixture.waitUntil("the design opens") { fixture.requests.count == 2 || window.session.state !== state }
        XCTAssertTrue(window.session.state === state)
        XCTAssertEqual(fixture.requests.map(\.fileURL), [shelf, lid])
        XCTAssertEqual(state.prompt, "Make a box")
    }

    func testADesignOpenInAnotherWindowComesForwardWhenTheReceivingWindowHoldsADraft() async throws {
        let fixture = try Fixture(self), dropped = try fixture.design("Lid"), draft = fixture.state()
        let open = fixture.open(try fixture.loaded(dropped))
        draft.start(restoringRecent: false)
        draft.prompt = "Make a box"
        let window = fixture.open(draft)
        fixture.coordinator.markActive(window.id)
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.settle()
        XCTAssertTrue(window.session.state === draft)
        XCTAssertTrue(fixture.requests.isEmpty)
        XCTAssertTrue(open.session.state.messages.map(\.content) == ["Make a Lid"])
    }

    func testADesignStillBeingOpenedGivesWayToTheDroppedOne() async throws {
        let fixture = try Fixture(self), state = fixture.state()
        let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid")
        let window = fixture.open(state, sourceURL: source)
        state.start(restoringRecent: false, opening: source)
        XCTAssertFalse(state.canRenameProject)
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the design shows") { window.session.state !== state }
        try await fixture.settle()
        XCTAssertEqual(window.session.state.messages.map(\.content), ["Make a Lid"])
        XCTAssertEqual(window.session.sourceURL, dropped)
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testAQueuedRequestBeingEditedStaysInItsWindow() async throws {
        let fixture = try Fixture(self, agentDelay: 60)
        let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
        state.selectAgentVendor(.codex)
        try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
        for request in ["Make it wider", "Make it longer"] { state.prompt = request; state.submit() }
        state.cancel()
        state.beginEditingQueuedRequest(id: try XCTUnwrap(state.queuedRequests.first?.id))
        XCTAssertEqual(state.prompt, "Make it longer")
        state.prompt = "Make it 20 mm longer"
        let window = fixture.open(state)
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the design opens elsewhere") { !fixture.requests.isEmpty || window.session.state !== state }
        XCTAssertTrue(window.session.state === state)
        XCTAssertEqual(state.prompt, "Make it 20 mm longer")
        XCTAssertTrue(state.commitEditingQueuedRequest())
        XCTAssertEqual(state.queuedRequests.map(\.content), ["Make it 20 mm longer"])

        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.settle()
        XCTAssertTrue(window.session.state === state, "The dropped design is about to show in its own window")
        XCTAssertEqual(fixture.requests.count, 1)
    }

    // MARK: Changes made during the save

    func testWhatIsEnteredDuringTheSaveIsSavedBeforeTheDesignLeavesItsWindow() async throws {
        let changes = Self.drafts + [
            ("view", { state, _ in state.showGrid = false }, { !$0.showGrid }),
            ("pane", { state, _ in state.setPartsPaneFraction(0.4) }, { $0.partsPaneFraction == 0.4 })
        ]
        for step in [ProjectAutosaveStore.SaveStep.checked, .published] {
            for (label, change, isKept) in changes {
                let fixture = try Fixture(self), label = "\(label), \(step)"
                let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid")
                let state = try fixture.loaded(source)
                try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
                let window = fixture.open(state)
                var saves = 0
                fixture.duringSaves(step) {
                    saves += 1
                    guard saves == 1 else { return }
                    do { try change(state, fixture.root) } catch { XCTFail("\(error) \(label)") }
                }
                fixture.coordinator.replaceProject(at: dropped, in: window.id)
                try await fixture.waitUntil("the design shows: \(label)") { window.session.state !== state }
                // Read as the window switches: nothing is written later.
                XCTAssertFalse(state.hasUnsavedChanges, label)
                let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL), caching: false)
                XCTAssertTrue(saved.draftPrompt == (state.prompt.isEmpty ? nil : state.prompt), label)
                XCTAssertEqual((saved.draftAttachments ?? []).map(\.name), state.pendingAttachments.map(\.name), label)
                XCTAssertEqual(saved.projectName, state.projectName, label)
                XCTAssertEqual(saved.library ?? [], state.library.items, label)
                XCTAssertEqual(saved.showGrid, state.showGrid, label)
                XCTAssertEqual(saved.partsPaneFraction, state.partsPaneFraction, label)
                XCTAssertTrue(isKept(state), label)
                XCTAssertTrue(fixture.requests.isEmpty, label)
                XCTAssertNil(state.error, label)
            }
        }
    }

    func testADesignThatKeepsChangingStaysInItsWindow() async throws {
        let fixture = try Fixture(self)
        let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
        try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
        let window = fixture.open(state)
        fixture.duringSaves(.checked) { state.prompt += "x" }
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the design opens elsewhere") { !fixture.requests.isEmpty || window.session.state !== state }
        XCTAssertTrue(window.session.state === state)
        XCTAssertEqual(fixture.requests.map(\.fileURL), [dropped])
        XCTAssertNil(state.error)
        fixture.duringSaves(.checked) {}
        state.prompt += "y"
        try await fixture.waitUntil("the design is saved") { !state.hasUnsavedChanges }
        XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, state.prompt)
    }

    func testADesignChangedInSeveralSavesStillLeavesOnceItIsSaved() async throws {
        let fixture = try Fixture(self)
        let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
        try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
        let window = fixture.open(state)
        var saves = 0
        fixture.duringSaves(.published) { saves += 1; if saves <= 4 { state.prompt += "\(saves)" } }
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the design shows") { window.session.state !== state }
        XCTAssertEqual(saves, 5)
        XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, "1234")
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testARequestSentDuringTheSwitchGoesOnInItsWindow() async throws {
        for whileReading in [true, false] {
            let fixture = try Fixture(self, agentDelay: 60), label = whileReading ? "while reading" : "during the save"
            let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
            state.selectAgentVendor(.codex)
            try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
            let window = fixture.open(state)
            var sent = false
            func send() {
                guard !sent else { return }
                sent = true
                state.prompt = "Make it wider"
                state.submit()
                XCTAssertTrue(state.hasRequestInProgress, label)
            }
            if whileReading { fixture.holdReading() } else { fixture.duringSaves(.checked, send) }
            fixture.coordinator.replaceProject(at: dropped, in: window.id)
            if whileReading { send(); fixture.resumeReading() }
            try await fixture.waitUntil("the design opens elsewhere: \(label)") { !fixture.requests.isEmpty || window.session.state !== state }
            XCTAssertTrue(window.session.state === state, label)
            XCTAssertTrue(state.hasRequestInProgress, "Nobody was asked whether to stop it: \(label)")
            XCTAssertEqual(state.messages.filter { $0.role == "user" }.map(\.content), ["Make a Bracket", "Make it wider"], label)
            XCTAssertEqual(fixture.requests.map(\.fileURL), [dropped], label)
        }
    }

    func testAMovedJointIsSavedBeforeTheDesignLeavesItsWindow() async throws {
        for duringSave in [false, true] {
            for typed in [false, true] {
                let label = "\(duringSave ? "during the save" : "before"), \(typed ? "typed" : "dragged")"
                let fixture = try Fixture(self), dropped = try fixture.design("Lid"), state = try fixture.slider()
                let window = fixture.open(state)
                try await fixture.waitUntil("the design is saved") { state.projectURL != nil && !state.hasUnsavedChanges }
                func move() {
                    if typed {
                        state.jointPositionEdit = .init(joint: "slide", text: "3", position: 3)
                    } else {
                        let owner = UUID()
                        XCTAssertTrue(state.beginAssemblyGrab(ownerID: owner, solidIndex: 1, point: [0.5, 0, 0], projection: Fixture.projection), label)
                        state.moveAssemblyGrab(ownerID: owner, screenPoint: [270, 200])
                    }
                }
                if !duringSave {
                    move()
                    if !typed { try await fixture.waitUntil("the part moves") { state.assemblyPose?.positions["slide"] != 0 } }
                }
                var saves = 0
                fixture.duringSaves(.checked) {
                    saves += 1
                    guard duringSave, saves == 1 else { return }
                    move()
                }
                fixture.coordinator.replaceProject(at: dropped, in: window.id)
                try await fixture.waitUntil("the design shows: \(label)") { window.session.state !== state }
                XCTAssertFalse(state.isGrabbingAssembly, label)
                XCTAssertNil(state.jointPositionEdit, label)
                let position = state.assemblyPose?.positions["slide"]
                // The last pose a drag reached counts; one that had reached none leaves nothing.
                if typed { XCTAssertEqual(position, 3, label) } else if !duringSave { XCTAssertNotEqual(position, 0, label) }
                let saved = try ProjectStore.read(from: XCTUnwrap(state.projectURL), caching: false)
                XCTAssertEqual(saved.revisions.last?.jointPositions?["slide"] ?? 0, position ?? -1, label)
            }
        }
    }

    func testAVersionSavedElsewhereDuringTheSaveStaysWithWhatIsEnteredHere() async throws {
        for step in [ProjectAutosaveStore.SaveStep.checked, .published] {
            let fixture = try Fixture(self)
            let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
            try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
            let window = fixture.open(state)
            var saves = 0
            fixture.duringSaves(step) {
                saves += 1
                guard saves == 1 else { return }
                do {
                    var project = try ProjectStore.read(from: source, caching: false)
                    project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
                    try ProjectStore.write(project, to: source, thumbnail: nil)
                } catch { XCTFail("\(error)") }
                state.prompt = "Typed here"
            }
            state.prompt = "Typed"
            fixture.coordinator.replaceProject(at: dropped, in: window.id)
            try await fixture.waitUntil("the design shows") { window.session.state !== state || state.error != nil }
            XCTAssertNil(state.error, "\(step)")
            let saved = try ProjectStore.read(from: source, caching: false)
            XCTAssertEqual(saved.draftPrompt, "Typed here", "\(step)")
            XCTAssertEqual(saved.messages.map(\.content), ["Make a Bracket", "Asked elsewhere"], "\(step)")
        }
    }

    func testClosingOrQuittingDuringTheSaveKeepsWhatIsEnteredMeanwhile() async throws {
        for quits in [false, true] {
            let fixture = try Fixture(self)
            let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
            try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
            let window = fixture.open(state)
            var saves = 0
            var quitting: Task<Bool, Never>?
            fixture.duringSaves(.checked) {
                saves += 1
                guard saves == 1 else { return }
                state.prompt = "Typed during the save"
                if quits { quitting = Task { await fixture.coordinator.prepareToQuit() } }
                else { fixture.coordinator.windowClosed(window.id) }
            }
            fixture.coordinator.replaceProject(at: dropped, in: window.id)
            try await fixture.waitUntil("the design is saved") { saves > 1 && !state.hasUnsavedChanges }
            if let quitting { let quit = await quitting.value; XCTAssertTrue(quit) }
            XCTAssertTrue(window.session.state === state)
            XCTAssertTrue(fixture.requests.isEmpty)
            XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, "Typed during the save")
        }
    }

    func testClosingTheOtherWindowDuringTheSwitchSavesTheDesignLeavingItsLast() async throws {
        let fixture = try Fixture(self)
        let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
        let window = fixture.open(state), other = fixture.open(state)
        fixture.holdReading()
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        state.prompt = "Typed here"
        fixture.coordinator.windowClosed(other.id)
        fixture.resumeReading()
        try await fixture.waitUntil("the design shows") { window.session.state !== state }
        XCTAssertFalse(state.hasUnsavedChanges)
        XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, "Typed here")
    }

    /// Only a design that no window shows gives up on a save that failed.
    func testADesignThatAWindowStillShowsAfterTheSaveGoesOnAsBefore() async throws {
        enum Reason: CaseIterable { case keepsChanging, saveFails, shownDrop, unreadableDrop, otherWindow }
        for reason in Reason.allCases {
            let fixture = try Fixture(self), label = "\(reason)"
            let source = try fixture.design("Bracket"), lid = try fixture.design("Lid"), damaged = try fixture.design("Damaged")
            try Data("damaged".utf8).write(to: damaged.appendingPathComponent("project.json"))
            let state = try fixture.loaded(source), window = fixture.open(state)
            try await fixture.waitUntil("the design is open: \(label)") { !state.hasUnsavedChanges }
            state.saveRetryDelays = .milliseconds(50)...(.milliseconds(50))
            state.prompt = "Typed"
            if reason == .saveFails { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: source.path) }
            var saves = 0
            fixture.duringSaves(.checked) {
                saves += 1
                switch reason {
                case .keepsChanging: state.prompt += "x"
                case .saveFails: break
                case .shownDrop: if saves == 1 { fixture.coordinator.replaceProject(at: source, in: window.id) }
                case .unreadableDrop: if saves == 1 { fixture.coordinator.replaceProject(at: damaged, in: window.id) }
                case .otherWindow: if saves == 1 { _ = fixture.open(state) }
                }
            }
            fixture.coordinator.replaceProject(at: lid, in: window.id)
            try await fixture.waitUntil("the drop is over: \(label)") {
                switch reason {
                case .keepsChanging: !fixture.requests.isEmpty
                case .saveFails, .unreadableDrop: state.error != nil
                case .shownDrop: saves > 0
                case .otherWindow: window.session.state !== state
                }
            }
            fixture.duringSaves(.checked) {}
            try await fixture.settle()
            XCTAssertEqual(window.session.state === state, reason != .otherWindow, label)

            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: source.path)
            state.prompt = "Typed later"
            try await fixture.waitUntil("a save fails: \(label)") { state.retriesSave }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path)
            try await fixture.waitUntil("the design is saved after all: \(label)") { !state.hasUnsavedChanges }
            XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, "Typed later", label)
        }
    }

    func testADropFollowedByAnotherOpensOnlyTheLastAndSavesOnce() async throws {
        let fixture = try Fixture(self)
        let source = try fixture.design("Bracket"), lid = try fixture.design("Lid"), shelf = try fixture.design("Shelf")
        let state = try fixture.loaded(source)
        try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
        let window = fixture.open(state)
        var saves = 0
        fixture.duringSaves(.checked) {
            saves += 1
            guard saves == 1 else { return }
            state.prompt = "Typed during the first save"
            fixture.coordinator.replaceProject(at: shelf, in: window.id)
        }
        fixture.coordinator.replaceProject(at: lid, in: window.id)
        try await fixture.waitUntil("a design shows") { window.session.state !== state }
        XCTAssertEqual(window.session.state.messages.map(\.content), ["Make a Shelf"])
        XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, "Typed during the first save")
        XCTAssertEqual(saves, 2)
        try await fixture.settle()
        XCTAssertEqual(window.session.state.messages.map(\.content), ["Make a Shelf"])
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    // MARK: A save that fails

    func testAConflictNamesTheDesignThatCouldNotBeSavedAndDroppingAgainWorksOnceSolved() async throws {
        let fixture = try Fixture(self)
        let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = try fixture.loaded(source)
        try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
        let window = fixture.open(state)
        var project = try ProjectStore.read(from: source, caching: false)
        project.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
        // Before the file is looked at again.
        state.messages.append(ChatMessage(role: "user", content: "Asked here"))
        try ProjectStore.write(project, to: source, thumbnail: nil)

        for attempt in 1...2 {
            state.error = nil
            fixture.coordinator.replaceProject(at: dropped, in: window.id)
            try await fixture.waitUntil("the window says why") { state.error != nil || window.session.state !== state }
            let conflict = try XCTUnwrap(state.saveConflict)
            XCTAssertEqual(state.error, "“Lid” was not opened because “Bracket” in this window could not be saved. \(conflict.localizedDescription)")
            XCTAssertTrue(window.session.state === state)
            if attempt == 1 { XCTAssertNotNil(state.unpresentedSaveConflict, "The window asks which version to keep") }
            XCTAssertTrue(fixture.requests.isEmpty)
            XCTAssertEqual(state.messages.map(\.content), ["Make a Bracket", "Asked here"])
            try await state.resolveSaveConflict(.cancel)
        }

        try await state.resolveSaveConflict(.keepBoth)
        XCTAssertEqual(state.messages.map(\.content), ["Make a Bracket", "Asked elsewhere"])
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the design shows") { window.session.state !== state }
        XCTAssertEqual(window.session.state.messages.map(\.content), ["Make a Lid"])
        XCTAssertNil(window.session.state.error)
    }

    func testAFailedSaveNamesTheDesignsOfTheSameName() async throws {
        let fixture = try Fixture(self)
        let source = try fixture.design("Bracket"), state = try fixture.loaded(source)
        let dropped = try fixture.design("Bracket", in: "Elsewhere")
        try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges }
        state.saveRetryDelays = .seconds(3_600)...(.seconds(3_600))
        let window = fixture.open(state)
        state.prompt = "Typed here"
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: source.path)
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the window says why") { state.error != nil || window.session.state !== state }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path)
        XCTAssertTrue(state.error?.hasPrefix("“Bracket” was not opened because “Bracket” in this window could not be saved. ") == true, state.error ?? "none")
        XCTAssertTrue(window.session.state === state)
        XCTAssertEqual(state.prompt, "Typed here")
        XCTAssertTrue(state.hasUnsavedChanges)

        state.error = nil
        fixture.coordinator.replaceProject(at: dropped, in: window.id)
        try await fixture.waitUntil("the design shows") { window.session.state !== state }
        XCTAssertEqual(window.session.sourceURL, ProjectFileOrigin.canonicalURL(dropped))
        XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, "Typed here")
    }

    func testAnUnreadableDesignIsNamedAndNothingElseHappens() async throws {
        for draft in [false, true] {
            let fixture = try Fixture(self)
            let dropped = try fixture.design("Lid"), state = draft ? fixture.state() : try fixture.loaded(try fixture.design("Bracket"))
            if draft { state.start(restoringRecent: false); state.prompt = "Make a box" }
            else { try await fixture.waitUntil("the design is open") { !state.hasUnsavedChanges } }
            try Data("damaged".utf8).write(to: dropped.appendingPathComponent("project.json"))
            let window = fixture.open(state)
            fixture.coordinator.replaceProject(at: dropped, in: window.id)
            try await fixture.waitUntil("the window says why") { state.error != nil }
            XCTAssertTrue(state.error?.hasPrefix("Unable to open “Lid”. ") == true, state.error ?? "none")
            XCTAssertTrue(window.session.state === state)
            XCTAssertTrue(fixture.requests.isEmpty)
            XCTAssertEqual(state.prompt, draft ? "Make a box" : "")
        }
    }

    func testWhyADroppedDesignDidNotOpenStaysOnceTheWindowsOwnDesignIsOpen() async throws {
        for restoring in [false, true] {
            for fails in [false, true] {
                let fixture = try Fixture(self), label = "restoring: \(restoring), fails: \(fails)"
                let source = try fixture.design("Bracket"), dropped = try fixture.design("Lid"), state = fixture.state()
                for url in fails ? [source, dropped] : [dropped] {
                    try Data("damaged".utf8).write(to: url.appendingPathComponent("project.json"))
                }
                let arrives = fixture.hold(source), window = fixture.open(state, sourceURL: source)
                if restoring {
                    fixture.defaults.set(source.path, forKey: "lastAutosavedProjectPath")
                    state.start()
                } else { state.start(restoringRecent: false, opening: source) }
                fixture.coordinator.replaceProject(at: dropped, in: window.id)
                try await fixture.waitUntil("the window says why: \(label)") { state.error != nil }
                let error = try XCTUnwrap(state.error)
                XCTAssertTrue(error.hasPrefix("Unable to open “Lid”. "), "\(error) \(label)")
                XCTAssertFalse(state.acceptsInput, label)

                arrives.signal()
                try await fixture.waitUntil("the window's design is done: \(label)") { state.acceptsInput && !state.isWorking }
                if fails {
                    XCTAssertTrue(state.error?.hasPrefix(error + "\n\n") == true, "\(state.error ?? "none") \(label)")
                } else {
                    XCTAssertEqual(state.error, error, label)
                    XCTAssertEqual(state.messages.map(\.content), ["Make a Bracket"], label)
                }
            }
        }
    }

    // MARK: A design that takes long to read

    func testAWindowSaysWhichDesignItIsOpeningOnceThatTakesLong() async throws {
        enum Ending: CaseIterable { case opens, fails, anotherDrop, shownDrop, closes }
        for ending in Ending.allCases {
            let fixture = try Fixture(self), label = "\(ending)"
            let source = try fixture.design("Bracket"), lid = try fixture.design("Lid"), shelf = try fixture.design("Shelf")
            let state = try fixture.loaded(source), window = fixture.open(state)
            if ending == .fails { try Data("damaged".utf8).write(to: lid.appendingPathComponent("project.json")) }
            let arrives = fixture.hold(lid), dropped = ContinuousClock.now
            fixture.coordinator.replaceProject(at: lid, in: window.id)
            try await fixture.settle()
            let name = state.incomingProjectName
            if ContinuousClock.now - dropped < .seconds(1) { XCTAssertNil(name, "Most designs open at once. \(label)") }
            try await fixture.waitUntil("the window says so: \(label)") { state.incomingProjectName == "Lid" }

            switch ending {
            case .opens:
                arrives.signal()
                try await fixture.waitUntil("the design shows") { window.session.state !== state }
                XCTAssertNil(window.session.state.incomingProjectName)
            case .fails:
                arrives.signal()
                try await fixture.waitUntil("the window says why") { state.error != nil }
                try await fixture.settle()
            case .anotherDrop:
                let arrivesToo = fixture.hold(shelf)
                fixture.coordinator.replaceProject(at: shelf, in: window.id)
                XCTAssertNil(state.incomingProjectName)
                try await fixture.waitUntil("the window names the other") { state.incomingProjectName == "Shelf" }
                arrives.signal()
                try await fixture.settle()
                XCTAssertEqual(state.incomingProjectName, "Shelf")
                arrivesToo.signal()
                try await fixture.waitUntil("the other shows") { window.session.state !== state }
            case .shownDrop: fixture.coordinator.replaceProject(at: source, in: window.id)
            case .closes: fixture.coordinator.windowClosed(window.id)
            }
            XCTAssertNil(state.incomingProjectName, label)
        }
    }

    func testAnOpeningDesignIsNamedInTheStatusBar() async throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to show the design.") }
        TestScreen.hold()
        let fixture = try Fixture(self), state = fixture.state()
        state.start(restoringRecent: false)
        let window = fixture.show(state)
        defer { window.close() }
        try await fixture.settle()
        let before = try fixture.drawing(of: window)
        state.notice = "Opening “Lid”…"
        try await fixture.waitUntil("a status bar shows") { try fixture.drawing(of: window) != before }
        let expected = try fixture.drawing(of: window)
        state.notice = "STEP exported · Bracket.step"
        try await fixture.waitUntil("its text changes") { try fixture.drawing(of: window) != expected }
        state.incomingProjectName = "Lid"
        try await fixture.waitUntil("it names the design") { try fixture.drawing(of: window) == expected }
        state.incomingProjectName = nil; state.notice = nil
        try await fixture.waitUntil("it is gone") { try fixture.drawing(of: window) == before }
    }

    func testNothingWaitsForASlowDesignThatIsNoLongerWanted() async throws {
        enum Reason: CaseIterable { case quits, closes, anotherDrop }
        for reason in Reason.allCases {
            let fixture = try Fixture(self), label = "\(reason)"
            let source = try fixture.design("Bracket"), lid = try fixture.design("Lid"), shelf = try fixture.design("Shelf")
            let state = try fixture.loaded(source), window = fixture.open(state)
            let arrives = fixture.hold(lid)
            fixture.coordinator.replaceProject(at: lid, in: window.id)
            try await fixture.settle()
            state.prompt = "Typed meanwhile"
            var quits = false
            switch reason {
            case .quits: Task { quits = await fixture.coordinator.prepareToQuit() }
            case .closes: fixture.coordinator.windowClosed(window.id)
            case .anotherDrop: fixture.coordinator.replaceProject(at: shelf, in: window.id)
            }
            try await fixture.waitUntil("it is done: \(label)") {
                guard !state.hasUnsavedChanges else { return false }
                return switch reason {
                case .quits: quits
                case .closes: true
                case .anotherDrop: window.session.state !== state
                }
            }
            XCTAssertEqual(try ProjectStore.read(from: source, caching: false).draftPrompt, "Typed meanwhile", label)
            let shown = window.session.state
            arrives.signal()
            try await fixture.settle()
            XCTAssertTrue(window.session.state === shown, label)
            XCTAssertEqual(shown.messages.map(\.content), [reason == .anotherDrop ? "Make a Shelf" : "Make a Bracket"], label)
            XCTAssertNil(shown.error, label)
        }
    }

    // MARK: Fixture

    /// What the user can enter in a new design that never sent a request.
    private static let drafts: [Entry] = [
        ("text", { state, _ in state.prompt = "Make a shelf" }, { $0.prompt == "Make a shelf" }),
        ("attachment", { state, _ in state.pendingAttachments = [attachment] }, { $0.pendingAttachments == [attachment] }),
        ("attachment being read", { state, folder in
            let file = folder.appendingPathComponent("Reference.py")
            try Data("reference = 1".utf8).write(to: file)
            state.attachSourceFiles(urls: [file])
            XCTAssertTrue(state.isReadingPromptAttachments)
        }, { $0.pendingAttachments.count == 1 }),
        ("name", { state, _ in try state.renameProject(to: "Shelf") }, { $0.projectName == "Shelf" }),
        ("library folder", { state, _ in _ = try state.createLibraryFolder(named: "Drawings", in: nil) },
         { $0.library.items.contains { $0.name == "Drawings" } })
    ]
    private static let attachment = SourceAttachment(name: "Reference.py", path: "/tmp/Reference.py", content: "reference = 1",
                                                     sha256: SHA256.hexDigest(Data("reference = 1".utf8)))

    @MainActor
    private final class Fixture {
        let root: URL
        let coordinator: ProjectWindowCoordinator
        private(set) var requests: [ProjectWindowRequest] = []
        private let preferences: TestPreferences
        private let codex: FakeCodex
        private let store: ProjectAutosaveStore
        private var states: [AppState] = []
        private let hook: SaveHook
        private let reading: ReadGate
        private var held: [DispatchSemaphore] = []
        var defaults: UserDefaults { preferences.defaults }
        private var designs: URL { root.appendingPathComponent("LAD", isDirectory: true) }
        static let projection = AssemblyGrabProjection(worldToClip: [
            0.1, 0, 0, 0, 0, 0.1, 0, 0, 0, 0, 0.1, 0, 0, 0, 0, 1], viewportSize: [400, 400])

        init(_ test: XCTestCase, agentDelay: Double = 0.05) throws {
            root = ProjectFileOrigin.canonicalURL(FileManager.default.temporaryDirectory)
                .appendingPathComponent("LAD-replacement-\(UUID())", isDirectory: true)
            let designs = root.appendingPathComponent("LAD", isDirectory: true)
            try FileManager.default.createDirectory(at: designs, withIntermediateDirectories: true)
            codex = try FakeCodex(responseJSON: #"{"status":"message","message":"Done.","model":null,"assetIDs":[]}"#, delay: agentDelay)
            let preferences = TestPreferences(codex: codex.executable.path)
            self.preferences = preferences
            let hook = SaveHook(), reading = ReadGate()
            self.hook = hook; self.reading = reading
            let store = ProjectAutosaveStore(rootDirectory: designs, didReach: { step, _ in hook.reached(step) })
            self.store = store
            coordinator = ProjectWindowCoordinator(defaults: preferences.defaults, saveUnsavedProject: { _ in
                XCTFail("Every design saves")
                return true
            }, readProject: { url in
                await reading.wait()
                return try await Task.detached { try ProjectAutosaveStore.readProject(from: url) }.value
            }, loadProject: { project, url in
                let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: designs), python: "/missing/python",
                                     geometryCache: nil, defaults: preferences.defaults)
                state.loadProject(project, from: url)
                return state
            })
            coordinator.onReopenProjectWindow = { [unowned self] in requests.append($0) }
            coordinator.finishLaunching()
            test.addTeardownBlock { @MainActor [self] in
                duringSaves(.checked) {}
                for release in held { release.signal() }
                coordinator.onReopenProjectWindow = nil
                for state in states { state.cancel(); state.newProject() }
                codex.remove()
                try? FileManager.default.removeItem(at: root)
                ProjectPackage.clearSessionCache()
            }
        }

        func state() -> AppState {
            let state = AppState(autosaveStore: store, thumbnailRenderer: { _, _ in throw CancellationError() },
                                 geometryCache: nil, defaults: preferences.defaults)
            states.append(state)
            return state
        }

        func loaded(_ url: URL) throws -> AppState {
            let state = state()
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            return state
        }

        func design(_ name: String, in folder: String? = nil) throws -> URL {
            let directory = folder.map { root.appendingPathComponent($0, isDirectory: true) } ?? designs
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("\(name).lad")
            try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Make a \(name)")], revisions: [],
                                              selectedRevisionID: nil, projectID: UUID(),
                                              codexSettings: CodexProjectSettings(vendor: .codex, model: "model", reasoningEffort: "high"),
                                              projectName: name), to: url)
            return url
        }

        /// A shown design whose arm slides along X.
        func slider() throws -> AppState {
            let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "arm", name: "Arm", solidIndices: [1])]
            let motion = AssemblyMotion(grounded: ["base"], connectors: [
                .init(id: "a", part: "base", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0]),
                .init(id: "b", part: "arm", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0])
            ], joints: [.init(id: "slide", name: "Travel", type: .slider, parent: "a", child: "b", limits: [-5, 5])])
            let vertex = CADVertex(id: .init(kind: .vertex, solidIndex: 1, localIndex: 0), position: [0.5, 0, 0])
            let facts = (0..<2).map { CADPart(solidIndex: $0, area: 0.24, volume: 0.008, bounds: [0, 0, 0, 0.2, 0.2, 0.2], centroid: [0.1, 0.1, 0.1]) }
            var mesh = PreviewMesh(vertices: [[0, 0, 0], [0.2, 0, 0], [0, 0.2, 0]], triangles: [[0, 1, 2], [0, 1, 2]], edges: [],
                bounds: [-0.6, 0, 0, 0.6, 0.8, 0.2], volume: 0.016, area: 0.48, solids: 2, faces: 2, buildSeconds: 0, threads: 1,
                stepPath: root.appendingPathComponent("model.step").path, triangleSolids: [0, 1], edgeSolids: [], parts: parts,
                topology: CADTopology(vertices: [vertex], edges: [], faces: [], parts: facts))
            mesh.assemblyMotion = motion
            mesh.assemblyPose = try motion.solve(parts: parts)
            let state = state()
            state.newProjectWithSubmittedRequest()
            let revision = ProjectRevision(model: ModelSpec(title: "Slider", summary: "A slider", units: "mm", script: "result=None"),
                                           preview: mesh, parts: parts)
            state.revisions = [revision]
            state.selectedRevisionID = revision.id
            XCTAssertTrue(state.loadStoredRevision())
            state.showGrid = false // Saves the version.
            return state
        }

        func open(_ state: AppState, sourceURL: URL? = nil, isImplicitWindow: Bool = false) -> (session: ProjectWindowSession, id: UUID) {
            let session = ProjectWindowSession(state: state), id = UUID()
            coordinator.register(session, id: id, sourceURL: sourceURL ?? state.projectURL, isImplicitWindow: isImplicitWindow)
            return (session, id)
        }

        /// Runs `action` on the main actor in the middle of every save from
        /// now on, which goes on when it returns.
        func duringSaves(_ step: ProjectAutosaveStore.SaveStep, _ action: @escaping @MainActor () -> Void) { hook.set(step, action) }

        /// Keeps readers of a design waiting until the semaphore is signaled,
        /// as iCloud does until the design has arrived.
        func hold(_ url: URL) -> DispatchSemaphore {
            let release = DispatchSemaphore(value: 0), ready = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                var error: NSError?
                NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &error) { _ in
                    ready.signal(); release.wait()
                }
            }
            ready.wait()
            held.append(release)
            return release
        }

        /// The design's window as it ships.
        func show(_ state: AppState, size: NSSize = NSSize(width: 1280, height: 780)) -> NSWindow {
            _ = NSApplication.shared
            let host = NSHostingView(rootView: WorkspaceView(state: state).frame(minWidth: 1080, minHeight: 700)
                .preferredColorScheme(.dark).tint(Palette.accent))
            host.sizingOptions = []
            let window = FixedSizeWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                                         styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            return window
        }

        /// The left end of the window's lowest 40 points.
        func drawing(of window: NSWindow) throws -> Data {
            let host = try XCTUnwrap(window.contentView)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = bitmap.pixelsWide / Int(host.bounds.width), width = 300 * scale * bitmap.bitsPerPixel / 8
            return (bitmap.pixelsHigh - 40 * scale..<bitmap.pixelsHigh).reduce(into: Data()) { data, y in
                data.append(bitmap.bitmapData! + y * bitmap.bytesPerRow, count: width)
            }
        }

        func holdReading() { reading.hold() }
        func resumeReading() { reading.release() }

        /// Lets work that must not change anything finish.
        func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

        func waitUntil(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while try !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timed out waiting until \(description).", file: file, line: line)
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }
}

/// Only the main actor sets the action, and only it runs there.
private final class SaveHook: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (step: ProjectAutosaveStore.SaveStep, run: @MainActor () -> Void)?

    func set(_ step: ProjectAutosaveStore.SaveStep, _ run: @escaping @MainActor () -> Void) {
        lock.withLock { action = (step, run) }
    }

    /// Called off the main thread, in the middle of a save.
    func reached(_ step: ProjectAutosaveStore.SaveStep) {
        guard lock.withLock({ action?.step == step }) else { return }
        DispatchQueue.main.sync { MainActor.assumeIsolated { lock.withLock { action }?.run() } }
    }
}

/// Holds the reads of dropped designs until released.
private final class ReadGate: Sendable {
    private let state = OSAllocatedUnfairLock<(held: Bool, waiting: [CheckedContinuation<Void, Never>])>(initialState: (false, []))

    func hold() { state.withLock { $0.held = true } }

    func release() {
        let waiting = state.withLock { state in
            defer { state = (false, []) }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state in
                if state.held { state.waiting.append(continuation) }
                return state.held
            }
            if !waits { continuation.resume() }
        }
    }
}
