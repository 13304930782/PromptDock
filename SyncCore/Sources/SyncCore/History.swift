import Foundation

public struct Prompt: Codable, Equatable {
    public let id: UUID
    public var title: String
    public var category: String
    public var content: String
    public let createdDate: Date
    public var updatedDate: Date
    public var isFavorite: Bool

    public init(id: UUID = UUID(), title: String, category: String, content: String,
                createdDate: Date, updatedDate: Date, isFavorite: Bool = false) {
        self.id = id
        self.title = title
        self.category = category
        self.content = content
        self.createdDate = createdDate
        self.updatedDate = updatedDate
        self.isFavorite = isFavorite
    }
}

public struct Revision: Equatable {
    public let id: UUID
    public let parents: Set<UUID>
    public let prompt: Prompt? // nil is a tombstone
    let writes: Set<PartialKeyPath<Prompt>>
}

public enum Record: Equatable {
    case live(Prompt)
    case deleted
    case conflict([Revision])
}

struct History: Equatable {
    private var versions: [UUID: Revision] = [:]

    private var heads: [Revision] {
        let parents = Set(versions.values.flatMap(\.parents))
        return versions.values.filter { !parents.contains($0.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    mutating func merge(_ other: History) {
        // Only complete snapshots made by this model; revision IDs are immutable.
        versions.merge(other.versions) { existing, _ in existing }
    }

    mutating func append(_ prompt: Prompt?, replacing old: Prompt?) {
        var writes = Set<PartialKeyPath<Prompt>>()
        if prompt?.title != old?.title { writes.insert(\Prompt.title) }
        if prompt?.category != old?.category { writes.insert(\Prompt.category) }
        if prompt?.content != old?.content { writes.insert(\Prompt.content) }
        if prompt?.isFavorite != old?.isFavorite { writes.insert(\Prompt.isFavorite) }
        let id = UUID()
        versions[id] = Revision(id: id, parents: Set(heads.map(\.id)), prompt: prompt, writes: writes)
    }

    // Only a later write to this field supersedes a write. Traversal crosses
    // revisions of other fields, including joins of multiple branches.
    private func value<T: Equatable>(_ key: KeyPath<Prompt, T>) -> T? {
        let writers = versions.values.filter { $0.writes.contains(key) }
        var pending = Set(writers.flatMap(\.parents))
        var ancestors = Set<UUID>()
        while let id = pending.popFirst() {
            guard ancestors.insert(id).inserted, let node = versions[id] else { continue }
            pending.formUnion(node.parents)
        }
        let current = writers.filter { !ancestors.contains($0.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .compactMap { $0.prompt?[keyPath: key] }
        guard let first = current.first, current.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    var record: Record {
        let tips = heads
        let live = tips.compactMap(\.prompt)
        guard var result = live.first else { return .deleted }
        if tips.count == 1 { return .live(result) }
        guard live.count == tips.count,
              live.allSatisfy({ $0.createdDate == result.createdDate }),
              let title = value(\.title), let category = value(\.category),
              let content = value(\.content), let favorite = value(\.isFavorite)
        else { return .conflict(tips) }
        result.title = title
        result.category = category
        result.content = content
        result.isFavorite = favorite
        result.updatedDate = live.map(\.updatedDate).max() ?? result.updatedDate
        return .live(result)
    }
}
