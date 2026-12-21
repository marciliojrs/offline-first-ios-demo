import Foundation
import XCTest
@testable import OfflineFirstExample

@MainActor
final class ConflictLabTests: XCTestCase {
    private func paths() throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return (directory.appending(path: "local.json"), directory.appending(path: "server.json"))
    }

    func testIndependentFieldsMerge() {
        let base = LabValue(note: "Original")
        let local = LabValue(note: "Local")
        let remote = LabValue(note: "Original", priority: .high)
        let plan = LabPolicy.plan(base: base, local: local, remote: remote)
        XCTAssertEqual(plan.disposition, .automatic)
        XCTAssertEqual(plan.merged, LabValue(note: "Local", priority: .high))
    }

    func testSameFieldDivergesButIdenticalEditsDoNotConflict() {
        let base = LabValue(note: "Original")
        let local = LabValue(note: "Local")
        let remote = LabValue(note: "Remote")
        XCTAssertEqual(LabPolicy.plan(base: base, local: local, remote: remote).fields, [.note])
        XCTAssertEqual(LabPolicy.plan(base: base, local: local, remote: local).disposition, .automatic)
    }

    func testAutomaticRebaseIsAcknowledged() async throws {
        let (localFile, serverFile) = try paths()
        let store = try ConflictLabStore(file: localFile)
        let server = try ConflictLabServer(file: serverFile)
        let sync = ConflictLabSync(store: store, transport: server)
        let record = LabFixtures.records[0]
        _ = try await store.submit(recordID: record.id, value: LabValue(note: "Local"))
        try await server.externalEdit(recordID: record.id, value: LabValue(note: record.confirmed.value.note, priority: .high))
        try await sync.drain()
        let state = await store.current()
        XCTAssertTrue(state.pending.isEmpty)
        XCTAssertTrue(state.reviews.isEmpty)
        XCTAssertEqual(state.records[0].confirmed.number, 3)
        XCTAssertEqual(state.records[0].confirmed.value, LabValue(note: "Local", priority: .high))
    }

    func testConflictPersistsAcrossRestartAndOtherJobSyncs() async throws {
        let (localFile, serverFile) = try paths()
        let store = try ConflictLabStore(file: localFile)
        let server = try ConflictLabServer(file: serverFile)
        let first = LabFixtures.records[0], second = LabFixtures.records[1]
        let intent = try await store.submit(recordID: first.id, value: LabValue(note: "Oil leak"))
        try await server.externalEdit(recordID: first.id, value: LabValue(note: "Filter replaced"))
        _ = try await store.submit(recordID: second.id, value: LabValue(note: "Second job done"))
        try await ConflictLabSync(store: store, transport: server).drain()
        let reopened = try ConflictLabStore(file: localFile)
        let state = await reopened.current()
        XCTAssertEqual(state.reviews.first?.operation, intent)
        XCTAssertEqual(state.displayedValue(for: state.records[0]).note, "Oil leak")
        XCTAssertEqual(state.records[1].confirmed.value.note, "Second job done")
        XCTAssertTrue(state.pending.isEmpty)
    }

    func testManualResolutionUsesNewIDAndVersionAndCanConflictAgain() async throws {
        let (localFile, serverFile) = try paths()
        let store = try ConflictLabStore(file: localFile)
        let server = try ConflictLabServer(file: serverFile)
        let sync = ConflictLabSync(store: store, transport: server)
        let id = LabFixtures.records[0].id
        let initial = try await store.submit(recordID: id, value: LabValue(note: "Local"))
        try await server.externalEdit(recordID: id, value: LabValue(note: "Remote"))
        try await sync.drain()
        let rebased = try await store.resolve(reviewID: initial.id, choices: [.note: .local])
        XCTAssertNotEqual(rebased.id, initial.id)
        XCTAssertEqual(rebased.base.number, 2)
        try await server.externalEdit(recordID: id, value: LabValue(note: "New remote"))
        try await sync.drain()
        let state = await store.current()
        XCTAssertEqual(state.reviews.first?.operation.id, rebased.id)
        XCTAssertEqual(state.reviews.first?.remote.number, 3)
    }

    func testSafetyReviewBlocksOnlyDependentReleaseUntilAcknowledged() async throws {
        let (localFile, serverFile) = try paths()
        let store = try ConflictLabStore(file: localFile)
        let server = try ConflictLabServer(file: serverFile)
        let sync = ConflictLabSync(store: store, transport: server)
        let record = LabFixtures.records[0]
        let initial = try await store.submit(recordID: record.id, value: LabValue(note: "Local", signedOff: true))
        try await server.externalEdit(recordID: record.id, value: LabValue(note: record.confirmed.value.note, priority: .high))
        try await sync.drain()
        var state = await store.current()
        XCTAssertEqual(state.reviews.first?.plan.disposition, .blocksRelease)
        XCTAssertFalse(state.releaseReady(for: record.id))
        _ = try await store.resolve(reviewID: initial.id, choices: [.signedOff: .local])
        state = await store.current()
        XCTAssertFalse(state.releaseReady(for: record.id))
        try await sync.drain()
        state = await store.current()
        XCTAssertTrue(state.releaseReady(for: record.id))
    }

    func testLostAcknowledgmentReusesIDAfterServerRestart() async throws {
        let (localFile, serverFile) = try paths()
        let store = try ConflictLabStore(file: localFile)
        let server = try ConflictLabServer(file: serverFile)
        let operation = try await store.submit(recordID: LabFixtures.records[0].id, value: LabValue(note: "Local"))
        _ = try await server.send(operation) // Simulate response lost before local acknowledgment.
        let reopened = try ConflictLabServer(file: serverFile)
        let reopenedStore = try ConflictLabStore(file: localFile)
        try await ConflictLabSync(store: reopenedStore, transport: reopened).drain()
        let state = await reopenedStore.current()
        XCTAssertEqual(state.records[0].confirmed.number, 2)
        XCTAssertTrue(state.pending.isEmpty)
    }

    func testIncompleteReviewDoesNotDiscardIntent() async throws {
        let (localFile, serverFile) = try paths()
        let store = try ConflictLabStore(file: localFile)
        let server = try ConflictLabServer(file: serverFile)
        let id = LabFixtures.records[0].id
        let intent = try await store.submit(recordID: id, value: LabValue(note: "Local"))
        try await server.externalEdit(recordID: id, value: LabValue(note: "Remote"))
        try await ConflictLabSync(store: store, transport: server).drain()
        do {
            _ = try await store.resolve(reviewID: intent.id, choices: [:])
            XCTFail("Expected explicit decision")
        } catch LabError.incompleteReview {}
        let state = await store.current()
        XCTAssertEqual(state.reviews.first?.operation.id, intent.id)
    }
}
