import Foundation

public struct Session: Equatable {
    fileprivate let account: UUID
    fileprivate let generation = UUID()
}

public struct Snapshot: Equatable {
    public let account: UUID
    fileprivate let histories: [UUID: History]

    public var records: [UUID: Record] { histories.mapValues(\.record) }
}

public enum ReplicaError: Error {
    case inactiveSession, wrongAccount, notEditable
}

/// Serial, in-memory simulation. Capture the session at request start, not on callback.
public final class Replica {
    private var libraries: [UUID: [UUID: History]] = [:]
    private var selected: UUID?
    private var active: Session?

    public init() {}

    public func select(_ account: UUID?) {
        active = nil
        selected = account
    }

    public func optIn(to account: UUID) throws -> Session {
        guard selected == account else { throw ReplicaError.wrongAccount }
        let session = Session(account: account)
        active = session
        return session
    }

    public func optOut() { active = nil }

    public func snapshot(_ session: Session) throws -> Snapshot {
        guard active == session else { throw ReplicaError.inactiveSession }
        return Snapshot(account: session.account, histories: libraries[session.account] ?? [:])
    }

    public func receive(_ snapshot: Snapshot, in session: Session) throws {
        guard active == session else { throw ReplicaError.inactiveSession }
        guard snapshot.account == session.account else { throw ReplicaError.wrongAccount }
        for (id, history) in snapshot.histories {
            libraries[session.account, default: [:]][id, default: History()].merge(history)
        }
    }

    public func insert(_ prompt: Prompt, in session: Session) throws {
        guard active == session else { throw ReplicaError.inactiveSession }
        guard libraries[session.account]?[prompt.id] == nil else { throw ReplicaError.notEditable }
        libraries[session.account, default: [:]][prompt.id, default: History()].append(prompt, replacing: nil)
    }

    public func edit(_ id: UUID, in session: Session, change: (inout Prompt) -> Void) throws {
        let old = try editable(id, in: session)
        var updated = old
        change(&updated)
        guard active == session else { throw ReplicaError.inactiveSession }
        guard updated.id == id, updated.createdDate == old.createdDate,
              try editable(id, in: session) == old else { throw ReplicaError.notEditable }
        if updated != old { libraries[session.account]?[id]?.append(updated, replacing: old) }
    }

    public func delete(_ id: UUID, in session: Session) throws {
        let old = try editable(id, in: session)
        libraries[session.account]?[id]?.append(nil, replacing: old)
    }

    private func editable(_ id: UUID, in session: Session) throws -> Prompt {
        guard active == session else { throw ReplicaError.inactiveSession }
        guard case let .live(prompt)? = libraries[session.account]?[id]?.record else {
            throw ReplicaError.notEditable
        }
        return prompt
    }
}
