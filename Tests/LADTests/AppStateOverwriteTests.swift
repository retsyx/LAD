import XCTest
import os
@testable import LAD

/// What each answer to the save conflict question does to the design's file,
/// whatever took its place.
@MainActor
final class AppStateOverwriteTests: XCTestCase {
    func testOverwriteReplacesWhateverIsInTheFilesPlace() async throws {
        await check(Damage.allCases) { damage in
            let fixture = try await Fixture(self)
            try await fixture.askAbout(damage)
            XCTAssertEqual(fixture.state.saveConflict?.content, damage.content, "\(damage)")
            try await fixture.state.resolveSaveConflict(.overwrite)
            try await fixture.assertSaved("\(damage)")
        }
    }

    func testOverwriteWorksOutsideTheDefaultFolderAndWithANameThatWaits() async throws {
        let settings = [(true, nil), (false, "Wall bracket"), (true, "Wall bracket")]
        await check(Damage.unusual.flatMap { damage in settings.map { (damage, $0.0, $0.1) } }) { damage, outside, name in
            let fixture = try await Fixture(self, outside: outside)
            try await fixture.askAbout(damage, renaming: name)
            try await fixture.state.resolveSaveConflict(.overwrite)
            if let name { fixture.url = fixture.url.deletingLastPathComponent().appendingPathComponent("\(name).lad") }
            try await fixture.assertSaved("\(damage), outside: \(outside), name: \(name ?? "none")")
        }
    }

    func testOverwriteWorksAtQuit() async throws {
        await check(Damage.unusual) { damage in
            let fixture = try await Fixture(self), state = fixture.state
            try await fixture.askAbout(damage, closing: true)
            var asked = 0, failures = [String]()
            let quits = await ProjectQuitSave.save(state, chooseAction: { _ in XCTFail("\(damage) has a file"); return .cancel },
                                                   chooseURL: { _ in nil }, onFailure: { failures.append($0.localizedDescription) },
                                                   resolveConflict: { _ in asked += 1; return asked > 2 ? .cancel : .overwrite })
            XCTAssertTrue(quits, "\(damage)"); XCTAssertEqual(asked, 1, "\(damage)"); XCTAssertEqual(failures, [], "\(damage)")
            try await fixture.assertSaved("\(damage)")
        }
    }

    func testKeepBothNeverLosesTheWindowsVersion() async throws {
        await check(Damage.allCases) { damage in
            let fixture = try await Fixture(self), state = fixture.state
            try await fixture.askAbout(damage)
            let there = try fixture.contents(fixture.url)
            try await state.resolveSaveConflict(.keepBoth)
            XCTAssertEqual(try fixture.contents(fixture.url), there, "\(damage) stays as it is")
            let copy = fixture.url.deletingLastPathComponent().appendingPathComponent("Design copy.lad")
            XCTAssertEqual(try ProjectStore.read(from: copy, caching: false).messages.last?.content, "Asked here", "\(damage)")
            XCTAssertEqual(try fixture.images(copy), fixture.images, "\(damage)")
            XCTAssertEqual(state.projectURL?.lastPathComponent, damage.opens ? "Design.lad" : "Design copy.lad", "\(damage)")
            let failure = "“Design” could not be opened. This window shows your version, saved as “Design copy”.\n\n"
            XCTAssertEqual(state.error?.hasPrefix(failure) ?? false, !damage.opens, "\(damage): \(state.error ?? "none")")
        }
    }

    func testUseNewerVersionKeepsTheWindowsVersionWhenTheOtherCannotBeOpened() async throws {
        await check(Damage.allCases) { damage in
            let fixture = try await Fixture(self), state = fixture.state
            try await fixture.askAbout(damage)
            let there = try fixture.contents(fixture.url)
            var failure: String?
            do { try await state.resolveSaveConflict(.useNewer) } catch { failure = error.localizedDescription }
            XCTAssertEqual(try fixture.contents(fixture.url), there, "\(damage) stays as it is")
            XCTAssertEqual(failure?.hasPrefix("“Design” could not be opened. ") ?? false, !damage.opens, "\(damage): \(failure ?? "none")")
            XCTAssertEqual(state.messages.last?.content == "Asked here", !damage.opens, "\(damage)")
            XCTAssertEqual(state.hasUnsavedChanges, !damage.opens, "\(damage)")
            XCTAssertEqual(state.saveConflict != nil, !damage.opens, "\(damage)")
        }
    }

    func testAnythingElseInTheFilesPlaceIsAskedAboutAgain() async throws {
        await check([(Damage.newerVersion, Damage.anotherProject), (.newerVersion, .plainFile), (.lockedManifest, .hugeManifest),
                     (.plainFile, .emptyFolder), (.emptyManifest, .cutOffManifest), (.emptyFolder, .newerVersion),
                     (.linkToNothing, .anotherProject), (.linkToADesign, .plainFile), (.gone, .plainFile)]) { asked, arrived in
            let fixture = try await Fixture(self), state = fixture.state, name = "\(asked), then \(arrived)"
            try await fixture.askAbout(asked)
            try fixture.replace(with: arrived)
            let there = try fixture.contents(fixture.url)
            do { try await state.resolveSaveConflict(.overwrite); XCTFail("\(name): The design didn't ask again") }
            catch { XCTAssertEqual((error as? ProjectSaveConflict)?.content, arrived.content, "\(name): \(error.localizedDescription)") }
            XCTAssertEqual(try fixture.contents(fixture.url), there, name)
            XCTAssertTrue(state.hasUnsavedChanges, name)
            XCTAssertNotNil(state.unpresentedSaveConflict, name)
            try await state.resolveSaveConflict(.overwrite)
            try await fixture.assertSaved(name)
        }
    }

    func testAnItemThatArrivesWhileTheDesignIsWrittenIsNotReplaced() async throws {
        await check([Damage.noManifest, .anotherProject, .plainFile, .linkToNothing]) { damage in
            let arrive = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
            let fixture = try await Fixture(self, didReach: { step, _ in
                if step == .checked { arrive.withLock { action in defer { action = nil }; return action }?() }
            }), state = fixture.state, url = fixture.url
            try await fixture.askAbout(damage)
            arrive.withLock {
                $0 = {
                    try? FileManager.default.removeItem(at: url)
                    try? Data("Arrived".utf8).write(to: url)
                }
            }
            do { try await state.resolveSaveConflict(.overwrite); XCTFail("\(damage): The design didn't ask again") }
            catch { XCTAssertEqual((error as? ProjectSaveConflict)?.content, .unreadable, "\(damage): \(error.localizedDescription)") }
            XCTAssertEqual(try fixture.contents(url), ["": Data("Arrived".utf8)], "\(damage)")
            try await state.resolveSaveConflict(.overwrite)
            try await fixture.assertSaved("\(damage)")
        }
    }

    func testAFolderThatCannotBeChangedKeepsTheFileWhole() async throws {
        await check([Damage.emptyManifest, .anotherProject, .plainFile, .linkToADesign, .lockedPackage]) { damage in
            let fixture = try await Fixture(self, outside: true), state = fixture.state
            try await fixture.askAbout(damage)
            let there = try fixture.contents(fixture.url), folder = fixture.url.deletingLastPathComponent().path
            chmod(folder, 0o555)
            for choice in [ProjectSaveConflictPrompt.Choice.overwrite, .keepBoth] {
                do { try await state.resolveSaveConflict(choice); XCTFail("\(damage), \(choice): The folder is read-only") }
                catch { XCTAssertTrue(error.localizedDescription.contains("ermission"), "\(damage), \(choice): \(error.localizedDescription)") }
                XCTAssertEqual(try fixture.contents(fixture.url), there, "\(damage), \(choice)")
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["Design.lad"], "\(damage), \(choice)")
                XCTAssertEqual(state.messages.last?.content, "Asked here"); XCTAssertTrue(state.hasUnsavedChanges)
            }
            chmod(folder, 0o755)
            try await state.resolveSaveConflict(.overwrite)
            try await fixture.assertSaved("\(damage)")
        }
    }

    func testAFullDiskKeepsTheFileWhole() async throws {
        let disk = try TestVolume.mount("APFS", in: self)
        for damage in [Damage.newerVersion, .emptyManifest, .anotherProject, .lockedPackage] {
            let fixture = try await Fixture(self, in: disk), state = fixture.state
            try await fixture.askAbout(damage)
            let there = try fixture.contents(fixture.url), filler = try TestVolume.fill(disk)
            for choice in [ProjectSaveConflictPrompt.Choice.overwrite, .keepBoth] {
                do { try await state.resolveSaveConflict(choice); XCTFail("\(damage), \(choice): The disk is full") }
                catch { XCTAssertFalse(error is ProjectSaveConflict, "\(damage), \(choice): \(error.localizedDescription)") }
                XCTAssertEqual(try fixture.contents(fixture.url), there, "\(damage), \(choice)")
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.designs.path), ["Design.lad"], "\(damage), \(choice)")
                XCTAssertEqual(state.messages.last?.content, "Asked here"); XCTAssertTrue(state.hasUnsavedChanges)
            }
            try FileManager.default.removeItem(at: filler)
            try await state.resolveSaveConflict(.overwrite)
            try await fixture.assertSaved("\(damage)")
        }
    }

    /// Images live in LAD's own files while a design is open.
    func testOverwriteWithoutItsImagesKeepsTheFileWhole() async throws {
        let fixture = try await Fixture(self), state = fixture.state
        try await fixture.askAbout(.anotherProject)
        let there = try fixture.contents(fixture.url), folder = try XCTUnwrap(ProjectActivityImageFolder.shared?.url)
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) { try FileManager.default.removeItem(at: file) }
        do { try await state.resolveSaveConflict(.overwrite); XCTFail("The design would name images it doesn't hold") }
        catch { XCTAssertEqual(error.localizedDescription, "An image in Tool Activity could not be read.") }
        XCTAssertEqual(try fixture.contents(fixture.url), there)
        XCTAssertTrue(state.hasUnsavedChanges)
    }

    /// A backup can take the name under which the design was saved first.
    func testOverwriteReplacesTheRenamedFileNotTheOneInItsFormerPlace() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-overwrite-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = ProjectAutosaveStore(rootDirectory: folder), id = UUID()
        var project = LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [], projectID: id, projectName: "Design")
        let url = try await store.write(project: project, projectID: id, title: "Design", sequence: 1)
        let renamed = folder.appendingPathComponent("Renamed.lad")
        try FileManager.default.moveItem(at: url, to: renamed)
        try FileManager.default.copyItem(at: renamed, to: url)
        let backup = try ProjectStore.readArchive(from: url)
        try Data().write(to: renamed.appendingPathComponent("project.json"))
        project.messages.append(ChatMessage(role: "user", content: "Asked here")); project.projectName = "Renamed"
        let conflict = await store.fileConflict(at: renamed, projectID: id)
        let saved = try await store.write(project: project, projectID: id, title: "Renamed", sequence: 2, preferredURL: renamed, resolving: conflict)
        XCTAssertEqual(saved.lastPathComponent, "Renamed.lad")
        XCTAssertEqual(try ProjectStore.read(from: renamed, caching: false).messages, project.messages)
        XCTAssertEqual(try ProjectStore.readArchive(from: url), backup)
    }

    func testTheQuestionSaysWhatOverwriteReplaces() {
        let file = ProjectFileOrigin(url: URL(fileURLWithPath: "/tmp/Design.lad"), data: Data())
        func texts(_ content: ProjectSaveConflict.Content) -> [String] {
            let alert = ProjectSaveConflictPrompt.alert(ProjectSaveConflict(file: file, content: content))
            return [alert.messageText, alert.informativeText] + alert.buttons.map(\.title)
        }
        XCTAssertEqual(texts(.newerVersion), ["“Design” was also changed elsewhere.",
            "Keep Both saves your version as a copy and opens the newer version. Overwrite replaces the newer version with yours.",
            "Keep Both", "Use Newer Version", "Overwrite", "Cancel"])
        XCTAssertEqual(texts(.laterLAD), ["“Design” was also changed in a later version of LAD.",
            "Keep Both saves your version as a copy and leaves the newer version as it is. Overwrite replaces the newer version with yours.",
            "Keep Both", "Use Newer Version", "Overwrite", "Cancel"])
        XCTAssertEqual(texts(.anotherProject), ["Another design is in the place of “Design”.",
            "Keep Both saves your design as a copy and opens the other one. Overwrite deletes the other design.",
            "Keep Both", "Use Other Design", "Overwrite", "Cancel"])
        XCTAssertEqual(texts(.unreadable), ["“Design” can’t be read.",
            "Keep Both saves your version as a copy and leaves the file as it is. Overwrite replaces the file with your version.",
            "Keep Both", "Use Newer Version", "Overwrite", "Cancel"])
    }

    /// Each case mostly waits for its own saves, so they run at once.
    private func check<Case: Sendable>(_ cases: [Case], _ body: @escaping @MainActor (Case) async throws -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            for item in cases {
                group.addTask { @MainActor in
                    do { try await body(item) }
                    catch { XCTFail("\(item): \(error.localizedDescription)") }
                }
            }
        }
    }

    /// What can become of a design's file while it is open.
    enum Damage: CaseIterable {
        case newerVersion
        case emptyManifest, cutOffManifest, manifestIsNotJSON, manifestIsNoDesign, hugeManifest, lockedManifest
        case manifestIsAFolder, manifestIsALink, noManifest
        case noRecord, damagedRecord, noAsset, damagedAsset
        case anotherProject, olderCopy, plainFile, emptyFolder, linkToADesign, linkToNothing, lockedPackage, gone

        /// One of each kind that takes its own way through a save.
        static let unusual: [Damage] = [.newerVersion, .lockedManifest, .anotherProject, .linkToADesign, .lockedPackage, .gone]

        var content: ProjectSaveConflict.Content {
            switch self {
            case .newerVersion, .olderCopy, .gone: .newerVersion
            case .anotherProject: .anotherProject
            default: .unreadable
            }
        }
        var opens: Bool { content != .unreadable && self != .gone }
    }

    @MainActor
    private final class Fixture {
        let root: URL, designs: URL
        var url: URL
        let state: AppState
        let images: [Data]
        private let identity = UUID()
        /// The file as it was opened.
        private var original: URL { root.appendingPathComponent("Elsewhere/Original.lad") }
        private var other: URL { root.appendingPathComponent("Elsewhere/Other.lad") }
        private var otherContents: [String: Data] = [:]

        init(_ test: XCTestCase, outside: Bool = false, in disk: URL = FileManager.default.temporaryDirectory,
             didReach: (@Sendable (ProjectAutosaveStore.SaveStep, URL) -> Void)? = nil) async throws {
            root = ProjectFileOrigin.canonicalURL(disk).appendingPathComponent("LAD-overwrite-\(UUID())", isDirectory: true)
            designs = root.appendingPathComponent("designs", isDirectory: true)
            let folder = outside ? root.appendingPathComponent("outside", isDirectory: true) : designs
            for folder in [designs, folder, root.appendingPathComponent("Elsewhere")] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            url = folder.appendingPathComponent("Design.lad")
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: designs, didReach: didReach), python: "/nonexistent/python",
                             geometryCache: nil, defaults: TestPreferences(codex: "/nonexistent/codex").defaults)
            state.newerFileArrivalLimit = .milliseconds(100)
            images = (0..<2).map { index in Data([137, 80, 78, 71, 13, 10, 26, 10] + (0..<4_000).map { UInt8(($0 * (index + 3)) % 251) }) }
            let revision = ProjectRevision(model: .bracket)
            let project = LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [revision],
                                     selectedRevisionID: revision.id, projectID: identity, projectName: "Design",
                                     taskAudits: [ProjectTaskAudit(status: "completed", events: images.map {
                                         ProjectActivityEvent(id: UUID().uuidString, category: "tool", title: "lad_render", status: "completed",
                                                              image: ProjectActivityImage($0))
                                     }, externalClient: ProjectExternalAgentIdentity(clientID: "helper", name: "Helper"), request: "Make a bracket")])
            try ProjectStore.write(project, to: url)
            try FileManager.default.copyItem(at: url, to: original)
            ProjectPackage.clearSessionCache()
            state.loadProject(try ProjectAutosaveStore.readProject(from: url), from: url)
            test.addTeardownBlock { @MainActor [self] in
                state.cancel(); state.newProject()
                for case let item as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() { chmod(item.path, 0o755) }
                try? FileManager.default.removeItem(at: root)
            }
            try await waitUntil("the design is open and saved") { !self.state.isWorking && !self.state.hasUnsavedChanges }
        }

        /// Damages the file, then changes the design until it asks.
        func askAbout(_ damage: Damage, renaming name: String? = nil, closing: Bool = false) async throws {
            try write(damage)
            state.messages.append(ChatMessage(role: "user", content: "Asked here"))
            if let name { try state.renameProject(to: name) }
            if closing { await state.prepareToQuit() }
            else {
                if name == nil { state.showGrid.toggle() }
                try await waitUntil("the save ends") { self.state.saveConflict != nil || self.state.saveStatus?.hasPrefix("Not saved") == true }
                if state.saveConflict == nil { state.checkForNewerFile() }
            }
            try await waitUntil("the design asks") { self.state.saveConflict != nil }
            if damage == .gone { try FileManager.default.removeItem(at: url) }
            otherContents = FileManager.default.fileExists(atPath: other.path) ? try contents(other) : [:]
        }

        /// Puts something else in the file's place.
        func replace(with damage: Damage) throws {
            if (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil { try FileManager.default.removeItem(at: url) }
            try FileManager.default.copyItem(at: original, to: url)
            try write(damage)
        }

        private func write(_ damage: Damage) throws {
            let manager = FileManager.default, manifest = url.appendingPathComponent("project.json")
            func change(_ content: String) throws {
                var project = try ProjectStore.read(from: url, caching: false)
                project.messages.append(ChatMessage(role: "user", content: content))
                try ProjectStore.write(project, to: url)
            }
            func replace(_ change: (inout LADProject) -> Void) throws {
                var project = try ProjectStore.read(from: url, caching: false)
                change(&project)
                try manager.removeItem(at: url)
                try ProjectStore.write(project, to: url)
            }
            func file(_ prefix: String) throws -> URL {
                url.appendingPathComponent(try XCTUnwrap(manager.subpathsOfDirectory(atPath: url.path).sorted().last { path in
                    path.hasPrefix(prefix) && (try? manager.attributesOfItem(atPath: url.appendingPathComponent(path).path)[.type]) as? FileAttributeType == .typeRegular
                }))
            }
            switch damage {
            case .newerVersion, .gone: try change("Asked elsewhere")
            case .emptyManifest: try Data().write(to: manifest)
            case .cutOffManifest: let data = try Data(contentsOf: manifest); try data.prefix(data.count / 2).write(to: manifest)
            case .manifestIsNotJSON: try Data("Not a design".utf8).write(to: manifest)
            case .manifestIsNoDesign: try Data(#"{"name":"Not a design"}"#.utf8).write(to: manifest)
            case .hugeManifest: XCTAssertEqual(truncate(manifest.path, off_t(ProjectPackage.maximumRootBytes) + 1), 0)
            case .lockedManifest: try change("Asked elsewhere"); chmod(manifest.path, 0)
            case .manifestIsAFolder: try manager.removeItem(at: manifest); try manager.createDirectory(at: manifest, withIntermediateDirectories: false)
            case .manifestIsALink:
                let moved = root.appendingPathComponent("Elsewhere/project.json")
                try manager.moveItem(at: manifest, to: moved); try manager.createSymbolicLink(at: manifest, withDestinationURL: moved)
            case .noManifest: try manager.removeItem(at: manifest)
            case .noRecord: try change("Asked elsewhere"); try manager.removeItem(at: file("conversation/messages-"))
            case .damagedRecord: try change("Asked elsewhere"); try Data("[]".utf8).write(to: file("conversation/messages-"))
            case .noAsset: try change("Asked elsewhere"); try manager.removeItem(at: file("assets/"))
            case .damagedAsset: try change("Asked elsewhere"); try Data("?".utf8).write(to: file("assets/"))
            case .anotherProject: try replace { $0.projectID = UUID(); $0.messages = [ChatMessage(role: "user", content: "Another design")] }
            case .olderCopy: try replace { $0.messages = [ChatMessage(role: "user", content: "From a copy")]; $0.taskAudits = nil }
            case .plainFile: try manager.removeItem(at: url); try Data("Not a design".utf8).write(to: url)
            case .emptyFolder: try manager.removeItem(at: url); try manager.createDirectory(at: url, withIntermediateDirectories: false)
            case .linkToADesign:
                try ProjectStore.write(LADProject(messages: [ChatMessage(role: "user", content: "Another design")], revisions: [], projectID: UUID()), to: other)
                try manager.removeItem(at: url); try manager.createSymbolicLink(at: url, withDestinationURL: other)
            case .linkToNothing: try manager.removeItem(at: url); try manager.createSymbolicLink(atPath: url.path, withDestinationPath: root.path + "/Nowhere.lad")
            case .lockedPackage: try change("Asked elsewhere"); chmod(url.path, 0)
            }
        }

        /// The file holds this window's version and nothing else, opens again
        /// and takes later changes.
        func assertSaved(_ name: String) async throws {
            XCTAssertNil(state.saveConflict, name)
            XCTAssertFalse(state.hasUnsavedChanges, name)
            XCTAssertNil(state.saveStatus, name)
            XCTAssertEqual(state.projectURL?.path, url.path, name)
            let folder = url.deletingLastPathComponent()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [url.lastPathComponent], name)
            try assertHoldsWindow(name)
            state.messages.append(ChatMessage(role: "user", content: "Asked later")); state.showGrid.toggle()
            try await waitUntil("later changes are saved") { !self.state.hasUnsavedChanges }
            XCTAssertNil(state.saveStatus, name); XCTAssertNil(state.saveConflict, name)
            try assertHoldsWindow(name)
            if !otherContents.isEmpty { XCTAssertEqual(try contents(other), otherContents, "\(name): A linked design is left alone") }
        }

        private func assertHoldsWindow(_ name: String) throws {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType, .typeDirectory, name)
            ProjectPackage.clearSessionCache()
            let saved = try ProjectAutosaveStore.readProject(from: url)
            XCTAssertEqual(saved.projectID, identity, name)
            XCTAssertEqual(saved.projectName, url.deletingPathExtension().lastPathComponent, name)
            XCTAssertEqual(saved.messages, state.messages, name)
            XCTAssertEqual(saved.revisions.map(\.model), state.revisions.map(\.model), name)
            XCTAssertEqual(try images(url), images, name)
            // An unused index lists records and holds nothing itself.
            let fresh = root.appendingPathComponent("fresh-\(UUID()).lad")
            try ProjectStore.write(saved, to: fresh)
            defer { try? FileManager.default.removeItem(at: fresh) }
            func files(_ url: URL) throws -> Set<String> { Set(try contents(url).keys.filter { !$0.contains("/index-") }) }
            XCTAssertEqual(try files(url), try files(fresh), name)
        }

        func images(_ url: URL) throws -> [Data?] {
            try ProjectStore.read(from: url, caching: false).taskAudits?.flatMap(\.events).map(\.imageData) ?? []
        }

        /// Every file in a folder, or a description of what isn't one.
        func contents(_ url: URL) throws -> [String: Data] {
            var information = stat()
            guard lstat(url.path, &information) == 0 else { return ["": Data("missing".utf8)] }
            let kind = information.st_mode & S_IFMT
            if kind == S_IFLNK { return ["": Data(try FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8)] }
            if kind == S_IFREG { return ["": (try? Data(contentsOf: url)) ?? Data("unreadable".utf8)] }
            var result = [String: Data]()
            for path in (try? FileManager.default.subpathsOfDirectory(atPath: url.path)) ?? [] {
                let file = url.appendingPathComponent(path)
                guard lstat(file.path, &information) == 0, information.st_mode & S_IFMT != S_IFDIR else { continue }
                result[path] = (try? Data(contentsOf: file)) ?? Data("unreadable".utf8)
            }
            return result
        }

        func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    throw LADError.message("Timed out waiting until \(what). Status: \(state.saveStatus ?? "none")")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }
}
