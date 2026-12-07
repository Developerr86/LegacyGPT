import Foundation
import CryptoKit

/// Lowers site JavaScript to what iOS 15 JavaScriptCore can run (esbuild via libwctransform.a).
/// Results are cached on disk by the SHA-256 of the original source.
final class JSTransformer {
    static let shared = JSTransformer()
    /// Bump when transform options change; the app clears WebKit's HTTP cache when this changes.
    static let version = "2"

    private let cacheDir: URL
    private let queue = DispatchQueue(label: "wc.transform", attributes: .concurrent)
    private let limiter = DispatchSemaphore(value: 2)

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        cacheDir = caches.appendingPathComponent("wc-js-v\(JSTransformer.version)", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    func transform(_ source: Data, label: String, completion: @escaping (Data) -> Void) {
        guard !source.isEmpty else { completion(source); return }
        queue.async { [self] in
            let key = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
            let cached = cacheDir.appendingPathComponent(key + ".js")
            if let hit = try? Data(contentsOf: cached) {
                completion(hit)
                return
            }
            limiter.wait()
            let start = Date()
            let result = Self.run(source)
            limiter.signal()
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            switch result {
            case .success(let out):
                try? out.write(to: cached, options: .atomic)
                Logger.shared.log("xform", "\(label) \(source.count / 1024)KB -> \(out.count / 1024)KB in \(ms)ms")
                completion(out)
            case .failure(let msg):
                Logger.shared.log("xform", "FAILED \(label): \(msg.prefix(500)) — serving original")
                completion(source)
            }
        }
    }

    private enum Outcome { case success(Data), failure(String) }

    private static func run(_ source: Data) -> Outcome {
        var outPtr: UnsafeMutablePointer<CChar>?
        var outLen: Int32 = 0
        let rc = source.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Int32 in
            let p = UnsafeMutablePointer(mutating: buf.bindMemory(to: CChar.self).baseAddress!)
            return WCTransformJS(p, Int32(buf.count), 0, &outPtr, &outLen)
        }
        guard let ptr = outPtr else { return .failure("no output") }
        let data = Data(bytes: ptr, count: Int(outLen))
        WCFree(ptr)
        return rc == 0 ? .success(data) : .failure(String(decoding: data, as: UTF8.self))
    }

    /// Lowers a stylesheet; the container-query / color-mix registry is merged into CSSRegistry.
    func transformCSS(_ source: Data, label: String, completion: @escaping (Data) -> Void) {
        guard !source.isEmpty else { completion(source); return }
        queue.async { [self] in
            let key = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
            let cached = cacheDir.appendingPathComponent(key + ".css")
            let cachedReg = cacheDir.appendingPathComponent(key + ".reg.json")
            if let hit = try? Data(contentsOf: cached), let reg = try? Data(contentsOf: cachedReg) {
                CSSRegistry.shared.merge(reg)
                completion(hit)
                return
            }
            let start = Date()
            let (css, reg) = Self.runCSS(source)
            try? css.write(to: cached, options: .atomic)
            try? reg.write(to: cachedReg, options: .atomic)
            CSSRegistry.shared.merge(reg)
            Logger.shared.log("xform", "css \(label) \(source.count / 1024)KB -> \(css.count / 1024)KB in \(Int(Date().timeIntervalSince(start) * 1000))ms")
            completion(css)
        }
    }

    /// Synchronous variant for small inline <style> blocks posted by css-compat.js.
    func transformCSSNow(_ source: Data) -> Data {
        let (css, reg) = Self.runCSS(source)
        CSSRegistry.shared.merge(reg)
        return css
    }

    private static func runCSS(_ source: Data) -> (Data, Data) {
        var outPtr: UnsafeMutablePointer<CChar>?, regPtr: UnsafeMutablePointer<CChar>?
        var outLen: Int32 = 0, regLen: Int32 = 0
        _ = source.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Int32 in
            let p = UnsafeMutablePointer(mutating: buf.bindMemory(to: CChar.self).baseAddress!)
            return WCTransformCSS(p, Int32(buf.count), &outPtr, &outLen, &regPtr, &regLen)
        }
        var css = source, reg = Data("{}".utf8)
        if let o = outPtr { css = Data(bytes: o, count: Int(outLen)); WCFree(o) }
        if let r = regPtr { reg = Data(bytes: r, count: Int(regLen)); WCFree(r) }
        return (css, reg)
    }

    func clearCache() {
        let parent = cacheDir.deletingLastPathComponent()
        for item in (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent.hasPrefix("wc-js-") {
            try? FileManager.default.removeItem(at: item)
        }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }
}

/// Union of all container-query / color-mix registries seen so far (persisted), served to
/// css-compat.js at https://<rewrite host>/__wc/registry.json.
final class CSSRegistry {
    static let shared = CSSRegistry()
    private let lock = NSLock()
    private var containers: [String: [String: Any]] = [:]
    private var queries: [String: [String: Any]] = [:]
    private var mixes: [String: [String: Any]] = [:]
    private let file: URL

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        file = caches.appendingPathComponent("wc-css-registry-v\(JSTransformer.version).json")
        if let d = try? Data(contentsOf: file) { merge(d, persist: false) }
    }

    func merge(_ data: Data, persist: Bool = true) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        lock.lock()
        var changed = false
        for c in obj["containers"] as? [[String: Any]] ?? [] {
            let key = "\(c["s"] ?? "")|\(c["n"] ?? "")|\(c["t"] ?? "")"
            if containers[key] == nil { containers[key] = c; changed = true }
        }
        for q in obj["queries"] as? [[String: Any]] ?? [] {
            if let t = q["t"] as? String, queries[t] == nil { queries[t] = q; changed = true }
        }
        for m in obj["mixes"] as? [[String: Any]] ?? [] {
            if let i = m["i"] as? String, mixes[i] == nil { mixes[i] = m; changed = true }
        }
        lock.unlock()
        if changed && persist { try? json().write(to: file, options: .atomic) }
    }

    func json() -> Data {
        lock.lock(); defer { lock.unlock() }
        let obj: [String: Any] = ["containers": Array(containers.values), "queries": Array(queries.values), "mixes": Array(mixes.values)]
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }
}
