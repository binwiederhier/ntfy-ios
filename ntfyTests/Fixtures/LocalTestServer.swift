import Foundation
import Network
import Security

/// A one-route HTTP server on the loopback interface, so tests can run the app's real request
/// code end to end and see exactly what reached the server. Optionally serves TLS and requires a
/// client certificate, which is the only way to exercise a real mutual TLS handshake in a test.
/// Nothing leaves the machine.
final class LocalTestServer: @unchecked Sendable {
    struct ReceivedRequest {
        let method: String
        let path: String
        /// Keys lowercased, since HTTP header names are case-insensitive.
        let headers: [String: String]
        /// The subject of the client certificate the client presented, if it presented one.
        let clientCertificateSubject: String?
    }

    struct TLS {
        /// The server's own certificate and key.
        let identity: SecIdentity
        /// When true the handshake fails unless the client presents a certificate.
        let requireClientCertificate: Bool
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalTestServer")
    private let responseBody: Data
    private let contentType: String
    private let usesTLS: Bool
    private let lock = NSLock()
    private var received: [ReceivedRequest] = []

    /// Starts listening on a free port and returns once the port is known.
    init(responseBody: Data = Data("ok".utf8), contentType: String = "text/plain", tls: TLS? = nil) async throws {
        self.responseBody = responseBody
        self.contentType = contentType
        self.usesTLS = tls != nil
        let parameters: NWParameters
        if let tls {
            parameters = NWParameters(tls: LocalTestServer.tlsOptions(tls, queue: queue), tcp: NWProtocolTCP.Options())
        } else {
            parameters = .tcp
        }
        // Both 127.0.0.1 and ::1, so "localhost" connects at once whichever it resolves to first.
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection)
        }
        try await withCheckedThrowingContinuation { [listener] (continuation: CheckedContinuation<Void, Error>) in
            // Cleared after the first ready or failed state, so the continuation resumes once.
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    deinit {
        listener.cancel()
    }

    /// `http://127.0.0.1:<port>`, or `https://localhost:<port>` when serving TLS, the name the
    /// test certificate is issued for.
    var baseUrl: String {
        let port = listener.port?.rawValue ?? 0
        return usesTLS ? "https://localhost:\(port)" : "http://127.0.0.1:\(port)"
    }

    var requests: [ReceivedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    private static func tlsOptions(_ tls: TLS, queue: DispatchQueue) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_local_identity(security, sec_identity_create(tls.identity)!)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        if tls.requireClientCertificate {
            sec_protocol_options_set_peer_authentication_required(security, true)
        }
        // Who issued the client's certificate does not matter to these tests; that it arrived does.
        sec_protocol_options_set_verify_block(security, { _, _, complete in
            complete(true)
        }, queue)
        return options
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    /// Read when the request arrives, by which time the handshake is complete.
    private func clientCertificateSubject(of connection: NWConnection) -> String? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        var subject: String?
        sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { certificate in
            if subject == nil {
                let leaf = sec_certificate_copy_ref(certificate).takeRetainedValue()
                subject = SecCertificateCopySubjectSummary(leaf) as String?
            }
        }
        return subject
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                return
            }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.record(String(bytes: buffer[..<end.lowerBound], encoding: .utf8) ?? "", connection: connection)
                self.respond(on: connection)
            } else if error == nil && !isComplete {
                self.receiveRequest(on: connection, buffer: buffer)
            } else {
                connection.cancel()
            }
        }
    }

    private func record(_ head: String, connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                continue
            }
            let name = line[..<colon].lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        lock.lock()
        received.append(ReceivedRequest(
            method: requestLine.count > 0 ? String(requestLine[0]) : "",
            path: requestLine.count > 1 ? String(requestLine[1]) : "",
            headers: headers,
            clientCertificateSubject: clientCertificateSubject(of: connection)
        ))
        lock.unlock()
    }

    private func respond(on connection: NWConnection) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(responseBody.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + responseBody, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
