import Foundation
import GRPC

public class Collection {
    private let client: MongoRPC
    private let database: String
    private let name: String
    
    init(client: MongoRPC, database: String, name: String) {
        self.client = client
        self.database = database
        self.name = name
    }
    
    // MARK: - Read Operations
    
    public func findById(_ id: String) async throws -> [String: Any]? {
        var req = Mongorpc_V1_GetDocumentRequest()
        req.database = database
        req.collection = name
        req.id = Mongorpc_V1_ObjectId.with { $0.hex = id }
        
        do {
            let response = try await client.client.getDocument(req, callOptions: client.callOptions)
            return response.document.toDict()
        } catch {
            throw error
        }
    }
    
    public func find(_ filter: [String: Any], limit: Int? = nil) async throws -> [[String: Any]] {
        var req = Mongorpc_V1_ListDocumentsRequest()
        req.database = database
        req.collection = name
        req.filter = Mongorpc_V1_Filter.from(filter)
        if let limit = limit {
            req.pageSize = Int32(limit)
        }
        
        let response = try await client.client.listDocuments(req, callOptions: client.callOptions)
        return response.documents.map { $0.toDict() }
    }
    
    public func countDocuments(_ filter: [String: Any]) async throws -> Int {
        var req = Mongorpc_V1_CountDocumentsRequest()
        req.database = database
        req.collection = name
        req.filter = Mongorpc_V1_Filter.from(filter)
        
        let response = try await client.client.countDocuments(req, callOptions: client.callOptions)
        return Int(response.count)
    }
    
    public func findOne(_ filter: [String: Any]) async throws -> [String: Any]? {
        let docs = try await find(filter, limit: 1)
        return docs.first
    }
    
    // MARK: - Write Operations
    //
    // Every write takes an optional `idempotencyKey`. A v2.0 server applies a
    // write with a given key at most once and returns the first result to
    // retries, so `$inc` and `$push` are safe to retry. Use a new random key
    // (such as `UUID().uuidString`) per logical write and resend it on retry.
    
    public func insertOne(_ document: [String: Any], idempotencyKey: String? = nil) async throws -> String? {
        var req = Mongorpc_V1_CreateDocumentRequest()
        req.database = database
        req.collection = name
        req.document = Mongorpc_V1_Document.from(document)
        req.idempotencyKey = idempotencyKey ?? ""
        
        let response = try await client.client.createDocument(req, callOptions: client.callOptions)
        return response.document.id.hex
    }
    
    public func insertMany(_ documents: [[String: Any]], idempotencyKey: String? = nil) async throws -> [String] {
        var req = Mongorpc_V1_InsertManyRequest()
        req.database = database
        req.collection = name
        req.documents = documents.map { Mongorpc_V1_Document.from($0) }
        req.idempotencyKey = idempotencyKey ?? ""
        
        let response = try await client.client.insertMany(req, callOptions: client.callOptions)
        return response.insertedIds.map { $0.hex }
    }
    
    public func updateOne(filter: [String: Any], update: [String: Any], idempotencyKey: String? = nil) async throws {
        // Fallback approach: Find ID then update by ID, assuming MongoRPC behavior.
        // Or if backend supports updateMany with limit.
        if let doc = try await findOne(filter), let id = doc["_id"] as? String {
            try await updateById(id, update: update, idempotencyKey: idempotencyKey)
        }
    }
    
    public func updateById(_ id: String, update: [String: Any], idempotencyKey: String? = nil) async throws {
        var req = Mongorpc_V1_UpdateDocumentRequest()
        req.database = database
        req.collection = name
        req.id = Mongorpc_V1_ObjectId.with { $0.hex = id }
        req.update = Mongorpc_V1_UpdateSpec.from(update)
        req.idempotencyKey = idempotencyKey ?? ""
        
        _ = try await client.client.updateDocument(req, callOptions: client.callOptions)
    }
    
    public func updateMany(filter: [String: Any], update: [String: Any], idempotencyKey: String? = nil) async throws {
        var req = Mongorpc_V1_UpdateManyRequest()
        req.database = database
        req.collection = name
        req.filter = Mongorpc_V1_Filter.from(filter)
        req.update = Mongorpc_V1_UpdateSpec.from(update)
        req.idempotencyKey = idempotencyKey ?? ""
        
        _ = try await client.client.updateMany(req, callOptions: client.callOptions)
    }
    
    public func deleteById(_ id: String, idempotencyKey: String? = nil) async throws {
        var req = Mongorpc_V1_DeleteDocumentRequest()
        req.database = database
        req.collection = name
        req.id = Mongorpc_V1_ObjectId.with { $0.hex = id }
        req.idempotencyKey = idempotencyKey ?? ""
        
        _ = try await client.client.deleteDocument(req, callOptions: client.callOptions)
    }
    
    public func deleteOne(filter: [String: Any], idempotencyKey: String? = nil) async throws {
        if let doc = try await findOne(filter), let id = doc["_id"] as? String {
             try await deleteById(id, idempotencyKey: idempotencyKey)
        }
    }
    
    public func deleteMany(filter: [String: Any], idempotencyKey: String? = nil) async throws {
        var req = Mongorpc_V1_DeleteManyRequest()
        req.database = database
        req.collection = name
        req.filter = Mongorpc_V1_Filter.from(filter)
        req.idempotencyKey = idempotencyKey ?? ""
        
        _ = try await client.client.deleteMany(req, callOptions: client.callOptions)
    }
    
    public func aggregate(_ pipeline: [[String: Any]]) async throws -> [[String: Any]] {
        var req = Mongorpc_V1_AggregateRequest()
        req.pipeline = Mongorpc_V1_AggregationPipeline.with {
            $0.database = database
            $0.collection = name
            $0.stages = pipeline.map { stage in
                Mongorpc_V1_PipelineStage.with { ps in
                    ps.raw = Mongorpc_V1_MapValue.with { mv in
                        mv.fields = stage.mapValues { Mongorpc_V1_Value.from($0) }
                    }
                }
            }
        }
        
        var results: [[String: Any]] = []
        for try await resp in client.client.aggregate(req, callOptions: client.callOptions) {
            if resp.hasDocument {
                results.append(resp.document.toDict())
            }
        }
        return results
    }

    public struct SendableDocument: @unchecked Sendable {
        public let value: [String: Any]
    }

    /// Streams changes to this collection, surviving disconnects.
    ///
    /// The stream keeps the latest resume token, reconnects with backoff after
    /// network failures, and yields `["operationType": "resync"]` when the
    /// server can no longer resume: re-read the data you show when you see it.
    /// Save `options.onResumeToken` tokens to resume after a restart.
    ///
    /// ```swift
    /// for try await change in collection.watch() {
    ///     if change.value["operationType"] as? String == "resync" { reload() }
    /// }
    /// ```
    public func watch(pipeline: [[String: Any]] = [], options: WatchOptions = WatchOptions()) -> ChangeStream {
        let dbName = self.database
        let collName = self.name
        let grpcClient = self.client.client
        let callOptions = self.client.callOptions

        // Convert pipeline synchronously to avoid capturing non-Sendable [[String: Any]]
        let pbPipeline = pipeline.map { stage in
            Mongorpc_V1_PipelineStage.with { ps in
                ps.raw = Mongorpc_V1_MapValue.with { mv in
                    mv.fields = stage.mapValues { Mongorpc_V1_Value.from($0) }
                }
            }
        }

        return ChangeStream(open: { resumeAfter, startAfter in
            var req = Mongorpc_V1_WatchRequest()
            req.database = dbName
            req.collection = collName
            req.pipeline = pbPipeline
            if resumeAfter != nil || startAfter != nil {
                req.options = Mongorpc_V1_ChangeStreamOptions.with { o in
                    if let resumeAfter { o.resumeAfter = resumeAfter }
                    if let startAfter { o.startAfter = startAfter }
                }
            }
            return grpcClient.watchStream(req, callOptions: callOptions)
        }, options: options)
    }

    /// Streams real-time updates for a specific document.
    ///
    /// First emits the current state of the document, then emits updates
    /// whenever the document is modified, replaced, or deleted. Survives
    /// disconnects, and re-reads the document if the server cannot resume.
    /// It re-reads once more when the stream opens, so the first state can
    /// be emitted twice.
    ///
    /// Snapshots re-read current data on every start, so a saved resume
    /// token is not needed here; `options.onResumeToken` fires as changes
    /// are read, which can be before a buffered snapshot is handled.
    ///
    /// - Parameter docId: The 24-character hex ObjectId of the document.
    /// - Returns: An AsyncThrowingStream of DocumentSnapshot values.
    ///
    /// Example:
    /// ```swift
    /// for try await snapshot in collection.onSnapshot("docId") {
    ///     if snapshot.exists {
    ///         print("Document: \(snapshot.data ?? [:])")
    ///     } else {
    ///         print("Document does not exist")
    ///     }
    /// }
    /// ```
    public func onSnapshot(_ docId: String, options: WatchOptions = WatchOptions()) -> AsyncThrowingStream<DocumentSnapshot, Error> {
        let dbName = self.database
        let collName = self.name
        let grpcClient = self.client.client
        let callOptions = self.client.callOptions
        // The server matches ids exactly, and the oid filter is not applied in
        // change streams, so watch the collection and filter here.
        // Re-read once the stream answers, so a write made between the first
        // read and the stream opening is not missed.
        let changes: ChangeStream = {
            var stream = watch(options: options)
            stream.resyncOnOpen = true
            return stream
        }()

        return AsyncThrowingStream { continuation in
            let task = Task {
                guard docId.count == 24, docId.allSatisfy({ $0.isHexDigit }) else {
                    continuation.finish(throwing: NSError(
                        domain: "MongoRPC",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Invalid document ID: must be 24 character hex string"]
                    ))
                    return
                }
                let id = docId.lowercased()

                @Sendable func fetch() async throws -> DocumentSnapshot {
                    var req = Mongorpc_V1_GetDocumentRequest()
                    req.database = dbName
                    req.collection = collName
                    req.id = Mongorpc_V1_ObjectId.with { $0.hex = id }
                    do {
                        let response = try await grpcClient.getDocument(req, callOptions: callOptions)
                        let data = response.document.toDict()
                        return DocumentSnapshot(id: docId, data: data.isEmpty ? nil : data, exists: !data.isEmpty)
                    } catch let status as GRPCStatus where status.code == .notFound {
                        return DocumentSnapshot(id: docId, data: nil, exists: false)
                    }
                }

                do {
                    continuation.yield(try await fetch())
                    for try await change in changes {
                        let op = change.value["operationType"] as? String
                        if op == "resync" {
                            continuation.yield(try await fetch())
                            continue
                        }
                        guard changeDocumentID(change.value) == id else { continue }
                        switch op {
                        case "insert", "update", "replace":
                            let data = change.value["fullDocument"] as? [String: Any]
                            continuation.yield(DocumentSnapshot(id: docId, data: data, exists: data != nil))
                        case "delete":
                            continuation.yield(DocumentSnapshot(id: docId, data: nil, exists: false))
                        default:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Represents the current state of a document.
public struct DocumentSnapshot: @unchecked Sendable {
    /// The document's unique identifier.
    public let id: String
    
    /// The document's data. Nil if the document doesn't exist.
    public let data: [String: Any]?
    
    /// Whether the document exists.
    public let exists: Bool
    
    public init(id: String, data: [String: Any]?, exists: Bool) {
        self.id = id
        self.data = data
        self.exists = exists
    }
}

/// Represents the current state of a query result.
public struct QuerySnapshot: @unchecked Sendable {
    /// Documents currently matching the query.
    public let documents: [[String: Any]]
    
    /// Number of documents in the result.
    public var count: Int { documents.count }
    
    public init(documents: [[String: Any]]) {
        self.documents = documents
    }
}

extension Collection {
    /// Streams real-time updates for a filtered query.
    ///
    /// First emits the initial matching documents, then emits updates
    /// whenever documents enter or leave the result set.
    ///
    /// Note: Uses broad watch with client-side filtering for accuracy.
    ///
    /// - Parameter filter: The filter to match documents against.
    /// - Returns: An AsyncThrowingStream of QuerySnapshot values.
    public func onQuerySnapshot(_ filter: [String: Any], options: WatchOptions = WatchOptions()) -> AsyncThrowingStream<QuerySnapshot, Error> {
        let dbName = self.database
        let collName = self.name
        let grpcClient = self.client.client
        let callOptions = self.client.callOptions

        // Pre-convert filter to Sendable proto type before Task
        let pbFilter = Mongorpc_V1_Filter.from(filter)

        // Capture filter values for matching (convert to simple string-based comparison)
        let filterValues = filter.mapValues { matchKey($0) }
        // Re-read once the stream answers, so a write made between the first
        // read and the stream opening is not missed.
        let changes: ChangeStream = {
            var stream = watch(options: options)
            stream.resyncOnOpen = true
            return stream
        }()

        return AsyncThrowingStream { continuation in
            let task = Task {
                @Sendable func load() async throws -> [String: SendableDocument] {
                    var req = Mongorpc_V1_ListDocumentsRequest()
                    req.database = dbName
                    req.collection = collName
                    req.filter = pbFilter
                    // Read every page: a resync replaces the whole result.
                    var out: [String: SendableDocument] = [:]
                    repeat {
                        let response = try await grpcClient.listDocuments(req, callOptions: callOptions)
                        for doc in response.documents {
                            let dict = doc.toDict()
                            if let id = dict["_id"] as? String {
                                out[id.lowercased()] = SendableDocument(value: dict)
                            }
                        }
                        req.pageToken = response.nextPageToken
                    } while !req.pageToken.isEmpty
                    return out
                }

                do {
                    // Local state: map of ID -> Document
                    var state = try await load()
                    continuation.yield(QuerySnapshot(documents: state.values.map(\.value)))

                    for try await change in changes {
                        let op = change.value["operationType"] as? String
                        if op == "resync" {
                            state = try await load()
                            continuation.yield(QuerySnapshot(documents: state.values.map(\.value)))
                            continue
                        }
                        guard let id = changeDocumentID(change.value) else { continue }
                        let fullDoc = change.value["fullDocument"] as? [String: Any]
                        var stateChanged = false

                        switch op {
                        case "insert", "update", "replace":
                            if let doc = fullDoc, matchesFilter(doc, filterValues: filterValues) {
                                state[id] = SendableDocument(value: doc)
                                stateChanged = true
                            } else if state[id] != nil {
                                state.removeValue(forKey: id)
                                stateChanged = true
                            }
                        case "delete":
                            if state[id] != nil {
                                state.removeValue(forKey: id)
                                stateChanged = true
                            }
                        default:
                            break
                        }

                        if stateChanged {
                            continuation.yield(QuerySnapshot(documents: state.values.map(\.value)))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// The lowercased document id of a change event dictionary.
func changeDocumentID(_ change: [String: Any]) -> String? {
    if let key = change["documentKey"] as? [String: Any], let id = key["_id"] as? String, !id.isEmpty {
        return id.lowercased()
    }
    if let doc = change["fullDocument"] as? [String: Any], let id = doc["_id"] as? String {
        return id.lowercased()
    }
    return nil
}

/// A comparison key for equality matching. Dates and binary data are keyed
/// by value: their descriptions drop fractional seconds or show only a size.
func matchKey(_ value: Any) -> String {
    switch value {
    case let date as Date: return "date:\(date.timeIntervalSince1970)"
    case let data as Data: return "data:\(data.base64EncodedString())"
    default: return String(describing: value)
    }
}

/// Simple filter matching for top-level field equality.
private func matchesFilter(_ doc: [String: Any], filterValues: [String: String]) -> Bool {
    if filterValues.isEmpty { return true }
    
    for (key, filterValue) in filterValues {
        guard let docValue = doc[key] else { return false }
        if matchKey(docValue) != filterValue {
            return false
        }
    }
    return true
}
