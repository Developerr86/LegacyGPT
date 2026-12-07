# LegacyGPT: chatgpt.com on iOS 15

A TrollStore app that wraps chatgpt.com in a WKWebView and makes it work on iOS 15 (tested on iPhone 7 Plus and
iPhone SE 1st gen, iOS 15.8.8). Unofficial: it loads the real website and uses no APIs.

This repo builds only `ChatGPT` (`./build.sh`, then `./deploy.sh ChatGPT`). The sibling repo LegacyClaude builds the other app from
the same code. Build needs Xcode, Go, `ldid`, `rsvg-convert` and `openssl`. The notes below cover both apps.

Two TrollStore apps (`ChatGPT`, `Claude`) built from one Swift codebase. Each wraps the real website in a
WKWebView; nothing goes through the official APIs. Target: iPhone 7 Plus, iOS 15.8.8 (Dopamine rootless).

## Why the sites fail on iOS 15 (verified 2026-12-01)
- **claude.ai** ships code for Safari 16.4+. 23 of 82 startup modules use regex lookbehind
  `(?<=` / `(?<!`, and 2 use class `static {}` blocks. JSC 15 rejects both at parse time, so the page stays
  blank and then shows "can't reach Claude".
- **chatgpt.com**: the startup bundle parses, but once signed in, JSC 15 throws `ReferenceError: Can't find
  variable: cc` inside a class-field initializer (`subscriptions=new cc(...)` in chunk 418851). That is a
  JSC scope-resolution bug. The result is the "ChatGPT hit a snag" screen.

## How it works
- `Resources/regexp-compat.js` replaces `RegExp`. When a pattern fails because of lookbehind, it builds
  `LookbehindRegExp`: lookbehinds become empty marker groups (`d` flag for indices), and each marker
  position is checked with an anchored sticky regex on the prefix. Patterns with the `v` flag are
  retried as `u`. Tested on device JSC (16 cases).
- `Resources/polyfills.js` adds the runtime APIs iOS 15 lacks (ES2023+ array/set/iterator helpers,
  `AbortSignal.any/timeout`, stream async iteration, `Notification` stub, …).
- `Resources/bridge.js` relays console output, errors, fetch/XHR/WebSocket/EventSource activity to the log.
- **Rewriting proxy** (`Sources/RewriteProxy.swift`, `HTTPSession.swift`, `JSTransformer.swift`): an in-app
  HTTPS proxy on 127.0.0.1. The web view's data store is created with iOS 15 SPI
  (`_WKWebsiteDataStoreConfiguration` + `setHTTPSProxy:`, `-[WKWebsiteDataStore _initWithConfiguration:]`).
  It is persistent with default directories, so logins carry over.
  - Hosts in `WCRewriteHosts` are TLS-terminated with a bundled per-app certificate (`certs/<App>/`). The
    app's `didReceive challenge` accepts that certificate only for those hosts. Requests are replayed
    upstream with URLSession (Apple's own stack). JavaScript responses are lowered by esbuild
    (`transform/`, Go, built as `libwctransform.a`) to Safari 15 syntax, with every class
    field/private/static block compiled away. Results are cached in `Library/Caches/wc-js-v<N>`.
  - Every other host is a blind CONNECT tunnel: logins, Cloudflare, hCaptcha, APIs on other hosts.
- **CSS lowering** (`transform/css.go` + `Resources/css-compat.js`). Claude's Tailwind v4 CSS (2.8 MB) relies on
  features iOS 15 lacks. The proxy rewrites stylesheets as follows:
  - Range media queries such as `(width<40rem)` are lowered to min-/max- form. iOS 15 also rejects bare
    `not (…)`, which is why esbuild's CSS lowering isn't used.
  - `@container` rules are scoped with `:where([data-wcq~="<token>"])`.
  - `color-mix()` becomes `var(--wcm-<id>, fallback)`.
  - `lh` units become `em`, and `cq*` units become viewport units.

  A registry of queries, containers and mixes is served at `https://<rewrite host>/__wc/registry.json`.
  At runtime, `css-compat.js` does the rest:
  - tags containers with ResizeObserver, evaluating conditions without eval because of CSP;
  - resolves mixes against the theme variables;
  - posts inline `<style>` blocks to `/__wc/css`;
  - polyfills `matchMedia` range syntax.

  The `matchMedia` part is the key fix. Claude picks its phone layout with `matchMedia("(width < 40rem)")`.
  On iOS 15 that query never matched, so the desktop hover-peek sidebar sat invisibly over the page and
  swallowed taps on the composer.
- **Status bar follows the site theme** (`Resources/theme-sync.js`, handler `wcTheme`). The web view sits below
  the status bar, so the strip above it is the native view. The script samples the opaque background along the
  page's top row (majority of three points). It re-samples on html/body attribute changes, `prefers-color-scheme`
  changes and every 1.5 s, and posts only when the colour changes. Native code paints the strip with that colour
  and picks light or dark status bar text by luminance. Before the first report, it uses `WCBackgroundColor` /
  `WCBackgroundColorDark` from the system appearance. Force a re-sample with
  `tools/dbg.sh <App> eval '__wcThemeResample()'`.
- **Native composer** (`Sources/ComposerOverlay.swift` + `Resources/composer.js`, added 2026-12-07). Typing was the slowest
  part: each keystroke ran the site's editor and React plus WebKit's keyboard IPC (bench: Claude stalls ~520 ms on the
  5th character, ChatGPT 20-60 ms per key). A UITextView now covers just the site's text line. The site's buttons stay
  live around it. Text is pushed into the web editor after a 0.35 s pause, and on any touch on the page, so Send always
  sees current text. Pushing never focuses the web editor: ChatGPT gets ProseMirror select-all + synthetic paste;
  Claude gets `editor.commands.setContent` (`clearContent` would focus).
  - Site changes (cleared after send, restored draft, suggestion chip, dictation) are adopted when nothing native is
    pending. Pushes carry a sequence number so stale reports aren't adopted. Whitespace-only differences are ignored.
  - While the box is focused, the web view is shortened to the keyboard top so the site re-lays out (Claude takes
    ~0.5 s). The overlay hides when a sheet covers the editor, and drops the keyboard on taps outside the card.
  - Toggle: three-finger menu "Use the site's text box", or `tools/dbg.sh <App> cmd composer on|off`. Testing:
    `cmd composer focus|type <text>|blur|push`. `info` shows composer state. `snapview` captures the app screen
    with native views (`snap` only has the web view).
- **Telemetry stub** (`Resources/quiet.js`). Claude's RUM (`/api/v2/rum`, ~25 calls per session), event logging and
  page timings, plus ChatGPT's `ces/v1/rgstr`, get a fake 202 in-page (blocking would make the SDKs retry). Counts are
  in `window.__wcQuieted`. Effects trimming was considered and dropped: neither site uses blur or heavy animation.
- Icons: `Apps/<App>/icon.png` (1024, opaque, made from `../chatgpt.jpg` and `../claude.webp`). `icon.svg` is the
  fallback.
- `Info.plist` sets `NSAllowsArbitraryLoads`. Without it, ATS rejects the overridden certificate
  (-9802), even after the delegate accepts it.

## Status
- **Claude** (2026-12-01): signed in, the phone layout renders. The composer card is docked, the
  sidebar opens as a phone sheet, and taps reach the editor. First launch takes about 13 s (every
  script and stylesheet is rewritten once). Reloads take about 1.5 s. Claude's own dismissable "out of
  date" notice still appears.
- **ChatGPT**: rewriting is **off** (`build.sh` → `rewrite_hosts` is empty). chatgpt.com is HSTS-preloaded,
  and WebKit's network process refuses the proxy certificate for HSTS hosts even when the delegate accepts
  it and `allowsHSTSWithUntrustedRootCertificate` is set. Options:
  1. Trust the ChatGPT proxy CA on the device. Install it as a profile, then turn it on under Settings →
     General → About → Certificate Trust Settings. Plan: make the CA name-constrained to
     chatgpt.com/cdn.oaistatic.com and delete its private key after signing the leaf. Then build with
     `CHATGPT_REWRITE_HOSTS="chatgpt.com cdn.oaistatic.com" ./build.sh ChatGPT`.
  2. App-only (untested): neuter the inline `<script type=module>` bootstrap before it is prepared,
     re-issue its imports against a WKURLSchemeHandler scheme that serves lowered JS, and register the
     scheme as secure/CSP-bypassing on the process pool.

## Build, install, debug
- `./build.sh [ChatGPT] [Claude]`, then `./deploy.sh ChatGPT|Claude`. The deploy script reads
  `IPHONE_SUDO_PASS` and installs through TrollStore Lite.
- Devices: iPhone 7 Plus (`IPHONE_HOST=mobile@192.168.0.104`, sudo via `IPHONE_SUDO_PASS`) and iPhone SE 1st gen
  (`IPHONE_HOST=mobile@192.168.0.119`, install as root via `IPHONE_ROOT_PASS`). Both run iOS 15.8.8 Dopamine rootless,
  with TrollStore Lite. The same key `~/.ssh/id_ed25519_iphone7plus` works on both.
- The phone's IP changes with the network: set `IPHONE_IP` (the default is in `tools/dbg.sh` and `deploy.sh`).
- Debug server on the phone, ports 8777 (ChatGPT) and 8778 (Claude). The token lives in `.debug-token`.
  Commands: `tools/dbg.sh <App> info | log [from] | tail | snap [png] | cookies | eval '<js>' | cmd <command>`.
  Available `cmd` values: `reload`, `home`, `load <url>`, `ua <string>`, `clearcache`, `clearjs`
  (re-lower all JS), `cleardata` (signs out), `clearlog`, `proxytest <url>`.
  While the server is on, the screen doesn't auto-lock.
- In-app: a three-finger long-press opens the debug menu (reload, clear cache, copy log, toggle the
  debug server, sign out).
- On-device JSC tools (syntax check / runner) must run from under `/var/jb`. Elsewhere Dopamine
  SIGKILLs them. Copy them to a new file name each time: overwriting in place also gets the binary killed.
