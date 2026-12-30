// SPDX-License-Identifier: MPL-2.0
// StubServer: a small POSIX HTTP/1.1 server for tests, listening on 127.0.0.1
// with an operating-system assigned port, one thread per connection.
import Darwin
import Foundation

/// One query item of a request received by a `StubServer`.
public struct StubQueryItem: Sendable, Hashable {
    /// The decoded name.
    public let name: String
    /// The decoded value, or the empty string when the item has no `=`.
    public let value: String

    /// Creates a query item.
    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// One HTTP request received by a `StubServer`.
public struct StubRequest: Sendable {
    /// The HTTP method as sent by the client.
    public let method: String
    /// The raw request target, path and query together.
    public let target: String
    /// The request path without the query string.
    public let path: String
    /// The parsed query items, in the order sent.
    public let query: [StubQueryItem]
    /// The request headers, keyed by lowercased name.
    public let headers: [String: String]
    /// The request body.
    public let body: Data

    /// Creates a request description.
    public init(
        method: String,
        target: String,
        path: String,
        query: [StubQueryItem],
        headers: [String: String],
        body: Data
    ) {
        self.method = method
        self.target = target
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }

    /// The value of a header, keyed case-insensitively.
    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    /// The decoded value of the first query item with the given name.
    public func queryValue(_ name: String) -> String? {
        query.first { $0.name == name }?.value
    }

    /// The body decoded as UTF-8 text, when it is valid UTF-8.
    public var bodyString: String? {
        String(data: body, encoding: .utf8)
    }

    /// The body decoded as `application/x-www-form-urlencoded` pairs.
    public var formValues: [(name: String, value: String)] {
        guard let text = bodyString else { return [] }
        return Self.parseQuery(text)
    }

    /// Decodes an `&`-separated form or query string.
    static func parseQuery(_ text: String) -> [(name: String, value: String)] {
        text.split(separator: "&", omittingEmptySubsequences: true).map { item in
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = decode(String(parts[0]))
            let value = parts.count > 1 ? decode(String(parts[1])) : ""
            return (name, value)
        }
    }

    /// Percent-decodes a query or form component.
    private static func decode(_ text: String) -> String {
        let spaced = text.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
}

/// The response a `StubServer` handler returns for one request.
public struct StubResponse: Sendable {
    /// One piece of a chunked response body.
    public struct Chunk: Sendable {
        /// The bytes of the chunk.
        public let data: Data
        /// The delay before the chunk is written.
        public let delay: Duration

        /// Creates a chunk.
        public init(_ data: Data, delay: Duration = .zero) {
            self.data = data
            self.delay = delay
        }
    }

    /// The way the response body is written to the connection.
    public enum Body: Sendable {
        /// A complete body with a `Content-Length` header.
        case data(Data)
        /// A body sent with chunked transfer encoding, one chunk per entry.
        case chunks([Chunk])
        /// The given bytes, declared at length `declared`, then the connection is closed.
        case truncated(Data, declared: Int)
    }

    /// The HTTP status code.
    public var status: Int
    /// Additional response headers.
    public var headers: [String: String]
    /// The response body.
    public var body: Body

    /// Creates a response.
    public init(
        status: Int = 200,
        headers: [String: String] = [:],
        body: Body = .data(Data())
    ) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// A complete response with a data body.
    public static func data(
        _ data: Data,
        status: Int = 200,
        headers: [String: String] = [:]
    ) -> StubResponse {
        StubResponse(status: status, headers: headers, body: .data(data))
    }

    /// A complete response whose body is written in chunks.
    public static func chunks(
        _ chunks: [Chunk],
        status: Int = 200,
        headers: [String: String] = [:]
    ) -> StubResponse {
        StubResponse(status: status, headers: headers, body: .chunks(chunks))
    }

    /// A response whose body ends before its declared length.
    public static func truncated(
        _ data: Data,
        declared: Int,
        status: Int = 200,
        headers: [String: String] = [:]
    ) -> StubResponse {
        StubResponse(status: status, headers: headers, body: .truncated(data, declared: declared))
    }
}

/// A tiny HTTP/1.1 server on 127.0.0.1 that answers each request with a handler.
///
/// The server accepts one connection after another, handles every connection
/// on its own thread, and always closes the connection after the response.
public final class StubServer: @unchecked Sendable {
    /// A thread-safe log of received requests.
    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [StubRequest] = []

        /// Appends one request.
        func append(_ request: StubRequest) {
            lock.lock()
            items.append(request)
            lock.unlock()
        }

        /// A snapshot of the requests so far.
        var snapshot: [StubRequest] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    /// The socket helpers shared by the listener and connection threads.
    private enum Socket {
        /// Closes a socket after shutting it down.
        static func close(_ fd: Int32) {
            _ = shutdown(fd, Int32(SHUT_RDWR))
            _ = Darwin.close(fd)
        }

        /// Configures a socket to not raise `SIGPIPE` when the peer has closed.
        static func disableSigpipe(_ fd: Int32) {
            var one: Int32 = 1
            _ = setsockopt(
                fd,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &one,
                socklen_t(MemoryLayout<Int32>.size)
            )
        }

        /// Writes all bytes to a blocking socket, returning false on failure.
        static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
            data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var sent = 0
                let total = raw.count
                while sent < total {
                    let result = send(fd, base.advanced(by: sent), total - sent, 0)
                    if result < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if result == 0 { return false }
                    sent += result
                }
                return true
            }
        }

        /// Suspends the current thread for a duration.
        static func sleep(_ duration: Duration) {
            let components = duration.components
            let seconds = Double(components.seconds)
                + Double(components.attoseconds) * 1e-18
            guard seconds > 0 else { return }
            let microseconds = UInt32(min(seconds * 1_000_000, Double(UInt32.max)))
            usleep(microseconds)
        }

        /// The reason phrase for an HTTP status code.
        static func reason(for status: Int) -> String {
            switch status {
            case 100: return "Continue"
            case 200: return "OK"
            case 201: return "Created"
            case 204: return "No Content"
            case 206: return "Partial Content"
            case 301: return "Moved Permanently"
            case 302: return "Found"
            case 303: return "See Other"
            case 304: return "Not Modified"
            case 307: return "Temporary Redirect"
            case 308: return "Permanent Redirect"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 403: return "Forbidden"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            case 409: return "Conflict"
            case 413: return "Content Too Large"
            case 415: return "Unsupported Media Type"
            case 422: return "Unprocessable Content"
            case 429: return "Too Many Requests"
            case 500: return "Internal Server Error"
            case 502: return "Bad Gateway"
            case 503: return "Service Unavailable"
            default: return "Status"
            }
        }
    }

    private let handler: @Sendable (StubRequest) -> StubResponse
    private let log = RequestLog()
    private let listenLock = NSLock()
    private var listenFD: Int32 = -1

    /// The base URL of the server, on `127.0.0.1` with its assigned port.
    public let baseURL: URL
    /// The port the server listens on.
    public let port: UInt16

    /// Starts a server on an operating-system assigned port.
    ///
    /// - Parameter handler: Called once per request on the connection's thread.
    public init(handler: @escaping @Sendable (StubRequest) -> StubResponse) {
        self.handler = handler

        let listener = socket(AF_INET, SOCK_STREAM, 0)
        precondition(listener >= 0, "StubServer could not create a socket")
        Socket.disableSigpipe(listener)

        var reuse: Int32 = 1
        _ = setsockopt(
            listener,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(listener, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bindResult == 0, "StubServer could not bind to 127.0.0.1")
        precondition(listen(listener, 16) == 0, "StubServer could not listen")

        var bound = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                getsockname(listener, socketAddress, &boundLength)
            }
        }
        precondition(nameResult == 0, "StubServer could not read its bound address")
        let assignedPort = UInt16(bigEndian: bound.sin_port)
        self.port = assignedPort
        self.baseURL = URL(string: "http://127.0.0.1:\(assignedPort)")!

        listenLock.lock()
        listenFD = listener
        listenLock.unlock()

        let requestLog = log
        Thread.detachNewThread {
            Self.acceptLoop(listener, handler: handler, log: requestLog)
        }
    }

    /// The requests received so far, in arrival order.
    public var requests: [StubRequest] {
        log.snapshot
    }

    /// Stops accepting connections and closes the listening socket.
    ///
    /// Connections that are already open finish writing their response, or
    /// end when the peer closes them.
    public func stop() {
        listenLock.lock()
        let fd = listenFD
        listenFD = -1
        listenLock.unlock()
        if fd >= 0 {
            Socket.close(fd)
        }
    }

    deinit {
        stop()
    }

    /// Accepts connections until the listener is closed.
    private static func acceptLoop(
        _ listener: Int32,
        handler: @escaping @Sendable (StubRequest) -> StubResponse,
        log: RequestLog
    ) {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            Socket.disableSigpipe(client)
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            _ = setsockopt(
                client,
                SOL_SOCKET,
                SO_RCVTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            )
            _ = setsockopt(
                client,
                SOL_SOCKET,
                SO_SNDTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            )
            Thread.detachNewThread { [handler, log] in
                Self.handleConnection(
                    client,
                    handler: handler,
                    log: log
                )
            }
        }
    }

    /// Reads one request, writes one response, and closes the connection.
    private static func handleConnection(
        _ fd: Int32,
        handler: @escaping @Sendable (StubRequest) -> StubResponse,
        log: RequestLog
    ) {
        defer { Socket.close(fd) }
        guard let request = readRequest(fd) else { return }
        log.append(request)
        let response = handler(request)
        writeResponse(fd, response)
    }

    /// Reads the request line, headers and body from a connection.
    private static func readRequest(_ fd: Int32) -> StubRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let separator = Data("\r\n\r\n".utf8)
        var headerRange: Range<Data.Index>?

        while headerRange == nil {
            let count = chunk.withUnsafeMutableBytes { raw in
                recv(fd, raw.baseAddress, raw.count, 0)
            }
            if count <= 0 {
                if count < 0 && errno == EINTR { continue }
                return nil
            }
            if buffer.isEmpty, let first = chunk.first, first < 0x41 || first > 0x5A {
                return nil
            }
            buffer.append(contentsOf: chunk[0..<count])
            if let range = buffer.range(of: separator) {
                headerRange = range
            } else if buffer.count > 1_000_000 {
                return nil
            }
        }
        guard let range = headerRange else { return nil }

        let headData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
        guard let head = String(data: headData, encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }

        if headers["expect"]?.lowercased() == "100-continue" {
            _ = Socket.sendAll(fd, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }

        var body = Data(buffer[buffer.index(after: range.upperBound - 1)...])
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        if contentLength > 1_000_000 {
            return nil
        }
        while body.count < contentLength {
            let count = chunk.withUnsafeMutableBytes { raw in
                recv(fd, raw.baseAddress, raw.count, 0)
            }
            if count <= 0 {
                if count < 0 && errno == EINTR { continue }
                return nil
            }
            body.append(contentsOf: chunk[0..<count])
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        let path: String
        let queryText: String?
        if let questionMark = target.firstIndex(of: "?") {
            path = String(target[..<questionMark])
            queryText = String(target[target.index(after: questionMark)...])
        } else {
            path = target
            queryText = nil
        }
        let items = (queryText.map(StubRequest.parseQuery) ?? []).map {
            StubQueryItem(name: $0.name, value: $0.value)
        }

        return StubRequest(
            method: method,
            target: target,
            path: path,
            query: items,
            headers: headers,
            body: body
        )
    }

    /// Serializes and writes a response to a connection.
    private static func writeResponse(_ fd: Int32, _ response: StubResponse) {
        var headers = response.headers
        if !headers.keys.contains(where: { $0.lowercased() == "connection" }) {
            headers["Connection"] = "close"
        }

        var head = "HTTP/1.1 \(response.status) \(Socket.reason(for: response.status))\r\n"
        var payload: Data
        switch response.body {
        case .data(let data):
            if response.status != 204, response.status != 304 {
                if !headers.keys.contains(where: { $0.lowercased() == "content-length" }) {
                    headers["Content-Length"] = String(data.count)
                }
                payload = data
            } else {
                payload = Data()
            }
        case .chunks:
            headers = headers.filter { $0.key.lowercased() != "content-length" }
            headers["Transfer-Encoding"] = "chunked"
            payload = Data()
        case .truncated(let data, let declared):
            headers["Content-Length"] = String(declared)
            payload = data
        }
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        guard Socket.sendAll(fd, Data(head.utf8)) else { return }

        switch response.body {
        case .data:
            _ = Socket.sendAll(fd, payload)
        case .chunks(let chunks):
            for chunk in chunks {
                Socket.sleep(chunk.delay)
                let sizeLine = String(chunk.data.count, radix: 16) + "\r\n"
                guard Socket.sendAll(fd, Data(sizeLine.utf8)) else { return }
                guard Socket.sendAll(fd, chunk.data) else { return }
                guard Socket.sendAll(fd, Data("\r\n".utf8)) else { return }
            }
            _ = Socket.sendAll(fd, Data("0\r\n\r\n".utf8))
        case .truncated:
            _ = Socket.sendAll(fd, payload)
        }
    }
}
