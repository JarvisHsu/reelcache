// 最小 Service Worker：只为满足 Chrome 的 PWA 可安装条件 + 断网时给个壳。
// 不缓存 /api/，避免页面显示过期数据。
const CACHE = 'cache-ui-v2';
const SHELL = ['/', '/manifest.webmanifest', '/icon-192.png'];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).catch(() => {}).then(() => self.skipWaiting()));
});

self.addEventListener('activate', (e) => {
  e.waitUntil(
    caches.keys().then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
  // API 一律网络优先，不缓存
  if (url.pathname.startsWith('/api/')) return;

  // 页面/静态资源：网络优先，失败回退缓存
  e.respondWith(
    fetch(req)
      .then((res) => {
        if (res && res.status === 200 && url.pathname !== '/') {
          const copy = res.clone();
          caches.open(CACHE).then((c) => c.put(req, copy)).catch(() => {});
        }
        return res;
      })
      .catch(() => caches.match(req).then((hit) => hit || caches.match('/')))
  );
});
