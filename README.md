# mongo-rpc-swift

Swift client for MongoRPC - a gRPC proxy for MongoDB.

## Installation

Add dependencies to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/mongorpc/mongorpc-swift.git", from: "2.0.0")
],
targets: [
    .target(
        name: "MyTarget",
        dependencies: [
            .product(name: "MongoRPC", package: "mongorpc-swift"),
        ]
    )
]
```

## Quick Start

```swift
import MongoRPC

// Connect
let client = MongoRPC(host: "localhost", port: 50051)
let users = client.database("mydb").collection("users")

// Insert
let id = try await users.insertOne(["name": "Alice", "age": 30])

// Find by ID
if let doc = try await users.findById(id!) {
    print(doc)
}

// Find with filter
let results = try await users.find(["age": ["$gte": 21]])

// Update
try await users.updateById(id!, update: ["$set": ["verified": true]])

// Delete
try await users.deleteById(id!)
```

## Connecting securely

The client uses TLS for every host except loopback addresses (`localhost`, `127.0.0.1`, `::1`), so API keys and tokens are never sent in plaintext over the network. A local dev server needs no setup.

```swift
// Remote server: TLS with the system trust store (the default).
let client = MongoRPC(host: "api.example.com", port: 443, token: jwt)

// Server with a private or self-signed CA.
let client = MongoRPC(
    host: "mongorpc.internal", port: 50051, token: jwt,
    security: .tls(try TLSOptions(caFile: "/etc/mongorpc/ca.pem"))
)

// Plaintext to a non-loopback host, e.g. a dev server on your LAN or a
// sidecar behind a TLS-terminating proxy. Credentials travel unencrypted.
let client = MongoRPC(host: "192.168.1.20", port: 50051, security: .insecure)
```

`TLSOptions(caPEM:)` takes the certificate as a string, and `serverHostnameOverride:` checks the certificate against a different name than the one you dial. `AdminClientConfig` takes the same `security:` argument.

## Real-time changes

`watch()` streams changes and survives disconnects: it keeps the latest resume token, reconnects with backoff, and yields `["operationType": "resync"]` when the server can no longer resume, so you know to re-read. Pass `onResumeToken` to save the token and continue after a restart. Leaving the loop, or cancelling its task, closes the stream.

```swift
var options = WatchOptions(resumeAfter: savedToken)
options.onResumeToken = { token in save(token) }

for try await change in users.watch(options: options) {
    switch change.value["operationType"] as? String {
    case "resync": await reloadEverything()
    case "delete": remove(change.value["documentKey"])
    default: upsert(change.value["fullDocument"])
    }
}

// Or keep one document or one query up to date:
for try await snapshot in users.onSnapshot(id!) { print(snapshot.data ?? [:]) }
for try await result in users.onQuerySnapshot(["verified": true]) { print(result.count) }
```

Heartbeat tokens need MongoRPC server v2.0; older servers still work, resuming from the last event.
