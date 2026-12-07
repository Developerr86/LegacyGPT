// Answers the sites' telemetry calls (real-user monitoring, event logging, page timings) in-page with a fake
// success, so they cost no network or retries on the A10. Blocking them outright would make the SDKs queue and
// retry. Count of stubbed calls: window.__wcQuieted.
(function () {
  if (window.__wcQuiet) return;
  window.__wcQuiet = true;
  var patterns = {
    'claude.ai': /^\/(api\/v2\/rum|api\/event_logging\/|edge-api\/page-timings)/,
    'chatgpt.com': /^\/ces\/v1\/rgstr/,
  };
  var host = location.hostname.replace(/^www\./, '');
  var re = patterns[host];
  if (!re) return;
  var counts = window.__wcQuieted = {};
  function match(u) {
    try {
      var x = new URL(u, location.href);
      if (x.hostname.replace(/^www\./, '') !== host || !re.test(x.pathname)) return false;
      var k = x.pathname.split('/').slice(0, 4).join('/');
      counts[k] = (counts[k] || 0) + 1;
      return true;
    } catch (e) { return false; }
  }
  var origFetch = window.fetch;
  if (origFetch) {
    window.fetch = function (input) {
      var url = typeof input === 'string' ? input : (input && input.url) || String(input);
      if (match(url)) {
        return Promise.resolve(new Response('{"success":true}', { status: 202, headers: { 'content-type': 'application/json' } }));
      }
      return origFetch.apply(this, arguments);
    };
  }
  if (navigator.sendBeacon) {
    var origBeacon = navigator.sendBeacon.bind(navigator);
    navigator.sendBeacon = function (url) { return match(url) ? true : origBeacon.apply(null, arguments); };
  }
})();
