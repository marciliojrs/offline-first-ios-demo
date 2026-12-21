import Foundation
import Combine

enum DemoConnection: String, CaseIterable, Identifiable {
    case offline = "Offline", online = "Online", conflict = "Conflict"
    var id: String { rawValue }
}

actor DemoTransport: WorkOrderTransport {
    private struct ServerSnapshot: Codable {
        var versions: [UUID: Int] = [:]
        var responses: [UUID: Int] = [:]
    }

    private static let storageKey = "offline-first-demo-server"
    private var connection: DemoConnection = .offline
    private var server: ServerSnapshot

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode(ServerSnapshot.self, from: data) {
            server = saved
        } else {
            server = ServerSnapshot()
        }
    }

    func setConnection(_ value: DemoConnection) { connection = value }

    func send(_ write: PendingWrite) async -> SendResult {
        switch connection {
        case .offline: return .retryable
        case .conflict: return .conflict
        case .online:
            if let version = server.responses[write.id] { return .accepted(serverVersion: version) }
            let current = server.versions[write.workOrderID]
            guard current == write.baseVersion else { return .conflict }
            let next = (current ?? 0) + 1
            server.versions[write.workOrderID] = next
            server.responses[write.id] = next
            if let data = try? JSONEncoder().encode(server) {
                UserDefaults.standard.set(data, forKey: Self.storageKey)
            }
            return .accepted(serverVersion: next)
        }
    }
}

@MainActor
final class DemoModel: ObservableObject {
    @Published var note = ""
    @Published var connection: DemoConnection = .offline
    @Published private(set) var orders: [WorkOrder] = []
    @Published private(set) var pendingCount = 0
    @Published private(set) var message = "Saved edits remain on this device."

    private let store: OfflineStore?
    private let transport = DemoTransport()
    private let engine: SyncEngine?

    init() {
        do {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory,
                                                        in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
            let store = try OfflineStore(file: directory.appending(path: "demo-work-orders.json"))
            self.store = store
            self.engine = SyncEngine(store: store, transport: transport)
            Task { await refresh() }
        } catch {
            self.store = nil
            self.engine = nil
            message = "Could not open local storage: \(error.localizedDescription)"
        }
    }

    func add() {
        guard let store, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text = note
        note = ""
        Task {
            do {
                _ = try await store.create(note: text)
                message = "Saved on this device"
                await refresh()
            } catch { message = "Local save failed: \(error.localizedDescription)" }
        }
    }

    func edit(_ order: WorkOrder) {
        guard let store else { return }
        Task {
            do {
                try await store.edit(id: order.id, note: order.note + " · updated")
                message = "Edit saved on this device"
                await refresh()
            } catch { message = "Local save failed: \(error.localizedDescription)" }
        }
    }

    func sync() {
        guard let engine, let store else { return }
        Task {
            let selectedConnection = connection
            await transport.setConnection(selectedConnection)
            do {
                if selectedConnection != .offline {
                    try await store.makePendingWritesReady()
                }
                try await engine.drain()
                await refresh()
                message = selectedConnection == .offline ? "Retry scheduled; work is safe locally" :
                    selectedConnection == .conflict ? "Conflict: local work needs attention" :
                    orders.contains(where: { $0.state == .pending }) ? "Some writes are still pending" :
                    "All eligible writes synced"
            } catch { message = "Sync failed: \(error.localizedDescription)" }
        }
    }

    func refresh() async {
        guard let store else { return }
        let snapshot = await store.current()
        orders = snapshot.orders.reversed()
        pendingCount = snapshot.outbox.count
    }
}
