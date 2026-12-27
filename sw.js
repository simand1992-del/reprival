// Bump the version whenever files change.
const CACHE = 'reprival-v13';
const ASSETS = ['./', './index.html', './manifest.json', './icons/logo.svg', './icons/icon-192.png', './icons/icon-512.png',
  './vendor/app.css', './vendor/fonts/barlow-condensed-latin-600-normal.woff2', './vendor/fonts/barlow-condensed-latin-700-normal.woff2', './vendor/fonts/barlow-latin-400-normal.woff2', './vendor/fonts/barlow-latin-500-normal.woff2', './vendor/fonts/barlow-latin-600-normal.woff2', './vendor/fonts/barlow-latin-700-normal.woff2',
   './vendor/lucide.min.js', './vendor/chart.umd.js', './vendor/confetti.browser.js'];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(ASSETS.map((u) => new Request(u, { cache: 'reload' })))).then(() => self.skipWaiting()));
});
self.addEventListener('activate', (e) => {
  // Only tidy RepRival's own caches: other apps on the same github.io address share this storage.
  e.waitUntil(caches.keys()
    .then((ks) => Promise.all(ks.filter((k) => k.startsWith('reprival-') && k !== CACHE).map((k) => caches.delete(k))))
    .then(() => self.clients.claim()));
});
self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET' || url.origin !== self.location.origin) return;
  // no-cache: always ask GitHub if there is a newer file, so updates show up right away
  e.respondWith(fetch(e.request, { cache: 'no-cache' }).then((res) => {
    if (res.ok) { const copy = res.clone(); e.waitUntil(caches.open(CACHE).then((c) => c.put(e.request, copy))); }
    return res;
  }).catch(async () => (await caches.match(e.request, { ignoreSearch: true }))
      || (e.request.mode === 'navigate' ? caches.match('./index.html') : Response.error())));
});

// ---------- notifications ----------
self.addEventListener('push', (e) => {
  let msg = {};
  try { msg = e.data.json(); } catch (err) {}
  const hour = new Date().getHours();
  e.waitUntil(Promise.all([
    self.registration.showNotification(msg.title || 'RepRival', {
      body: msg.body || 'Something changed on the leaderboard.',
      icon: './icons/icon-192.png',
      badge: './icons/badge-96.png',
      data: msg.open || '',
      silent: hour < 7 || hour >= 22, // someone else's 5 am set shouldn't wake you
    }),
    self.clients.matchAll({ type: 'window' }).then((all) => all.forEach((c) => c.postMessage('refresh'))),
  ]));
});
self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const target = e.notification.data || '';
  e.waitUntil(self.clients.matchAll({ type: 'window' }).then((all) => {
    const open = all.find((c) => c.url.startsWith(self.registration.scope));
    if (!open) return self.clients.openWindow('./' + (target ? '#' + target : ''));
    open.postMessage({ open: target });
    return open.focus();
  }));
});
