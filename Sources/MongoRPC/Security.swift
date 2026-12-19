import Foundation
import GRPC
import NIO
import NIOSSL

/// How the client protects the connection to the server.
///
/// The default, ``automatic``, uses TLS for every host except loopback
/// addresses (`localhost`, `*.localhost`, `127.0.0.0/8`, `::1`), so API keys
/// and bearer tokens never leave the machine in plaintext.
public enum ConnectionSecurity: Sendable {
    /// TLS with the system trust store, except for loopback hosts, which use
    /// plaintext so a local dev server works with no setup.
    case automatic
    /// Always use TLS, with the given options.
    case tls(TLSOptions)
    /// Never use TLS. Credentials are sent in the clear: use this only for a
    /// local or otherwise trusted network.
    case insecure

    /// Always use TLS with the system trust store.
    public static var tls: ConnectionSecurity { .tls(TLSOptions()) }
}

/// TLS settings for ``ConnectionSecurity/tls(_:)``.
public struct TLSOptions: @unchecked Sendable {
    /// Extra certificate authorities to trust instead of the system store,
    /// for servers with a private or self-signed CA. `nil` uses the system store.
    public let trustedCertificates: [NIOSSLCertificate]?
    /// Name to verify the server certificate against, when it differs from
    /// the host you dial (for example when connecting by IP address).
    public var serverHostnameOverride: String?

    /// TLS with the system trust store.
    public init(serverHostnameOverride: String? = nil) {
        self.trustedCertificates = nil
        self.serverHostnameOverride = serverHostnameOverride
    }

    /// TLS that trusts the CA certificates in `caPEM` (one or more PEM blocks)
    /// instead of the system store.
    public init(caPEM: String, serverHostnameOverride: String? = nil) throws {
        let certs = try NIOSSLCertificate.fromPEMBytes(Array(caPEM.utf8))
        guard !certs.isEmpty else { throw MongoRPCError.invalidCertificate("no PEM certificate found") }
        self.trustedCertificates = certs
        self.serverHostnameOverride = serverHostnameOverride
    }

    /// TLS that trusts the CA certificates in the PEM file at `caFile`
    /// instead of the system store.
    public init(caFile: String, serverHostnameOverride: String? = nil) throws {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: caFile))
        } catch {
            throw MongoRPCError.invalidCertificate("cannot read \(caFile): \(error.localizedDescription)")
        }
        try self.init(caPEM: String(decoding: data, as: UTF8.self), serverHostnameOverride: serverHostnameOverride)
    }
}

/// Errors raised while setting up a client.
public enum MongoRPCError: Error, Equatable {
    case invalidCertificate(String)
}

/// Whether `host` names this machine, so plaintext cannot leak credentials
/// onto the network.
func isLoopbackHost(_ host: String) -> Bool {
    var h = host.lowercased()
    if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
    if h.hasSuffix(".") { h = String(h.dropLast()) }
    if h == "localhost" || h.hasSuffix(".localhost") { return true }
    if h == "::1" || h == "0:0:0:0:0:0:0:1" { return true }
    let parts = h.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count == 4, parts[0] == "127", parts.allSatisfy({ UInt8($0) != nil }) { return true }
    return false
}

/// The transport the client will actually use, after resolving ``ConnectionSecurity/automatic``.
enum ResolvedTransport {
    case plaintext
    case tls(TLSOptions)

    init(_ security: ConnectionSecurity, host: String) {
        switch security {
        case .insecure: self = .plaintext
        case .tls(let options): self = .tls(options)
        case .automatic: self = isLoopbackHost(host) ? .plaintext : .tls(TLSOptions())
        }
    }

    /// An event loop group that can run this transport. A custom trust store
    /// or hostname override needs NIOSSL, which cannot run on Network.framework
    /// event loops, so those get a POSIX group.
    func makeEventLoopGroup() -> EventLoopGroup {
        if case .tls(let options) = self, options.needsNIOSSL {
            return MultiThreadedEventLoopGroup(numberOfThreads: 1)
        }
        return PlatformSupport.makeEventLoopGroup(loopCount: 1)
    }

    /// The gRPC transport security for `group`, as made by ``makeEventLoopGroup()``.
    func grpcSecurity(for group: EventLoopGroup) -> GRPCChannelPool.Configuration.TransportSecurity {
        switch self {
        case .plaintext:
            return .plaintext
        case .tls(let options):
            return .tls(options.grpcConfiguration(compatibleWith: group))
        }
    }
}

extension TLSOptions {
    var needsNIOSSL: Bool { trustedCertificates != nil || serverHostnameOverride != nil }

    func grpcConfiguration(compatibleWith group: EventLoopGroup) -> GRPCTLSConfiguration {
        if needsNIOSSL {
            return .makeClientConfigurationBackedByNIOSSL(
                trustRoots: trustedCertificates.map { .certificates($0) } ?? .default,
                hostnameOverride: serverHostnameOverride
            )
        }
        return .makeClientDefault(compatibleWith: group)
    }
}
