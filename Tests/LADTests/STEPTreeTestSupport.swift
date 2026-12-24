import Foundation
import XCTest
@testable import LAD

/// The assembly in a STEP file by the file's text alone, such as "Lamp{Base, Arm{Lid ×2}}"
/// for a design with a part and a folder, whose part has two bodies.
@MainActor
func stepTree(_ step: Data) async throws -> String {
    let python = EngineService.defaultPython
    let helpers = ResourcePaths.root.appendingPathComponent("Engine/tests").path
    return try await Task.detached {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-step-tree-\(UUID().uuidString).step")
        try step.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let script = """
        import json,sys
        from pathlib import Path
        sys.path.insert(0,sys.argv[1])
        from test_step_names import step_tree
        def text(item):
            name,solids,children=item
            return name+(f' ×{solids}' if solids>1 else '')+('{'+', '.join(map(text,children))+'}' if children else '')
        print('LAD_STEP_TREE='+json.dumps(', '.join(map(text,step_tree(Path(sys.argv[2]))))))
        """
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-c", script, helpers, file.path]
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LADError.message("The names in a STEP file could not be read: " + String(decoding: diagnostic, as: UTF8.self))
        }
        let line = try XCTUnwrap(String(decoding: data, as: UTF8.self).split(separator: "\n").last { $0.hasPrefix("LAD_STEP_TREE=") })
        return try JSONDecoder().decode(String.self, from: Data(line.dropFirst("LAD_STEP_TREE=".count).utf8))
    }.value
}
