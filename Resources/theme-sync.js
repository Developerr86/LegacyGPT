// Reports the colour along the top edge of the page to native code (handler "wcTheme"), so the status bar
// strip above the web view and the status bar text follow the site's light/dark theme. Main frame only.
(function () {
  if (window.top !== window) return;
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.wcTheme;
  if (!handler) return;

  function parse(c) {
    var m = /rgba?\(([^)]+)\)/.exec(c || '');
    if (!m) return null;
    var p = m[1].split(/[\s,\/]+/).filter(Boolean).map(parseFloat);
    if (p.length < 3) return null;
    return { r: p[0], g: p[1], b: p[2], a: p.length > 3 ? p[3] : 1 };
  }

  // First mostly-opaque background at or above el.
  function bgAt(el) {
    while (el && el.nodeType === 1) {
      var c = parse(getComputedStyle(el).backgroundColor);
      if (c && c.a > 0.5) return c;
      el = el.parentElement;
    }
    return null;
  }

  function key(c) { return Math.round(c.r) + ',' + Math.round(c.g) + ',' + Math.round(c.b); }

  var last = null;
  function sample() {
    if (!document.documentElement) return;
    var w = window.innerWidth || document.documentElement.clientWidth;
    // Several points along the top row, so one header button doesn't decide it; majority wins.
    var counts = {}, best = null, bestN = 0;
    [1, w / 2, w - 2].forEach(function (x) {
      var c = bgAt(document.elementFromPoint(x, 1));
      if (!c) return;
      var k = key(c);
      counts[k] = (counts[k] || 0) + 1;
      if (counts[k] > bestN) { bestN = counts[k]; best = c; }
    });
    var c = best || bgAt(document.body) || bgAt(document.documentElement);
    var dark = window.matchMedia && matchMedia('(prefers-color-scheme: dark)').matches;
    if (!c) c = dark ? { r: 0, g: 0, b: 0 } : { r: 255, g: 255, b: 255 };
    var k = key(c);
    if (k === last) return;
    last = k;
    handler.postMessage({ r: Math.round(c.r), g: Math.round(c.g), b: Math.round(c.b), systemDark: !!dark });
  }

  var pending = false;
  function schedule() {
    if (pending) return;
    pending = true;
    requestAnimationFrame(function () { pending = false; try { sample(); } catch (e) {} });
  }

  var mo = new MutationObserver(schedule);
  function observe() {
    var opts = { attributes: true, attributeFilter: ['class', 'style', 'data-theme', 'data-mode'] };
    mo.observe(document.documentElement, opts);
    if (document.body) mo.observe(document.body, opts);
  }
  observe();
  document.addEventListener('DOMContentLoaded', function () { observe(); schedule(); });
  window.addEventListener('load', schedule);
  window.addEventListener('pageshow', schedule);
  document.addEventListener('visibilitychange', schedule);
  try {
    var mq = matchMedia('(prefers-color-scheme: dark)');
    if (mq.addEventListener) mq.addEventListener('change', schedule); else mq.addListener(schedule);
  } catch (e) {}
  // Theme toggles in the sites' settings, sheets and overlays don't always touch html/body attributes.
  setInterval(function () { if (!document.hidden) schedule(); }, 1500);
  window.__wcThemeResample = function () { last = null; sample(); return last; };
})();
