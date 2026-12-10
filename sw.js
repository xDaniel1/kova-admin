// Tower service worker: makes the home-screen app open instantly and show the last loaded shell offline.
// Same-origin files only, network first (so a deploy shows up on the next open), cache as fallback.
// Supabase and other cross-origin requests are never touched, so data is always live.
const CACHE = 'tower-shell-v3'; // bump when SHELL changes
const SHELL = ['./', './index.html', './styles.css', './config.js', './manifest.webmanifest', './icons/icon-192.png',
  './js/theme-boot.js', './vendor/supabase-js-2.49.1/supabase.js'];

self.addEventListener('install', e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).then(() => self.skipWaiting())); });
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const req = e.request, url = new URL(req.url);
  if (req.method !== 'GET' || url.origin !== self.location.origin) return;
  e.respondWith(fetch(req, { cache: 'no-cache' }).then(res => {
    if (res.ok) { const copy = res.clone(); caches.open(CACHE).then(c => c.put(req, copy)); }
    return res;
  }).catch(() => caches.match(req, { ignoreSearch: req.mode === 'navigate' }).then(hit => hit || caches.match('./index.html'))));
});

// Push notifications from the tower-push Edge Function.
self.addEventListener('push', e => {
  let d = {}; try { d = e.data ? e.data.json() : {}; } catch { d = { body: e.data && e.data.text() }; }
  e.waitUntil(self.registration.showNotification(d.title || 'Kova Tower', {
    body: d.body || '', tag: d.tag || undefined, icon: './icons/icon-192.png', badge: './icons/icon-192.png', data: { url: d.url || '/' },
  }));
});
// Where a notification may open: a page of this Tower only. Anything else (another origin, a protocol-relative
// or javascript: URL, a path outside the service worker's scope) opens Tower's home instead.
function notificationTarget(raw) {
  const scope = new URL(self.registration?.scope || './', self.location.href);
  try {
    const u = new URL(typeof raw === 'string' && raw ? raw : './', scope);
    if (u.origin === scope.origin && u.pathname.startsWith(scope.pathname)) return u.href;
  } catch {}
  return scope.href;
}
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const url = notificationTarget(e.notification.data?.url);
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(list => {
    const open = list.find(c => { try { return new URL(c.url).origin === self.location.origin; } catch { return false; } });
    if (open) return open.focus().then(c => c.navigate ? c.navigate(url) : c);
    return self.clients.openWindow(url);
  }));
});
