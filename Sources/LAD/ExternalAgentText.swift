import Foundation

/// LAD's tools are written for its own design agent, which works in the task's
/// workspace and ends with a response. An external agent has file IDs instead
/// and publishes with lad_commit, so every text it gets from them passes here.
enum ExternalAgentText {
    static func translated(_ text: String) -> String {
        // A large result has thousands of names and IDs, which are short or one word.
        guard text.utf8.count >= 24, text.utf8.contains(UInt8(ascii: " ")) else { return text }
        var text = text
        for (native, external) in phrases {
            let isThere = text.withUTF8 { memmem($0.baseAddress!, $0.count, native.utf8Start, native.utf8CodeUnitCount) != nil }
            if isThere { text = text.replacingOccurrences(of: native.description, with: external) }
        }
        return text
    }

    static func translated(_ error: Error) -> Error {
        let text = error.localizedDescription, external = translated(text)
        return external == text ? error : LADError.message(external)
    }

    /// LAD's own phrases, of which a design's names and texts have none.
    private static let phrases: [(StaticString, String)] = [
        // Files
        ("programPath", "programID"),
        ("local paths to the complete saved CAD program", "opaque file IDs of the complete saved CAD program"),
        ("Build a workspace Python CAD program", "Build an uploaded Python CAD program"),
        ("as STEP into the task workspace", "as a STEP task file"),
        ("Returns a workspace path only on success", "Returns a task file ID only on success"),
        ("geometry from the task workspace", "geometry uploaded to the task"),
        ("is a workspace JSON object", "is an uploaded JSON object"),
        ("is workspace JSON;", "is an uploaded JSON file;"),
        ("Supply a workspace JSON file through", "Supply an uploaded JSON file through"),
        ("Use a workspace JSON file path.", "Use the file ID of an uploaded JSON file."),
        ("Use a CAD program file path.", "Use the file ID of an uploaded CAD program."),
        ("the path of a file with the complete Python program", "the ID of an uploaded file with the complete Python program"),
        ("Use a valid file path inside the task workspace.", "Use a valid task file ID."),
        ("Use a file path inside the task workspace.", "Use a task file ID."),
        ("The workspace file", "The task file"),
        ("regular workspace file", "regular task file"),
        ("a private workspace output", "a private task file"),
        ("writing the workspace output", "writing the task file"),
        ("The task workspace is unavailable.", "The task's files are unavailable."),
        ("Workspace output directories", "Task file folders"),
        ("JSON file in the workspace", "JSON file uploaded to the task"),
        ("Write the typed query to a workspace JSON file.", "Upload the typed query as a JSON file."),
        ("(contextID, revisionID, comparisonID, path?)", "(contextID, revisionID, comparisonID)"),

        // Publishing
        ("successful final response", "successful lad_commit"),
        ("artifactID it delivers, or on current when it delivers none", "artifactID it names, such as current to change no geometry"),
        ("Deliver this reconstruction by the artifactID its lad_mesh tool returned", "Give lad_commit the artifactID the reconstruction's lad_mesh tool returned"),
        ("Then deliver that revision by the artifactID its lad_mesh tool returned", "Then give lad_commit the artifactID its lad_mesh tool returned"),
        ("Return the reviewed complete program through LAD's normal final CAD response when appropriate",
         "Give lad_commit the reviewed revision's artifactID when appropriate"),

        // The user's view
        ("what the user saw when making that request, on the version they saw. For an external task, omit",
         "what the user saw then, on the version they saw. Omit"),
        ("Request view ID from the request or the saved request view manifest.", "Request view ID of an earlier lad_screenshot of this task."),
        ("Optional request view ID. Renders the artifact the way the user saw that request:",
         "Optional request view ID of an earlier lad_screenshot of this task. Renders the artifact the way the user saw it then:"),
        ("Use a request view ID from this request or the saved request view manifest.", "Use the ID of an earlier lad_screenshot of this task."),
        ("such as this request's", "such as the last screenshot's"),
        ("The user's viewport when the request was made", "The user's viewport at an earlier screenshot"),
        ("including requestView or demonstration", "including requestView"),
        (", as lad_demonstrate shows them", ""),

        // What the agent does outside LAD
        ("capabilities, task workspace and available", "capabilities and available"),
        ("installed OCP classes with workspace commands; no CAD environment bootstrap is needed.",
         "OCP classes where you have the versions in runtime, or read their documentation; LAD runs no commands for you."),
        ("for a proposed task-workspace operation", "for a proposed operation"),
        ("allowed, source, rememberedPolicy and task-workspace scope only", "allowed, source and rememberedPolicy only"),
        ("optional installs belong in an isolated environment inside the task workspace", "optional installs belong in an isolated temporary environment of your own"),
        ("global settings, original inputs or files outside the workspace", "global settings or original inputs"),
        ("in an isolated environment inside this task workspace, using LAD's Python as the base for a helper environment if needed",
         "in an isolated temporary environment of your own"),
        ("global settings, original sources or files outside the task workspace", "global settings or original sources"),
        ("this proposed operation inside this task workspace", "this proposed operation"),
    ]
}
