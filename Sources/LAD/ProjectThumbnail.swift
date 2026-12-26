import Foundation

/// A small Finder presentation image, independent of CAD replay and tool images.
@MainActor
enum ProjectThumbnail {
    static let dimension = 512

    struct Input: Equatable {
        var revisionID: UUID
        var geometryPath: String
        var nativePath: String?
        var validationHash: String?
        var projection: ViewportProjectionMode
        var display: ViewportDisplayMode
        var hiddenSolids: Set<Int>
        var solidColors: [Int: PartColor]
    }

    static func render(preview: PreviewMesh, projection: ViewportProjectionMode,
                       display: ViewportDisplayMode, hiddenSolids: Set<Int>,
                       solidColors: [Int: PartColor]) async throws -> Data {
        try await CADAgentRenderer.renderPNG(preview: preview, projection: projection, display: display,
            hiddenSolids: hiddenSolids, solidColors: solidColors, width: dimension, height: dimension)
    }
}
