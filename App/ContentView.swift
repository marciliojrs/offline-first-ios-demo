import SwiftUI

struct ContentView: View {
    @ObservedObject var model: DemoModel

    var body: some View {
        NavigationStack {
            Form {
                Section("New work order") {
                    TextField("Inspection note", text: $model.note)
                    Button("Save locally") { model.add() }
                        .disabled(model.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Section("Simulated network") {
                    Picker("Response", selection: $model.connection) {
                        ForEach(DemoConnection.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .pickerStyle(.segmented)
                    Button("Sync eligible writes") { model.sync() }
                    Text(model.message).font(.footnote).foregroundStyle(.secondary)
                    Text("Outbox: \(model.pendingCount) operation(s)")
                        .font(.footnote.monospacedDigit())
                }

                Section("Local work orders") {
                    if model.orders.isEmpty {
                        Text("Add a note while offline. Relaunch to see it survive.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.orders) { order in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(order.note)
                            Text(order.state.rawValue)
                                .font(.caption).foregroundStyle(color(for: order.state))
                            Button("Edit locally") { model.edit(order) }
                                .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("Offline Work")
        }
    }

    private func color(for state: SyncState) -> Color {
        switch state {
        case .pending: .orange
        case .synced: .green
        case .needsAttention: .red
        }
    }
}
