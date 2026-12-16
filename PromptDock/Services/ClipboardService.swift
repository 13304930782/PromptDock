import AppKit
import Observation

final class ClipboardService {
    private let writeToPasteboard: (String) -> Bool
    private let recents: PromptCopyRecents?

    convenience init(pasteboard: NSPasteboard = .general, recents: PromptCopyRecents? = nil) {
        self.init(recents: recents) { text in
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
    }

    init(recents: PromptCopyRecents? = nil, writeToPasteboard: @escaping (String) -> Bool) {
        self.recents = recents
        self.writeToPasteboard = writeToPasteboard
    }

    @discardableResult
    func copy(_ text: String) -> Bool {
        writeToPasteboard(text)
    }

    @MainActor
    @discardableResult
    func copy(_ text: String, promptID: UUID) -> Bool {
        guard copy(text) else { return false }
        (recents ?? .shared).record(promptID)
        return true
    }
}

/// Local, app-only copy history. Persist only IDs, never clipboard contents.
@MainActor
@Observable
final class PromptCopyRecents {
    static let shared = PromptCopyRecents()
    static let storageKey = "promptCopyRecentIDs"

    private(set) var recentIDs: [UUID]
    private let defaults: UserDefaults
    private let capacity: Int

    init(defaults: UserDefaults = .standard, capacity: Int = 20) {
        self.defaults = defaults
        let limit = max(0, capacity)
        self.capacity = limit

        let storedValues = defaults.stringArray(forKey: Self.storageKey) ?? []
        var seen: Set<UUID> = []
        var ids: [UUID] = []
        for value in storedValues {
            guard ids.count < limit else { break }
            if let id = UUID(uuidString: value), seen.insert(id).inserted {
                ids.append(id)
            }
        }
        recentIDs = ids
    }

    func record(_ id: UUID) {
        guard capacity > 0, recentIDs.first != id else { return }

        var updated = [id]
        updated.append(contentsOf: recentIDs.lazy.filter { $0 != id }.prefix(capacity - 1))
        defaults.set(updated.map(\.uuidString), forKey: Self.storageKey)
        recentIDs = updated
    }

    func resolve(
        in prompts: [Prompt],
        locale: Locale = .autoupdatingCurrent,
        recentLimit: Int = 4,
        favoriteLimit: Int = 4
    ) -> (recents: [Prompt], favorites: [Prompt]) {
        let promptsByID = Dictionary(
            prompts.lazy.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // Ignore stale IDs without rewriting history from a possibly partial source.
        let recents = Array(recentIDs.lazy.compactMap { promptsByID[$0] }.prefix(max(0, recentLimit)))
        let shownIDs = Set(recents.map(\.id))
        let favorites = promptsByID.values.filter {
            $0.isFavorite && !shownIDs.contains($0.id)
        }.sorted { first, second in
            if first.updatedDate != second.updatedDate {
                return first.updatedDate > second.updatedDate
            }
            let order = first.title.compare(
                second.title,
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: locale
            )
            if order != .orderedSame { return order == .orderedAscending }
            return first.id.uuidString < second.id.uuidString
        }.prefix(max(0, favoriteLimit))

        return (recents, Array(favorites))
    }
}
