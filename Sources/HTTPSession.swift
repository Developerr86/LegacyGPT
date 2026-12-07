import Foundation
import Network

/// Serves one decrypted HTTP/1.1 connection from WebKit for a rewritten host.
/// Requests are replayed upstream with URLSession (Apple's own network stack, so servers and
/// Cloudflare see the same TLS/HTTP2 client as Safari); JavaScript responses are lowered for
/// iOS 15 before being returned. WebSocket upgrades are relayed byte-for-byte over a fresh TLS
/// connection.
final class HTTPSession {
    private let conn: NWConnection
    private let host: String
    private weak var proxy: RewriteProxy?
    private let queue: DispatchQueue
    private var buffer = Data()
    private var closed = false

    struct Request {
        var method = ""
        var target = ""
        var headers: [(String, String)] = []
        var rawHead = Data()
        var body = Data()
        func header(_ name: String) -> String? {
            headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
        }
    }

    init(connection: NWConnection, host: String, proxy: RewriteProxy, queue: DispatchQueue) {
        conn = connection
        self.host = host
        self.proxy = proxy
        self.queue = queue
    }

    func start() {
        // The connection's state handler holds the session strongly; the cycle is broken once the
        // connection fails or is cancelled.
        conn.stateUpdateHandler = { state in
            switch state {
            case .failed(let e):
                Logger.shared.log("proxy", "TLS session \(self.host) failed: \(e)")
                self.closed = true
                self.conn.stateUpdateHandler = nil
            case .cancelled:
                self.closed = true
                self.conn.stateUpdateHandler = nil
            default: break
            }
        }
        conn.start(queue: queue)
        nextRequest()
    }

    private func close() {
        closed = true
        conn.cancel()
    }

    // MARK: request parsing

    private func nextRequest() {
        if let req = parse() { handle(req); return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self = self else { return }
            if let d = data { self.buffer.append(d) }
            if let req = self.parse() { self.handle(req) }
            else if done || error != nil || self.buffer.count > 64 << 20 { self.close() }
            else { self.nextRequest() }
        }
    }

    private func parse() -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headText = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = headText.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { close(); return nil }
        var req = Request()
        req.method = String(first[0])
        req.target = String(first[1])
        for line in lines {
            guard let c = line.firstIndex(of: ":") else { continue }
            req.headers.append((String(line[..<c]), line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)))
        }
        var cursor = end.upperBound
        if req.header("transfer-encoding")?.lowercased().contains("chunked") == true {
            var body = Data()
            while true {
                guard let lineEnd = buffer[cursor...].range(of: Data("\r\n".utf8)) else { return nil }
                let sizeText = String(decoding: buffer[cursor..<lineEnd.lowerBound], as: UTF8.self).split(separator: ";").first ?? "0"
                guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else { close(); return nil }
                let dataStart = lineEnd.upperBound
                if size == 0 {
                    guard let trailerEnd = buffer[dataStart...].range(of: Data("\r\n".utf8)) else { return nil }
                    cursor = trailerEnd.upperBound
                    break
                }
                guard buffer.endIndex - dataStart >= size + 2 else { return nil }
                body.append(buffer[dataStart..<(dataStart + size)])
                cursor = dataStart + size + 2
            }
            req.body = body
        } else if let len = Int(req.header("content-length") ?? "0"), len > 0 {
            guard buffer.endIndex - cursor >= len else { return nil }
            req.body = buffer[cursor..<(cursor + len)]
            cursor += len
        }
        req.rawHead = buffer[buffer.startIndex..<end.upperBound]
        buffer = Data(buffer[cursor...])
        return req
    }

    // MARK: dispatch

    static var verbose = false

    private func handle(_ req: Request) {
        if Self.verbose { Logger.shared.log("proxy", "req \(req.method) \(host)\(req.target.prefix(100)) body=\(req.body.count)") }
        if req.target.hasPrefix("/__wc/") {
            serveLocal(req)
        } else if req.header("upgrade")?.lowercased() == "websocket" {
            relayWebSocket(req)
        } else {
            forward(req)
        }
    }

    /// Endpoints for css-compat.js, answered by the app itself on the rewritten host.
    private func serveLocal(_ req: Request) {
        let keepAlive = req.header("connection")?.lowercased() != "close"
        var status = 200
        var type = "application/json"
        var body = Data()
        let path = req.target.components(separatedBy: "?").first ?? req.target
        switch (req.method, path) {
        case ("GET", "/__wc/registry.json"):
            body = CSSRegistry.shared.json()
        case ("POST", "/__wc/css"):
            type = "text/css; charset=utf-8"
            body = JSTransformer.shared.transformCSSNow(req.body)
        case ("OPTIONS", _):
            status = 204
        default:
            status = 404
        }
        let origin = req.header("origin") ?? "*"
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : status == 204 ? "No Content" : "Not Found")\r\n"
        head += "Content-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n"
        head += "Access-Control-Allow-Origin: \(origin)\r\nAccess-Control-Allow-Methods: GET, POST\r\nAccess-Control-Allow-Headers: content-type\r\nVary: Origin\r\n"
        head += "Connection: keep-alive\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .idempotent)
        finish(keepAlive: keepAlive)
    }

    private func relayWebSocket(_ req: Request) {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let upstream = NWConnection(host: NWEndpoint.Host(host), port: 443, using: NWParameters(tls: tls))
        var started = false
        upstream.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                guard !started else { return }
                started = true
                var first = req.rawHead
                first.append(req.body)
                first.append(self.buffer)
                self.buffer.removeAll()
                Logger.shared.log("proxy", "ws relay \(self.host)\(req.target.prefix(80))")
                upstream.send(content: first, completion: .contentProcessed { _ in Pipe.connect(self.conn, upstream) })
            case .failed(let e):
                if !started { Logger.shared.log("proxy", "ws upstream failed \(e)"); self.close() }
            default: break
            }
        }
        upstream.start(queue: queue)
    }

    private static let skipRequestHeaders: Set<String> = [
        "host", "connection", "proxy-connection", "keep-alive", "te", "trailer", "transfer-encoding",
        "upgrade", "content-length", "accept-encoding", "expect",
    ]
    private static let skipResponseHeaders: Set<String> = [
        "content-encoding", "content-length", "transfer-encoding", "connection", "keep-alive", "alt-svc", "set-cookie",
    ]

    private func forward(_ req: Request) {
        guard let proxy = proxy, let url = URL(string: "https://\(host)\(req.target)") else { close(); return }
        var r = URLRequest(url: url)
        r.httpMethod = req.method
        r.httpShouldHandleCookies = false
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.timeoutInterval = 600
        for (k, v) in req.headers where !Self.skipRequestHeaders.contains(k.lowercased()) {
            r.addValue(v, forHTTPHeaderField: k)
        }
        if !req.body.isEmpty { r.httpBody = req.body }

        let keepAlive = req.header("connection")?.lowercased() != "close"
        let noBody = req.method == "HEAD"
        let started = Date()
        var response: HTTPURLResponse?
        var transformBody: Data?   // non-nil while collecting a JS response to rewrite
        var headSent = false
        var isCSS = false

        proxy.forwarder.start(r, Forwarder.Handler(
            onResponse: { [weak self] resp in
                self?.queue.async {
                    guard let self = self, !self.closed else { return }
                    response = resp
                    if Self.verbose { Logger.shared.log("proxy", "resp \(resp.statusCode) \(url.path.suffix(60)) \(resp.value(forHTTPHeaderField: "Content-Type") ?? "")") }
                    let type = (resp.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    if req.method == "GET", resp.statusCode == 200,
                       type.contains("javascript") || type.contains("ecmascript") || type.contains("text/css") {
                        isCSS = type.contains("text/css")
                        transformBody = Data()
                    } else {
                        let bodyless = noBody || resp.statusCode == 204 || resp.statusCode == 304 || resp.statusCode < 200
                        self.conn.send(content: self.head(resp, url: url, length: bodyless ? 0 : nil), completion: .idempotent)
                        headSent = true
                        if resp.statusCode >= 400 {
                            Logger.shared.log("proxy", "\(req.method) \(self.host)\(url.path) -> \(resp.statusCode)")
                        }
                    }
                }
            },
            onData: { [weak self] data in
                self?.queue.async {
                    guard let self = self, !self.closed else { return }
                    if transformBody != nil { transformBody!.append(data); return }
                    guard headSent, !data.isEmpty else { return }
                    var chunk = Data(String(data.count, radix: 16).utf8)
                    chunk.append(Data("\r\n".utf8)); chunk.append(data); chunk.append(Data("\r\n".utf8))
                    self.conn.send(content: chunk, completion: .idempotent)
                }
            },
            onComplete: { [weak self] error in
                self?.queue.async {
                    guard let self = self, !self.closed else { return }
                    if let error = error {
                        Logger.shared.log("proxy", "\(req.method) \(url.absoluteString.prefix(120)) failed: \(error.localizedDescription)")
                        if headSent { self.close(); return }   // mid-stream failure: drop the connection
                        let msg = Data("proxy error: \(error.localizedDescription)\n".utf8)
                        self.conn.send(content: Data("HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nContent-Length: \(msg.count)\r\n\r\n".utf8) + msg, completion: .idempotent)
                        self.finish(keepAlive: keepAlive)
                        return
                    }
                    if let body = transformBody, let resp = response {
                        let run = isCSS ? JSTransformer.shared.transformCSS : JSTransformer.shared.transform
                        run(body, url.path) { out in
                            self.queue.async {
                                guard !self.closed else { return }
                                self.conn.send(content: self.head(resp, url: url, length: out.count) + out, completion: .idempotent)
                                self.finish(keepAlive: keepAlive)
                            }
                        }
                        return
                    }
                    let bodyless = noBody || (response.map { $0.statusCode == 204 || $0.statusCode == 304 || $0.statusCode < 200 } ?? true)
                    if !bodyless { self.conn.send(content: Data("0\r\n\r\n".utf8), completion: .idempotent) }
                    if Date().timeIntervalSince(started) > 20 {
                        Logger.shared.log("proxy", "long request \(req.method) \(url.path) \(Int(Date().timeIntervalSince(started)))s")
                    }
                    self.finish(keepAlive: keepAlive)
                }
            }))
    }

    private func finish(keepAlive: Bool) {
        if keepAlive { nextRequest() } else { close() }
    }

    /// Response head for WebKit. `length` nil means chunked.
    private func head(_ resp: HTTPURLResponse, url: URL, length: Int?) -> Data {
        var s = "HTTP/1.1 \(resp.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: resp.statusCode).capitalized)\r\n"
        for (k, v) in resp.allHeaderFields {
            guard let k = k as? String, let v = v as? String, !Self.skipResponseHeaders.contains(k.lowercased()) else { continue }
            s += "\(k): \(v.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " "))\r\n"
        }
        if let raw = resp.value(forHTTPHeaderField: "Set-Cookie") {
            for c in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": raw], for: url) {
                s += "Set-Cookie: \(Self.serialize(c))\r\n"
            }
        }
        if let length = length { s += "Content-Length: \(length)\r\n" } else { s += "Transfer-Encoding: chunked\r\n" }
        s += "Connection: keep-alive\r\n\r\n"
        return Data(s.utf8)
    }

    private static let cookieDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()

    static func serialize(_ c: HTTPCookie) -> String {
        var s = "\(c.name)=\(c.value); Path=\(c.path)"
        if c.domain.hasPrefix(".") { s += "; Domain=\(c.domain)" }
        if let e = c.expiresDate { s += "; Expires=\(cookieDate.string(from: e))" }
        if c.isSecure { s += "; Secure" }
        if c.isHTTPOnly { s += "; HttpOnly" }
        if let ss = c.sameSitePolicy { s += "; SameSite=\(ss.rawValue)" }
        return s
    }
}

/// One URLSession for all upstream requests, with per-task callbacks.
final class Forwarder: NSObject, URLSessionDataDelegate {
    struct Handler {
        let onResponse: (HTTPURLResponse) -> Void
        let onData: (Data) -> Void
        let onComplete: (Error?) -> Void
    }

    private var handlers: [Int: Handler] = [:]
    private let lock = NSLock()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 6 * 3600
        cfg.httpMaximumConnectionsPerHost = 12
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        return URLSession(configuration: cfg, delegate: self, delegateQueue: q)
    }()

    func start(_ request: URLRequest, _ handler: Handler) {
        let task = session.dataTask(with: request)
        lock.lock(); handlers[task.taskIdentifier] = handler; lock.unlock()
        task.resume()
    }

    private func handler(_ task: URLSessionTask) -> Handler? {
        lock.lock(); defer { lock.unlock() }
        return handlers[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse { handler(dataTask)?.onResponse(http) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handler(dataTask)?.onData(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let h = handlers.removeValue(forKey: task.taskIdentifier); lock.unlock()
        h?.onComplete(error)
    }

    // Hand redirects back to WebKit instead of following them here.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
