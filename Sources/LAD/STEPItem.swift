/// A design, or a folder or part of it, under the name a STEP file gives it.
struct STEPItem: Encodable, Hashable, Sendable {
    var name: String
    var solidIndices: [Int]
    /// Nil for a part.
    var children: [STEPItem]?

    /// A design with its folders and parts as the parts list shows them.
    init(project name: String, parts: [PartNode]) {
        self.name = name
        solidIndices = []
        children = parts.map(Self.init)
    }

    private init(_ node: PartNode) {
        name = node.name
        solidIndices = node.solidIndices
        children = node.children?.map(Self.init)
    }
}
