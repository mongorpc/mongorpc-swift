import Foundation
import GRPC
import SwiftProtobuf

/// Options for ``Collection/watch(pipeline:options:)``.
public struct WatchOptions: Sendable {
    /// Resume after this token (from an event's `resumeToken` or ``onResumeToken``).
    public var resumeAfter: Data?
    /// Like ``resumeAfter``, but also works after an `invalidate` event.
    public var startAfter: Data?
    /// Reconnect after network failures. When false, every error ends the stream.
    public var reconnect: Bool
    /// First delay before reconnecting, in seconds. Doubles up to ``maxDelay``.
    public var initialDelay: TimeInterval
    /// Longest delay between reconnect attempts, in seconds.
    public var maxDelay: TimeInterval
    /// Give up after this many failed attempts in a row. Nil: never give up.
    public var maxAttempts: Int?
    /// Called with every new resume token once the event it belongs to has been
    /// handled (when you ask for the next one), and with heartbeat tokens.
    /// Persist it to resume after a restart.
    public var onResumeToken: (@Sendable (Data) -> Void)?

    public init(
        resumeAfter: Data? = nil,
        startAfter: Data? = nil,
        reconnect: Bool = true,
        initialDelay: TimeInterval = 0.5,
        maxDelay: TimeInterval = 30,
        maxAttempts: Int? = nil,
        onResumeToken: (@Sendable (Data) -> Void)? = nil
    ) {
        self.resumeAfter = resumeAfter
        self.startAfter = startAfter
        self.reconnect = reconnect
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.maxAttempts = maxAttempts
        self.onResumeToken = onResumeToken
    }
}

/// Opens one server stream from a start point.
typealias OpenWatch = @Sendable (_ resumeAfter: Data?, _ startAfter: Data?) -> AsyncThrowingStream<Mongorpc_V1_WatchResponse, Error>

/// Errors a reconnect cannot fix.
private let fatalCodes: Set<GRPCStatus.Code> = [
    .unauthenticated, .permissionDenied, .invalidArgument, .unimplemented, .notFound, .failedPrecondition,
]

private func statusCode(_ error: Error) -> GRPCStatus.Code? {
    (error as? GRPCStatusTransformable)?.makeGRPCStatus().code
}

/// The resume loop behind `watch()`: keeps the latest token from every
/// response, reconnects with jittered backoff after transient failures, and
/// reports `resync` once a fresh stream is open after `OUT_OF_RANGE`.
///
/// It is pull-based: nothing is read from the server until the caller asks
/// for the next item, so a token is reported only after its event was handled.
struct ResumableWatchCore {
    enum Item {
        case event(Mongorpc_V1_ChangeEvent, resumeToken: Data?)
        case resync
    }

    let open: OpenWatch
    let options: WatchOptions

    private var resumeAfter: Data?
    private var startAfter: Data?
    private var stream: AsyncThrowingStream<Mongorpc_V1_WatchResponse, Error>.AsyncIterator?
    private var attempts = 0
    private var pendingResync = false
    private var queued: Mongorpc_V1_WatchResponse?
    private var unreported: Data?
    private var finished = false

    /// - Parameter resyncOnOpen: report `resync` once the first stream answers,
    ///   so a caller that read its data before opening can re-read and not
    ///   miss a write made in between.
    init(open: @escaping OpenWatch, options: WatchOptions, resyncOnOpen: Bool = false) {
        self.open = open
        self.options = options
        self.resumeAfter = options.resumeAfter
        self.startAfter = options.startAfter
        self.pendingResync = resyncOnOpen
    }

    mutating func next() async throws -> Item? {
        // The caller came back for more, so the previous event was handled.
        if let token = unreported {
            unreported = nil
            options.onResumeToken?(token)
        }
        if let resp = queued {
            queued = nil
            if let item = handle(resp) { return item }
        }
        while !finished {
            if Task.isCancelled { return finish() }
            if stream == nil {
                stream = open(resumeAfter, startAfter).makeAsyncIterator()
            }
            var failure: Error?
            do {
                while let resp = try await stream?.next() {
                    attempts = 0
                    if !resp.resumeToken.isEmpty {
                        resumeAfter = resp.resumeToken
                        startAfter = nil
                    }
                    if pendingResync {
                        // The fresh stream is open: a re-read now cannot miss a change.
                        pendingResync = false
                        if resp.hasEvent {
                            queued = resp
                        } else if !resp.resumeToken.isEmpty {
                            unreported = resp.resumeToken
                        }
                        return .resync
                    }
                    if let item = handle(resp) { return item }
                }
                // The server closed the stream cleanly; reconnect from the token.
            } catch {
                // Only our own cancellation ends the stream quietly; a CANCELLED
                // status from the server is a failure like any other.
                if Task.isCancelled || error is CancellationError {
                    return finish()
                }
                failure = error
            }
            stream = nil
            if Task.isCancelled { return finish() }

            if let failure, statusCode(failure) == .outOfRange {
                if !options.reconnect { finish(); throw failure }
                // The resume point left the oplog: start fresh, and tell the
                // caller once the new stream is open.
                pendingResync = true
                if resumeAfter != nil || startAfter != nil {
                    resumeAfter = nil
                    startAfter = nil
                    attempts = 0
                    continue
                }
                // A fresh stream failed too: back off like any other failure.
            }
            if let failure, let code = statusCode(failure), fatalCodes.contains(code) {
                finish()
                throw failure
            }
            if !options.reconnect {
                finish()
                if let failure { throw failure }
                return nil
            }
            attempts += 1
            if resumeAfter == nil && startAfter == nil {
                // No resume point: the next stream starts now, so a change made
                // since the last one opened would be missed without a re-read.
                pendingResync = true
            }
            if let max = options.maxAttempts, attempts > max {
                finish()
                throw failure ?? GRPCStatus(code: .unavailable, message: "change stream closed")
            }
            let delay = Self.backoffDelay(attempt: attempts, initial: options.initialDelay, max: options.maxDelay)
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return finish()
            }
        }
        return nil
    }

    private mutating func handle(_ resp: Mongorpc_V1_WatchResponse) -> Item? {
        let token = resp.resumeToken.isEmpty ? nil : resp.resumeToken
        guard resp.hasEvent else {
            if let token { options.onResumeToken?(token) }
            return nil
        }
        unreported = token
        if resp.event.operationType == .invalidate {
            // The stream is over for good; a new watch must use startAfter.
            finished = true
            stream = nil
        }
        return .event(resp.event, resumeToken: resumeAfter)
    }

    /// Jittered exponential backoff in seconds; bad option values are clamped.
    static func backoffDelay(attempt: Int, initial: TimeInterval, max maxDelay: TimeInterval) -> TimeInterval {
        func clean(_ v: TimeInterval) -> TimeInterval { v.isFinite ? Swift.min(Swift.max(v, 0), 3600) : 0 }
        let base = Swift.min(clean(maxDelay), clean(initial) * pow(2, Double(Swift.min(Swift.max(attempt - 1, 0), 16))))
        return base / 2 + Double.random(in: 0...(base / 2))
    }

    @discardableResult
    private mutating func finish() -> Item? {
        finished = true
        stream = nil
        return nil
    }
}

/// A change stream that survives disconnects. Iterate it with `for try await`.
///
/// Each element is a change event dictionary with `operationType`,
/// `documentKey`, `fullDocument`, `ns`, `clusterTime` (`Date`) and
/// `resumeToken` (`Data`), or `["operationType": "resync"]` when the server
/// could not resume and you should re-read the data you show.
///
/// Leaving the loop, or cancelling the task that runs it, closes the stream.
public struct ChangeStream: AsyncSequence, Sendable {
    public typealias Element = Collection.SendableDocument

    let open: OpenWatch
    let options: WatchOptions
    var resyncOnOpen = false

    public func makeAsyncIterator() -> Iterator {
        Iterator(core: ResumableWatchCore(open: open, options: options, resyncOnOpen: resyncOnOpen))
    }

    public struct Iterator: AsyncIteratorProtocol {
        var core: ResumableWatchCore

        public mutating func next() async throws -> Collection.SendableDocument? {
            switch try await core.next() {
            case nil:
                return nil
            case .resync:
                return Collection.SendableDocument(value: ["operationType": "resync"])
            case let .event(event, token):
                var dict = changeEventToDict(event)
                if let token { dict["resumeToken"] = token }
                return Collection.SendableDocument(value: dict)
            }
        }
    }
}

func operationTypeName(_ type: Mongorpc_V1_ChangeEventType) -> String {
    switch type {
    case .insert: return "insert"
    case .update: return "update"
    case .replace: return "replace"
    case .delete: return "delete"
    case .drop: return "drop"
    case .rename: return "rename"
    case .dropDatabase: return "dropDatabase"
    case .invalidate: return "invalidate"
    default: return "unknown"
    }
}

func changeEventToDict(_ event: Mongorpc_V1_ChangeEvent) -> [String: Any] {
    var dict: [String: Any] = ["operationType": operationTypeName(event.operationType)]
    if event.hasDocumentKey {
        dict["documentKey"] = ["_id": event.documentKey.hex]
        dict["_id"] = ["_id": event.documentKey.hex]
    }
    if event.hasFullDocument {
        dict["fullDocument"] = event.fullDocument.toDict()
    }
    if event.hasClusterTime {
        dict["clusterTime"] = event.clusterTime.date
    }
    dict["ns"] = ["db": event.database, "coll": event.collection]
    return dict
}

extension Mongorpc_V1_MongoRPCAsyncClient {
    /// Wraps one server Watch call; ending iteration cancels the call.
    func watchStream(_ request: Mongorpc_V1_WatchRequest, callOptions: CallOptions) -> AsyncThrowingStream<Mongorpc_V1_WatchResponse, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await resp in self.watch(request, callOptions: callOptions) {
                        continuation.yield(resp)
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
