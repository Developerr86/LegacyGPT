import UIKit
import WebKit
import Network

/// Tiny HTTP server for remote debugging over the LAN (see tools/dbg.sh on the Mac).
/// Every request must carry the build's token as `?t=<token>` or an `X-Token` header.
///
///   GET  /info          current URL, title, UA, build
///   GET  /log?from=N    log lines with seq >= N (first line "X-Next: <n>" tells the next N)
///   GET  /logfile       Documents/web.log
///   POST /eval          body = JS function body (async allowed; add `return`); JSON result
///   GET  /snap          PNG of the web view
///   POST /cmd           body = reload | home | load <url> | ua <str> | cleardata | clearcache | clearlog
///   GET  /cookies       cookie names/domains/expiry (no values)
final class DebugServer {
    private weak var controller: WebViewController?
    private var listener: NWListener?
    let port: UInt16
    private let token: String

    init?(controller: WebViewController) {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let token = info["WCDebugToken"] as? String, !token.isEmpty,
              let portNum = (info["WCDebugPort"] as? NSNumber)?.uint16Value ?? UInt16(info["WCDebugPort"] as? String ?? "")
        else { return nil }
        self.controller = controller
        self.token = token
        self.port = portNum
    }

    func start() {
        guard listener == nil, let p = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: p)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { [weak self, weak l] state in
                Logger.shared.log("debugsrv", "listener \(state)")
                if case .failed = state {
                    // Usually EADDRINUSE right after a reinstall; the old socket clears within seconds.
                    l?.cancel()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        guard let self = self, self.listener === l, UserDefaults.standard.bool(forKey: WebViewController.debugServerDefaultsKey) else { return }
                        self.listener = nil
                        self.start()
                    }
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            Logger.shared.log("debugsrv", "listen failed \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    var isRunning: Bool { listener != nil }

    // MARK: HTTP plumbing

    private struct Request {
        var method = "", path = "", query: [String: String] = [:], headers: [String: String] = [:], body = Data()
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: .main)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            var buf = buffer
            if let data = data { buf.append(data) }
            if let req = self.parse(buf) {
                self.handle(req) { status, type, body in self.respond(conn, status: status, type: type, body: body) }
            } else if isComplete || error != nil || buf.count > 8 << 20 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func parse(_ buf: Data) -> Request? {
        guard let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buf.subdata(in: buf.startIndex..<headerEnd.lowerBound), encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ").map(String.init)
        guard requestLine.count >= 2 else { return nil }
        var req = Request()
        req.method = requestLine[0]
        let comps = URLComponents(string: requestLine[1])
        req.path = comps?.path ?? requestLine[1]
        for item in comps?.queryItems ?? [] { req.query[item.name] = item.value ?? "" }
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            req.headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(req.headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEnd.upperBound
        guard buf.count - (bodyStart - buf.startIndex) >= length else { return nil }
        req.body = buf.subdata(in: bodyStart..<(bodyStart + length))
        return req
    }

    private func respond(_ conn: NWConnection, status: Int, type: String, body: Data, extra: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private typealias Reply = (Int, String, Data) -> Void

    private func handle(_ req: Request, reply: @escaping Reply) {
        guard req.query["t"] == token || req.headers["x-token"] == token else {
            return reply(403, "text/plain", Data("bad token\n".utf8))
        }
        guard let c = controller, let web = c.webView else { return reply(500, "text/plain", Data("no web view\n".utf8)) }
        let text: (String) -> Void = { reply(200, "text/plain; charset=utf-8", Data(($0 + "\n").utf8)) }
        switch (req.method, req.path) {
        case ("GET", "/info"):
            let info: [String: Any] = [
                "url": web.url?.absoluteString ?? "",
                "title": web.title ?? "",
                "ua": web.customUserAgent ?? "",
                "loading": web.isLoading,
                "bundle": Bundle.main.bundleIdentifier ?? "",
                "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
                "ios": UIDevice.current.systemVersion,
                "composer": c.composer?.debugInfo ?? [:],
                "statusBar": c.pageColor.map { $0.luminance < 0.5 ? "light text" : "dark text" } ?? "system default",
                "statusBarColor": c.pageColor.map { col -> String in
                    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                    col.getRed(&r, green: &g, blue: &b, alpha: &a)
                    return String(format: "#%02x%02x%02x", Int(r * 255), Int(g * 255), Int(b * 255))
                } ?? "fallback",
            ]
            let data = (try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            reply(200, "application/json", data)
        case ("GET", "/log"):
            let from = Int(req.query["from"] ?? "1") ?? 1
            let (lines, next) = Logger.shared.entries(from: from)
            let body = Data((lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).utf8)
            replyWithHeaders(reply, body: body, next: next)
        case ("GET", "/logfile"):
            text(Logger.shared.fileText())
        case ("POST", "/eval"):
            let code = String(data: req.body, encoding: .utf8) ?? ""
            let fnBody = code.contains("return") ? code : "return (\(code)\n)"
            let wrapped = """
            const __v = await (async () => {
            \(fnBody)
            })();
            if (__v === undefined) return 'undefined';
            try { const s = JSON.stringify(__v, null, 1); return s === undefined ? String(__v) : s; } catch (e) { return String(__v); }
            """
            web.callAsyncJavaScript(wrapped, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let v): text("\(v)")
                case .failure(let e):
                    let ns = e as NSError
                    let msg = ns.userInfo["WKJavaScriptExceptionMessage"] as? String ?? "\(e)"
                    reply(500, "text/plain", Data("JS error: \(msg)\n".utf8))
                }
            }
        case ("GET", "/snapview"):
            // The whole app screen, native overlays included (the /snap web snapshot can't show them).
            let r = UIGraphicsImageRenderer(bounds: c.view.bounds)
            let img = r.image { _ in c.view.drawHierarchy(in: c.view.bounds, afterScreenUpdates: false) }
            reply(200, "image/png", img.pngData() ?? Data())
        case ("GET", "/snap"):
            web.takeSnapshot(with: WKSnapshotConfiguration()) { image, error in
                if let png = image?.pngData() { reply(200, "image/png", png) }
                else { reply(500, "text/plain", Data("snapshot failed \(String(describing: error))\n".utf8)) }
            }
        case ("POST", "/cmd"):
            DebugCommands.run(String(data: req.body, encoding: .utf8) ?? "", on: c, done: text)
        case ("GET", "/cookies"):
            web.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                let lines = cookies.sorted { ($0.domain, $0.name) < ($1.domain, $1.name) }.map {
                    "\($0.domain)\t\($0.name)\tlen=\($0.value.count)\t\($0.isSecure ? "secure " : "")\($0.isHTTPOnly ? "httponly " : "")exp=\($0.expiresDate.map { "\($0)" } ?? "session")"
                }
                text(lines.joined(separator: "\n"))
            }
        default:
            reply(404, "text/plain", Data("not found\n".utf8))
        }
    }

    private func replyWithHeaders(_ reply: Reply, body: Data, next: Int) {
        var out = Data("X-Next: \(next)\n".utf8)
        out.append(body)
        reply(200, "text/plain; charset=utf-8", out)
    }
}

enum NetInfo {
    /// The Wi-Fi IPv4 address, shown in the debug menu.
    static func wifiAddress() -> String? {
        var addr: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard ifa.ifa_addr.pointee.sa_family == UInt8(AF_INET), String(cString: ifa.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(ifa.ifa_addr, socklen_t(ifa.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            addr = String(cString: host)
        }
        return addr
    }
}
