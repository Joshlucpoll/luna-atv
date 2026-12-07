// Reads Luna's "Continue playing" row and sends it to native for the tvOS Top Shelf (RecentGamesStore.swift).
// Tiles carry no links: the game's page path lives in the tile component's React props
// (actions[].payload.fallbackAction.target = "/game/<slug>/<ASIN>").
// An empty list clears the Top Shelf: sent when signed out, or when the home page has no "Continue playing" row.
(() => {
  if (window.__lunaRecent) return;
  window.__lunaRecent = true;
  const post = list => window.webkit.messageHandlers.recent.postMessage(list);
  // Amazon's sign-in pages mean signed out (or re-checking the password): drop the old games. They come back
  // from the home page after sign-in.
  if (window.__lunaSites.amazon.test(location.host) && location.pathname.startsWith('/ap/')) return post([]);
  if (!window.__lunaSites.luna.test(location.host)) return;
  // shortcut: module 52331 (root store) is from Luna's Dec 2026 build, as in gamepad-polyfill.js; if it moves,
  // only the signed-out check is lost.
  let req;
  const rootStore = () => {
    try {
      if (!req) { const k = Object.keys(window).find(k => /^webpackChunk/.test(k)); if (k) window[k].push([[Symbol('recent')], {}, r => { req = r; }]); }
      return req && req(52331).rootStore;
    } catch (e) {}
  };
  const target = el => {
    const key = Object.keys(el).find(k => k.startsWith('__reactFiber'));
    for (let f = key && el[key], i = 0; f && i < 8; f = f.return, i++) {
      for (const a of (f.memoizedProps && f.memoizedProps.actions) || []) {
        const t = a && a.payload && ((a.payload.fallbackAction && a.payload.fallbackAction.target) || a.payload.target);
        if (typeof t === 'string' && /^\/game\//.test(t)) return t;
      }
    }
  };
  // Prefer the untransformed art URL from props; else strip the CDN's resize/format suffix (._SX900_..._.png -> .png).
  const art = img => {
    const key = Object.keys(img).find(k => k.startsWith('__reactProps'));
    const src = (key && img[key].src) || img.currentSrc || img.src || '';
    return src.replace(/\._[^/]*_\.(\w+)$/, '.$1');
  };
  let last = '', emptySince = 0;
  const scan = () => {
    const home = location.pathname === '/';
    const tiles = home ? [...document.querySelectorAll('[data-test-id="game_tile"]')] : [];
    const label = t => (t.querySelector('[aria-label]') || t).getAttribute('aria-label') || '';
    const games = tiles.filter(t => /, Continue playing$/.test(label(t)))
      .map(t => { const img = t.querySelector('img'); return img && { title: img.alt || img.title, path: target(t), image: art(img) }; })
      .filter(g => g && g.title && g.path && g.image);
    if (games.length) {
      emptySince = 0;
      const sig = JSON.stringify(games);
      if (sig !== last) { last = sig; post(games); }
      return;
    }
    // Nothing to show only if that holds for 10 s, so a page still rendering never clears the list.
    const store = rootStore(), signedOut = !!store && store.customerState && store.customerState.isAuthenticated === false;
    const atTop = tiles.length > 0 && tiles[0].getBoundingClientRect().bottom > 0;  // lower rows may unmount when scrolled
    const noRow = home && tiles.length >= 10 && atTop &&
      !document.evaluate('//*[text()="Continue playing"]', document, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null).singleNodeValue;
    if (!signedOut && !noRow) { emptySince = 0; return; }
    emptySince = emptySince || Date.now();
    if (Date.now() - emptySince >= 10000 && last !== '[]') { last = '[]'; post([]); }
  };
  setInterval(scan, 5000);

  // Top Shelf picks: Luna sends a cold load of /game/... back to its home page, so open the game with an in-app
  // route change. Returns true only once it has navigated; native retries until then (page loading, profile
  // picker, sign-in). Ready = Luna's router is past the profile picker: game tiles on screen, or any route but "/".
  // Same path rule as RecentGames.isGamePath in Swift.
  window.__lunaOpen = path => {
    if (!/^\/game\/[A-Za-z0-9_-]+\/[A-Za-z0-9]+$/.test(path)) return false;
    if (location.pathname === path) return true;
    if (location.pathname === '/' && !document.querySelector('[data-test-id="game_tile"]')) return false;
    history.pushState({}, '', path);
    dispatchEvent(new PopStateEvent('popstate', { state: {} }));
    return true;
  };
})();
