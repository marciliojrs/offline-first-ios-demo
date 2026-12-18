# Offline-first work orders: runnable iOS demo

This repository accompanies **[Offline-First Is a Data Problem, Not a Cache Problem](https://dev.to/marciliojrs/offline-first-is-a-data-problem-not-a-cache-problem-5384-temp-slug-4732527)**, an unpublished DEV draft. The article explains the design decisions; this project lets you run a small SwiftUI example of local writes, a durable outbox, ordered retries, and conflict handling.

## Run it

Requirements: Xcode 16 or later and an iOS 16+ simulator. No backend, API key, or network connection is required.

1. Open `OfflineFirstDemo.xcodeproj` in Xcode.
2. Select the `OfflineFirstDemo` scheme and an iOS simulator.
3. Press **Run**.
4. Choose **Offline**, add a work order, then stop and relaunch the app. The local record and queued write should remain.
5. Choose **Online** and tap **Sync eligible writes**. The mock server acknowledges writes and the record changes to `synced`. A manual tap bypasses retry backoff.
6. Add another work order, choose **Conflict**, and sync. The app keeps the local edit and marks it `needsAttention`.

The connection selector drives an in-app mock transport. Its simulated server state and idempotency responses persist in `UserDefaults`; it does not send HTTP requests. The local work-order store and outbox use an atomically replaced JSON snapshot for clarity.

## What the sample demonstrates

- The UI reads from a local projection and remains usable offline.
- A local write and its outbox operation are persisted together.
- Client-generated record and operation IDs remain stable across retries.
- Writes for one record replay in order, with a version carried forward after acknowledgement.
- Retryable errors use capped exponential backoff with jitter; a deliberate manual retry can run immediately.
- A conflict preserves the user's edit and moves the record to `needsAttention`.

## Library usage

The app uses the `OfflineFirstExample` Swift package target. Its core API can also be adapted to an existing app:

```swift
let store = try OfflineStore(
    file: applicationSupportURL.appending(path: "work-orders.json")
)
let id = try await store.create(note: "Replace filter")

// Render the local record immediately, even without a network connection.
let orders = await store.current().orders

let engine = SyncEngine(store: store, transport: yourTransport)
try await engine.drain()
```

Implement `WorkOrderTransport` for your API. Send `write.id` as an idempotency key, `write.workOrderID` as the client-generated resource ID, and `write.baseVersion` as the edit precondition. The server must persist idempotency results and reject reuse of a key with a different request. Map version mismatches to `.conflict`, transient transport errors and retryable HTTP responses to `.retryable`, and accepted writes to `.accepted(serverVersion:)`.

## Scope and production considerations

This is a learning sample, not a production sync framework. The mock transport is not a real server, and the JSON snapshot is not a replacement for a transactional database in a multi-process app. A production implementation also needs schema migrations, authentication and account-scoped storage, remote change pulls and merge rules, deletion tombstones, permanent validation handling, attachment uploads, and a scheduler that resumes eligible work. Background execution is system-controlled. A client idempotency key only prevents duplicate effects when the server implements the matching contract.

## Tests

Run `swift test` with an Xcode toolchain selected. The tests cover persistence across store reload, acknowledgement, conflict retention, manual retry after backoff, and ordered replay of multiple edits.
