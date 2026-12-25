import Foundation

/// What a design holds of everything its file limits, and whether that leaves
/// room for more. LAD never deletes from a design to make room. It accepts a
/// request, attachment, version or library document only with room to spare, so
/// that whatever the running request then adds can still be saved.
struct ProjectRoom {
    /// Set aside for a request: its commentary and notes, its activity, its
    /// renders and other files, and its records with their demonstrations.
    static let requestMessages = 200
    static let requestEvents = 2_000
    static let requestFileBytes = 64_000_000
    static let requestMetadataBytes = 48_000_000
    /// What activity in turn leaves for the request's result.
    static let resultFileBytes = 16_000_000
    static let resultMetadataBytes = 24_000_000
    static let resultEvents = 100
    /// What progress messages leave for the request's result, notes and answers.
    static let resultMessages = 70
    /// What a request's result in turn leaves for the last of its activity.
    static let minimumFileBytes = 1_000_000
    /// The queue is saved in the manifest, beside the draft and the library.
    static let maximumQueueBytes = ProjectPackage.maximumRootBytes / 2

    var revisions = 0
    var messages = 0
    var tasks = 0
    var events = 0
    var fileBytes = 0
    var metadataBytes = 0
    /// The part of `fileBytes` that the user can remove from the library.
    var libraryBytes = 0
    var maximumFileBytes = ProjectStore.maximumFileBytes

    /// Throws what is full when the design has no room for another request. A
    /// design with no room for another version still takes one, which may ask
    /// a question or change parts' colors; its agent is told. `answers` more
    /// messages can come from work already under way.
    func requireRequest(answers: Int = 0) throws {
        guard messages <= ProjectStore.maximumMessages - Self.requestMessages - answers else {
            throw Self.full("This design's conversation is close to \(ProjectStore.maximumMessages.formatted()) messages, the most a design holds.")
        }
        try requireTask()
        try requireFiles(for: "another request")
    }

    /// Throws what is full when the design can't take the version that
    /// `fileBytes` includes.
    func requireVersion() throws {
        guard revisions < ProjectStore.maximumRevisions else {
            throw Self.full("This design has \(ProjectStore.maximumRevisions.formatted()) versions, the most a design holds.")
        }
        try requireFiles(for: "the new version", leaving: Self.minimumFileBytes)
    }

    /// Throws what is full when the design can't record another agent task.
    func requireTask() throws {
        guard tasks < ProjectStore.maximumTasks, events <= ProjectStore.maximumEvents - Self.requestEvents else {
            throw Self.full("This design's tool activity is close to the most a design holds.")
        }
        guard metadataBytes <= ProjectPackage.maximumMetadataBytes - Self.requestMetadataBytes else {
            throw Self.full("This design's history is close to the most a design holds.")
        }
    }

    /// Throws when the design's files, with those of `item`, leave less than
    /// `margin`, normally what a request needs for its own.
    func requireFiles(for item: String, leaving margin: Int = requestFileBytes) throws {
        let excess = fileBytes - (maximumFileBytes - margin)
        guard excess > 0 else { return }
        throw Self.full("This design's files are close to \((maximumFileBytes / 1_000_000).formatted()) MB, the most a design holds, which leaves no room for \(item).",
                        remedy: libraryBytes >= excess ? "Remove documents from its library to make room, or choose Save New to continue" : nil)
    }

    /// The file bytes a request's result can still add.
    var freeFileBytes: Int { maximumFileBytes - Self.minimumFileBytes - fileBytes }

    /// Throws, for the agent, when its result can't bring files of this size.
    func requireReserve(_ bytes: Int) throws {
        let free = maximumFileBytes - Self.resultFileBytes - fileBytes
        guard bytes > max(0, free) else { return }
        func megabytes(_ bytes: Int) -> String { String(format: "%.1f MB", Double(max(0, bytes)) / 1_000_000) }
        throw Self.full("The design has room for \(megabytes(free)) of files, and this one takes \(megabytes(bytes)). Use a smaller file, or tell the user that the design is full.")
    }

    /// Throws when requests are too long to wait in the queue together, or
    /// a single one to be saved.
    static func requireQueue(_ requests: [ProjectQueuedRequest]) throws {
        var bytes = 0
        for var request in requests {
            request.attachments = nil // Only named in the queue.
            bytes += try ProjectPackage.encodedBytes(request)
            guard bytes <= maximumQueueBytes else {
                throw LADError.message(requests.count == 1 ? "This request selects too much to save. Select fewer parts, edges and faces."
                    : "The queued requests are too long to save together. Shorten this one, or wait until the next one is sent.")
            }
        }
    }

    private static func full(_ reason: String, remedy: String? = nil) -> LADError {
        .message("\(reason) \(remedy ?? "Save New continues") from the current version in a new design.")
    }
}

/// Adds up a design's files as its package stores them, equal ones once. It
/// never counts too little; equal files counted by different means count twice.
struct ProjectStoredFiles {
    private(set) var bytes = 0
    private var hashes = Set<String>()
    private var payloads = Set<Payload<Data>>()
    private var texts = Set<Payload<String.UTF8View>>()

    /// Compares only payloads that begin and end alike, by their bytes, and
    /// hashes no more of them: a design's may be hundreds of megabytes.
    private struct Payload<Bytes: BidirectionalCollection>: Hashable where Bytes.Element == UInt8 {
        var bytes: Bytes

        static func == (lhs: Self, rhs: Self) -> Bool {
            let equal = lhs.bytes.withContiguousStorageIfAvailable { left in
                rhs.bytes.withContiguousStorageIfAvailable { right in
                    guard left.count == right.count else { return false }
                    guard let start = left.baseAddress, let other = right.baseAddress, start != other else { return true }
                    return memcmp(start, other, left.count) == 0
                }
            }
            return (equal ?? nil) ?? lhs.bytes.elementsEqual(rhs.bytes)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(bytes.count)
            for byte in bytes.prefix(64) { hasher.combine(byte) }
            for byte in bytes.suffix(64) { hasher.combine(byte) }
        }
    }

    mutating func add(_ attachments: [SourceAttachment]?) {
        for attachment in attachments ?? [] { add(attachment.sha256, attachment.byteCount) }
    }

    /// Files by the hashes of their content.
    mutating func add(_ files: [String: Int]) {
        for (hash, count) in files { add(hash, count) }
    }

    mutating func add(_ item: ProjectLibraryItem) {
        if let hash = item.sha256 { add(hash, item.byteCount) }
    }

    mutating func add(_ model: ModelSpec) {
        add(model.script)
        add(model.sourceSTEP)
        for input in model.inputAssets ?? [] { add(input.data) }
    }

    mutating func add(_ task: ProjectTaskAudit) {
        add(task.request)
        for event in task.events { add(event) }
    }

    mutating func add(_ event: ProjectActivityEvent) {
        add(event.input)
        add(event.output)
        if let image = event.image { add(image.sha256, image.byteCount) }
        for file in event.files ?? [] { add(file.data) }
    }

    private mutating func add(_ hash: String, _ count: Int) {
        if hashes.insert(hash).inserted { bytes += count }
    }

    private mutating func add(_ data: Data?) {
        if let data, payloads.insert(Payload(bytes: data)).inserted { bytes += data.count }
    }

    private mutating func add(_ text: String?) {
        if let text, texts.insert(Payload(bytes: text.utf8)).inserted { bytes += text.utf8.count }
    }
}
