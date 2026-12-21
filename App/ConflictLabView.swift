import SwiftUI
import Combine

@MainActor
final class ConflictLabModel: ObservableObject {
    @Published private(set) var snapshot = LabSnapshot(records: [])
    @Published private(set) var message = "Loading…"
    @Published private(set) var busy = true
    @Published private(set) var online = false
    private var store: ConflictLabStore?
    private var server: ConflictLabServer?
    private var engine: ConflictLabSync?

    init() {
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory,
                                                   in: .userDomainMask, appropriateFor: nil, create: true)
                .appending(path: "conflict-lab-v2")
            let store = try ConflictLabStore(file: root.appending(path: "local.json"))
            let server = try ConflictLabServer(file: root.appending(path: "server.json"))
            self.store = store
            self.server = server
            self.engine = ConflictLabSync(store: store, transport: server)
            Task {
                snapshot = await store.current()
                message = "Device A is offline. Device B can still edit the server."
                busy = false
            }
        } catch {
            message = "Unable to open storage: \(error)"
        }
    }

    func setOnline(_ value: Bool) {
        guard !busy else { return }
        online = value
        message = value ? "Connected. Tap Sync to reconcile." : "Offline. Local edits remain available."
    }

    func save(id: UUID, value: LabValue) {
        perform { store, _, _ in
            _ = try await store.submit(recordID: id, value: value)
            return "Saved on this device. Not yet confirmed by the server."
        }
    }

    func simulate(id: UUID, field: LabField) {
        perform { _, server, _ in
            var value = try await server.record(id: id).confirmed.value
            switch field {
            case .note: value.note += " · Device B"
            case .priority: value.priority = value.priority == .normal ? .high : .normal
            case .signedOff: value.signedOff.toggle()
            }
            try await server.externalEdit(recordID: id, value: value)
            return "Device B changed \(field.rawValue) on the server."
        }
    }

    func sync() {
        guard online else { message = "Offline. Changes are retained."; return }
        perform { store, _, engine in
            try await engine.drain()
            let state = await store.current()
            return "Pending: \(state.pending.count) · Needs review: \(state.reviews.count)"
        }
    }

    func resolve(id: UUID, choices: [LabField: LabChoice]) {
        perform { store, _, _ in
            _ = try await store.resolve(reviewID: id, choices: choices)
            return "Resolution saved locally. Sync to submit against the reviewed version."
        }
    }

    private func perform(_ work: @escaping @MainActor (ConflictLabStore, ConflictLabServer, ConflictLabSync) async throws -> String) {
        guard !busy, let store, let server, let engine else { return }
        busy = true
        Task {
            defer { busy = false }
            do { message = try await work(store, server, engine) }
            catch { message = "Operation failed: \(error)" }
            snapshot = await store.current()
        }
    }
}

struct ConflictLabView: View {
    @StateObject private var model = ConflictLabModel()

    var body: some View {
        NavigationStack {
            List {
                Section("Device A") {
                    Toggle("Online", isOn: Binding(get: { model.online }, set: { model.setOnline($0) }))
                    Button("Sync pending operations") { model.sync() }
                        .disabled(!model.online || model.busy)
                    Text(model.message).font(.footnote).foregroundStyle(.secondary)
                }
                Section("Work orders") {
                    ForEach(model.snapshot.records) { record in
                        NavigationLink {
                            LabRecordEditor(model: model, recordID: record.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(record.name).font(.headline)
                                Text(model.snapshot.displayedValue(for: record).note)
                                if let review = model.snapshot.review(for: record.id) {
                                    Label(review.plan.disposition == .blocksRelease ? "Release blocked · Needs review" : "Needs review", systemImage: "exclamationmark.circle")
                                        .foregroundStyle(.orange)
                                } else if model.snapshot.operation(for: record.id) != nil {
                                    Label("Saved locally · Pending", systemImage: "clock")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Label("Server version \(record.confirmed.number)", systemImage: "checkmark.circle")
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }
                }
                Section("Review queue (\(model.snapshot.reviews.count))") {
                    if model.snapshot.reviews.isEmpty { Text("No unresolved conflicts").foregroundStyle(.secondary) }
                    ForEach(model.snapshot.reviews) { review in
                        NavigationLink {
                            LabReviewView(model: model, review: review)
                        } label: {
                            Text(model.snapshot.records.first { $0.id == review.operation.recordID }?.name ?? "Work order")
                        }
                    }
                }
            }
            .navigationTitle("Conflict Lab")
            .disabled(model.busy)
        }
    }
}

private struct LabRecordEditor: View {
    @ObservedObject var model: ConflictLabModel
    let recordID: UUID
    @State private var draft = LabValue(note: "")

    var body: some View {
        Form {
            if let record = model.snapshot.records.first(where: { $0.id == recordID }) {
                Section("Device A · Local edit") {
                    TextField("Note", text: $draft.note)
                    Picker("Priority", selection: $draft.priority) {
                        ForEach(LabPriority.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Request safety sign-off", isOn: $draft.signedOff)
                    Button("Save locally") { model.save(id: recordID, value: draft) }
                        .disabled(model.snapshot.operation(for: recordID) != nil || model.snapshot.review(for: recordID) != nil)
                }
                Section("Device B · Simulate remote edit") {
                    Button("Change note remotely") { model.simulate(id: recordID, field: .note) }
                    Button("Toggle priority remotely") { model.simulate(id: recordID, field: .priority) }
                    Button("Toggle sign-off remotely") { model.simulate(id: recordID, field: .signedOff) }
                }
                Section("Dependent action (simulation)") {
                    Label(model.snapshot.releaseReady(for: recordID) ? "Ready for server validation" : "Release unavailable",
                          systemImage: model.snapshot.releaseReady(for: recordID) ? "checkmark.shield" : "lock.shield")
                    Text("A real release requires live authorization and validation on the server.").font(.caption)
                }
                Section("Status") {
                    Text(model.message).font(.footnote)
                    Text("Last known server version: \(record.confirmed.number)")
                }
            }
        }
        .navigationTitle("Work order")
        .disabled(model.busy)
        .onAppear {
            if let record = model.snapshot.records.first(where: { $0.id == recordID }) {
                draft = model.snapshot.displayedValue(for: record)
            }
        }
        .onChange(of: model.snapshot.records) { _ in
            if let record = model.snapshot.records.first(where: { $0.id == recordID }) {
                draft = model.snapshot.displayedValue(for: record)
            }
        }
    }
}

private struct LabReviewView: View {
    @ObservedObject var model: ConflictLabModel
    let review: LabReview
    @State private var choices: [LabField: LabChoice] = [:]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            if model.snapshot.reviews.contains(where: { $0.id == review.id }) {
                Section("Version comparison") {
                    Text("Base v\(review.operation.base.number) → server v\(review.remote.number)")
                    Text(review.plan.disposition == .blocksRelease ? "A dependent release is blocked." : "Other work can continue.")
                }
                ForEach(review.plan.fields, id: \.self) { field in
                    Section(field.rawValue) {
                        Text("Original: \(label(field, review.operation.base.value))")
                        Text("Your edit: \(label(field, review.operation.local))")
                        Text("Server: \(label(field, review.remote.value))")
                        Button { choices[field] = .local } label: {
                            Label("Keep my value", systemImage: choices[field] == .local ? "checkmark.circle.fill" : "circle")
                        }
                        Button { choices[field] = .remote } label: {
                            Label("Keep server value", systemImage: choices[field] == .remote ? "checkmark.circle.fill" : "circle")
                        }
                    }
                }
                Button("Save resolution locally") { model.resolve(id: review.id, choices: choices) }
                    .disabled(choices.count != review.plan.fields.count || model.busy)
                Text("Sync will validate the new operation; another remote edit may cause another conflict.").font(.footnote)
            } else {
                Text(model.message)
                Button("Back to queue") { dismiss() }
            }
        }
        .navigationTitle("Review conflict")
    }

    private func label(_ field: LabField, _ value: LabValue) -> String {
        switch field {
        case .note: value.note
        case .priority: value.priority.rawValue
        case .signedOff: value.signedOff ? "Signed off" : "Not signed off"
        }
    }
}
