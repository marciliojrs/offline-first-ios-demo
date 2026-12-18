import Foundation

public enum SendResult: Sendable {
    case accepted(serverVersion: Int)
    case retryable
    case conflict
}

public protocol WorkOrderTransport: Sendable {
    func send(_ write: PendingWrite) async -> SendResult
}

/// Call drain on launch, foreground, a user retry, or an available network path.
/// One runner at a time is required; this actor serializes calls in this process.
public actor SyncEngine {
    private let store: OfflineStore
    private let transport: any WorkOrderTransport
    private var running = false

    public init(store: OfflineStore, transport: any WorkOrderTransport) {
        self.store = store
        self.transport = transport
    }

    public func drain(now: Date = .now) async throws {
        guard !running else { return }
        running = true
        defer { running = false }
        while let write = await store.nextReady(now: now) {
            let result = await transport.send(write)
            switch result {
            case .accepted(let version): try await store.acknowledge(write, version: version)
            case .retryable: try await store.retry(write, now: now)
            case .conflict: try await store.reject(write)
            }
        }
    }
}
