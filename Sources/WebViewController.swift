import UIKit
import WebKit

final class WebViewController: UIViewController {
    let config: ShellConfig
    private(set) var webView: WKWebView!
    private var debugServer: DebugServer?
    private(set) var proxy: RewriteProxy?
    private var popups: [PopupViewController] = []
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    private(set) var composer: ComposerOverlay?
    private var webBottom: NSLayoutConstraint!
    /// How far the web view is lifted for the keyboard while the native composer has focus.
    private var keyboardLift: CGFloat = 0

    static let userAgentDefaultsKey = "WCUserAgentOverride"
    static let debugServerDefaultsKey = "WCDebugServerEnabled"

    init(config: ShellConfig) {
        self.config = config
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Colour along the top edge of the page, reported by theme-sync.js. Paints the status bar strip.
    private(set) var pageColor: UIColor?

    override var preferredStatusBarStyle: UIStatusBarStyle {
        guard let c = pageColor else { return .default }  // follows the system theme, like the fallback colour
        return c.luminance < 0.5 ? .lightContent : .darkContent
    }

    private func applyPageColor(_ color: UIColor) {
        pageColor = color
        UIView.animate(withDuration: 0.2) {
            self.view.backgroundColor = color
            self.webView.backgroundColor = color
            self.webView.scrollView.backgroundColor = color
            self.setNeedsStatusBarAppearanceUpdate()
        }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        guard traitCollection.userInterfaceStyle != previous?.userInterfaceStyle else { return }
        // The page re-themes via prefers-color-scheme; sample again once it has.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.webView?.evaluateJavaScript("window.__wcThemeResample && window.__wcThemeResample()", completionHandler: nil)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = config.backgroundColor

        let wkConfig = WKWebViewConfiguration()
        wkConfig.websiteDataStore = makeDataStore()
        wkConfig.allowsInlineMediaPlayback = true
        wkConfig.mediaTypesRequiringUserActionForPlayback = []
        wkConfig.preferences.javaScriptCanOpenWindowsAutomatically = true
        wkConfig.defaultWebpagePreferences.preferredContentMode = .mobile
        wkConfig.userContentController = Self.makeContentController(handler: self)

        webView = WKWebView(frame: .zero, configuration: wkConfig)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isOpaque = false
        webView.backgroundColor = config.backgroundColor
        webView.scrollView.backgroundColor = config.backgroundColor
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.customUserAgent = currentUserAgent()
        view.addSubview(webView)
        webBottom = webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webBottom,
        ])
        let composer = ComposerOverlay(controller: self)
        composer.install(in: view, above: webView)
        self.composer = composer
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            if self?.composer?.isDirty == true { self?.composer?.push() }
        }

        Logger.shared.log("native", "launch \(Bundle.main.bundleIdentifier ?? "?") UA=\(webView.customUserAgent ?? "(default)")")
        UserDefaults.standard.register(defaults: [Self.debugServerDefaultsKey: true])
        debugServer = DebugServer(controller: self)
        applyDebugServerSetting()
        // iOS tears down listening sockets of suspended apps; rebind on return.
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.debugServer?.stop()
            self?.applyDebugServerSetting()
        }

        let menuGesture = UILongPressGestureRecognizer(target: self, action: #selector(showDebugMenu(_:)))
        menuGesture.numberOfTouchesRequired = 3
        menuGesture.minimumPressDuration = 0.6
        view.addGestureRecognizer(menuGesture)

        if let proxy = proxy {
            proxy.start { [weak self] ok in
                guard let self = self else { return }
                if !ok { Logger.shared.log("native", "proxy failed to start; loading without JS rewriting") }
                self.webView.load(URLRequest(url: self.config.startURL))
            }
        } else {
            webView.load(URLRequest(url: config.startURL))
        }
    }

    /// Builds the web view's data store, routed through the in-app rewriting proxy when configured.
    /// iOS 15 WebKit SPI: `_WKWebsiteDataStoreConfiguration` (persistent, default directories, so logins
    /// and storage are the same as the default store's) + `setHTTPSProxy:`, `-[WKWebsiteDataStore
    /// _initWithConfiguration:]`, and `_allowTLSCertificateChain:forHost:` to trust the proxy's certificate.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        composer?.layout()
    }

    /// While the native composer is focused, shrink the web view to end at the keyboard, so the site lays its
    /// composer out above it (WebKit only does this itself for focused web inputs).
    @objc private func keyboardWillChange(_ n: Notification) {
        guard let composer = composer else { return }
        var lift: CGFloat = 0
        if n.name != UIResponder.keyboardWillHideNotification, composer.textView.isFirstResponder,
           let end = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
            let kb = view.convert(end, from: nil)
            lift = max(0, view.bounds.maxY - kb.minY)
        }
        guard lift != keyboardLift else { return }
        let delta = lift - keyboardLift
        keyboardLift = lift
        let duration = n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        webBottom.constant = -lift
        UIView.animate(withDuration: duration) {
            self.view.layoutIfNeeded()
            composer.webViewBottomChanged(by: delta)
        }
    }

    private func makeDataStore() -> WKWebsiteDataStore {
        guard !config.rewriteHosts.isEmpty, config.proxyPort != 0,
              let proxy = RewriteProxy(port: config.proxyPort, rewriteHosts: config.rewriteHosts),
              let cfgClass = NSClassFromString("_WKWebsiteDataStoreConfiguration") as? NSObject.Type else {
            return .default()
        }
        let cfg = cfgClass.init()
        let setHTTPS = NSSelectorFromString("setHTTPSProxy:")
        let initWith = NSSelectorFromString("_initWithConfiguration:")
        guard cfg.responds(to: setHTTPS), WKWebsiteDataStore.instancesRespond(to: initWith) else {
            Logger.shared.log("native", "data store proxy SPI missing; JS rewriting disabled")
            return .default()
        }
        cfg.perform(setHTTPS, with: URL(string: "http://127.0.0.1:\(config.proxyPort)")! as NSURL)
        // HSTS-preloaded hosts (chatgpt.com) otherwise refuse the proxy certificate even when the delegate accepts it.
        cfg.setValue(true, forKey: "allowsHSTSWithUntrustedRootCertificate")
        guard let raw = WKWebsiteDataStore.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject,
              let store = raw.perform(initWith, with: cfg)?.takeUnretainedValue() as? WKWebsiteDataStore else {
            Logger.shared.log("native", "could not create proxied data store")
            return .default()
        }
        let allowChain = NSSelectorFromString("_allowTLSCertificateChain:forHost:")
        if store.responds(to: allowChain) {
            for host in config.rewriteHosts {
                store.perform(allowChain, with: proxy.certificateChain as NSArray, with: host as NSString)
            }
        }
        Logger.shared.log("native", "data store via proxy 127.0.0.1:\(config.proxyPort), persistent=\(store.isPersistent)")
        self.proxy = proxy

        // Cached responses predate the current rewriter: drop them once per transform version.
        let key = "WCTransformVersionSeen"
        if UserDefaults.standard.string(forKey: key) != JSTransformer.version {
            let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache,
                                      WKWebsiteDataTypeServiceWorkerRegistrations]
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                Logger.shared.log("native", "cleared WebKit caches for transform v\(JSTransformer.version)")
            }
            UserDefaults.standard.set(JSTransformer.version, forKey: key)
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.proxy?.start { _ in }
        }
        return store
    }

    /// Accept the proxy's certificate for rewritten hosts (WebKit asks here for every load).
    func handleServerTrust(_ challenge: URLAuthenticationChallenge) -> URLCredential? {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, let proxy = proxy,
              proxy.rewriteHosts.contains(space.host.lowercased()) else {
            return nil
        }
        let presented = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        let ours = Set(proxy.certificateChain.map { SecCertificateCopyData($0) as Data })
        if let leaf = presented.first, ours.contains(SecCertificateCopyData(leaf) as Data) {
            return URLCredential(trust: trust)
        }
        Logger.shared.log("native", "trust for \(space.host): presented \(presented.count) certs, none ours (\(presented.map { SecCertificateCopySubjectSummary($0) as String? ?? "?" }))")
        return nil
    }

    func applyDebugServerSetting() {
        let on = UserDefaults.standard.bool(forKey: Self.debugServerDefaultsKey)
        if on { debugServer?.start() } else { debugServer?.stop() }
        // Keep the screen (and with it Wi-Fi) awake while remote debugging is on.
        UIApplication.shared.isIdleTimerDisabled = on && debugServer != nil
    }

    @objc private func showDebugMenu(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, presentedViewController == nil else { return }
        let ip = NetInfo.wifiAddress() ?? "no Wi-Fi"
        let serverOn = debugServer?.isRunning ?? false
        let status = debugServer.map { serverOn ? "Debug server: \(ip):\($0.port)" : "Debug server off" } ?? "Debug server not in this build"
        let sheet = UIAlertController(title: webView.url?.host, message: status, preferredStyle: .actionSheet)
        let run: (String) -> Void = { [weak self] cmd in
            guard let self = self else { return }
            DebugCommands.run(cmd, on: self) { _ in }
        }
        sheet.addAction(UIAlertAction(title: "Reload", style: .default) { _ in run("reload") })
        sheet.addAction(UIAlertAction(title: "Go to start page", style: .default) { _ in run("home") })
        sheet.addAction(UIAlertAction(title: "Clear cache (stay signed in)", style: .default) { _ in run("clearcache") })
        sheet.addAction(UIAlertAction(title: "Copy log", style: .default) { _ in
            UIPasteboard.general.string = Logger.shared.entries(from: 1).lines.suffix(800).joined(separator: "\n")
        })
        if debugServer != nil {
            sheet.addAction(UIAlertAction(title: serverOn ? "Turn debug server off" : "Turn debug server on", style: .default) { [weak self] _ in
                UserDefaults.standard.set(!serverOn, forKey: Self.debugServerDefaultsKey)
                self?.applyDebugServerSetting()
            })
        }
        let composerOn = composer?.enabled ?? false
        sheet.addAction(UIAlertAction(title: composerOn ? "Use the site's text box" : "Use the native text box", style: .default) { _ in
            run(composerOn ? "composer off" : "composer on")
        })
        sheet.addAction(UIAlertAction(title: "Sign out & clear all data", style: .destructive) { _ in run("cleardata") })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: g.location(in: view).x, y: g.location(in: view).y, width: 1, height: 1)
        present(sheet, animated: true)
    }

    func currentUserAgent() -> String? {
        if let o = UserDefaults.standard.string(forKey: Self.userAgentDefaultsKey), !o.isEmpty { return o }
        return config.defaultUserAgent.isEmpty ? nil : config.defaultUserAgent
    }

    static func makeContentController(handler: WKScriptMessageHandler) -> WKUserContentController {
        let ucc = WKUserContentController()
        if let assetHost = ShellConfig.load().rewriteHosts.first {
            ucc.addUserScript(WKUserScript(source: "window.__wcAssetHost = \"\(assetHost)\";", injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        for name in ["regexp-compat", "polyfills", "bridge", "quiet", "css-compat", "theme-sync", "composer"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
                  let src = try? String(contentsOf: url) else { continue }
            ucc.addUserScript(WKUserScript(source: src, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        ucc.add(WeakScriptHandler(handler), name: "wcLog")
        ucc.add(WeakScriptHandler(handler), name: "wcTheme")
        ucc.add(WeakScriptHandler(handler), name: "wcComposer")
        return ucc
    }

    func openExternally(_ url: URL) {
        Logger.shared.log("native", "open externally \(url.absoluteString)")
        UIApplication.shared.open(url)
    }
}

// MARK: - JS -> native log bridge

extension WebViewController: WKScriptMessageHandler {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if message.name == "wcComposer" {
            if message.webView === webView, message.frameInfo.isMainFrame { composer?.handleReport(body) }
            return
        }
        if message.name == "wcTheme" {
            // Popups share the content controller; only the main web view drives the status bar.
            guard message.webView === webView, message.frameInfo.isMainFrame,
                  let r = body["r"] as? Double, let g = body["g"] as? Double, let b = body["b"] as? Double else { return }
            let color = UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
            Logger.shared.log("native", "page colour rgb(\(Int(r)),\(Int(g)),\(Int(b))) -> status bar \(color.luminance < 0.5 ? "light" : "dark") text")
            applyPageColor(color)
            return
        }
        let level = body["level"] as? String ?? "log"
        let text = body["text"] as? String ?? ""
        let page = message.frameInfo.request.url?.host ?? "?"
        Logger.shared.log("js:\(level)", "[\(page)\(message.frameInfo.isMainFrame ? "" : " frame")] \(text)")
    }
}

final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
}

// MARK: - Navigation

extension WebViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        let isMain = action.targetFrame?.isMainFrame ?? true
        if let url = url, let scheme = url.scheme?.lowercased(),
           !["http", "https", "about", "blob", "data", "javascript"].contains(scheme) {
            // tel:, mailto:, itms-apps:, etc.
            openExternally(url)
            decisionHandler(.cancel)
            return
        }
        if isMain, action.navigationType == .linkActivated, !config.isInternal(url), let url = url {
            openExternally(url)
            decisionHandler(.cancel)
            return
        }
        if action.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let http = response.response as? HTTPURLResponse, response.isForMainFrame {
            Logger.shared.log("native", "main response \(http.statusCode) \(http.url?.absoluteString ?? "")")
        }
        if !response.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let cred = handleServerTrust(challenge) {
            completionHandler(.useCredential, cred)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Logger.shared.log("native", "didFinish \(webView.url?.absoluteString ?? "")")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Logger.shared.log("native", "didFail \(error)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Logger.shared.log("native", "didFailProvisional \(error)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Logger.shared.log("native", "web content process terminated; reloading")
        webView.reload()
    }
}

// MARK: - Downloads (files, exports)

extension WebViewController: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(suggestedFilename.isEmpty ? "download" : suggestedFilename)
        try? FileManager.default.removeItem(at: dest)
        downloadDestinations[ObjectIdentifier(download)] = dest
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let dest = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        let sheet = UIActivityViewController(activityItems: [dest], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        topPresenter().present(sheet, animated: true)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        Logger.shared.log("native", "download failed \(error)")
    }

    func topPresenter() -> UIViewController {
        var vc: UIViewController = self
        while let p = vc.presentedViewController { vc = p }
        return vc
    }
}

// MARK: - UI (popups, dialogs, media permission)

extension WebViewController: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let url = action.request.url
        if let url = url, !config.isInternal(url), url.absoluteString != "about:blank" {
            openExternally(url)
            return nil
        }
        Logger.shared.log("native", "popup \(url?.absoluteString ?? "(blank)")")
        let popup = PopupViewController(configuration: configuration, owner: self)
        popups.append(popup)
        topPresenter().present(popup, animated: true)
        return popup.webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let idx = popups.firstIndex(where: { $0.webView === webView }) else { return }
        let popup = popups.remove(at: idx)
        popup.dismiss(animated: true)
    }

    func popupDismissedByUser(_ popup: PopupViewController) {
        popups.removeAll { $0 === popup }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        topPresenter().present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        topPresenter().present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        a.addTextField { $0.text = defaultText }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(a.textFields?.first?.text) })
        topPresenter().present(a, animated: true)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(config.isInternal(URL(string: "https://\(origin.host)")) ? .grant : .prompt)
    }
}

/// Hosts window.open() targets (OAuth / SSO popups) so window.opener keeps working.
final class PopupViewController: UIViewController {
    let webView: WKWebView
    private weak var owner: WebViewController?

    init(configuration: WKWebViewConfiguration, owner: WebViewController) {
        self.owner = owner
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = owner.webView.customUserAgent
        super.init(nibName: nil, bundle: nil)
        webView.navigationDelegate = owner
        webView.uiDelegate = owner
        modalPresentationStyle = .pageSheet
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let bar = UINavigationBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        let item = UINavigationItem(title: "")
        item.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(closeTapped))
        bar.items = [item]
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: bar.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    @objc private func closeTapped() {
        owner?.popupDismissedByUser(self)
        dismiss(animated: true)
    }
}
