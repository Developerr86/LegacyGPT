import UIKit
import WebKit

/// Native text box laid over the site's prompt editor (page half: Resources/composer.js).
///
/// Typing goes into a UITextView in the app process, so keystrokes never wait on the site's JavaScript, layout or
/// WebKit's keyboard IPC. The text is pushed into the web editor after a short pause, and on any touch in the web
/// view, so the site's own Send / attach / voice buttons (left uncovered) always see current text. When the site
/// changes its editor (cleared after send, draft restored, suggestion chip, dictation) and nothing typed natively is
/// pending, the native box adopts that text.
final class ComposerOverlay: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
    static let defaultsKey = "WCNativeComposer"

    private weak var controller: WebViewController?
    let container = UIView()
    let textView = UITextView()
    private let placeholder = UILabel()

    /// What the web editor is believed to contain (last pushed or adopted).
    private(set) var syncedText = ""
    private var pushTimer: Timer?
    private var pushSeq = 0
    private var editorRect: CGRect = .zero   // CSS px == points (no page zoom), web view coordinates
    private var cardRect: CGRect = .zero
    private(set) var isShown = false
    private var lineHeight: CGFloat = 24
    private var fontSize: CGFloat = 16
    private var textColor: UIColor = .label
    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.defaultsKey) }
    var isDirty: Bool { textView.text != syncedText }

    init(controller: WebViewController) {
        self.controller = controller
        super.init()
        UserDefaults.standard.register(defaults: [Self.defaultsKey: true])
        container.isHidden = true
        container.clipsToBounds = true
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.isScrollEnabled = false
        textView.delegate = self
        textView.keyboardDismissMode = .interactive
        textView.autocorrectionType = .default
        textView.spellCheckingType = .default
        placeholder.numberOfLines = 1
        placeholder.isUserInteractionEnabled = false
        container.addSubview(textView)
        container.addSubview(placeholder)
    }

    func install(in view: UIView, above webView: WKWebView) {
        view.insertSubview(container, aboveSubview: webView)
        let touches = TouchDownRecognizer(target: nil, action: nil)
        touches.onTouchDown = { [weak self] point in self?.webViewTouched(at: point) }
        touches.delegate = self
        webView.addGestureRecognizer(touches)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    // MARK: page -> native

    func handleReport(_ body: [String: Any]) {
        // Off-screen while focused = the page hasn't re-laid out for the keyboard yet; keep the overlay (and focus).
        let visible = body["visible"] as? Bool == true || (body["offscreen"] as? Bool == true && textView.isFirstResponder)
        guard enabled, body["present"] as? Bool == true, visible,
              let r = body["rect"] as? [Double], r.count == 4, r[2] > 20, r[3] > 8 else {
            hide()
            return
        }
        editorRect = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
        if let c = body["card"] as? [Double], c.count == 4 { cardRect = CGRect(x: c[0], y: c[1], width: c[2], height: c[3]) }
        container.backgroundColor = UIColor(css: body["bg"] as? String) ?? controller?.view.backgroundColor
        textColor = UIColor(css: body["color"] as? String) ?? .label
        fontSize = CGFloat(body["fontSize"] as? Double ?? 16)
        lineHeight = max(CGFloat(body["lineHeight"] as? Double ?? 0), ceil(UIFont.systemFont(ofSize: fontSize).lineHeight))
        placeholder.text = body["placeholder"] as? String
        placeholder.textColor = UIColor(css: body["placeholderColor"] as? String) ?? textColor.withAlphaComponent(0.5)
        applyTextStyle()

        let webText = body["text"] as? String ?? ""
        let reportSeq = body["seq"] as? Int ?? 0
        // Reports from before our latest push describe old text; differences in whitespace only are the page
        // normalising what we pushed (trailing spaces), not a change worth adopting.
        if reportSeq >= pushSeq, Self.norm(webText) != Self.norm(syncedText) {
            if !isDirty || textView.text.isEmpty {
                adopt(webText)
            } else if pushTimer == nil {
                push()   // web drifted while we have unsent edits: ours win
            }
        }
        isShown = true
        container.isHidden = false
        layout()
    }

    static func norm(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func adopt(_ text: String) {
        syncedText = text
        if textView.text != text {
            textView.text = text
            textChanged(push: false)
        }
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        if isDirty { push() }
        if textView.isFirstResponder { textView.resignFirstResponder() }
        container.isHidden = true
    }

    // MARK: layout & style

    private func applyTextStyle() {
        let font = UIFont.systemFont(ofSize: fontSize)
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = lineHeight
        para.maximumLineHeight = lineHeight
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: textColor, .paragraphStyle: para,
            .baselineOffset: (lineHeight - font.lineHeight) / 4,
        ]
        textView.typingAttributes = attrs
        textView.tintColor = textColor
        placeholder.font = font
        if textView.textStorage.length > 0 {
            let sel = textView.selectedRange
            textView.textStorage.setAttributes(attrs, range: NSRange(location: 0, length: textView.textStorage.length))
            textView.selectedRange = sel
        }
    }

    func layout() {
        guard isShown, let web = controller?.webView else { return }
        let origin = web.frame.origin
        let width = editorRect.width
        let maxH = lineHeight * 6
        let content = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let h = min(max(editorRect.height, ceil(content)), maxH)
        textView.isScrollEnabled = content > maxH
        // Bottom-anchored: the site's composer grows upward, so does ours until the web editor catches up.
        container.frame = CGRect(x: origin.x + editorRect.minX, y: origin.y + editorRect.maxY - h, width: width, height: h)
        textView.frame = container.bounds
        placeholder.frame = CGRect(x: 0, y: 0, width: width, height: lineHeight)
        placeholder.isHidden = !textView.text.isEmpty
    }

    /// The web view moved/resized (keyboard): shift with it until the page reports the new rect.
    func webViewBottomChanged(by delta: CGFloat) {
        editorRect.origin.y -= delta
        cardRect.origin.y -= delta
        layout()
    }

    // MARK: native -> page

    func textViewDidChange(_ tv: UITextView) { textChanged(push: true) }

    func textViewDidEndEditing(_ tv: UITextView) { if isDirty { push() } }

    private func textChanged(push schedulePush: Bool) {
        placeholder.isHidden = !textView.text.isEmpty
        layout()
        guard schedulePush else { return }
        pushTimer?.invalidate()
        pushTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if self.textView.markedTextRange != nil { self.textChanged(push: true); return }  // mid-IME composition
            self.push()
        }
    }

    func push() {
        pushTimer?.invalidate()
        pushTimer = nil
        guard let web = controller?.webView else { return }
        let text = textView.text ?? ""
        syncedText = text
        pushSeq += 1
        web.callAsyncJavaScript("return !!(window.__wcComposer && window.__wcComposer.setText(t, n))",
                                arguments: ["t": text, "n": pushSeq], in: nil, in: .page) { result in
            if case .failure(let e) = result { Logger.shared.log("native", "composer push failed: \(e)") }
        }
    }

    /// Any touch on the page: flush pending text first (Send reads it on touch-up), and drop the keyboard when the
    /// touch is outside the composer card.
    private func webViewTouched(at point: CGPoint) {
        guard isShown else { return }
        if isDirty { push() }
        if textView.isFirstResponder, !cardRect.insetBy(dx: -6, dy: -6).contains(point) {
            textView.resignFirstResponder()
        }
    }

    var debugInfo: [String: Any] {
        ["enabled": enabled, "shown": isShown, "focused": textView.isFirstResponder, "dirty": isDirty,
         "chars": textView.text.count, "frame": NSCoder.string(for: container.frame)]
    }
}

/// Reports touch-down on the web view without taking part in gesture recognition.
final class TouchDownRecognizer: UIGestureRecognizer {
    var onTouchDown: ((CGPoint) -> Void)?
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let t = touches.first, let v = view { onTouchDown?(t.location(in: v)) }
        state = .failed
    }
}

extension UIColor {
    /// Parses CSS `rgb()` / `rgba()` as returned by getComputedStyle.
    convenience init?(css: String?) {
        guard let s = css, let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")") else { return nil }
        let parts = s[s.index(after: open)..<close].split(whereSeparator: { ", /".contains($0) }).compactMap { Double($0) }
        guard parts.count >= 3 else { return nil }
        self.init(red: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255, alpha: parts.count > 3 ? parts[3] : 1)
    }
}
