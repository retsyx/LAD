/// What one limit of a reconstruction task counts. Adding an item makes room
/// by releasing the ones needed least and used longest ago, and never one the
/// current work requires. Either the item then counts, or nothing changed.
struct CADMeshQuota {
    /// How much the current work needs an item.
    enum Need: Int { case none, cited, required }

    let limit: Int
    private(set) var bytes = 0
    private var items: [String: (bytes: Int, use: Int)] = [:]
    private var uses = 0

    init(limit: Int) { self.limit = limit }

    func contains(_ id: String) -> Bool { items[id] != nil }

    mutating func use(_ id: String) {
        uses += 1
        items[id]?.use = uses
    }

    /// The items to release, or nil when the required ones leave too little
    /// room for this one and for `room` more bytes.
    mutating func add(_ id: String, bytes size: Int, leaving room: Int = 0, need: (String) -> Need) -> [String]? {
        guard !contains(id) else { use(id); return [] }
        var released: [String] = []
        if bytes + size > limit - room {
            let needs = items.keys.reduce(into: [:]) { $0[$1] = need($1).rawValue }
            let required = items.reduce(0) { needs[$1.key] == Need.required.rawValue ? $0 + $1.value.bytes : $0 }
            guard required + size <= limit - room else { return nil }
            let candidates = items.filter { needs[$0.key] != Need.required.rawValue }
                .sorted { (needs[$0.key]!, $0.value.use) < (needs[$1.key]!, $1.value.use) }
            for item in candidates where bytes + size > limit {
                remove(item.key)
                released.append(item.key)
            }
        }
        items[id] = (size, 0)
        bytes += size
        use(id)
        return released
    }

    mutating func remove(_ id: String) {
        if let item = items.removeValue(forKey: id) { bytes -= item.bytes }
    }
}
