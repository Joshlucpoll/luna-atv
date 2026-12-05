// navigator.getGamepads() backed by native GameController state (see GamepadBridge.swift).
(() => {
  const pads = [null, null, null, null];
  const start = performance.now();
  const button = v => ({ pressed: v > 0.1, touched: v > 0, value: v });
  let homeUntil = 0;  // fallback Home press (see __lunaHome)
  const make = (p, held) => ({ id: p.id, index: p.index, connected: true, mapping: 'standard', timestamp: performance.now() - start,
    buttons: p.buttons.map((v, j) => button(j === 16 && held ? 1 : v)), axes: p.axes, vibrationActuator: null, hapticActuators: [], _key: p.key, _raw: p });
  const disconnect = i => {
    const gone = { ...pads[i], connected: false }; pads[i] = null;
    dispatchEvent(Object.assign(new Event('gamepaddisconnected'), { gamepad: gone }));
  };
  window.__lunaPads = list => {
    const seen = new Set(), held = performance.now() < homeUntil;
    for (const p of list) {
      seen.add(p.index);
      // A different controller now in this slot: announce it as a disconnect + connect, as a browser would.
      if (pads[p.index] && pads[p.index]._key !== p.key) disconnect(p.index);
      const fresh = !pads[p.index];
      pads[p.index] = make(p, held && p.index === list[0].index);
      if (fresh) dispatchEvent(Object.assign(new Event('gamepadconnected'), { gamepad: pads[p.index] }));
    }
    for (let i = 0; i < 4; i++) if (pads[i] && !seen.has(i)) disconnect(i);
  };
  // Hold Home on the first pad for 400 ms, for when Luna's overlay module can't be found.
  const pressHome = () => {
    const i = pads.findIndex(Boolean);
    if (i < 0) return;
    homeUntil = performance.now() + 400;
    pads[i] = make(pads[i]._raw, true);
    // A second press inside the 400 ms extends homeUntil; only the last timer lets go.
    setTimeout(() => { if (pads[i] && performance.now() >= homeUntil) pads[i] = make(pads[i]._raw, false); }, 410);
  };
  Navigator.prototype.getGamepads = function () { return pads.slice(); };
  // Home: Luna's own gamepad poller misses short or repeated Home presses, so call its overlay toggle directly.
  // shortcut: webpack module id 48667 (overlay actions) is from Luna's Dec 2026 build; on a
  // new build they change and Home falls back to a held gamepad Home press (pressHome).
  let req;
  const luna = id => {
    if (!req) { const k = Object.keys(window).find(k => /^webpackChunk/.test(k)); if (k) window[k].push([[Symbol('luna')], {}, r => { req = r; }]); }
    try { return req && req(id); } catch (e) { return null; }
  };
  window.__lunaHome = () => {
    const actions = luna(48667);
    if (actions && actions.d && typeof actions.d.toggleOverlay === 'function') { actions.d.toggleOverlay(); return 'toggled'; }
    pressHome();
    return 'fallback';
  };

  // Remote/arrow keys are already sent as gamepad buttons natively; stop Luna also seeing them as keyboard input.
  const bridged = new Set(['ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Enter', 'Escape', ' ']);
  for (const t of ['keydown', 'keyup', 'keypress']) addEventListener(t, e => {
    const el = e.target;
    if (bridged.has(e.key) && !(el && (el.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(el.tagName)))) {
      e.stopImmediatePropagation(); e.preventDefault();
    }
  }, true);
})();
