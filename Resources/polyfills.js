// Runtime APIs that chatgpt.com / claude.ai expect but iOS 15.8 WebKit (Safari 15.6 feature set) lacks.
// Injected at document start in every frame. Each shim installs only if the API is missing.
(function () {
  'use strict';
  if (window.__wcPolyfills) return;
  if (/(^|\.)challenges\.cloudflare\.com$/.test(location.hostname)) return; // leave bot checks untouched
  window.__wcPolyfills = [];
  function def(obj, name, value) {
    if (!obj || name in obj) return;
    Object.defineProperty(obj, name, { value: value, writable: true, configurable: true, enumerable: false });
    window.__wcPolyfills.push(name);
  }

  // --- Symbols used by `using` / explicit resource management helpers
  if (typeof Symbol === 'function') {
    if (!Symbol.dispose) Symbol.dispose = Symbol('Symbol.dispose');
    if (!Symbol.asyncDispose) Symbol.asyncDispose = Symbol('Symbol.asyncDispose');
  }

  // --- Array (ES2023 change-array-by-copy, Safari 16)
  function toInt(n) { n = Number(n); return isNaN(n) ? 0 : Math.trunc(n); }
  var arrayLikes = [Array.prototype];
  ['Int8Array', 'Uint8Array', 'Uint8ClampedArray', 'Int16Array', 'Uint16Array', 'Int32Array', 'Uint32Array',
   'Float32Array', 'Float64Array', 'BigInt64Array', 'BigUint64Array'].forEach(function (n) {
    if (window[n]) arrayLikes.push(window[n].prototype);
  });
  arrayLikes.forEach(function (proto) {
    var isArr = proto === Array.prototype;
    function copy(self) { return isArr ? Array.prototype.slice.call(self) : self.slice(); }
    def(proto, 'toReversed', function () { return copy(this).reverse(); });
    def(proto, 'toSorted', function (cmp) {
      if (cmp !== undefined && typeof cmp !== 'function') throw new TypeError('comparator must be a function');
      return copy(this).sort(cmp);
    });
    def(proto, 'with', function (index, value) {
      var len = this.length, i = toInt(index);
      if (i < 0) i += len;
      if (i < 0 || i >= len) throw new RangeError('Invalid index');
      var c = copy(this); c[i] = value; return c;
    });
    def(proto, 'findLast', function (fn, thisArg) {
      for (var i = this.length - 1; i >= 0; i--) if (fn.call(thisArg, this[i], i, this)) return this[i];
    });
    def(proto, 'findLastIndex', function (fn, thisArg) {
      for (var i = this.length - 1; i >= 0; i--) if (fn.call(thisArg, this[i], i, this)) return i;
      return -1;
    });
  });
  def(Array.prototype, 'toSpliced', function () {
    var c = Array.prototype.slice.call(this);
    Array.prototype.splice.apply(c, arguments);
    return c;
  });
  def(Array, 'fromAsync', function (src, mapFn, thisArg) {
    return (async function () {
      var out = [], i = 0;
      if (src && typeof src[Symbol.asyncIterator] === 'function') {
        for await (var v of src) out.push(mapFn ? await mapFn.call(thisArg, v, i++) : v);
      } else {
        var items = src && typeof src[Symbol.iterator] === 'function' ? Array.from(src) : Array.from(src || []);
        for (var j = 0; j < items.length; j++) {
          var w = await items[j];
          out.push(mapFn ? await mapFn.call(thisArg, w, j) : w);
        }
      }
      return out;
    })();
  });

  // --- Object.groupBy / Map.groupBy (Safari 17.4)
  def(Object, 'groupBy', function (items, fn) {
    var out = Object.create(null), i = 0;
    for (var v of items) { var k = fn(v, i++); (out[k] || (out[k] = [])).push(v); }
    return out;
  });
  def(Map, 'groupBy', function (items, fn) {
    var out = new Map(), i = 0;
    for (var v of items) { var k = fn(v, i++); if (!out.has(k)) out.set(k, []); out.get(k).push(v); }
    return out;
  });

  // --- Promise
  def(Promise, 'withResolvers', function () {
    var r = {};
    r.promise = new this(function (res, rej) { r.resolve = res; r.reject = rej; });
    return r;
  });
  def(Promise, 'try', function (fn) {
    var args = Array.prototype.slice.call(arguments, 1);
    return new this(function (res) { res(fn.apply(undefined, args)); });
  });

  // --- Set methods (Safari 17)
  function setLike(o) { return { has: function (v) { return o.has(v); }, keys: function () { return o.keys(); }, size: o.size }; }
  def(Set.prototype, 'union', function (o) { var r = new Set(this); for (var v of setLike(o).keys()) r.add(v); return r; });
  def(Set.prototype, 'intersection', function (o) { var s = setLike(o), r = new Set(); this.forEach(function (v) { if (s.has(v)) r.add(v); }); return r; });
  def(Set.prototype, 'difference', function (o) { var s = setLike(o), r = new Set(); this.forEach(function (v) { if (!s.has(v)) r.add(v); }); return r; });
  def(Set.prototype, 'symmetricDifference', function (o) {
    var r = new Set(this), self = this;
    for (var v of setLike(o).keys()) { if (self.has(v)) r.delete(v); else r.add(v); }
    return r;
  });
  def(Set.prototype, 'isSubsetOf', function (o) { var s = setLike(o), ok = true; this.forEach(function (v) { if (!s.has(v)) ok = false; }); return ok; });
  def(Set.prototype, 'isSupersetOf', function (o) { for (var v of setLike(o).keys()) if (!this.has(v)) return false; return true; });
  def(Set.prototype, 'isDisjointFrom', function (o) { var s = setLike(o), ok = true; this.forEach(function (v) { if (s.has(v)) ok = false; }); return ok; });

  // --- String (Safari 16.4)
  def(String.prototype, 'isWellFormed', function () { return !/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(^|[^\uD800-\uDBFF])[\uDC00-\uDFFF]/.test(String(this)); });
  def(String.prototype, 'toWellFormed', function () {
    return String(this).replace(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|([^\uD800-\uDBFF]|^)[\uDC00-\uDFFF]/g, function (m, pre) {
      return pre !== undefined ? pre + '�' : '�';
    });
  });

  // --- Iterator helpers (Safari 18.4). Installed on %IteratorPrototype% so generators/Map/Set iterators get them.
  try {
    var IterProto = Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]()));
    if (typeof window.Iterator === 'undefined') {
      var IteratorCtor = function Iterator() {};
      IteratorCtor.prototype = IterProto;
      def(window, 'Iterator', IteratorCtor);
    }
    var wrapGen = function (gen) {
      var it = gen();
      return it;
    };
    def(IterProto, 'map', function (fn) { var src = this, i = 0; return wrapGen(function* () { for (var v of { [Symbol.iterator]: function () { return src; } }) yield fn(v, i++); }); });
    def(IterProto, 'filter', function (fn) { var src = this, i = 0; return wrapGen(function* () { for (var v of { [Symbol.iterator]: function () { return src; } }) if (fn(v, i++)) yield v; }); });
    def(IterProto, 'take', function (n) { var src = this; return wrapGen(function* () { if (n <= 0) return; var c = 0; for (var v of { [Symbol.iterator]: function () { return src; } }) { yield v; if (++c >= n) return; } }); });
    def(IterProto, 'drop', function (n) { var src = this; return wrapGen(function* () { var c = 0; for (var v of { [Symbol.iterator]: function () { return src; } }) { if (c++ < n) continue; yield v; } }); });
    def(IterProto, 'flatMap', function (fn) { var src = this, i = 0; return wrapGen(function* () { for (var v of { [Symbol.iterator]: function () { return src; } }) yield* fn(v, i++); }); });
    def(IterProto, 'toArray', function () { var out = []; for (var v of { [Symbol.iterator]: () => this }) out.push(v); return out; });
    def(IterProto, 'forEach', function (fn) { var i = 0; for (var v of { [Symbol.iterator]: () => this }) fn(v, i++); });
    def(IterProto, 'some', function (fn) { var i = 0; for (var v of { [Symbol.iterator]: () => this }) if (fn(v, i++)) return true; return false; });
    def(IterProto, 'every', function (fn) { var i = 0; for (var v of { [Symbol.iterator]: () => this }) if (!fn(v, i++)) return false; return true; });
    def(IterProto, 'find', function (fn) { var i = 0; for (var v of { [Symbol.iterator]: () => this }) if (fn(v, i++)) return v; });
    def(IterProto, 'reduce', function (fn, init) {
      var i = 0, acc = init, first = arguments.length < 2;
      for (var v of { [Symbol.iterator]: () => this }) { if (first) { acc = v; first = false; i++; continue; } acc = fn(acc, v, i++); }
      if (first) throw new TypeError('Reduce of empty iterator with no initial value');
      return acc;
    });
    if (window.Iterator) def(window.Iterator, 'from', function (o) {
      var it = typeof o[Symbol.iterator] === 'function' ? o[Symbol.iterator]() : o;
      if (it instanceof window.Iterator) return it;
      return (function* () { var r; while (!(r = it.next()).done) yield r.value; })();
    });
  } catch (e) {}

  // --- AbortSignal (timeout: Safari 16, any: Safari 17.4)
  if (window.AbortSignal) {
    def(AbortSignal, 'timeout', function (ms) {
      var c = new AbortController();
      setTimeout(function () {
        var err;
        try { err = new DOMException('signal timed out', 'TimeoutError'); } catch (e) { err = new Error('TimeoutError'); }
        c.abort(err);
      }, ms);
      return c.signal;
    });
    def(AbortSignal, 'any', function (signals) {
      var c = new AbortController();
      for (var s of signals) {
        if (s.aborted) { c.abort(s.reason); return c.signal; }
      }
      for (var t of signals) {
        t.addEventListener('abort', function (e) { c.abort(e.target.reason); }, { once: true });
      }
      return c.signal;
    });
    def(AbortSignal.prototype, 'throwIfAborted', function () { if (this.aborted) throw this.reason; });
  }

  // --- Streams: async iteration (not shipped in any iOS Safari) and ReadableStream.from
  if (window.ReadableStream) {
    var rsValues = function (opts) {
      var reader = this.getReader(), preventCancel = !!(opts && opts.preventCancel);
      var it = {
        next: function () { return reader.read().then(function (r) { if (r.done) reader.releaseLock(); return r; }); },
        return: function (value) {
          var p = preventCancel ? Promise.resolve() : reader.cancel(value);
          return p.then(function () { reader.releaseLock(); return { done: true, value: value }; });
        }
      };
      it[Symbol.asyncIterator] = function () { return this; };
      return it;
    };
    def(ReadableStream.prototype, 'values', rsValues);
    if (!ReadableStream.prototype[Symbol.asyncIterator]) {
      Object.defineProperty(ReadableStream.prototype, Symbol.asyncIterator, { value: rsValues, writable: true, configurable: true });
      window.__wcPolyfills.push('ReadableStream@@asyncIterator');
    }
    def(ReadableStream, 'from', function (src) {
      var it = src[Symbol.asyncIterator] ? src[Symbol.asyncIterator]() : src[Symbol.iterator]();
      return new ReadableStream({
        pull: function (ctl) { return Promise.resolve(it.next()).then(function (r) { if (r.done) ctl.close(); else ctl.enqueue(r.value); }); },
        cancel: function (reason) { if (it.return) return it.return(reason); }
      });
    });
  }

  // --- Response.json static (Safari 17)
  if (window.Response) def(Response, 'json', function (data, init) {
    init = init || {};
    var headers = new Headers(init.headers || {});
    if (!headers.has('content-type')) headers.set('content-type', 'application/json');
    return new Response(JSON.stringify(data), { status: init.status || 200, statusText: init.statusText || '', headers: headers });
  });

  // --- URL.canParse / URL.parse (Safari 17 / 18)
  def(URL, 'canParse', function (u, base) { try { new URL(u, base); return true; } catch (e) { return false; } });
  def(URL, 'parse', function (u, base) { try { return new URL(u, base); } catch (e) { return null; } });
  if (window.URLSearchParams && !('size' in URLSearchParams.prototype)) {
    Object.defineProperty(URLSearchParams.prototype, 'size', { get: function () { var n = 0; this.forEach(function () { n++; }); return n; }, configurable: true });
  }

  // --- requestIdleCallback (not in iOS Safari)
  def(window, 'requestIdleCallback', function (cb, opts) {
    var start = Date.now();
    return setTimeout(function () {
      cb({ didTimeout: false, timeRemaining: function () { return Math.max(0, 50 - (Date.now() - start)); } });
    }, 1);
  });
  def(window, 'cancelIdleCallback', function (id) { clearTimeout(id); });

  // --- Element.checkVisibility (Safari 17.4)
  if (window.Element) def(Element.prototype, 'checkVisibility', function (opts) {
    if (!this.isConnected) return false;
    var cs = getComputedStyle(this);
    if (cs.display === 'none') return false;
    if (this.getClientRects().length === 0 && cs.display !== 'contents') return false;
    if (opts && (opts.checkVisibilityCSS || opts.visibilityProperty) && cs.visibility !== 'visible') return false;
    if (opts && (opts.checkOpacity || opts.opacityProperty) && cs.opacity === '0') return false;
    return true;
  });

  // --- Notification: absent before iOS 16.4; some code reads Notification.permission unguarded.
  if (typeof window.Notification === 'undefined') {
    var N = function Notification() { throw new TypeError('Notifications are not supported'); };
    N.permission = 'denied';
    N.requestPermission = function (cb) { if (cb) cb('denied'); return Promise.resolve('denied'); };
    N.maxActions = 0;
    def(window, 'Notification', N);
  }

  // --- structuredClone fallback (present on 15.4+, kept for safety)
  def(window, 'structuredClone', function (v) { return JSON.parse(JSON.stringify(v)); });
})();
