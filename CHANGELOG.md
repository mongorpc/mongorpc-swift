# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### Changed
- `Date` values are sent as BSON dates instead of ISO strings, matching the other SDKs. **Needs server 2.0.1 or later**; server 2.0.0 rejects dates.
- `Data` is sent as binary and `UUID` as a BSON UUID.
  - Upgrading: fields written by 2.0.0 hold ISO strings, and a `Date` filter does not match them. Convert them once, for example in `mongosh`: `db.notes.updateMany({ createdAt: { $type: 'string' } }, [{ $set: { createdAt: { $toDate: '$createdAt' } } }])`.
- `onQuerySnapshot` compares dates and binary data by value, not by their descriptions.

### Fixed
- Reading dates, 32-bit integers, binary data, Decimal128 (as `String`), UUIDs (as `UUID`), regexes (pattern) and geo points (GeoJSON) returned `nil`.

## [2.0.0] - 2026-12-19

### Added
- **Idempotent writes.** `insertOne`, `insertMany`, `updateById`, `updateOne`, `updateMany`, `deleteById`, `deleteOne` and `deleteMany` take an optional `idempotencyKey:`; a v2.0 server applies a write with a given key once and returns the first result to retries.
- **Resumable `watch()`**: reconnects with jittered backoff after network failures and continues from the last resume token (including server heartbeats), so no change is missed. Yields `["operationType": "resync"]` once a fresh stream is open when the server can no longer resume. New `WatchOptions` (`resumeAfter`, `startAfter`, `reconnect`, `initialDelay`, `maxDelay`, `maxAttempts`, `onResumeToken`); events carry `resumeToken` (`Data`) and `clusterTime` (`Date`).
- `onSnapshot` and `onQuerySnapshot` survive disconnects, re-read after a resync, and accept `options:`. They also re-read once the stream opens, so a write made during startup is not missed (the first state can be emitted twice). `onQuerySnapshot` reads every page when it re-reads.
- A reconnect with no resume token also yields `resync`, since the new stream starts at the current time.

### Changed
- `watch()` returns a `ChangeStream` (an `AsyncSequence` of `SendableDocument`) instead of `AsyncThrowingStream`. `for try await` code is unchanged.
- `onSnapshot` watches the whole collection and filters by id on the client, compared case-insensitively. Before, its `$oid` filter never matched, so it emitted no updates.
- `onSnapshot` throws errors other than `NOT_FOUND` from the initial read (such as `PERMISSION_DENIED`) instead of reporting a missing document.

### Security
- Updated dependencies to clear Dependabot alerts: `swift-crypto` 4.2.0 to 5.4.0, `swift-nio-http2` 1.44.0 to 1.47.0 and `swift-nio-extras` 1.31.2 to 1.35.5.

## [1.0.0] - 2026-01-05

### Added
- **Admin SDK**: Added `AdminClient` struct for privileged operations.
- **Async/Await**: Full Swift 5.5 concurrency support.
- **Combine**: Publishers for `watch` and snapshot operations.

### Changed
- **Dependencies**: Updated `grpc-swift` and `protobuf` dependencies.
- **API**: Standardized `MongoRPC` client initialization.

### Fixed
- **Real-time Sync**: Resolved issues with stream connectivity and decoding.
