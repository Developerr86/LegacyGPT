// Runtime half of the CSS lowering done by the in-app proxy (transform/css.go), for iOS 15 WebKit.
//  * matchMedia(): media-query range syntax "(width < 40rem)" -> "(max-width:39.998rem)"   [Safari 16.4]
//  * container queries: the proxy rewrote `@container q {…}` into rules scoped by
//    :where([data-wcq~="<token>"]); here containers are measured (ResizeObserver) and tagged.
//  * color-mix(): the proxy replaced each mix with var(--wcm-<id>, fallback); here mixes are
//    resolved against the page's theme variables and published on <html>.
//  * inline <style> blocks (served by the site itself, not through the proxy) are sent to the
//    proxy's /__wc/css endpoint and replaced with the lowered text.
// Registry of queries / containers / mixes: https://<rewrite host>/__wc/registry.json
(function () {
  'use strict';
  if (window.__wcCssCompat) return;
  window.__wcCssCompat = true;
  var log = function () { if (window.__wcLog) window.__wcLog.apply(null, ['[css-compat]'].concat([].slice.call(arguments))); };

  // ---------- media query range syntax ----------
  var rangeRe = /\(\s*([^()<>=:]+?)\s*(<=|>=|<|>|=)\s*([^()<>=:]+?)\s*(?:(<=|>=|<|>|=)\s*([^()<>=:]+?)\s*)?\)/g;
  var feats = { width: 1, height: 1, 'aspect-ratio': 1, resolution: 1, 'device-width': 1, 'device-height': 1 };
  function nudge(v, down) {
    var m = /^(-?[0-9]*\.?[0-9]+)([a-z%]*)$/.exec(v.trim());
    if (!m) return v;
    var eps = m[2] === 'rem' || m[2] === 'em' ? 0.002 : 0.02;
    return String(+(parseFloat(m[1]) + (down ? -eps : eps)).toFixed(4)) + m[2];
  }
  function cmp(f, op, v) {
    if (op === '>=') return '(min-' + f + ':' + v + ')';
    if (op === '>') return '(min-' + f + ':' + nudge(v, false) + ')';
    if (op === '<=') return '(max-' + f + ':' + v + ')';
    if (op === '<') return '(max-' + f + ':' + nudge(v, true) + ')';
    return '(' + f + ':' + v + ')';
  }
  var flip = { '<': '>', '<=': '>=', '>': '<', '>=': '<=', '=': '=' };
  function lowerMedia(q) {
    if (!/[<>=]/.test(q)) return q;
    return q.replace(rangeRe, function (m, a, op1, b, op2, c) {
      a = a.trim(); b = b.trim();
      if (op2) return feats[b] ? cmp(b, flip[op1], a) + ' and ' + cmp(b, op2, c.trim()) : m;
      if (feats[a]) return cmp(a, op1, b);
      if (feats[b]) return cmp(b, flip[op1], a);
      return m;
    });
  }
  window.__wcLowerMedia = lowerMedia;
  try {
    if (!matchMedia('(width >= 1px)').matches) {
      var origMM = window.matchMedia;
      window.matchMedia = function (q) { return origMM.call(window, lowerMedia(String(q))); };
    }
  } catch (e) {}

  var host = window.__wcAssetHost;
  if (!host || window.top !== window) return;
  var base = 'https://' + host + '/__wc/';

  var queries = {}, containerSels = {}, mixes = {}, parsedCond = {};
  var rootPx = 16;

  // ---------- container condition evaluation ----------
  function toPx(v) {
    var m = /^(-?[0-9]*\.?[0-9]+)([a-z%]*)$/.exec(String(v).trim());
    if (!m) return NaN;
    var n = parseFloat(m[1]);
    switch (m[2]) {
      case '': case 'px': return n;
      case 'rem': return n * rootPx;
      case 'em': return n * 16;
      case 'vw': return n * innerWidth / 100;
      case 'vh': return n * innerHeight / 100;
      default: return NaN;
    }
  }
  // Compiles a container condition to fn(w, h) -> bool without eval (pages forbid unsafe-eval).
  // Grammar: or := and ("or" and)* ; and := unary ("and" unary)* ; unary := "not" unary | "(" feature | or ")"
  var never = function () { return false; };
  function compile(cond) {
    var s = lowerMedia(cond), i = 0;
    function ws() { while (i < s.length && /\s/.test(s[i])) i++; }
    function word(w) {
      ws();
      if (s.substr(i, w.length).toLowerCase() === w && !/[\w-]/.test(s[i + w.length] || '')) { i += w.length; return true; }
      return false;
    }
    function feature(inner) {
      var m = /^\s*(min-|max-)?(width|height|inline-size|block-size|aspect-ratio|orientation)\s*:\s*(.+?)\s*$/.exec(inner);
      if (!m) return never;
      var mm = m[1] || '', f = m[2], v = m[3];
      if (f === 'orientation') return v === 'portrait' ? function (w, h) { return h >= w; } : function (w, h) { return w > h; };
      if (f === 'aspect-ratio') {
        var p = v.split('/'), r = p.length === 2 ? parseFloat(p[0]) / parseFloat(p[1]) : parseFloat(v);
        return function (w, h) { var x = w / h; return mm === 'min-' ? x >= r : mm === 'max-' ? x <= r : x === r; };
      }
      var useH = f === 'height' || f === 'block-size';
      return function (w, h) {
        var px = toPx(v), x = useH ? h : w;
        if (isNaN(px)) return false;
        return mm === 'min-' ? x >= px : mm === 'max-' ? x <= px : x === px;
      };
    }
    function unary() {
      if (word('not')) { var f = unary(); return function (w, h) { return !f(w, h); }; }
      ws();
      if (s[i] !== '(') throw new Error('expected (');
      var depth = 0, k = i;
      for (; k < s.length; k++) { if (s[k] === '(') depth++; else if (s[k] === ')' && --depth === 0) break; }
      var inner = s.slice(i + 1, k);
      i = k + 1;
      if (/^\s*(\(|not\b)/.test(inner)) return compile(inner);
      return feature(inner);
    }
    function and() {
      var f = unary();
      while (word('and')) { var g = unary(), a = f; f = (function (a, g) { return function (w, h) { return a(w, h) && g(w, h); }; })(a, g); }
      return f;
    }
    function or() {
      var f = and();
      while (word('or')) { var g = and(), a = f; f = (function (a, g) { return function (w, h) { return a(w, h) || g(w, h); }; })(a, g); }
      return f;
    }
    try { var fn = or(); ws(); return i >= s.length ? fn : never; } catch (e) { return never; }
  }
  window.__wcCompileCond = compile;
  function evalCond(q, w, h) {
    var fn = parsedCond[q.t] || (parsedCond[q.t] = compile(q.c));
    try { return fn(w, h); } catch (e) { return false; }
  }

  // ---------- containers ----------
  var tracked = new Map(); // el -> {names}
  var ro = new ResizeObserver(function (entries) {
    entries.forEach(function (e) { tag(e.target, e.contentRect.width, e.contentRect.height); });
  });
  function tag(el, w, h) {
    var info = tracked.get(el);
    if (!info) return;
    var list = [];
    for (var t in queries) {
      var q = queries[t];
      if (q.n && info.names.indexOf(q.n) < 0) continue;
      if (evalCond(q, w, h)) list.push(t);
    }
    var v = list.join(' ');
    if (el.getAttribute('data-wcq') !== v) el.setAttribute('data-wcq', v);
  }
  var badSel = {};
  function scan() {
    scanPending = false;
    tracked.forEach(function (info, el) { if (!el.isConnected) { ro.unobserve(el); tracked.delete(el); } });
    for (var sel in containerSels) {
      if (badSel[sel]) continue;
      var found;
      try { found = document.querySelectorAll(sel); } catch (e) { badSel[sel] = true; continue; }
      var names = containerSels[sel];
      for (var i = 0; i < found.length; i++) {
        var el = found[i], info = tracked.get(el);
        if (!info) { info = { names: [] }; tracked.set(el, info); ro.observe(el); }
        names.forEach(function (n) { if (info.names.indexOf(n) < 0) info.names.push(n); });
      }
    }
  }
  var scanPending = false;
  function scheduleScan() {
    if (scanPending) return;
    scanPending = true;
    requestAnimationFrame(scan);
  }
  function retagAll() {
    tracked.forEach(function (info, el) { var r = el.getBoundingClientRect(); tag(el, r.width, r.height); });
  }

  // ---------- color-mix ----------
  var probe;
  function toRGBA(color) {
    if (!probe) { probe = document.createElement('i'); probe.style.display = 'none'; document.documentElement.appendChild(probe); }
    probe.style.color = '';
    probe.style.color = color;
    if (!probe.style.color) return null;
    var m = /rgba?\(([^)]+)\)/.exec(getComputedStyle(probe).color);
    if (!m) return null;
    var p = m[1].split(/[\s,/]+/).filter(Boolean).map(parseFloat);
    return [p[0], p[1], p[2], p.length > 3 ? p[3] : 1];
  }
  function resolveVars(v, cs, depth) {
    if (depth > 8) return v;
    return v.replace(/var\(\s*(--[\w-]+)\s*(?:,\s*((?:[^()]|\([^()]*\))*))?\)/g, function (m, name, fb) {
      var val = cs.getPropertyValue(name).trim();
      if (!val) val = fb !== undefined ? fb.trim() : '';
      return resolveVars(val, cs, depth + 1);
    });
  }
  function splitTop(s, sep) {
    var out = [], d = 0, st = 0;
    for (var i = 0; i < s.length; i++) {
      var c = s[i];
      if (c === '(') d++; else if (c === ')') d--; else if (c === sep && d === 0) { out.push(s.slice(st, i)); st = i + 1; }
    }
    out.push(s.slice(st));
    return out;
  }
  function colorPart(s) {
    var pct = null, col = [];
    splitTop(s.trim(), ' ').forEach(function (f) {
      if (/^-?[0-9.]+%$/.test(f)) pct = parseFloat(f); else if (f) col.push(f);
    });
    return { c: col.join(' '), p: pct };
  }
  function computeMix(expr, cs, cur) {
    var parts = splitTop(resolveVars(expr, cs, 0), ',');
    if (parts.length < 3) return null;
    var A = colorPart(parts[1]), B = colorPart(parts[2]);
    var pa = A.p, pb = B.p;
    if (pa === null && pb === null) { pa = 50; pb = 50; } else if (pa === null) pa = 100 - pb; else if (pb === null) pb = 100 - pa;
    var sum = pa + pb;
    if (sum <= 0) return null;
    var alphaMul = sum < 100 ? sum / 100 : 1;
    pa /= sum; pb /= sum;
    var a = /^currentcolor$/i.test(A.c) ? cur : toRGBA(A.c), b = /^currentcolor$/i.test(B.c) ? cur : toRGBA(B.c);
    if (!a || !b) return null;
    var alpha = a[3] * pa + b[3] * pb;
    var rgb = [0, 1, 2].map(function (i) { return alpha ? Math.round((a[i] * a[3] * pa + b[i] * b[3] * pb) / alpha) : 0; });
    return 'rgba(' + rgb.join(',') + ',' + +(alpha * alphaMul).toFixed(4) + ')';
  }
  var mixTimer = 0;
  function computeMixes() {
    mixTimer = 0;
    var ctx = document.querySelector('.cds-root:not(html)') || document.body || document.documentElement;
    var cs = getComputedStyle(ctx);
    var cur = toRGBA(cs.color) || [0, 0, 0, 1];
    var root = document.documentElement.style, done = 0;
    for (var id in mixes) {
      var v = computeMix(mixes[id], cs, cur);
      if (v) { root.setProperty('--wcm-' + id, v); done++; }
    }
    if (!computeMixes.logged) { computeMixes.logged = true; log('mixes resolved', done, 'of', Object.keys(mixes).length); }
  }
  function scheduleMixes() { if (!mixTimer) mixTimer = setTimeout(computeMixes, 30); }

  // ---------- registry ----------
  var regTimer = 0;
  function loadRegistry() {
    regTimer = 0;
    fetch(base + 'registry.json', { cache: 'no-store', credentials: 'omit' }).then(function (r) { return r.json(); }).then(function (reg) {
      var newQ = 0, newC = 0, newM = 0;
      (reg.queries || []).forEach(function (q) { if (!queries[q.t]) { queries[q.t] = q; newQ++; } });
      (reg.containers || []).forEach(function (c) {
        if (!containerSels[c.s]) { containerSels[c.s] = []; newC++; }
        (c.n || []).forEach(function (n) { if (containerSels[c.s].indexOf(n) < 0) { containerSels[c.s].push(n); newC++; } });
      });
      (reg.mixes || []).forEach(function (m) { if (!mixes[m.i]) { mixes[m.i] = m.e; newM++; } });
      if (newQ || newC) { scan(); retagAll(); }
      if (newM) computeMixes();
    }).catch(function (e) { log('registry fetch failed', String(e)); });
  }
  function scheduleRegistry() { if (!regTimer) regTimer = setTimeout(loadRegistry, 80); }

  // ---------- inline <style> lowering ----------
  var needsLowering = /@container|color-mix\(|\((?:width|height)\s*[<>]|[<>]=?\s*(?:width|height)\)|[0-9]lh\b/;
  function lowerStyle(el) {
    if (el.__wcLowered || el.tagName !== 'STYLE') return;
    var text = el.textContent;
    if (!text || !needsLowering.test(text)) return;
    el.__wcLowered = true;
    fetch(base + 'css', { method: 'POST', body: text, headers: { 'content-type': 'text/plain' }, credentials: 'omit' })
      .then(function (r) { return r.ok ? r.text() : null; })
      .then(function (css) {
        if (css && el.textContent === text) { el.textContent = css; el.__wcLowered = true; }
        scheduleRegistry();
      }).catch(function (e) { el.__wcLowered = false; log('inline style lowering failed', String(e)); });
  }

  // ---------- wiring ----------
  new MutationObserver(function (muts) {
    var structural = false;
    for (var i = 0; i < muts.length; i++) {
      var m = muts[i];
      if (m.type === 'childList') {
        structural = true;
        for (var j = 0; j < m.addedNodes.length; j++) {
          var n = m.addedNodes[j];
          if (n.tagName === 'STYLE') lowerStyle(n);
          else if (n.tagName === 'LINK' && /stylesheet/.test(n.rel)) n.addEventListener('load', scheduleRegistry);
        }
        if (m.target.tagName === 'STYLE') { m.target.__wcLowered = false; lowerStyle(m.target); }
      } else if (m.type === 'attributes') {
        scheduleMixes();
      }
    }
    if (structural) scheduleScan();
  }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'data-mode', 'data-theme'] });
  matchMedia('(prefers-color-scheme: dark)').addListener(scheduleMixes);
  document.addEventListener('DOMContentLoaded', function () {
    try { rootPx = parseFloat(getComputedStyle(document.documentElement).fontSize) || 16; } catch (e) {}
    Array.prototype.forEach.call(document.querySelectorAll('style'), lowerStyle);
    loadRegistry();
  });
  window.addEventListener('load', scheduleRegistry);
  window.addEventListener('resize', function () { retagAll(); });
  window.__wcCssState = function () {
    return { queries: Object.keys(queries).length, containers: Object.keys(containerSels).length, tracked: tracked.size, mixes: Object.keys(mixes).length };
  };
})();
