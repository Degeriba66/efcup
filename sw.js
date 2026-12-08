/* Keeps the app installable, and receives push notifications.
   Always goes to the network so nobody sees a stale table;
   falls back to the last copy when offline. */
const CACHE = "efcup-v2";

self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", e => e.waitUntil(self.clients.claim()));

self.addEventListener("fetch", e => {
  if (e.request.method !== "GET") return;
  e.respondWith(
    fetch(e.request)
      .then(res => {
        if (res && res.ok && e.request.url.startsWith(self.location.origin)) {
          const copy = res.clone();
          caches.open(CACHE).then(c => c.put(e.request, copy)).catch(() => {});
        }
        return res;
      })
      .catch(() => caches.match(e.request))
  );
});

self.addEventListener("push", e => {
  let body = "Something needs you. Open the app.";
  if (e.data) { try { body = e.data.text() || body; } catch (_) {} }
  e.waitUntil(self.registration.showNotification("eF Cup", {
    body: body,
    icon: "icon-192.png",
    badge: "icon-192.png",
    tag: "efcup",
    renotify: true,
    data: { url: "./" }
  }));
});

self.addEventListener("notificationclick", e => {
  e.notification.close();
  e.waitUntil(self.clients.matchAll({ type: "window", includeUncontrolled: true }).then(list => {
    for (const c of list) { if ("focus" in c) return c.focus(); }
    if (self.clients.openWindow) return self.clients.openWindow("./");
  }));
});
