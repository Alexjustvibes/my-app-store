const CACHE = 'devrequests-v7';
const ASSETS = ['index.html', 'manifest.json', 'apple-touch-icon.png', 'icon-192.png', 'icon-512.png'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(ASSETS)));
  self.skipWaiting();
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(keys =>
    Promise.all(keys.filter(k => k.startsWith('devrequests-') && k !== CACHE).map(k => caches.delete(k)))));
  self.clients.claim();
});
// Network first; only this app's own files fall back to the cache. Supabase calls are never cached.
self.addEventListener('fetch', e => {
  if (new URL(e.request.url).origin !== self.location.origin) return;
  // Revalidate with the server every time so a new version shows up on the next open,
  // instead of a copy the browser kept from the last 10 minutes.
  e.respondWith(fetch(e.request, { cache: 'no-cache' }).catch(() => caches.match(e.request)));
});
