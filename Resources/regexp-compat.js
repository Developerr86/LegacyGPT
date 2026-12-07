// RegExp features newer than iOS 15 JavaScriptCore, emulated on top of the native engine.
// The JS rewriter (esbuild) turns regex literals that use them into `new RegExp(...)` calls,
// which land here:
//  * lookbehind (?<=x) / (?<!x)  -> LookbehindRegExp (exact for the common cases; see notes)
//  * the `v` flag               -> retried as `u`
(function () {
  'use strict';
  var N = window.RegExp;
  if (N.__wcPatched) return;
  var lookbehindNative = true;
  try { new N('(?<=a)b'); } catch (e) { lookbehindNative = false; }
  var vNative = true;
  try { new N('a', 'v'); } catch (e) { vNative = false; }
  if (lookbehindNative && vNative) return;

  var nativeExec = N.prototype.exec;
  var seen = window.__wcLookbehinds = [];

  // ---- pattern analysis -------------------------------------------------------------
  function analyze(src) {
    var groups = [], lbs = [], stack = [], inClass = false, lbDepth = 0;
    for (var i = 0; i < src.length; i++) {
      var c = src[i];
      if (c === '\\') { i++; continue; }
      if (inClass) { if (c === ']') inClass = false; continue; }
      if (c === '[') { inClass = true; continue; }
      if (c === '(') {
        if (src[i + 1] !== '?') { groups.push({ start: i, inLB: lbDepth > 0 }); stack.push({ t: 'cap' }); continue; }
        if (src[i + 2] === '<' && (src[i + 3] === '=' || src[i + 3] === '!')) {
          var outer = lbDepth === 0, lb = null;
          if (outer) { lb = { start: i, negative: src[i + 3] === '!', firstGroup: groups.length + 1 }; lbs.push(lb); }
          lbDepth++;
          stack.push({ t: 'lb', lb: lb });
          continue;
        }
        if (src[i + 2] === '<') { groups.push({ start: i, inLB: lbDepth > 0 }); stack.push({ t: 'cap' }); continue; }
        stack.push({ t: 'other' });
        continue;
      }
      if (c === ')') {
        var top = stack.pop();
        if (top && top.t === 'lb') {
          lbDepth--;
          if (top.lb) { top.lb.end = i; top.lb.groupCount = groups.length - (top.lb.firstGroup - 1); }
        }
      }
    }
    // New numbering: captures outside lookbehinds plus one marker group per lookbehind, in source order.
    var events = [];
    groups.forEach(function (g, k) { if (!g.inLB) events.push({ pos: g.start, orig: k + 1 }); });
    lbs.forEach(function (l, k) { events.push({ pos: l.start, lb: k }); });
    events.sort(function (a, b) { return a.pos - b.pos; });
    var origToNew = [], markerNew = [];
    events.forEach(function (e, k) { if (e.lb === undefined) origToNew[e.orig] = k + 1; else markerNew[e.lb] = k + 1; });

    function renumber(seg, map) {
      var out = '', cls = false;
      for (var j = 0; j < seg.length; j++) {
        var ch = seg[j];
        if (ch === '\\') {
          var m = !cls && /^[1-9]\d*/.exec(seg.slice(j + 1));
          if (m) { var n = map(+m[0]); out += '\\' + (n === undefined ? m[0] : n); j += m[0].length; continue; }
          out += ch + (seg[j + 1] || ''); j++; continue;
        }
        if (cls) { if (ch === ']') cls = false; } else if (ch === '[') cls = true;
        out += ch;
      }
      return out;
    }
    var outer = '', pos = 0;
    lbs.forEach(function (l) {
      outer += renumber(src.slice(pos, l.start), function (n) { return origToNew[n]; }) + '()';
      pos = l.end + 1;
      l.body = renumber(src.slice(l.start + 4, l.end), function (n) {
        return n >= l.firstGroup && n < l.firstGroup + l.groupCount ? n - l.firstGroup + 1 : undefined;
      });
      l.maxLen = maxLength(l.body);
    });
    outer += renumber(src.slice(pos), function (n) { return origToNew[n]; });
    return { pattern: outer, lbs: lbs, origToNew: origToNew, markerNew: markerNew, groupCount: groups.length };
  }

  // Upper bound on the UTF-16 length a lookbehind body can match (Infinity if unbounded).
  function maxLength(body) {
    var atoms = 0, cls = false;
    for (var i = 0; i < body.length; i++) {
      var c = body[i];
      if (cls) { if (c === '\\') i++; else if (c === ']') cls = false; continue; }
      if (c === '\\') {
        var nx = body[i + 1];
        if (/[1-9k]/.test(nx)) return Infinity;
        if (/[pPu]/.test(nx) && body[i + 2] === '{') { i = body.indexOf('}', i); }
        else if (nx === 'u') i += 5; else if (nx === 'x') i += 3; else i++;
        if (!/[bB]/.test(nx)) atoms++;
        continue;
      }
      if (c === '*' || c === '+') return Infinity;
      if (c === '{') {
        var q = /^\{(\d+)(,(\d*))?\}/.exec(body.slice(i));
        if (!q || (q[2] && !q[3])) return Infinity;
        atoms += +(q[3] || q[1]) * 1; // generous
        i += q[0].length - 1;
        continue;
      }
      if (c === '[') { cls = true; atoms++; continue; }
      if ('()|?^$'.indexOf(c) >= 0) continue;
      atoms++;
    }
    return atoms * 2;
  }

  function stripFlags(f, drop) { return f.split('').filter(function (x) { return drop.indexOf(x) < 0; }).join(''); }

  // ---- the emulating subclass ----------------------------------------------------------
  class LookbehindRegExp extends N {
    constructor(pattern, flags) {
      var src = pattern instanceof N ? (pattern.__wcSource !== undefined ? pattern.__wcSource : pattern.source) : String(pattern);
      var fl = flags === undefined ? (pattern instanceof N ? pattern.flags : '') : String(flags);
      if (!vNative && fl.indexOf('v') >= 0) fl = fl.replace('v', 'u');
      var info = analyze(src);
      var base = stripFlags(fl, 'gyd');
      super(info.pattern, base + 'gd' + (fl.indexOf('y') >= 0 ? 'y' : ''));
      var hidden = { __wcSource: src, __wcFlags: fl, __wcInfo: info, __wcBase: base };
      for (var k in hidden) Object.defineProperty(this, k, { value: hidden[k] });
      if (seen.length < 200) seen.push(src);
    }
    get source() { return this.__wcSource; }
    get flags() { return this.__wcFlags; }
    get global() { return this.__wcFlags.indexOf('g') >= 0; }
    get sticky() { return this.__wcFlags.indexOf('y') >= 0; }
    get hasIndices() { return this.__wcFlags.indexOf('d') >= 0; }
    toString() { return '/' + this.__wcSource + '/' + this.__wcFlags; }

    exec(input) {
      var s = String(input), info = this.__wcInfo;
      var g = this.global, y = this.sticky;
      var saved = this.lastIndex;
      var start = g || y ? Math.max(0, Math.min(Number(saved) || 0, Number.MAX_SAFE_INTEGER)) : 0;
      if (start > s.length) { if (g || y) this.lastIndex = 0; return null; }
      var pos = start;
      for (;;) {
        this.lastIndex = pos;
        var m = nativeExec.call(this, s);
        if (!m) break;
        var caps = this.__wcVerify(m, s);
        if (caps) {
          var end = m.index + m[0].length;
          var res = [m[0]];
          for (var gi = 1; gi <= info.groupCount; gi++) {
            var ni = info.origToNew[gi];
            res[gi] = ni !== undefined ? m[ni] : caps[gi];
          }
          res.index = m.index;
          res.input = s;
          res.groups = m.groups;
          if (this.hasIndices) {
            var ind = [m.indices[0]];
            for (var gj = 1; gj <= info.groupCount; gj++) { var nj = info.origToNew[gj]; ind[gj] = nj !== undefined ? m.indices[nj] : undefined; }
            ind.groups = m.indices.groups;
            res.indices = ind;
          }
          this.lastIndex = g || y ? end : saved;
          return res;
        }
        if (y) break;
        pos = m.index + 1;
        if (pos > s.length) break;
      }
      this.lastIndex = g || y ? 0 : saved;
      return null;
    }

    __wcVerify(m, s) {
      var info = this.__wcInfo, caps = {};
      for (var k = 0; k < info.lbs.length; k++) {
        var ix = m.indices[info.markerNew[k]];
        if (!ix) continue; // this lookbehind wasn't on the matched path
        var lb = info.lbs[k], p = ix[0];
        var hit = lookbehindAt(lb, this.__wcBase, s, p);
        if (lb.negative ? hit : !hit) return null;
        if (hit && lb.groupCount) for (var j = 1; j <= lb.groupCount; j++) caps[lb.firstGroup + j - 1] = hit[j];
      }
      return caps;
    }
  }

  // Does lb.body match a substring of s that ends exactly at p? Returns the match or null.
  function lookbehindAt(lb, baseFlags, s, p) {
    if (!lb.check) lb.check = new P('(?:' + lb.body + ')(?![\\s\\S])', baseFlags + 'y');
    var prefix = s.slice(0, p), re = lb.check;
    var lo = lb.maxLen === Infinity ? 0 : Math.max(0, p - lb.maxLen);
    if (lb.groupCount) {            // prefer the longest match, like a real backwards lookbehind
      for (var q = lo; q <= p; q++) { re.lastIndex = q; var m = re.exec(prefix); if (m) return m; }
    } else {
      for (var r = p; r >= lo; r--) { re.lastIndex = r; var n = re.exec(prefix); if (n) return n; }
    }
    return null;
  }

  // ---- constructor replacement ----------------------------------------------------------
  var P = function RegExp(pattern, flags) {
    try {
      return new.target ? Reflect.construct(N, arguments, new.target === P ? N : new.target) : N.apply(this, arguments);
    } catch (e) {
      if (!(e instanceof SyntaxError)) throw e;
      var src = pattern instanceof N ? (pattern.__wcSource !== undefined ? pattern.__wcSource : pattern.source) : String(pattern === undefined ? '' : pattern);
      var fl = flags === undefined ? (pattern instanceof N ? pattern.flags : '') : String(flags);
      if (!lookbehindNative && /\(\?<[=!]/.test(src)) return new LookbehindRegExp(src, fl);
      if (!vNative && fl.indexOf('v') >= 0) return new N(src, fl.replace('v', 'u'));
      throw e;
    }
  };
  P.prototype = N.prototype;
  Object.setPrototypeOf(P, N);
  Object.defineProperty(N.prototype, 'constructor', { value: P, writable: true, configurable: true });
  Object.defineProperty(P, '__wcPatched', { value: true });
  Object.defineProperty(N, '__wcPatched', { value: true });
  window.RegExp = P;
  window.__wcLookbehindRegExp = LookbehindRegExp;
})();
