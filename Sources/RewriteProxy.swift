import Foundation
import Network
import Security

/// In-app HTTPS proxy that WebKit is pointed at (via WKWebsiteDataStore's private proxy SPI).
///
/// * Hosts in `rewriteHosts` are TLS-terminated with the bundled certificate (trusted only by this
///   app's web view through `_allowTLSCertificateChain:forHost:`) and served by `HTTPSession`,
///   which forwards requests with URLSession and lowers JavaScript responses for iOS 15.
/// * Every other CONNECT is a blind TCP tunnel, so logins, APIs on other hosts, Cloudflare
///   challenges, uploads and websockets are untouched.
final class RewriteProxy {
    let port: UInt16
    let rewriteHosts: Set<String>
    private let identity: SecIdentity
    let certificateChain: [SecCertificate]
    private let queue = DispatchQueue(label: "wc.proxy")
    private var listener: NWListener?
    private var terminators: [String: TLSTerminator] = [:]
    let forwarder = Forwarder()
    private var seenHosts = Set<String>()

    init?(port: UInt16, rewriteHosts: [String]) {
        guard let p12URL = Bundle.main.url(forResource: "mitm", withExtension: "p12"),
              let p12 = try? Data(contentsOf: p12URL) else {
            Logger.shared.log("proxy", "mitm.p12 missing from bundle")
            return nil
        }
        var items: CFArray?
        let status = SecPKCS12Import(p12 as CFData, [kSecImportExportPassphrase as String: "webchatshell"] as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let idRef = first[kSecImportItemIdentity as String] else {
            Logger.shared.log("proxy", "PKCS12 import failed \(status)")
            return nil
        }
        let identity = idRef as! SecIdentity
        var chain: [SecCertificate] = []
        var leaf: SecCertificate?
        if SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf = leaf { chain.append(leaf) }
        for c in (first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? [] where !chain.contains(where: { CFEqual($0, c) }) {
            chain.append(c)
        }
        self.identity = identity
        self.certificateChain = chain
        self.port = port
        self.rewriteHosts = Set(rewriteHosts.map { $0.lowercased() })
    }

    /// Starts listening on 127.0.0.1:port; calls `ready` once (on the main queue) when accepting.
    func start(ready: @escaping (Bool) -> Void) {
        stop()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        guard let l = try? NWListener(using: params) else {
            Logger.shared.log("proxy", "cannot create listener on \(port)")
            DispatchQueue.main.async { ready(false) }
            return
        }
        var reported = false
        l.stateUpdateHandler = { state in
            switch state {
            case .ready:
                Logger.shared.log("proxy", "listening on 127.0.0.1:\(self.port), rewriting \(self.rewriteHosts.sorted())")
                if !reported { reported = true; DispatchQueue.main.async { ready(true) } }
            case .failed(let e):
                Logger.shared.log("proxy", "listener failed \(e); retrying")
                // Port still held by a previous instance (reinstall/relaunch): retry; WebKit is bound to this port.
                let pending: (Bool) -> Void = reported ? { _ in } : ready
                reported = true
                self.queue.asyncAfter(deadline: .now() + 1.5) { [weak self, weak l] in
                    guard let self = self, let l = l, self.listener === l else { return }
                    self.start(ready: pending)
                }
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for t in terminators.values { t.stop() }
        terminators.removeAll()
    }

    // MARK: CONNECT front end

    private func accept(_ client: NWConnection) {
        client.start(queue: queue)
        readHead(client, buffer: Data())
    }

    private func readHead(_ client: NWConnection, buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self = self else { return }
            var buf = buffer
            if let d = data { buf.append(d) }
            guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil || buf.count > 65536 { client.cancel() } else { self.readHead(client, buffer: buf) }
                return
            }
            let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
            let leftover = buf[end.upperBound...]
            let parts = (head.components(separatedBy: "\r\n").first ?? "").split(separator: " ")
            guard parts.count >= 2, parts[0] == "CONNECT" else {
                Logger.shared.log("proxy", "non-CONNECT request: \(head.prefix(80))")
                client.send(content: Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in client.cancel() })
                return
            }
            let target = String(parts[1])
            let hostPort = target.split(separator: ":")
            let host = String(hostPort.first ?? "").lowercased()
            let port = UInt16(hostPort.count > 1 ? String(hostPort[1]) : "443") ?? 443
            if self.seenHosts.insert(host).inserted {
                Logger.shared.log("proxy", "CONNECT \(host):\(port) \(self.rewriteHosts.contains(host) ? "(rewrite)" : "(tunnel)")")
            }
            if port == 443, self.rewriteHosts.contains(host) {
                self.terminator(for: host) { localPort in
                    guard let localPort = localPort else { client.cancel(); return }
                    self.splice(client, leftover: Data(leftover), toHost: "127.0.0.1", port: localPort, label: "mitm \(host)")
                }
            } else {
                self.splice(client, leftover: Data(leftover), toHost: host, port: port, label: "tunnel \(host)")
            }
        }
    }

    private func terminator(for host: String, completion: @escaping (UInt16?) -> Void) {
        if let t = terminators[host] {
            t.whenReady(completion)
            return
        }
        let t = TLSTerminator(host: host, identity: identity, proxy: self, queue: queue)
        terminators[host] = t
        t.whenReady(completion)
        t.start()
    }

    /// Answers the CONNECT with 200 once the upstream side is connected, then pipes bytes both ways.
    private func splice(_ client: NWConnection, leftover: Data, toHost host: String, port: UInt16, label: String) {
        let upstream = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        var answered = false
        upstream.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard !answered else { return }
                answered = true
                client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { _ in
                    if !leftover.isEmpty { upstream.send(content: leftover, completion: .contentProcessed { _ in }) }
                    Pipe.connect(client, upstream)
                })
            case .failed(let e), .waiting(let e):
                guard !answered else { upstream.cancel(); return }
                answered = true
                Logger.shared.log("proxy", "\(label) connect failed: \(e)")
                client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in client.cancel() })
                upstream.cancel()
            default: break
            }
        }
        upstream.start(queue: queue)
    }
}

/// Bidirectional byte pump between two connections; closing either side closes both.
enum Pipe {
    static func connect(_ a: NWConnection, _ b: NWConnection) {
        pump(from: a, to: b)
        pump(from: b, to: a)
    }

    private static func pump(from src: NWConnection, to dst: NWConnection) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, done, error in
            if let data = data, !data.isEmpty {
                dst.send(content: data, completion: .contentProcessed { sendError in
                    if sendError != nil { src.cancel(); dst.cancel(); return }
                    if done || error != nil { dst.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent); return }
                    pump(from: src, to: dst)
                })
            } else if done || error != nil {
                dst.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    src.cancel(); dst.cancel()
                })
            } else {
                pump(from: src, to: dst)
            }
        }
    }
}

/// A loopback TLS server presenting the bundled certificate for one rewritten host.
final class TLSTerminator {
    let host: String
    private let identity: SecIdentity
    private weak var proxy: RewriteProxy?
    private let queue: DispatchQueue
    private var listener: NWListener?
    private var port: UInt16?
    private var waiters: [(UInt16?) -> Void] = []
    private var failed = false

    init(host: String, identity: SecIdentity, proxy: RewriteProxy, queue: DispatchQueue) {
        self.host = host
        self.identity = identity
        self.proxy = proxy
        self.queue = queue
    }

    func whenReady(_ cb: @escaping (UInt16?) -> Void) {
        if let p = port { cb(p) } else if failed { cb(nil) } else { waiters.append(cb) }
    }

    func start() {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        // Present leaf + CA so clients can build a chain to our (untrusted) root; WebKit's HSTS override needs that.
        var chainCerts: [SecCertificate] = []
        if let p = proxy { chainCerts = p.certificateChain }
        let secId = chainCerts.count > 1
            ? sec_identity_create_with_certificates(identity, chainCerts as CFArray)
            : sec_identity_create(identity)
        sec_protocol_options_set_local_identity(sec, secId!)
        sec_protocol_options_add_tls_application_protocol(sec, "http/1.1")
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: params) else { finish(nil); return }
        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .ready: self?.finish(l?.port?.rawValue)
            case .failed(let e):
                Logger.shared.log("proxy", "TLS listener for \(self?.host ?? "?") failed: \(e)")
                self?.finish(nil)
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self = self, let proxy = self.proxy else { conn.cancel(); return }
            HTTPSession(connection: conn, host: self.host, proxy: proxy, queue: self.queue).start()
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func finish(_ p: UInt16?) {
        port = p
        failed = p == nil
        let w = waiters
        waiters.removeAll()
        w.forEach { $0(p) }
    }
}
