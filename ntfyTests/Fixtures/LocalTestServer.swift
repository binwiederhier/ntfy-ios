import Foundation
import Network

/// A one-route HTTP server on the loopback interface, so tests can run the app's real request
/// code end to end and see exactly what reached the server. Nothing leaves the machine.
final class LocalTestServer: @unchecked Sendable {
    struct ReceivedRequest {
        let method: String
        let path: String
        /// Keys lowercased, since HTTP header names are case-insensitive.
        let headers: [String: String]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalTestServer")
    private let responseBody: Data
    private let contentType: String
    private let lock = NSLock()
    private var received: [ReceivedRequest] = []

    /// Starts listening on a free port and returns once the port is known.
    init(responseBody: Data = Data("ok".utf8), contentType: String = "text/plain") async throws {
        self.responseBody = responseBody
        self.contentType = contentType
        let parameters = NWParameters.tcp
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

    /// `http://127.0.0.1:<port>`.
    var baseUrl: String {
        "http://127.0.0.1:\(listener.port?.rawValue ?? 0)"
    }

    var requests: [ReceivedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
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
            headers: headers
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
