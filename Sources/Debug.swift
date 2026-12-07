import UIKit
import WebKit

/// Keeps the last 8000 log lines in memory (served by DebugServer) and appends them to
/// Documents/web.log, which rotates at 2 MB.
final class Logger {
    static let shared = Logger()
    private let queue = DispatchQueue(label: "wc.logger")
    private let url: URL
    private let formatter: DateFormatter
    private var ring: [(seq: Int, line: String)] = []
    private var nextSeq = 1
    private let ringLimit = 8000

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        url = docs.appendingPathComponent("web.log")
        formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
    }

    func log(_ tag: String, _ message: String) {
        let stamp = formatter.string(from: Date())
        queue.async { [self] in
            let line = "\(stamp) \(tag) \(message)"
            ring.append((nextSeq, line))
            nextSeq += 1
            if ring.count > ringLimit { ring.removeFirst(ring.count - ringLimit) }
            appendToFile(line + "\n")
        }
    }

    /// Lines with seq >= from, plus the seq to ask for next time.
    func entries(from: Int) -> (lines: [String], next: Int) {
        queue.sync {
            let lines = ring.filter { $0.seq >= from }.map { "#\($0.seq) \($0.line)" }
            return (lines, nextSeq)
        }
    }

    func clear() {
        queue.async { [self] in
            ring.removeAll()
            try? FileManager.default.removeItem(at: url)
        }
    }

    func fileText() -> String {
        queue.sync { (try? String(contentsOf: url)) ?? "" }
    }

    private func appendToFile(_ text: String) {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 2_000_000 {
            let old = url.deletingLastPathComponent().appendingPathComponent("web.log.1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        guard let data = text.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            h.closeFile()
        } else {
            try? data.write(to: url)
        }
    }
}

/// Commands shared by the HTTP debug server and the in-app debug menu.
enum DebugCommands {
    static func run(_ cmd: String, on c: WebViewController, done: @escaping (String) -> Void) {
        let parts = cmd.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 1).map(String.init)
        guard let name = parts.first, let web = c.webView else { return done("no command") }
        let arg = parts.count > 1 ? parts[1] : ""
        Logger.shared.log("debug", "cmd \(name) \(arg.prefix(200))")
        switch name {
        case "reload":
            web.reload(); done("ok")
        case "load":
            guard let u = URL(string: arg) else { return done("bad url") }
            web.load(URLRequest(url: u)); done("ok")
        case "home":
            web.load(URLRequest(url: c.config.startURL)); done("ok")
        case "ua":
            UserDefaults.standard.set(arg.isEmpty || arg == "-" ? nil : arg, forKey: WebViewController.userAgentDefaultsKey)
            web.customUserAgent = c.currentUserAgent()
            web.reload()
            done("UA now \(web.customUserAgent ?? "(default)")")
        case "cleardata":
            // Wipes cookies (signs out), storage, caches and service workers for every site.
            web.configuration.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                    modifiedSince: .distantPast) {
                web.load(URLRequest(url: c.config.startURL)); done("website data cleared")
            }
        case "clearcache":
            // Keeps cookies and local storage, so the user stays signed in.
            let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
                                      WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeServiceWorkerRegistrations,
                                      WKWebsiteDataTypeOfflineWebApplicationCache]
            web.configuration.websiteDataStore.removeData(ofTypes: types, modifiedSince: .distantPast) {
                web.reload(); done("caches cleared")
            }
        case "clearjs":
            // Forget rewritten scripts (app cache + WebKit cache) so everything is re-fetched and re-lowered.
            JSTransformer.shared.clearCache()
            web.configuration.websiteDataStore.removeData(ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
                                                              WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeServiceWorkerRegistrations],
                                                    modifiedSince: .distantPast) {
                web.reload(); done("rewritten JS cache cleared")
            }
        case "proxytest":
            // Fetch a URL through the in-app proxy with URLSession and log the outcome / error chain.
            guard let proxy = c.proxy, let u = URL(string: arg.isEmpty ? "https://\(proxy.rewriteHosts.first ?? "")/" : arg) else { return done("no proxy") }
            ProxyProbe.shared.run(u, port: proxy.port, chain: proxy.certificateChain, done: done)
        case "composer":
            // composer on|off|focus|blur|type <text>|push
            guard let comp = c.composer else { return done("no composer") }
            let sub = arg.split(separator: " ", maxSplits: 1).map(String.init)
            switch sub.first ?? "" {
            case "on", "off":
                UserDefaults.standard.set(sub.first == "on", forKey: ComposerOverlay.defaultsKey)
                if sub.first == "off" { comp.hide() }
                web.evaluateJavaScript("window.__wcComposer && window.__wcComposer.report()", completionHandler: nil)
            case "focus": comp.textView.becomeFirstResponder()
            case "blur": comp.textView.resignFirstResponder()
            case "type":
                comp.textView.insertText(sub.count > 1 ? sub[1] : "")
            case "push": comp.push()
            default: break
            }
            done("\(comp.debugInfo)")
        case "clearlog":
            Logger.shared.clear(); done("ok")
        default:
            done("unknown command \(name)")
        }
    }
}

/// Debug helper: requests a URL via the local proxy, trusting only the proxy's own certificate.
final class ProxyProbe: NSObject, URLSessionDelegate {
    static let shared = ProxyProbe()
    private var chain: [SecCertificate] = []

    func run(_ url: URL, port: UInt16, chain: [SecCertificate], done: @escaping (String) -> Void) {
        self.chain = chain
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(port)]
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session.dataTask(with: url) { data, resp, err in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let msg = err.map { "error \($0)" } ?? "status \(status), \(data?.count ?? 0) bytes"
            Logger.shared.log("probe", "\(url.absoluteString): \(msg)")
            DispatchQueue.main.async { done(msg) }
            session.finishTasksAndInvalidate()
        }.resume()
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
        let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        let ours = chain.map { SecCertificateCopyData($0) as Data }
        if let leaf = leaf, ours.contains(SecCertificateCopyData(leaf) as Data) {
            Logger.shared.log("probe", "challenge: proxy cert presented, accepting")
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            Logger.shared.log("probe", "challenge: unexpected cert \(leaf.map { SecCertificateCopySubjectSummary($0) as String? ?? "?" } ?? "none")")
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
