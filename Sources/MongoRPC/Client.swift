import Foundation
import GRPC
import NIO
import SwiftProtobuf

public class MongoRPC {
    private let channel: ClientConnection
    internal let client: Mongorpc_V1_MongoRPCAsyncClient
    private let group: EventLoopGroup
    internal var callOptions: CallOptions
    private let closedLock = NSLock()
    private var closed = false
    
    /// Connects to a MongoRPC server.
    ///
    /// - Parameters:
    ///   - security: TLS settings. The default, `.automatic`, uses TLS for every
    ///     host except loopback addresses. Pass `.insecure` to send traffic in
    ///     plaintext to another host (local networks only), or
    ///     `.tls(try TLSOptions(caFile:))` to trust a private CA.
    public init(
        host: String,
        port: Int,
        apiKey: String? = nil,
        token: String? = nil,
        security: ConnectionSecurity = .automatic
    ) {
        let transport = ResolvedTransport(security, host: host)
        self.group = transport.makeEventLoopGroup()
        switch transport {
        case .plaintext:
            self.channel = ClientConnection.insecure(group: group)
                .connect(host: host, port: port)
        case .tls(let options):
            self.channel = ClientConnection
                .usingTLS(with: options.grpcConfiguration(compatibleWith: group), on: group)
                .connect(host: host, port: port)
        }
        self.client = Mongorpc_V1_MongoRPCAsyncClient(channel: channel)
        
        self.callOptions = CallOptions()
        if let apiKey = apiKey {
            self.callOptions.customMetadata.add(name: "x-api-key", value: apiKey)
        }
        if let token = token {
            self.callOptions.customMetadata.add(name: "authorization", value: "Bearer \(token)")
        }
    }
    
    deinit {
        close()
    }
    
    public func database(_ name: String) -> Database {
        return Database(client: self, name: name)
    }
    
    public func close() {
        let alreadyClosed = closedLock.withLock { () -> Bool in
            defer { closed = true }
            return closed
        }
        if alreadyClosed { return }
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }
}

public class Database {
    private let client: MongoRPC
    public let name: String
    
    init(client: MongoRPC, name: String) {
        self.client = client
        self.name = name
    }
    
    public func collection(_ name: String) -> Collection {
        return Collection(client: client, database: self.name, name: name)
    }
}
