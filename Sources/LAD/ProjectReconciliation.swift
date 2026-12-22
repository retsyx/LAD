import Foundation

/// Decides what a design file changed outside this window means for the open
/// design, from what both had in common: the file as this window last loaded
/// or saved it.
///
/// A design's contents are its conversation, versions, library, materials,
/// name and queued requests. Only contents changed on both sides need the user
/// to choose. Everything else, such as view settings and the unsent request,
/// keeps the side that changed it.
enum ProjectReconciliation {
    struct Merge: Sendable {
        /// What the window shows now, with the file's baseline.
        var project: LADProject
        /// The file's contents replace the window's.
        var loadsContents: Bool
        /// The window has something the file doesn't, so it must be saved.
        var needsSave: Bool
    }

    /// Nil when both sides changed the contents, and differently.
    static func merge(file: LADProject, open: LADProject, base: LADProject) -> Merge? {
        // Another design in the file's place is not a newer version of this one.
        guard file.projectID == open.projectID else { return nil }
        let loadsContents: Bool, keepsContents: Bool
        if sameContents(open, file) { loadsContents = false; keepsContents = false }
        else if sameContents(open, base) { loadsContents = true; keepsContents = false }
        else if sameContents(file, base) { loadsContents = false; keepsContents = true }
        else { return nil }

        var project = loadsContents ? file : open
        var needsSave = keepsContents
        project.fileOrigin = file.fileOrigin
        project.thumbnailData = file.thumbnailData

        func keepChanged<Value: Equatable>(_ path: WritableKeyPath<LADProject, Value>) {
            let changed = open[keyPath: path] != base[keyPath: path]
            project[keyPath: path] = changed ? open[keyPath: path] : file[keyPath: path]
            if changed, open[keyPath: path] != file[keyPath: path] { needsSave = true }
        }
        // Another Mac's look through the history leaves this window's version.
        if loadsContents { keepChanged(\.selectedRevisionID) }
        else if open.selectedRevisionID != base.selectedRevisionID, open.selectedRevisionID != file.selectedRevisionID { needsSave = true }
        keepChanged(\.codexSettings)
        keepChanged(\.showGrid)
        keepChanged(\.printVersionView)
        keepChanged(\.printLayoutView)
        keepChanged(\.projectionMode)
        keepChanged(\.displayMode)
        keepChanged(\.recentPartColors)
        keepChanged(\.libraryExpandedFolderIDs)
        keepChanged(\.saveNewCopiesLibrary)
        keepChanged(\.partsPaneFraction)
        if !project.revisions.contains(where: { $0.id == project.selectedRevisionID }) {
            project.selectedRevisionID = file.selectedRevisionID ?? project.revisions.last?.id
        }

        project.draftPrompt = draft(file: file.draftPrompt, open: open.draftPrompt, base: base.draftPrompt)
        project.draftAttachments = attachments(file: file.draftAttachments, open: open.draftAttachments, base: base.draftAttachments)
        if project.draftPrompt != file.draftPrompt || project.draftAttachments != file.draftAttachments { needsSave = true }

        let audits = taskAudits(file: file.taskAudits ?? [], open: open.taskAudits ?? [], base: base.taskAudits ?? [])
        project.taskAudits = audits.isEmpty ? nil : audits
        if audits != file.taskAudits ?? [] { needsSave = true }

        let files = Dictionary(file.revisions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let opens = Dictionary(open.revisions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let bases = Dictionary(base.revisions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in project.revisions.indices {
            let id = project.revisions[index].id
            guard let file = files[id], let open = opens[id], let base = bases[id] else { continue }
            if (open.hiddenSolids ?? []) == (base.hiddenSolids ?? []) { project.revisions[index].hiddenSolids = file.hiddenSolids }
            else {
                project.revisions[index].hiddenSolids = open.hiddenSolids
                if (open.hiddenSolids ?? []) != (file.hiddenSolids ?? []) { needsSave = true }
            }
            if (open.jointPositions ?? [:]) == (base.jointPositions ?? [:]) { project.revisions[index].jointPositions = file.jointPositions }
            else {
                project.revisions[index].jointPositions = open.jointPositions
                if (open.jointPositions ?? [:]) != (file.jointPositions ?? [:]) { needsSave = true }
            }
            let collapsed = (file: file.partLayout?.collapsedNodeIDs ?? [], open: open.partLayout?.collapsedNodeIDs ?? [],
                             base: base.partLayout?.collapsedNodeIDs ?? [])
            // A side without a layout shows the program's own hierarchy.
            if project.revisions[index].partLayout == nil { project.revisions[index].partLayout = open.partLayout ?? file.partLayout }
            if collapsed.open == collapsed.base { project.revisions[index].partLayout?.collapsedNodeIDs = collapsed.file }
            else {
                project.revisions[index].partLayout?.collapsedNodeIDs = collapsed.open
                if collapsed.open != collapsed.file { needsSave = true }
            }
        }
        return Merge(project: project, loadsContents: loadsContents, needsSave: needsSave)
    }

    /// The file as it is, with the window's unsent request kept.
    static func load(_ file: LADProject, keepingRequestOf open: LADProject, base: LADProject?) -> Merge {
        var project = file
        project.draftPrompt = draft(file: file.draftPrompt, open: open.draftPrompt, base: base?.draftPrompt)
        project.draftAttachments = attachments(file: file.draftAttachments, open: open.draftAttachments, base: base?.draftAttachments)
        return Merge(project: project, loadsContents: true, needsSave: project.draftPrompt != file.draftPrompt ||
                        project.draftAttachments != file.draftAttachments)
    }

    /// Whether the window has anything to save since `base`. Values LAD works
    /// out again, such as previews and thumbnails, are not changes.
    static func hasChanges(_ open: LADProject, since base: LADProject) -> Bool {
        var file = base
        file.fileOrigin = open.fileOrigin
        return merge(file: file, open: open, base: base)?.needsSave ?? true
    }

    static func sameContents(_ lhs: LADProject, _ rhs: LADProject) -> Bool {
        lhs.projectName == rhs.projectName && lhs.messages == rhs.messages &&
            (lhs.queuedRequests ?? []) == (rhs.queuedRequests ?? []) &&
            (lhs.projectMaterials ?? []) == (rhs.projectMaterials ?? []) && (lhs.library ?? []) == (rhs.library ?? []) &&
            lhs.revisions.count == rhs.revisions.count && zip(lhs.revisions, rhs.revisions).allSatisfy(sameContents)
    }

    /// Validation receipts, runtimes and the solids each part has in a build
    /// are worked out again on every Mac.
    private static func sameContents(_ lhs: ProjectRevision, _ rhs: ProjectRevision) -> Bool {
        lhs.id == rhs.id && lhs.date == rhs.date && lhs.name == rhs.name && lhs.userMessageID == rhs.userMessageID &&
            lhs.responseMessageID == rhs.responseMessageID && lhs.model == rhs.model &&
            (lhs.partColors ?? [:]) == (rhs.partColors ?? [:]) && (lhs.partMaterials ?? [:]) == (rhs.partMaterials ?? [:]) &&
            sameOrganization(lhs, rhs)
    }

    private static func sameOrganization(_ lhs: ProjectRevision, _ rhs: ProjectRevision) -> Bool {
        if lhs.partLayout == nil && rhs.partLayout == nil { return true }
        guard let first = lhs.partLayout?.nodes ?? lhs.parts, let second = rhs.partLayout?.nodes ?? rhs.parts else { return false }
        return (lhs.partLayout?.movedNodeIDs ?? []) == (rhs.partLayout?.movedNodeIDs ?? []) &&
            (lhs.partLayout?.userFolderIDs ?? []) == (rhs.partLayout?.userFolderIDs ?? []) &&
            (lhs.partLayout?.renamedNodes ?? [:]) == (rhs.partLayout?.renamedNodes ?? [:]) && sameNodes(first, second)
    }

    private static func sameNodes(_ lhs: [PartNode], _ rhs: [PartNode]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { first, second in
            guard first.id == second.id, first.name == second.name, first.color == second.color,
                  first.isGroup == second.isGroup else { return false }
            return sameNodes(first.children ?? [], second.children ?? [])
        }
    }

    /// Text typed on both sides is all kept, the window's first so the
    /// insertion point stays where the user is typing.
    private static func draft(file: String?, open: String?, base: String?) -> String? {
        guard open != base else { return file }
        guard file != base, let file, !file.isEmpty else { return open }
        guard let open, !open.isEmpty else { return file }
        if open.contains(file) { return open }
        return file.contains(open) ? file : open + "\n\n" + file
    }

    private static func attachments(file: [SourceAttachment]?, open: [SourceAttachment]?, base: [SourceAttachment]?) -> [SourceAttachment]? {
        guard open != base else { return file }
        guard file != base, let file else { return open }
        let kept = open ?? [], known = Set((kept + (base ?? [])).map(\.id))
        let all = kept + file.filter { !known.contains($0.id) }
        return all.isEmpty ? nil : all
    }

    /// Each task keeps the record of the side that ran it.
    private static func taskAudits(file: [ProjectTaskAudit], open: [ProjectTaskAudit], base: [ProjectTaskAudit]) -> [ProjectTaskAudit] {
        if open == base { return file }
        if file == base { return open }
        let opens = Dictionary(open.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let bases = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let saved = Set(file.map(\.id))
        return file.map { task in
            guard let open = opens[task.id], open != bases[task.id] else { return task }
            return open
        } + open.filter { !saved.contains($0.id) }
    }
}
