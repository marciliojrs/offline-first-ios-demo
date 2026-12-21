# Offline-first work orders: runnable iOS demo

This repository accompanies **[Offline-First Is a Data Problem, Not a Cache Problem](https://dev.to/marciliojrs/offline-first-is-a-data-problem-not-a-cache-problem-4m7f)**. The article explains the design decisions; this project lets you run a small SwiftUI example of local writes, a durable outbox, ordered retries, and conflict handling.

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

The Xcode app compiles the same core sources exposed by the `OfflineFirstExample` Swift package. Its core API can also be adapted to an existing app:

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

Run `swift test` with Swift 6. The tests cover persistence across store reload, acknowledgement, conflict retention, manual retry after backoff, and ordered replay of multiple edits.


## Part 2 — Conflict Resolution Is a Business Problem, Not a Sync Problem

This extension keeps Part 1 intact and adds a second tab, **Conflict Lab**, backed by its own persisted client and simulated server. No service credentials or real customer data are needed.

Open the same Xcode project, run on an iOS 16+ simulator and select Part 2. Device A starts offline; Device B simulates independent edits to the server. To reset the scenarios, delete the simulator app and reinstall it.

### Try these scenarios

Start from a clean install for each independent scenario.

| Scenario | Steps in Conflict Lab | Expected |
|---|---|---|
| Auto merge | Pump A: edit note, save locally; toggle priority remotely; return, switch Online, Sync | Both changes retained, server v3 |
| Review later | Pump A: change note and save; change note remotely; return and sync | Needs review, both versions preserved |
| Continue working | With Pump A in review, edit Filter B and sync | Filter B syncs independently |
| Safety dependency | Pump A: request sign-off and save; toggle priority remotely; sync | Explicit safety review; release unavailable until resolution is acknowledged |
| Review becomes stale | Resolve a diverging note, then change remote note again before sync | A new review, not an unconditional overwrite |
| Restart | Kill/relaunch after a local save or after conflict detection | Pending intent or review remains stored |

### Part 2 code

- `Sources/OfflineFirstExample/ConflictLab.swift`: base/local/remote model, field policy, durable review queue, atomic snapshot transitions, versioned mock transport and bounded reconciliation.
- `App/ConflictLabView.swift`: simulated Device A and Device B, per-field decisions, queue and dependent-release hint.
- `Tests/OfflineFirstExampleTests/ConflictLabTests.swift`: eight deterministic XCTest cases.

The lab assumes one writer per JSON snapshot and one unresolved operation per record. Real transport needs authentication, a typed conflict contract, server-side domain validation, permission checks, idempotency retention, and live authoritative approval. The release indicator is a UI hint, not authorization. Deletes, rejected permissions, multi-field invariants and concurrent same-record local drafts need additional production policy. The lab is user-triggered, not a background scheduler.

### Verification

On December 21, 2026, `swift test` passed all 12 tests (eight XCTest cases and four Swift Testing cases) with Swift 6.2.1 on Linux. The SwiftUI application still requires an Xcode simulator build and manual UI verification on macOS.
