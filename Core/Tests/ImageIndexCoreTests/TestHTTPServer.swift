import Foundation
import Network

/// A tiny HTTP/1.1 server on 127.0.0.1 for exercising the real URLSession
/// transfer paths: one request per connection, then the connection closes.
/// `answerEarly` may answer as soon as the headers arrive, before the body;
/// a response with status 0 is never sent, so the client waits.
final class TestHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        var target: String
        var headers: [String: String]
        var body: Data

        var path: String { String(target.split(separator: "?").first ?? "") }
    }

    struct Response: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-http-server")
    private let lock = NSLock()
    private var received: [Request] = []
    private let handle: @Sendable (Request) -> Response
    private let answerEarly: @Sendable (Request) -> Response?

    var requests: [Request] { lock.withLock { received } }

    init(
        answerEarly: @escaping @Sendable (Request) -> Response? = { _ in nil },
        handle: @escaping @Sendable (Request) -> Response
    ) throws {
        self.handle = handle
        self.answerEarly = answerEarly
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            receive(on: connection, buffer: Data())
        }
        listener.start(queue: queue)
        ready.wait()
        guard listener.port != nil else { throw CocoaError(.featureUnsupported) }
    }

    var port: Int { Int(listener.port!.rawValue) }

    deinit {
        listener.cancel()
    }

    func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer += data }
            if let head = Self.parse(buffer, connection: connection, headOnly: true),
               let early = answerEarly(head) {
                lock.withLock { received.append(head) }
                send(early, on: connection)
            } else if let request = Self.parse(buffer, connection: connection, headOnly: false) {
                lock.withLock { received.append(request) }
                send(handle(request), on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receive(on: connection, buffer: buffer)
            }
        }
    }

    /// nil until the whole request (headers and body) has arrived.
    private static func parse(_ buffer: Data, connection: NWConnection, headOnly: Bool) -> Request? {
        guard let headerEnd = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = head[0].split(separator: " ")
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let rest = buffer[headerEnd.upperBound...]
        if headOnly {
            return Request(method: String(requestLine[0]), target: String(requestLine[1]), headers: headers, body: Data())
        }
        let body: Data
        if headers["transfer-encoding"]?.lowercased() == "chunked" {
            guard let decoded = decodeChunked(Data(rest)) else { return nil }
            body = decoded
        } else {
            let length = Int(headers["content-length"] ?? "0") ?? 0
            guard rest.count >= length else {
                if headers["expect"]?.lowercased() == "100-continue", rest.isEmpty {
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }
                return nil
            }
            body = Data(rest.prefix(length))
        }
        return Request(method: String(requestLine[0]), target: String(requestLine[1]), headers: headers, body: body)
    }

    private static func decodeChunked(_ data: Data) -> Data? {
        var body = Data()
        var index = data.startIndex
        while let lineEnd = data[index...].firstRange(of: Data("\r\n".utf8)) {
            guard let size = Int(String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self), radix: 16) else { return nil }
            if size == 0 { return body }
            let start = lineEnd.upperBound
            guard data.endIndex - start >= size + 2 else { return nil }
            body += data[start..<start + size]
            index = start + size + 2
        }
        return nil
    }

    private func send(_ response: Response, on connection: NWConnection) {
        guard response.status != 0 else { return }
        var head = "HTTP/1.1 \(response.status) Status\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n"
        for (name, value) in response.headers {
            head += "\(name): \(value)\r\n"
        }
        connection.send(content: Data((head + "\r\n").utf8) + response.body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
