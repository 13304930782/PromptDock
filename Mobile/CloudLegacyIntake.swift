#if os(iOS) || PROMPTDOCK_CLOUD_DIRECT
import Foundation

extension SixStore {
    struct Intake: Equatable {
        let keys: Set<String>
        fileprivate let scope: String
        fileprivate let revision: UUID
        fileprivate let baseline: Rows
        fileprivate let incoming: Rows
    }

    /// Review first so the bridge cannot send a bootstrap copy over a late v1
    /// write. The coordinator checks the account, backup and exact daily-zone
    /// absences, then confirms against a second read without suspending again.
    @discardableResult
    func legacyIntake(baseline: CloudLibrary?, evidence: LegacyRead,
                      pending: [UUID: PromptDockBackup.PromptRecord]? = nil,
                      confirming: Intake? = nil, missing: Set<String> = []) throws -> Intake {
        guard isBootstrapped else { throw Problem.invalidScope }
        try check()
        let committed = try committedLibrary()
        let local = try LegacyProjection.project(committed)
        try capture(rows: local)
        let base = try baseline.map(LegacyProjection.project) ?? [:]
        var incoming = Rows()
        var duplicateCategories = Set<String>()
        if case .found(let snapshot) = evidence {
            incoming = try LegacyProjection.project(snapshot)
            // Fresh installs can seed the same category names under new IDs.
            // Hold those collisions, but still retrieve prompts linked by name.
            let names = Set(committed.library.categories.map { CategoryNameIdentity.normalized($0.name) })
            for category in snapshot.library.categories where names.contains(CategoryNameIdentity.normalized(category.name)) {
                let key = "category:" + category.id.uuidString
                if local[key] == nil { duplicateCategories.insert(key) }
            }
        }
        let inserts = try LegacyProjection.projectPending(pending ?? [:])
        var legacy = state.legacy ?? Legacy()
        var changes = Rows()
        for (key, row) in incoming {
            // Bootstrap queues a copy of every live row. Only the exact clean
            // ancestor (or no row at all) can be displaced, never a local edit.
            guard !duplicateCategories.contains(key),
                  legacy.seen[key] == row, let held = legacy.holds[key], held.contains(row),
                  held.allSatisfy({ $0 == row || $0 == base[key] }),
                  legacy.accepted?[key] == nil, legacy.approved[key] == nil,
                  state.remote[key] == nil, state.fields[key] == nil,
                  state.deferred[key] == nil, state.rivals?[key] == nil,
                  state.conflicts[key] == nil, inserts[key] == nil,
                  base[key] != .tombstone, row != base[key],
                  local[key] == base[key], state.known[key] == base[key],
                  state.queue[key] == base[key] else { continue }
            changes[key] = row
        }
        let preview = Intake(keys: Set(changes.keys), scope: scope, revision: revision,
                             baseline: base, incoming: incoming)
        guard let confirming else { return preview }
        guard !changes.isEmpty, preview == confirming, missing == preview.keys,
              try self.local() == local else { throw Problem.stale }

        var next = state
        if legacy.accepted == nil { legacy.accepted = [:] }
        for (key, row) in changes {
            if let previous = local[key] { next.archived[key, default: []].insert(previous) }
            if row == .tombstone, key.hasPrefix("prompt:"), local[key] != nil {
                try Self.rememberLinks(for: key, from: local, in: &next)
            }
            legacy.holds[key] = nil
            legacy.disputed.remove(key)
            legacy.accepted?[key] = row
            next.known[key] = row
            next.queue[key] = row
        }
        next.legacy = legacy
        // Validate all references together. A blocked linked row must not leave
        // a partial deletion, a dangling relationship, or an acceptance marker.
        try commit(next) { try SixApply.stage(changes, in: context) }
        return preview
    }
}
#endif
