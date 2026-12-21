import Foundation

// MARK: - Domain and policy

public enum LabPriority: String, Codable, CaseIterable, Hashable, Sendable { case normal, high }

public struct LabValue: Codable, Equatable, Sendable {
    public var note: String
    public var priority: LabPriority
    public var signedOff: Bool

    public init(note: String, priority: LabPriority = .normal, signedOff: Bool = false) {
        self.note = note
        self.priority = priority
        self.signedOff = signedOff
    }
}

public struct LabVersion: Codable, Equatable, Sendable {
    public let number: Int
    public let value: LabValue
}

public struct LabRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public var confirmed: LabVersion
}

public struct LabOperation: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let recordID: UUID
    public let base: LabVersion
    public let local: LabValue
}

public enum LabField: String, Codable, CaseIterable, Hashable, Sendable {
    case note, priority, signedOff
}

public enum LabDisposition: String, Codable, Sendable {
    case automatic, review, blocksRelease
}

public enum LabChoice: String, Codable, CaseIterable, Hashable, Sendable {
    case local, remote
}

public struct LabPlan: Codable, Equatable, Sendable {
    public var merged: LabValue
    public var fields: [LabField]
    public var disposition: LabDisposition
}

public enum LabPolicy {
    /// A field can merge when at least one side is unchanged or both sides agree.
    static func merge<T: Equatable>(base: T, local: T, remote: T) -> T? {
        if local == remote { return local }
        if local == base { return remote }
        if remote == base { return local }
        return nil
    }

    public static func plan(base: LabValue, local: LabValue, remote: LabValue) -> LabPlan {
        var merged = remote
        var fields: [LabField] = []
        if let note = merge(base: base.note, local: local.note, remote: remote.note) {
            merged.note = note
        } else { fields.append(.note) }
        if let priority = merge(base: base.priority, local: local.priority, remote: remote.priority) {
            merged.priority = priority
        } else { fields.append(.priority) }

        // A synthetic business policy: stale changes involving safety sign-off
        // require explicit review even when a scalar merge would be possible.
        let safetyChanged = local.signedOff != base.signedOff || remote.signedOff != base.signedOff
        if safetyChanged { fields.append(.signedOff) }
        return LabPlan(merged: merged, fields: fields,
                       disposition: safetyChanged ? .blocksRelease : fields.isEmpty ? .automatic : .review)
    }

    public static func resolve(_ review: LabReview, choices: [LabField: LabChoice]) throws -> LabValue {
        guard Set(choices.keys) == Set(review.plan.fields) else { throw LabError.incompleteReview }
        var value = review.plan.merged
        for field in review.plan.fields {
            let source = choices[field] == .local ? review.operation.local : review.remote.value
            switch field {
            case .note: value.note = source.note
            case .priority: value.priority = source.priority
            case .signedOff: value.signedOff = source.signedOff
            }
        }
        return value
    }
}

public struct LabReview: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID { operation.id }
    public let operation: LabOperation
    public let remote: LabVersion
    public let plan: LabPlan
}

public struct LabSnapshot: Codable, Sendable {
    public var records: [LabRecord]
    public var pending: [LabOperation] = []
    public var reviews: [LabReview] = []

    public func operation(for id: UUID) -> LabOperation? { pending.first { $0.recordID == id } }
    public func review(for id: UUID) -> LabReview? { reviews.first { $0.operation.recordID == id } }

    public func displayedValue(for record: LabRecord) -> LabValue {
        operation(for: record.id)?.local ?? review(for: record.id)?.operation.local ?? record.confirmed.value
    }

    /// UI hint only, never authorization to release equipment in the field.
    public func releaseReady(for id: UUID) -> Bool {
        guard let record = records.first(where: { $0.id == id }), record.confirmed.value.signedOff else {
            return false
        }
        if review(for: id)?.plan.disposition == .blocksRelease { return false }
        if operation(for: id) != nil { return false }
        return true
    }
}

public enum LabError: Error {
    case missingRecord, unresolvedIntent, staleReview, incompleteReview, invalidReceipt, reusedOperationID
}

// MARK: - Storage

public enum LabFixtures {
    public static let records: [LabRecord] = [
        LabRecord(id: UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1)), name: "Pump A",
                  confirmed: LabVersion(number: 1, value: LabValue(note: "Inspect pump"))),
        LabRecord(id: UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,2)), name: "Filter B",
                  confirmed: LabVersion(number: 1, value: LabValue(note: "Replace filter")))
    ]
}

private func persistLab<T: Encodable>(_ value: T, at file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try JSONEncoder().encode(value).write(to: file, options: .atomic)
}

/// Independent snapshot for Part 2. One unresolved intent per record keeps the
/// policy visible; Part 1 still demonstrates ordered replay of multiple writes.
public actor ConflictLabStore {
    private let file: URL
    private var snapshot: LabSnapshot

    public init(file: URL, records: [LabRecord] = LabFixtures.records) throws {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            snapshot = try JSONDecoder().decode(LabSnapshot.self, from: Data(contentsOf: file))
        } else { snapshot = LabSnapshot(records: records) }
    }

    public func current() -> LabSnapshot { snapshot }

    @discardableResult
    public func submit(recordID: UUID, value: LabValue) throws -> LabOperation {
        guard let record = snapshot.records.first(where: { $0.id == recordID }) else {
            throw LabError.missingRecord
        }
        guard snapshot.operation(for: recordID) == nil, snapshot.review(for: recordID) == nil else {
            throw LabError.unresolvedIntent
        }
        let operation = LabOperation(id: UUID(), recordID: recordID, base: record.confirmed, local: value)
        var changed = snapshot
        changed.pending.append(operation)
        try save(changed)
        return operation
    }

    /// Acknowledgement and removal of the outbox entry share a durable boundary.
    public func acknowledge(_ operation: LabOperation, remote: LabVersion) throws {
        guard snapshot.operation(for: operation.recordID)?.id == operation.id else { return }
        guard remote.number > operation.base.number,
              let index = snapshot.records.firstIndex(where: { $0.id == operation.recordID }) else {
            throw LabError.invalidReceipt
        }
        var changed = snapshot
        changed.records[index].confirmed = remote
        changed.pending.removeAll { $0.id == operation.id }
        try save(changed)
    }

    /// Replace only a definitively rejected operation. A transport timeout is
    /// not evidence of rejection and must retry the original ID and payload.
    @discardableResult
    public func conflict(_ operation: LabOperation, remote: LabVersion) throws -> LabOperation? {
        guard snapshot.operation(for: operation.recordID)?.id == operation.id else { return nil }
        guard remote.number > operation.base.number,
              let index = snapshot.records.firstIndex(where: { $0.id == operation.recordID }) else {
            throw LabError.invalidReceipt
        }
        let plan = LabPolicy.plan(base: operation.base.value, local: operation.local, remote: remote.value)
        var changed = snapshot
        changed.records[index].confirmed = remote
        changed.pending.removeAll { $0.id == operation.id }
        if plan.disposition == .automatic {
            // New intent, new precondition, new idempotency key.
            let rebased = LabOperation(id: UUID(), recordID: operation.recordID, base: remote, local: plan.merged)
            changed.pending.append(rebased)
            try save(changed)
            return rebased
        }
        changed.reviews.append(LabReview(operation: operation, remote: remote, plan: plan))
        try save(changed)
        return nil
    }

    @discardableResult
    public func resolve(reviewID: UUID, choices: [LabField: LabChoice]) throws -> LabOperation {
        guard let review = snapshot.reviews.first(where: { $0.id == reviewID }) else {
            throw LabError.staleReview
        }
        let value = try LabPolicy.resolve(review, choices: choices)
        let operation = LabOperation(id: UUID(), recordID: review.operation.recordID, base: review.remote, local: value)
        var changed = snapshot
        changed.reviews.removeAll { $0.id == reviewID }
        changed.pending.append(operation)
        try save(changed)
        return operation
    }

    private func save(_ value: LabSnapshot) throws {
        try persistLab(value, at: file)
        snapshot = value
    }
}

// MARK: - Transport and synchronization

public enum LabSendResult: Sendable {
    case accepted(LabVersion), conflict(LabVersion), retryable
}

public protocol LabTransport: Sendable {
    func send(_ operation: LabOperation) async throws -> LabSendResult
}

/// A file-backed mock, not an HTTP server. A second device is simulated by
/// externalEdit; accepted receipts survive restart and bind ID to payload.
public actor ConflictLabServer: LabTransport {
    private struct Receipt: Codable {
        let operation: LabOperation
        let version: LabVersion
    }
    private struct State: Codable {
        var records: [LabRecord]
        var receipts: [Receipt] = []
    }
    private let file: URL
    private var state: State

    public init(file: URL, records: [LabRecord] = LabFixtures.records) throws {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
        } else { state = State(records: records) }
    }

    public func record(id: UUID) throws -> LabRecord {
        guard let record = state.records.first(where: { $0.id == id }) else { throw LabError.missingRecord }
        return record
    }

    public func externalEdit(recordID: UUID, value: LabValue) throws {
        guard let index = state.records.firstIndex(where: { $0.id == recordID }) else { throw LabError.missingRecord }
        var changed = state
        let number = changed.records[index].confirmed.number + 1
        changed.records[index].confirmed = LabVersion(number: number, value: value)
        try commit(changed)
    }

    public func send(_ operation: LabOperation) async throws -> LabSendResult {
        if let receipt = state.receipts.first(where: { $0.operation.id == operation.id }) {
            guard receipt.operation == operation else { throw LabError.reusedOperationID }
            return .accepted(receipt.version)
        }
        guard let index = state.records.firstIndex(where: { $0.id == operation.recordID }) else {
            throw LabError.missingRecord
        }
        let current = state.records[index].confirmed
        guard current == operation.base else { return .conflict(current) }
        let next = LabVersion(number: current.number + 1, value: operation.local)
        var changed = state
        changed.records[index].confirmed = next
        changed.receipts.append(Receipt(operation: operation, version: next))
        try commit(changed)
        return .accepted(next)
    }

    private func commit(_ value: State) throws {
        try persistLab(value, at: file)
        state = value
    }
}

public actor ConflictLabSync {
    private let store: ConflictLabStore
    private let transport: any LabTransport
    private var running = false

    public init(store: ConflictLabStore, transport: any LabTransport) {
        self.store = store
        self.transport = transport
    }

    public func drain() async throws {
        guard !running else { return }
        running = true
        defer { running = false }

        let initial = await store.current().pending
        for operation in initial {
            var current = operation
            // At most one automatic retry per record per drain. Under active
            // contention a rebased operation stays pending for another pass.
            for _ in 0..<2 {
                switch try await transport.send(current) {
                case .accepted(let remote):
                    try await store.acknowledge(current, remote: remote)
                case .retryable:
                    break
                case .conflict(let remote):
                    if let replacement = try await store.conflict(current, remote: remote) {
                        current = replacement
                        continue
                    }
                }
                break
            }
        }
    }
}
