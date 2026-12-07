// Text entry and d-pad navigation for tvOS.
// - Select on a text field asks native for tvOS's own text-entry screen (iPhone keyboard, AutoFill) and
//   writes the answer back into the field.
// - Pages that Luna doesn't drive with a controller (Amazon sign-in) get simple spatial navigation:
//   d-pad moves focus, Select clicks, Back goes back.
(() => {
  if (window.__lunaPromptDone) return;
  const textTypes = /^(text|email|password|tel|number|search|url)$/;
  const isText = el => !!el && ((el.tagName === 'INPUT' && textTypes.test(el.type || 'text')) || el.tagName === 'TEXTAREA');
  const onLuna = () => window.__lunaSites.luna.test(location.host);

  let nextId = 0;
  const waiting = new Map();
  const ask = el => {
    const id = ++nextId;
    waiting.set(id, el);
    const label = (el.labels && el.labels[0] && el.labels[0].textContent) || el.getAttribute('aria-label') || el.placeholder || el.name || '';
    window.webkit.messageHandlers.prompt.postMessage({ id, type: el.type || 'text', label: label.trim().replace(/\s+/g, ' ').slice(0, 80),
      value: el.type === 'password' ? '' : el.value, autocomplete: el.autocomplete || '' });
  };
  window.__lunaPromptDone = (id, value) => {
    const el = waiting.get(id);
    waiting.delete(id);
    if (!el || value == null) return;
    // Use the prototype setter so React-style pages see the change, then fire the events forms listen for.
    const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, value);
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    el.focus();
  };

  const focusables = () => [...document.querySelectorAll('a[href],button,input:not([type=hidden]),select,textarea,[tabindex]:not([tabindex="-1"]),[role=button]')]
    .filter(e => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && !e.disabled && getComputedStyle(e).visibility !== 'hidden'; });
  const move = dir => {
    const cur = document.activeElement && document.activeElement !== document.body ? document.activeElement : null;
    const list = focusables();
    if (!list.length) return;
    if (!cur) { list[0].focus(); return; }
    const a = cur.getBoundingClientRect(), ax = a.left + a.width / 2, ay = a.top + a.height / 2;
    let best = null, bestScore = Infinity;
    for (const e of list) {
      if (e === cur) continue;
      const r = e.getBoundingClientRect(), dx = r.left + r.width / 2 - ax, dy = r.top + r.height / 2 - ay;
      const ahead = { up: -dy, down: dy, left: -dx, right: dx }[dir];
      if (ahead <= 1) continue;
      const score = ahead + 2 * (dir === 'up' || dir === 'down' ? Math.abs(dx) : Math.abs(dy));
      if (score < bestScore) { bestScore = score; best = e; }
    }
    if (best) { best.focus(); best.scrollIntoView({ block: 'nearest', inline: 'nearest' }); }
  };
  const activate = () => {
    const el = document.activeElement;
    if (isText(el)) ask(el);
    else if (el && el !== document.body) el.click();
  };

  // Ride on the gamepad feed (gamepad-polyfill.js): act on rising edges of the first pad's buttons.
  let prev = [];
  const feed = window.__lunaPads;
  window.__lunaPads = list => {
    if (feed) feed(list);
    const b = (list[0] && list[0].buttons) || [];
    const edge = i => b[i] > 0.5 && !(prev[i] > 0.5);
    if (!onLuna()) {
      if (edge(12)) move('up');
      if (edge(13)) move('down');
      if (edge(14)) move('left');
      if (edge(15)) move('right');
      if (edge(0)) activate();
      if (edge(1)) history.back();
    } else if (edge(0) && isText(document.activeElement)) {
      ask(document.activeElement);  // Luna moves focus itself; we only add typing
    }
    prev = b.slice();
  };

  if (!onLuna()) {
    const style = document.createElement('style');
    // Amazon's sign-in pages are desktop-sized (a ~350 px column at 1920 wide): scale them up for a TV.
    style.textContent = 'html { zoom: 1.5 !important; } :focus { outline: 3px solid #ff9900 !important; outline-offset: 2px !important; }';
    document.documentElement.appendChild(style);
    // Start on the first text field, so sign-in pages are one Select away from typing.
    addEventListener('DOMContentLoaded', () => { const f = focusables().find(isText); if (f && document.activeElement === document.body) f.focus(); });
  }
})();
