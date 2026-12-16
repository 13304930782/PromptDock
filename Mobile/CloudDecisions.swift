import Foundation

/// A snapshot of two factual user-visible edits. The opaque token binds a
/// choice to these exact revisions, not to a title or a wall-clock timestamp.
struct PromptDifference: Identifiable, Equatable {
    let id: UUID
    let first: PromptDockBackup.PromptRecord?
    let second: PromptDockBackup.PromptRecord?
    let token: Data
    var ancestor: PromptDockBackup.PromptRecord? = nil
    var title: String { first?.title ?? second?.title ?? "" }
    var isDeletion: Bool { first == nil || second == nil }
}

enum PromptChoice: Equatable { case first, second, both, keepDeleted, keepChanges }
struct SavedDraft: Identifiable, Equatable, Codable {
    let id: UUID
    let prompt: PromptDockBackup.PromptRecord
    let date: Date
}

enum SyncPhase: Equatable {
    case off, checking, synced, pending, offline, paused, account, storage, differences
}
