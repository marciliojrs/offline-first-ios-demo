import Foundation

public enum SyncState: String, Codable, Sendable {
    case pending, synced, needsAttention
}

public struct WorkOrder: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var note: String
    public var serverVersion: Int?
    public var state: SyncState
}

public struct PendingWrite: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID // Stable idempotency key; never regenerate on retry.
    public let workOrderID: UUID
    public let note: String // Immutable snapshot of the user's intent.
    public var baseVersion: Int?
    public let sequence: Int
    public var attempts: Int
    public var nextAttemptAt: Date
}

public struct Snapshot: Codable, Sendable {
    public var orders: [WorkOrder] = []
    public var outbox: [PendingWrite] = []
    public var nextSequence = 0
}

public enum StoreError: Error { case missingOrder }

/// Educational file-backed store. For a production app use a transactional database
/// so the record and its outbox entry are committed together across processes.
public actor OfflineStore {
    private let file: URL
    private var snapshot: Snapshot

    public init(file: URL) throws {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
        } else {
            snapshot = Snapshot()
        }
    }

    public func current() -> Snapshot { snapshot }

    @discardableResult
    public func create(note: String, now: Date = .now) throws -> UUID {
        let id = UUID()
        var changed = snapshot
        changed.orders.append(WorkOrder(id: id, note: note, serverVersion: nil, state: .pending))
        changed.outbox.append(PendingWrite(id: UUID(), workOrderID: id, note: note,
                                           baseVersion: nil, sequence: changed.nextSequence,
                                           attempts: 0, nextAttemptAt: now))
        changed.nextSequence += 1
        try persist(changed)
        return id
    }

    public func edit(id: UUID, note: String, now: Date = .now) throws {
        var changed = snapshot
        guard let index = changed.orders.firstIndex(where: { $0.id == id }) else {
            throw StoreError.missingOrder
        }
        changed.orders[index].note = note
        changed.orders[index].state = .pending
        changed.outbox.append(PendingWrite(id: UUID(), workOrderID: id, note: note,
                                           baseVersion: changed.orders[index].serverVersion,
                                           sequence: changed.nextSequence,
                                           attempts: 0, nextAttemptAt: now))
        changed.nextSequence += 1
        try persist(changed)
    }

    public func nextReady(now: Date) -> PendingWrite? {
        let ordered = snapshot.outbox.sorted { $0.sequence < $1.sequence }
        // A later edit must not overtake an earlier operation on the same record.
        return ordered.first(where: { write in
            write.nextAttemptAt <= now &&
            !ordered.contains(where: { $0.workOrderID == write.workOrderID && $0.sequence < write.sequence })
        })
    }

    public func acknowledge(_ write: PendingWrite, version: Int) throws {
        var changed = snapshot
        guard changed.outbox.contains(where: { $0.id == write.id }) else { return }
        changed.outbox.removeAll { $0.id == write.id }
        if let next = changed.outbox.indices
            .filter({ changed.outbox[$0].workOrderID == write.workOrderID })
            .min(by: { changed.outbox[$0].sequence < changed.outbox[$1].sequence }) {
            changed.outbox[next].baseVersion = version
        }
        if let index = changed.orders.firstIndex(where: { $0.id == write.workOrderID }) {
            changed.orders[index].serverVersion = version
            if !changed.outbox.contains(where: { $0.workOrderID == write.workOrderID }) {
                changed.orders[index].state = .synced
            }
        }
        try persist(changed)
    }

    public func retry(_ write: PendingWrite, now: Date) throws {
        var changed = snapshot
        guard let index = changed.outbox.firstIndex(where: { $0.id == write.id }) else { return }
        changed.outbox[index].attempts += 1
        let exponent = min(changed.outbox[index].attempts, 6)
        let ceiling = min(300.0, 2.0 * pow(2.0, Double(exponent)))
        changed.outbox[index].nextAttemptAt = now.addingTimeInterval(Double.random(in: 0.1...ceiling))
        try persist(changed)
    }

    /// A deliberate user retry can bypass transient backoff, but never a conflict.
    public func makePendingWritesReady(now: Date = .now) throws {
        var changed = snapshot
        for index in changed.outbox.indices {
            guard changed.orders.contains(where: {
                $0.id == changed.outbox[index].workOrderID && $0.state == .pending
            }) else { continue }
            changed.outbox[index].nextAttemptAt = now
        }
        try persist(changed)
    }

    public func reject(_ write: PendingWrite) throws {
        var changed = snapshot
        if let index = changed.orders.firstIndex(where: { $0.id == write.workOrderID }) {
            changed.orders[index].state = .needsAttention
        }
        // Retain the operation and user's edit for explicit conflict resolution.
        if let index = changed.outbox.firstIndex(where: { $0.id == write.id }) {
            changed.outbox[index].nextAttemptAt = .distantFuture
        }
        try persist(changed)
    }

    private func persist(_ value: Snapshot) throws {
        let data = try JSONEncoder().encode(value)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        snapshot = value
    }
}
