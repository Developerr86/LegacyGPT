// Page half of the native composer (Sources/ComposerOverlay.swift). Reports where the site's prompt editor is,
// how it looks and what it contains (handler "wcComposer"). Takes text typed natively through
// window.__wcComposer.setText() without focusing the web editor, so the site's keyboard and per-keystroke
// rendering never run. Main frame only.
(function () {
  if (window.top !== window || window.__wcComposer) return;
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.wcComposer;
  if (!handler) return;
  var host = location.hostname.replace(/^www\./, '');

  function key(o) { return Object.assign({ key: 'a', code: 'KeyA', keyCode: 65, which: 65, metaKey: true, bubbles: true, cancelable: true }, o || {}); }
  // ChatGPT: no editor handle on the element. ProseMirror's own keymap (select all) plus its paste handler work on
  // its state without DOM focus.
  function pmSetText(ed, t) {
    ed.dispatchEvent(new KeyboardEvent('keydown', key()));
    if (t) {
      var dt = new DataTransfer();
      dt.setData('text/plain', t);
      ed.dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true }));
    } else {
      ed.dispatchEvent(new KeyboardEvent('keydown', key({ key: 'Backspace', code: 'Backspace', keyCode: 8, which: 8, metaKey: false })));
    }
  }
  // Claude: its editor exposes a Tiptap-style API on the element. setContent doesn't focus (clearContent does).
  function cmdSetText(ed, t) {
    if (ed.editor && ed.editor.commands && ed.editor.commands.setContent) ed.editor.commands.setContent(t);
    else pmSetText(ed, t);
  }
  var sites = {
    'chatgpt.com': { editor: '#prompt-textarea[contenteditable="true"], form div.ProseMirror[contenteditable="true"]', set: pmSetText },
    'claude.ai': { editor: 'div.ProseMirror[contenteditable="true"][data-testid="chat-input"]', set: cmdSetText },
  };
  var site = sites[host];
  if (!site) return;

  function editor() { return document.querySelector(site.editor); }
  function textOf(ed) {
    var blocks = ed.children.length ? Array.prototype.map.call(ed.children, function (b) { return b.innerText.replace(/\n$/, ''); }) : [ed.innerText];
    return blocks.join('\n').replace(/ /g, ' ').replace(/\n+$/, '');
  }
  function opaqueBg(el) {
    for (var e = el; e && e.nodeType === 1; e = e.parentElement) {
      var c = getComputedStyle(e).backgroundColor, m = /rgba?\(([^)]+)\)/.exec(c);
      if (m) { var p = m[1].split(/[\s,\/]+/).map(parseFloat); if (p.length < 4 || p[3] > 0.9) return { el: e, color: c }; }
    }
    return { el: document.body, color: getComputedStyle(document.body).backgroundColor };
  }
  function rectOf(el) { var r = el.getBoundingClientRect(); return [r.left, r.top, r.width, r.height].map(function (v) { return Math.round(v * 10) / 10; }); }

  function norm(t) { return String(t).replace(/\s+/g, ' ').trim(); }
  var last = '', seq = 0;
  function report(force) {
    var ed = editor(), msg;
    if (!ed) msg = { present: false };
    else {
      var r = ed.getBoundingClientRect(), cs = getComputedStyle(ed);
      var cx = r.left + Math.min(r.width / 2, 40), cy = r.top + Math.min(r.height / 2, 12);
      var offscreen = cy < 0 || cy > window.innerHeight;
      var hit = r.width > 0 && r.height > 0 && !offscreen && document.elementFromPoint(cx, cy);
      var visible = !!hit && (hit === ed || ed.contains(hit) || hit.contains(ed));
      var card = opaqueBg(ed);
      var ph = ed.querySelector('[data-placeholder]'), phColor = '';
      if (ph) { try { phColor = getComputedStyle(ph, '::before').color; } catch (e) {} }
      msg = {
        present: true, visible: visible, offscreen: offscreen, rect: rectOf(ed), card: rectOf(card.el), bg: card.color,
        color: cs.color, placeholderColor: phColor, fontSize: parseFloat(cs.fontSize), lineHeight: parseFloat(cs.lineHeight) || 0,
        placeholder: (ph && ph.getAttribute('data-placeholder')) || ed.getAttribute('aria-label') || '',
        text: textOf(ed), seq: seq,
      };
    }
    var s = JSON.stringify(msg);
    if (!force && s === last) return;
    last = s;
    handler.postMessage(msg);
  }
  var pending = false;
  function schedule() {
    if (pending) return;
    pending = true;
    requestAnimationFrame(function () { pending = false; try { report(); } catch (e) {} });
  }

  window.__wcComposer = {
    // n: native's push counter, echoed in reports so stale ones aren't adopted.
    setText: function (t, n) {
      var ed = editor();
      if (!ed) return false;
      if (n) seq = n;
      if (norm(textOf(ed)) !== norm(t)) site.set(ed, t);
      report();
      return true;
    },
    report: function () { last = ''; report(true); return last; },
  };

  var watched = null, ro = window.ResizeObserver ? new ResizeObserver(schedule) : null;
  var mo = new MutationObserver(schedule);
  function watch() {
    var ed = editor();
    if (ed === watched) return;
    if (watched) { mo.disconnect(); if (ro) ro.disconnect(); }
    watched = ed;
    if (ed) {
      mo.observe(ed, { childList: true, subtree: true, characterData: true });
      if (ro) ro.observe(ed);
    }
    schedule();
  }
  window.addEventListener('resize', schedule);
  if (window.visualViewport) visualViewport.addEventListener('resize', schedule);
  document.addEventListener('scroll', schedule, true);
  // Sheets, menus and route changes move or cover the editor without touching it.
  setInterval(function () { if (!document.hidden) { watch(); schedule(); } }, 400);
  document.addEventListener('DOMContentLoaded', watch);
})();
