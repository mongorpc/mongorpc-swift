import Foundation
import GRPC
import NIO
import NIOSSL
import Testing
@testable import MongoRPC

// Test-only PKI: a CA and a server certificate for localhost / 127.0.0.1 /
// mongorpc.test, valid until 2126. Generated with openssl; not used anywhere else.
let testCAPEM = """
-----BEGIN CERTIFICATE-----
MIIBnDCCAUOgAwIBAgIUb7AJLzOptrCoKMXEqeQuCdeeFKcwCgYIKoZIzj0EAwIw
GzEZMBcGA1UEAwwQTW9uZ29SUEMgVGVzdCBDQTAgFw0yNjEyMTkxOTA1NDlaGA8y
MTI2MTEyNTE5MDU0OVowGzEZMBcGA1UEAwwQTW9uZ29SUEMgVGVzdCBDQTBZMBMG
ByqGSM49AgEGCCqGSM49AwEHA0IABIyhxFzL7JD/DTCw7p/nypuNnxAgmwH5gjPQ
hgNusSHTGxYmmShf9nXJaj5SmPwFTUcpAJsjH79PUPTGqxLeonyjYzBhMB0GA1Ud
DgQWBBRDh/Bxapwl43TXMQKexzG47MoeOzAfBgNVHSMEGDAWgBRDh/Bxapwl43TX
MQKexzG47MoeOzAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAKBggq
hkjOPQQDAgNHADBEAiBWfSRbgdG+1L/2672Lov6U1i5brHySPZUqqvHkrbgFOwIg
EvyNuJlB5UMgb76QkHi4FXRuUAeX/aCoXzm8CUxPy34=
-----END CERTIFICATE-----
"""

let testServerCertPEM = """
-----BEGIN CERTIFICATE-----
MIIBwzCCAWigAwIBAgIUKsNr323OR0E9cfgwHXTvaHpOFqAwCgYIKoZIzj0EAwIw
GzEZMBcGA1UEAwwQTW9uZ29SUEMgVGVzdCBDQTAgFw0yNjEyMTkxOTA1NDlaGA8y
MTI2MTEyNTE5MDU0OVowFDESMBAGA1UEAwwJbG9jYWxob3N0MFkwEwYHKoZIzj0C
AQYIKoZIzj0DAQcDQgAEHfjC9/atR/vgTq9Y5w6/v0OFCqhLyFiQFFX/9xk9x3Ps
ibvpNZn3jqiW24Cj4meBDek1o3/+hmv0HRzNmb5aXqOBjjCBizApBgNVHREEIjAg
gglsb2NhbGhvc3SCDW1vbmdvcnBjLnRlc3SHBH8AAAEwCQYDVR0TBAIwADATBgNV
HSUEDDAKBggrBgEFBQcDATAdBgNVHQ4EFgQULg5k9L0RuFyS7ZGnbbCVIXyy77Iw
HwYDVR0jBBgwFoAUQ4fwcWqcJeN01zECnscxuOzKHjswCgYIKoZIzj0EAwIDSQAw
RgIhAJZ54s4VV6OiM/kfw7M3FVUTCIwstVm1uuslafA07LmVAiEA3N+H7buwdYAf
aDO7CBRF+5D1Msw0Kaj6dXVE2DihFzQ=
-----END CERTIFICATE-----
"""

let testServerKeyPEM = """
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQguAyIFJhGyJ1u1jQZ
yGXpW0nM1/VEer5nfdSQ9F5a10GhRANCAAQd+ML39q1H++BOr1jnDr+/Q4UKqEvI
WJAUVf/3GT3Hc+yJu+k1mfeOqJbbgKPiZ4EN6TWjf/6Ga/QdHM2Zvlpe
-----END PRIVATE KEY-----
"""

@Suite("Connection security")
struct SecurityTests {
    @Test func loopbackHosts() {
        for host in ["localhost", "LOCALHOST", "api.localhost", "localhost.", "127.0.0.1", "127.1.2.3", "::1", "[::1]"] {
            #expect(isLoopbackHost(host), "\(host) should be loopback")
        }
        for host in ["example.com", "localhost.example.com", "10.0.0.1", "127.0.0.1.nip.io", "128.0.0.1", "::", "0.0.0.0", "notlocalhost"] {
            #expect(!isLoopbackHost(host), "\(host) should not be loopback")
        }
    }

    @Test func automaticUsesTLSForRemoteHosts() {
        guard case .tls = ResolvedTransport(.automatic, host: "db.example.com") else {
            Issue.record("remote host must use TLS by default")
            return
        }
        guard case .plaintext = ResolvedTransport(.automatic, host: "localhost") else {
            Issue.record("localhost should use plaintext by default")
            return
        }
    }

    @Test func explicitChoicesWin() {
        guard case .plaintext = ResolvedTransport(.insecure, host: "db.example.com") else {
            Issue.record(".insecure must be plaintext")
            return
        }
        guard case .tls = ResolvedTransport(.tls, host: "localhost") else {
            Issue.record(".tls must use TLS on localhost too")
            return
        }
    }

    @Test func customCAFromPEMAndFile() throws {
        let options = try TLSOptions(caPEM: testCAPEM)
        #expect(options.trustedCertificates?.count == 1)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mongorpc-ca-\(UUID()).pem")
        try testCAPEM.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let fromFile = try TLSOptions(caFile: url.path, serverHostnameOverride: "mongorpc.test")
        #expect(fromFile.trustedCertificates?.count == 1)
        #expect(fromFile.serverHostnameOverride == "mongorpc.test")
    }

    @Test func badCAIsRejected() {
        #expect(throws: (any Error).self) { try TLSOptions(caPEM: "not a certificate") }
        #expect(throws: (any Error).self) { try TLSOptions(caFile: "/nonexistent/ca.pem") }
    }
}

/// A gRPC server on 127.0.0.1 that speaks TLS with the test certificate and
/// serves no methods, so a call that gets through the handshake returns
/// `unimplemented`, and one that fails it never reaches the server.
private func withTLSServer(_ body: (Int) async throws -> Void) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let cert = try NIOSSLCertificate(bytes: Array(testServerCertPEM.utf8), format: .pem)
    let key = try NIOSSLPrivateKey(bytes: Array(testServerKeyPEM.utf8), format: .pem)
    let server = try await Server.usingTLSBackedByNIOSSL(on: group, certificateChain: [cert], privateKey: key)
        .bind(host: "127.0.0.1", port: 0).get()
    do {
        try await body(server.channel.localAddress!.port!)
    } catch {
        try? await server.close().get()
        try? await group.shutdownGracefully()
        throw error
    }
    try await server.close().get()
    try await group.shutdownGracefully()
}

private func statusOfListCollections(_ client: MongoRPC) async -> GRPCStatus.Code? {
    var options = client.callOptions
    options.timeLimit = .timeout(.seconds(10))
    do {
        _ = try await client.client.listCollections(Mongorpc_V1_ListCollectionsRequest(), callOptions: options)
        return .ok
    } catch let status as GRPCStatus {
        return status.code
    } catch {
        return nil
    }
}

@Suite("TLS handshake", .serialized)
struct TLSHandshakeTests {
    @Test func trustsCustomCA() async throws {
        try await withTLSServer { port in
            let client = MongoRPC(host: "localhost", port: port, token: "t",
                                  security: .tls(try TLSOptions(caPEM: testCAPEM)))
            defer { client.close() }
            #expect(await statusOfListCollections(client) == .unimplemented)
        }
    }

    @Test func hostnameOverride() async throws {
        try await withTLSServer { port in
            let client = MongoRPC(host: "127.0.0.1", port: port,
                                  security: .tls(try TLSOptions(caPEM: testCAPEM, serverHostnameOverride: "mongorpc.test")))
            defer { client.close() }
            #expect(await statusOfListCollections(client) == .unimplemented)
        }
    }

    @Test func rejectsUntrustedServer() async throws {
        try await withTLSServer { port in
            // System trust store: the test CA is not in it, so the handshake
            // fails and the call never reaches the server.
            let client = MongoRPC(host: "localhost", port: port, security: .tls)
            defer { client.close() }
            var options = client.callOptions
            options.timeLimit = .timeout(.seconds(3))
            do {
                _ = try await client.client.listCollections(Mongorpc_V1_ListCollectionsRequest(), callOptions: options)
                Issue.record("call to an untrusted server succeeded")
            } catch let status as GRPCStatus {
                #expect(status.code != .unimplemented, "handshake with an untrusted server must fail")
            } catch {
                // A TLS or connection error: the handshake failed, as it should.
            }
        }
    }

    @Test func adminClientUsesTLS() async throws {
        try await withTLSServer { port in
            let admin = try MongoRPCAdminClient(AdminClientConfig(
                host: "localhost", port: port, adminKey: "k", adminSecret: "s",
                security: .tls(try TLSOptions(caPEM: testCAPEM))))
            var options = admin.callOptions
            options.timeLimit = .timeout(.seconds(10))
            var code: GRPCStatus.Code?
            do {
                _ = try await admin.client.listCollections(Mongorpc_V1_ListCollectionsRequest(), callOptions: options)
            } catch let status as GRPCStatus {
                code = status.code
            }
            #expect(code == .unimplemented)
            try await admin.close()
        }
    }
}
