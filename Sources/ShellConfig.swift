import UIKit

/// Per-app settings, read from the WC* keys in Info.plist so one codebase builds both apps.
struct ShellConfig {
    let startURL: URL
    /// Host suffixes that stay inside the app. Everything else opens in Safari when tapped.
    let internalHosts: [String]
    let defaultUserAgent: String
    let backgroundColor: UIColor
    /// Hosts whose JavaScript is rewritten for iOS 15 by the in-app proxy.
    let rewriteHosts: [String]
    let proxyPort: UInt16

    static func load() -> ShellConfig {
        let info = Bundle.main.infoDictionary ?? [:]
        let start = URL(string: info["WCStartURL"] as? String ?? "") ?? URL(string: "https://example.com")!
        let hosts = info["WCInternalHosts"] as? [String] ?? [start.host ?? ""]
        let ua = info["WCUserAgent"] as? String ?? ""
        // Shown behind the status bar until the page reports its own colour (see theme-sync.js).
        let light = UIColor(hex: info["WCBackgroundColor"] as? String ?? "#ffffff")
        let dark = UIColor(hex: info["WCBackgroundColorDark"] as? String ?? "#000000")
        let bg = UIColor { $0.userInterfaceStyle == .dark ? dark : light }
        let rewrite = info["WCRewriteHosts"] as? [String] ?? []
        let port = (info["WCProxyPort"] as? NSNumber)?.uint16Value ?? 0
        return ShellConfig(startURL: start, internalHosts: hosts, defaultUserAgent: ua, backgroundColor: bg,
                           rewriteHosts: rewrite, proxyPort: port)
    }

    func isInternal(_ url: URL?) -> Bool {
        guard let url = url else { return true }
        guard let scheme = url.scheme?.lowercased() else { return true }
        if ["about", "blob", "data", "javascript"].contains(scheme) { return true }
        guard scheme == "https" || scheme == "http", let host = url.host?.lowercased() else { return false }
        return internalHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

extension UIColor {
    convenience init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        self.init(red: CGFloat((v >> 16) & 0xff) / 255,
                  green: CGFloat((v >> 8) & 0xff) / 255,
                  blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }

    /// Relative luminance (sRGB weights, no gamma), 0 = black, 1 = white.
    var luminance: CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return 1 }
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}
