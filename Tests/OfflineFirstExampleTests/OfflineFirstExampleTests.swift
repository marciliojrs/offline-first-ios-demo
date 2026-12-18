import Foundation
import Testing
@testable import OfflineFirstExample

struct StubTransport: WorkOrderTransport {
    let result: SendResult
    func send(_ write: PendingWrite) async -> SendResult { result }
}

actor VersionedTransport: WorkOrderTransport {
    private var version: Int?
    func send(_ write: PendingWrite) async -> SendResult {
        guard write.baseVersion == version else { return .conflict }
        let next = (version ?? 0) + 1
        version = next
        return .accepted(serverVersion: next)
    }
}

@Test func localWriteSurvivesReloadAndAcknowledgement() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "store.json")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = try OfflineStore(file: file)
    let id = try await store.create(note: "Replace filter")
    let reopened = try OfflineStore(file: file)
    #expect(await reopened.current().orders.first?.id == id)
    #expect(await reopened.current().outbox.count == 1)
    let engine = SyncEngine(store: reopened, transport: StubTransport(result: .accepted(serverVersion: 1)))
    try await engine.drain()
    #expect(await reopened.current().outbox.isEmpty)
    #expect(await reopened.current().orders.first?.state == .synced)
}

@Test func conflictRetainsUserWork() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "store.json")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = try OfflineStore(file: file)
    _ = try await store.create(note: "Inspect pump")
    try await SyncEngine(store: store, transport: StubTransport(result: .conflict)).drain()
    #expect(await store.current().outbox.count == 1)
    #expect(await store.current().orders.first?.state == .needsAttention)
}

@Test func manualRetryBypassesBackoffAndPreservesOperationID() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "store.json")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = try OfflineStore(file: file)
    let now = Date()
    _ = try await store.create(note: "Check valve", now: now)
    let originalID = await store.current().outbox[0].id
    try await SyncEngine(store: store, transport: StubTransport(result: .retryable)).drain(now: now)
    #expect(await store.nextReady(now: now) == nil)
    try await store.makePendingWritesReady(now: now)
    #expect(await store.nextReady(now: now)?.id == originalID)
    try await SyncEngine(store: store, transport: StubTransport(result: .accepted(serverVersion: 1))).drain(now: now)
    #expect(await store.current().orders.first?.state == .synced)
}

@Test func manualRetryReplaysSeveralEditsInOrder() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "store.json")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = try OfflineStore(file: file)
    let now = Date()
    let id = try await store.create(note: "Test", now: now)
    try await store.edit(id: id, note: "Test · updated", now: now)
    try await store.edit(id: id, note: "Test · updated · updated", now: now)
    try await SyncEngine(store: store, transport: StubTransport(result: .retryable)).drain(now: now)
    try await store.makePendingWritesReady(now: now)
    try await SyncEngine(store: store, transport: VersionedTransport()).drain(now: now)
    let result = await store.current()
    #expect(result.outbox.isEmpty)
    #expect(result.orders.first?.state == .synced)
    #expect(result.orders.first?.serverVersion == 3)
}
