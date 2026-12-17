#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if os(Linux)
import NIOCore
import NIOHTTP1
import NIOPosix
#endif

/// Plain PBS REST API (HTTP/1.1) with API-token auth and optional certificate pinning.
struct PBSRest {
    let settings: PBSSettings
    let secret: String
    /// How long a request may take, from connecting to the end of the answer.
    var timeout: TimeInterval = 30

    func get(_ path: String, query: [(String, String)] = []) async throws -> Any? {
        try await perform(method: "GET", path: path + PBSH2Session.encodeQuery(query), body: nil)
    }

    func post(_ path: String, form: [(String, String)]) async throws -> Any? {
        let body = String(PBSH2Session.encodeQuery(form).dropFirst())
        return try await perform(method: "POST", path: path, body: Data(body.utf8))
    }

    #if os(Linux)
    /// URLSession on Linux can't pin a certificate: one HTTP/1.1 request over NIO, with PBSH2Session's TLS.
    private func perform(method: String, path: String, body: Data?) async throws -> Any? {
        let group = MultiThreadedEventLoopGroup.singleton
        let makeTLS = try PBSH2Session.tlsHandlerFactory(settings)
        let loop = group.next()
        let response = loop.makePromise(of: (HTTPResponseHead, ByteBuffer).self)
        // From before connecting: a server that accepts the connection and then says nothing (not even its half of
        // the TLS handshake) would otherwise be waited for forever.
        let limit = timeout
        let deadline = loop.scheduleTask(in: .milliseconds(Int64(limit * 1000))) {
            response.fail(ProxmacsError("PBS did not answer within \(Int(limit)) s"))
        }
        defer { deadline.cancel() }

        let channel: Channel
        do {
            channel = try await ClientBootstrap(group: group)
                .connectTimeout(.seconds(15))
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        try pipeline.addHandler(makeTLS())
                        try pipeline.addHTTPClientHandlers()
                        try pipeline.addHandler(ResponseCollector(promise: response))
                    }
                }
                .connect(host: settings.host, port: settings.port).get()
        } catch {
            // Nothing else completes the promise now, and NIO takes one that is dropped unanswered for a bug.
            response.fail(error)
            throw error
        }
        channel.closeFuture.whenComplete { _ in response.fail(ProxmacsError("PBS closed the connection")) }

        var head = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: method), uri: path)
        head.headers.add(name: "Host", value: "\(settings.host):\(settings.port)")
        head.headers.add(name: "Authorization", value: "PBSAPIToken \(settings.authId):\(secret)")
        head.headers.add(name: "User-Agent", value: "proxmacs/0.1")
        head.headers.add(name: "Connection", value: "close")
        if let body {
            head.headers.add(name: "Content-Type", value: "application/x-www-form-urlencoded")
            head.headers.add(name: "Content-Length", value: String(body.count))
        }
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        if let body { channel.write(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: body))), promise: nil) }
        // The write finishes only after the TLS handshake: its failure is the request's, and so is the deadline.
        channel.writeAndFlush(HTTPClientRequestPart.end(nil)).whenFailure { response.fail($0) }

        let responseHead: HTTPResponseHead, buffer: ByteBuffer
        do {
            (responseHead, buffer) = try await response.futureResult.get()
        } catch {
            channel.close(promise: nil)
            throw error
        }
        try? await channel.close().get()
        let data = Data(buffer.readableBytesView)
        let status = Int(responseHead.status.code)
        guard (200..<300).contains(status) else { throw PBSHTTPError(status: status, body: String(decoding: data, as: UTF8.self)) }
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return (object as? [String: Any])?["data"]
    }
    #else
    private func perform(method: String, path: String, body: Data?) async throws -> Any? {
        guard let url = URL(string: "https://\(settings.host):\(settings.port)\(path)") else {
            throw ProxmacsError("Invalid PBS URL for \(settings.host)")
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("PBSAPIToken \(settings.authId):\(secret)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }

        let delegate = PinnedTrustDelegate(fingerprint: settings.fingerprint.map(PBSFingerprint.normalize))
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw PBSHTTPError(status: status, body: String(decoding: data, as: UTF8.self)) }
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return (object as? [String: Any])?["data"]
    }
    #endif
}

#if !os(Linux)
private final class PinnedTrustDelegate: NSObject, URLSessionDelegate {
    let fingerprint: String?

    init(fingerprint: String?) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust, let fingerprint else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let actual = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        if actual == fingerprint {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
#endif
