import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import LAD

final class STEPExportOptionsTests: XCTestCase {
    @MainActor
    func testOptionsPersistAcrossDialogsAndUseEachProjectFolderName() throws {
        let suite = "LADSTEPExportOptionsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstPanel = try panel(named: "Tentacle PCB Case.step")
        let first = STEPExportOptionsView(panel: firstPanel, projectName: "Tentacle PCB Case", defaults: defaults)
        XCTAssertFalse(first.for3DPrinting)
        XCTAssertFalse(first.exportIndividualParts)
        try checkbox("Export individual parts", in: first).performClick(nil)
        try checkbox("For 3D printing", in: first).performClick(nil)

        // Reopening a dialog for another design uses the same app preferences,
        // while the destination remains specific to the current design.
        let secondPanel = try panel(named: "Étagère selected parts.step")
        let second = STEPExportOptionsView(panel: secondPanel, projectName: "Étagère", defaults: defaults)
        XCTAssertTrue(second.for3DPrinting)
        XCTAssertTrue(second.exportIndividualParts)
        XCTAssertEqual(secondPanel.nameFieldStringValue, "Étagère")
        XCTAssertTrue(secondPanel.allowedContentTypes.isEmpty)
        XCTAssertTrue(secondPanel.allowsOtherFileTypes)
        XCTAssertEqual(secondPanel.nameFieldLabel, "Folder:")
    }

    @MainActor
    func testReturningToSTEPOutputRestoresFilenameAndKeepsPrintingPreference() throws {
        let suite = "LADSTEPExportOptionsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let savePanel = try panel(named: "My selected parts.step")
        let types = savePanel.allowedContentTypes
        let label = savePanel.nameFieldLabel
        let view = STEPExportOptionsView(panel: savePanel, projectName: "Tentacle PCB Case", defaults: defaults)
        try checkbox("For 3D printing", in: view).performClick(nil)
        let individual = try checkbox("Export individual parts", in: view)
        individual.performClick(nil)
        XCTAssertEqual(savePanel.nameFieldStringValue, "Tentacle PCB Case")
        individual.performClick(nil)
        XCTAssertEqual(savePanel.nameFieldStringValue, "My selected parts.step")
        XCTAssertEqual(savePanel.allowedContentTypes, types)
        XCTAssertFalse(savePanel.allowsOtherFileTypes)
        XCTAssertEqual(savePanel.nameFieldLabel, label)

        let nextPanel = try panel(named: "Another.step")
        let next = STEPExportOptionsView(panel: nextPanel, projectName: "Another", defaults: defaults)
        XCTAssertTrue(next.for3DPrinting)
        XCTAssertFalse(next.exportIndividualParts)
        XCTAssertEqual(nextPanel.nameFieldStringValue, "Another.step")
        XCTAssertEqual(nextPanel.allowedContentTypes, types)
    }

    /// A save panel. macOS makes none at times, such as while the display
    /// sleeps, which `NSSavePanel()` cannot report; the test is skipped then.
    @MainActor
    private func panel(named filename: String) throws -> NSSavePanel {
        guard let panel = NSSavePanel.perform(NSSelectorFromString("savePanel"))?.takeUnretainedValue() as? NSSavePanel else {
            throw XCTSkip("macOS made no save panel.")
        }
        panel.allowedContentTypes = [UTType(filenameExtension: "step") ?? .data]
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = filename
        return panel
    }

    @MainActor
    private func checkbox(_ title: String, in view: NSView) throws -> NSButton {
        func find(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        return try XCTUnwrap(find(in: view))
    }
}
