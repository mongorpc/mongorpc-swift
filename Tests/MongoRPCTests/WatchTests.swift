import Foundation
import GRPC
import Testing
@testable import MongoRPC

/// Records starts and tokens across concurrent closures.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _starts: [Data?] = []
    private var _tokens: [UInt8] = []
    func start(_ t: Data?) { lock.withLock { _starts.append(t) } }
    func token(_ t: Data) { lock.withLock { _tokens.append(t.first ?? 0) } }
    var starts: [Data?] { lock.withLock { _starts } }
    var tokens: [UInt8] { lock.withLock { _tokens } }
}

private func heartbeat(_ t: UInt8) -> Mongorpc_V1_WatchResponse {
    Mongorpc_V1_WatchResponse.with { $0.resumeToken = Data([t]) }
}

private func insert(_ t: UInt8) -> Mongorpc_V1_WatchResponse {
    Mongorpc_V1_WatchResponse.with {
        $0.resumeToken = Data([t])
        $0.event = Mongorpc_V1_ChangeEvent.with { $0.operationType = .insert }
    }
}

/// Scripted server: each entry is one stream's responses and the error that
/// ends it (nil: the stream then stays open until cancelled).
private func scripted(_ streams: [([Mongorpc_V1_WatchResponse], Error?)], _ rec: Recorder) -> OpenWatch {
    let queue = ScriptQueue(streams)
    return { resumeAfter, _ in
        rec.start(resumeAfter)
        let next = queue.pop()
        return AsyncThrowingStream { continuation in
            guard let (resps, err) = next else { return }
            for r in resps { continuation.yield(r) }
            if let err { continuation.finish(throwing: err) }
        }
    }
}

private final class ScriptQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [([Mongorpc_V1_WatchResponse], Error?)]
    init(_ s: [([Mongorpc_V1_WatchResponse], Error?)]) { streams = s }
    func pop() -> ([Mongorpc_V1_WatchResponse], Error?)? {
        lock.withLock { streams.isEmpty ? nil : streams.removeFirst() }
    }
}

private let fast = WatchOptions(initialDelay: 0.001, maxDelay: 0.002)

private func take(_ core: inout ResumableWatchCore, _ n: Int) async throws -> [String] {
    var out: [String] = []
    while out.count < n, let item = try await core.next() {
        switch item {
        case .resync: out.append("resync")
        case let .event(_, token): out.append("event:\(token?.first ?? 0)")
        }
    }
    return out
}

@Suite("Resumable watch")
struct ResumableWatchTests {
    @Test func resumesFromLastTokenIncludingHeartbeats() async throws {
        let rec = Recorder()
        var opts = fast
        opts.onResumeToken = { rec.token($0) }
        var core = ResumableWatchCore(open: scripted([
            ([heartbeat(1), insert(2), heartbeat(3)], GRPCStatus(code: .unavailable, message: "down")),
            ([insert(4)], nil),
        ], rec), options: opts)
        let items = try await take(&core, 2)
        #expect(items == ["event:2", "event:4"])
        #expect(rec.starts == [nil, Data([3])])
        // Token 4 is reported only when the caller asks for the next item.
        #expect(rec.tokens == [1, 2, 3])
    }

    @Test func resyncComesAfterTheFreshStreamAnswers() async throws {
        let rec = Recorder()
        var core = ResumableWatchCore(open: scripted([
            ([insert(1)], GRPCStatus(code: .outOfRange, message: "gone")),
            ([heartbeat(5), insert(6)], nil),
        ], rec), options: fast)
        #expect(try await take(&core, 2) == ["event:1", "resync"])
        // The fresh stream was opened, from no token, before resync was reported.
        #expect(rec.starts == [nil, nil])
        #expect(try await take(&core, 1) == ["event:6"])
    }

    @Test func outOfRangeIsThrownWithoutReconnect() async throws {
        let rec = Recorder()
        var opts = fast
        opts.reconnect = false
        var core = ResumableWatchCore(open: scripted([([], GRPCStatus(code: .outOfRange, message: "gone"))], rec), options: opts)
        await #expect(throws: GRPCStatus.self) { _ = try await core.next() }
        #expect(rec.starts.count == 1)
    }

    @Test func fatalErrorsAreThrown() async throws {
        let rec = Recorder()
        var core = ResumableWatchCore(open: scripted([([], GRPCStatus(code: .permissionDenied, message: "no"))], rec), options: fast)
        do {
            _ = try await core.next()
            Issue.record("expected an error")
        } catch let status as GRPCStatus {
            #expect(status.code == .permissionDenied)
        }
    }

    @Test func givesUpAfterMaxAttempts() async throws {
        let rec = Recorder()
        var opts = fast
        opts.maxAttempts = 2
        let down = { ([Mongorpc_V1_WatchResponse](), GRPCStatus(code: .unavailable, message: "down") as Error?) }
        var core = ResumableWatchCore(open: scripted([down(), down(), down()], rec), options: opts)
        await #expect(throws: GRPCStatus.self) { _ = try await core.next() }
        #expect(rec.starts.count == 3)
    }

    @Test func invalidateEndsTheStream() async throws {
        let rec = Recorder()
        let invalidate = Mongorpc_V1_WatchResponse.with {
            $0.resumeToken = Data([7])
            $0.event = Mongorpc_V1_ChangeEvent.with { $0.operationType = .invalidate }
        }
        var core = ResumableWatchCore(open: scripted([([invalidate, insert(8)], nil)], rec), options: fast)
        #expect(try await take(&core, 5) == ["event:7"])
    }

    @Test func cancellingTheTaskEndsIteration() async throws {
        let rec = Recorder()
        let stream = ChangeStream(open: scripted([([heartbeat(1)], nil)], rec), options: fast)
        let task = Task {
            var count = 0
            for try await _ in stream { count += 1 }
            return count
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        #expect(try await task.value == 0)
    }

    @Test func eventsCarryTokenAndClusterTime() async throws {
        let rec = Recorder()
        let resp = Mongorpc_V1_WatchResponse.with {
            $0.resumeToken = Data([9])
            $0.event = Mongorpc_V1_ChangeEvent.with {
                $0.operationType = .update
                $0.documentKey = Mongorpc_V1_ObjectId.with { $0.hex = "65A1B2C3D4E5F60718293A4B" }
                $0.clusterTime = .init(seconds: 100, nanos: 1)
            }
        }
        var it = ChangeStream(open: scripted([([resp], nil)], rec), options: fast).makeAsyncIterator()
        let doc = try await it.next()?.value
        #expect(doc?["operationType"] as? String == "update")
        #expect(doc?["resumeToken"] as? Data == Data([9]))
        #expect(doc?["clusterTime"] is Date)
        #expect(changeDocumentID(doc ?? [:]) == "65a1b2c3d4e5f60718293a4b")
    }

    @Test func tokenlessReconnectAsksForAResync() async throws {
        let rec = Recorder()
        var core = ResumableWatchCore(open: scripted([
            ([], GRPCStatus(code: .unavailable, message: "down")),
            ([heartbeat(1), insert(2)], nil),
        ], rec), options: fast)
        #expect(try await take(&core, 2) == ["resync", "event:2"])
    }

    @Test func resyncOnOpenWaitsForTheFirstResponse() async throws {
        let rec = Recorder()
        var core = ResumableWatchCore(open: scripted([([heartbeat(1), insert(2)], nil)], rec), options: fast, resyncOnOpen: true)
        #expect(try await take(&core, 2) == ["resync", "event:2"])
    }

    @Test func repeatedOutOfRangeOnFreshStreamsHitsTheLimit() async throws {
        let rec = Recorder()
        var opts = fast
        opts.resumeAfter = Data([7])
        opts.maxAttempts = 2
        let gone = GRPCStatus(code: .outOfRange, message: "gone")
        var core = ResumableWatchCore(open: scripted(Array(repeating: ([], gone), count: 10), rec), options: opts)
        await #expect(throws: GRPCStatus.self) { _ = try await core.next() }
        // The saved token, then one fresh try plus two retries.
        #expect(rec.starts.count == 4)
    }

    @Test func serverCancelledIsAnError() async throws {
        let rec = Recorder()
        var opts = fast
        opts.reconnect = false
        var core = ResumableWatchCore(open: scripted([([], GRPCStatus(code: .cancelled, message: "x"))], rec), options: opts)
        await #expect(throws: GRPCStatus.self) { _ = try await core.next() }
    }

    @Test func badDelaysAreClamped() {
        #expect(ResumableWatchCore.backoffDelay(attempt: 1, initial: -1, max: 30) == 0)
        #expect(ResumableWatchCore.backoffDelay(attempt: 3, initial: 0.5, max: .nan) == 0)
        #expect(ResumableWatchCore.backoffDelay(attempt: 100, initial: 1, max: 1e300) <= 3600)
    }
}
