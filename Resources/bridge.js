// Relays console output, uncaught errors and network activity (fetch / XHR / WebSocket / EventSource)
// to the native log. View it with tools/dbg.sh on the Mac or the in-app debug menu.
(function () {
  if (window.__wcBridge) return;
  window.__wcBridge = true;
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.wcLog;
  if (!handler) return;
  // Cloudflare's challenge frames fingerprint their environment; leave them untouched apart from errors.
  var quiet = /(^|\.)challenges\.cloudflare\.com$/.test(location.hostname);
  var sending = false;
  var budget = 6000; // messages per page load
  function fmt(v) {
    try {
      if (v instanceof Error) return (v.name || 'Error') + ': ' + v.message + (v.stack ? '\n' + v.stack : '');
      if (typeof v === 'string') return v;
      if (v && typeof v === 'object') {
        if (typeof Event !== 'undefined' && v instanceof Event) return '[Event ' + v.type + ']';
        if (v.nodeType) return '<' + (v.nodeName || '').toLowerCase() + '>';
        var seen = [];
        var s = JSON.stringify(v, function (k, x) {
          if (x && typeof x === 'object') { if (seen.indexOf(x) >= 0) return '[Circular]'; seen.push(x); }
          return x;
        });
        if (s === '{}' && v.message) return String(v.name || 'Error') + ': ' + v.message + (v.stack ? '\n' + v.stack : '');
        return s;
      }
      return String(v);
    } catch (e) { return '[unserialisable]'; }
  }
  function send(level, args) {
    if (sending || budget <= 0) return;
    sending = true;
    budget--;
    try {
      var text = Array.prototype.map.call(args, fmt).join(' ');
      if (text.length > 6000) text = text.slice(0, 6000) + '…';
      handler.postMessage({ level: level, text: text });
    } catch (e) {}
    sending = false;
  }
  window.__wcLog = function () { send('log', arguments); };
  ['error', 'warn', 'info', 'log', 'debug'].forEach(function (level) {
    var orig = console[level];
    if (typeof orig !== 'function') return;
    console[level] = function () {
      if (level === 'error' || level === 'warn' || window.__wcVerboseConsole) send(level, arguments);
      return orig.apply(console, arguments);
    };
  });
  window.addEventListener('error', function (e) {
    var t = e.target;
    if (t && t !== window && (t.src || t.href)) {
      send('resource', ['failed to load <' + (t.tagName || '').toLowerCase() + '> ' + (t.src || t.href)]);
    } else {
      send('uncaught', [(e.message || 'error') + ' @ ' + (e.filename || '?') + ':' + e.lineno + ':' + e.colno +
        (e.error && e.error.stack ? '\n' + e.error.stack : '')]);
    }
  }, true);
  window.addEventListener('unhandledrejection', function (e) { send('rejection', [e.reason]); });
  document.addEventListener('securitypolicyviolation', function (e) {
    send('csp', [e.violatedDirective + ' blocked ' + e.blockedURI + ' (' + e.sourceFile + ':' + e.lineNumber + ')']);
  });
  send('page', ['start ' + location.href + (window.top === window ? '' : ' (frame)')]);
  window.addEventListener('DOMContentLoaded', function () { send('page', ['DOMContentLoaded ' + location.href]); });
  window.addEventListener('load', function () { send('page', ['load ' + location.href]); });

  if (quiet) return;

  // Short URLs keep the log readable; query strings are dropped (they can carry tokens).
  function shortUrl(u) {
    try { var x = new URL(u, location.href); return (x.host === location.host ? '' : x.host) + x.pathname; }
    catch (e) { return String(u).slice(0, 200); }
  }
  var noisy = /(\/ces\/|\/v1\/(rgstr|initialize)|statsig|datadog|sentry|intercom|segment|\/_vercel\/|google-analytics|googletagmanager|featuregates|\/api\/event_logging)/;

  // --- fetch
  var origFetch = window.fetch;
  if (origFetch) {
    window.fetch = function (input, init) {
      var url = typeof input === 'string' ? input : (input && input.url) || String(input);
      var method = (init && init.method) || (input && input.method) || 'GET';
      var t0 = Date.now(), su = shortUrl(url);
      var p = origFetch.apply(this, arguments);
      p.then(function (r) {
        if (!r.ok) {
          var c; try { c = r.clone(); } catch (e) {}
          var head = 'fetch ' + method + ' ' + su + ' -> ' + r.status + ' (' + (Date.now() - t0) + 'ms)';
          if (c) c.text().then(function (b) { send('net', [head + ' body: ' + b.slice(0, 600)]); }, function () { send('net', [head]); });
          else send('net', [head]);
        } else if (!noisy.test(url)) {
          send('net', ['fetch ' + method + ' ' + su + ' -> ' + r.status + ' ' + (r.headers.get('content-type') || '') + ' (' + (Date.now() - t0) + 'ms)']);
        }
      }, function (e) {
        send('net', ['fetch FAILED ' + method + ' ' + su + ' (' + (Date.now() - t0) + 'ms): ' + fmt(e)]);
      });
      return p;
    };
  }

  // --- XMLHttpRequest
  var XO = XMLHttpRequest.prototype.open, XS = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function (m, u) { this.__wc = { m: m, u: u }; return XO.apply(this, arguments); };
  XMLHttpRequest.prototype.send = function () {
    var x = this, info = x.__wc || {}, t0 = Date.now();
    x.addEventListener('loadend', function () {
      if (x.status >= 200 && x.status < 400 && noisy.test(info.u)) return;
      var extra = '';
      if (x.status === 0 || x.status >= 400) { try { extra = ' body: ' + String(x.responseText || '').slice(0, 600); } catch (e) {} }
      send('net', ['xhr ' + info.m + ' ' + shortUrl(info.u) + ' -> ' + x.status + ' (' + (Date.now() - t0) + 'ms)' + extra]);
    });
    return XS.apply(this, arguments);
  };

  // --- WebSocket
  var WS = window.WebSocket;
  if (WS) {
    var Wrapped = function (url, protocols) {
      var ws = protocols === undefined ? new WS(url) : new WS(url, protocols);
      var su = shortUrl(url);
      send('net', ['ws connect ' + su]);
      ws.addEventListener('open', function () { send('net', ['ws open ' + su]); });
      ws.addEventListener('error', function () { send('net', ['ws error ' + su]); });
      ws.addEventListener('close', function (e) { send('net', ['ws close ' + su + ' code=' + e.code + ' reason=' + e.reason]); });
      return ws;
    };
    Wrapped.prototype = WS.prototype;
    ['CONNECTING', 'OPEN', 'CLOSING', 'CLOSED'].forEach(function (k) { Wrapped[k] = WS[k]; });
    window.WebSocket = Wrapped;
  }

  // --- EventSource
  var ES = window.EventSource;
  if (ES) {
    var WrappedES = function (url, opts) {
      var es = new ES(url, opts), su = shortUrl(url);
      send('net', ['eventsource ' + su]);
      es.addEventListener('error', function () { send('net', ['eventsource error ' + su + ' state=' + es.readyState]); });
      return es;
    };
    WrappedES.prototype = ES.prototype;
    ['CONNECTING', 'OPEN', 'CLOSED'].forEach(function (k) { WrappedES[k] = ES[k]; });
    window.EventSource = WrappedES;
  }

  // --- dynamic import / module script failures surface as rejections; also note script tags added later
  new MutationObserver(function (muts) {
    muts.forEach(function (m) {
      m.addedNodes.forEach(function (n) {
        if (n.tagName === 'SCRIPT' && n.src && !noisy.test(n.src)) send('script', ['added ' + shortUrl(n.src) + (n.type ? ' type=' + n.type : '')]);
      });
    });
  }).observe(document, { childList: true, subtree: true });
})();
