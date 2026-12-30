// Service worker: only shows push notifications and opens the page behind
// them. On purpose without a fetch handler and cache (no offline mode): the
// app always loads from the server. Registered by js/push.js.

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));

self.addEventListener('push', (event) => {
  let data = {};
  try {
    data = event.data?.json() ?? {};
  } catch {
    // unreadable: browsers require a notification for every push anyway
  }
  event.waitUntil(self.registration.showNotification(data.title || 'Lumo', {
    body: data.message ?? '',
    icon: '/icon-192.png',
    lang: 'de',
    data: { path: data.path ?? '/' },
  }));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil(open(event.notification.data?.path));
});

/** Shows [path] in the open app, else in a new window. */
async function open(path) {
  let url = new URL(path || '/', self.location.origin);
  if (url.origin !== self.location.origin) url = new URL('/', self.location.origin);
  const [client] = await self.clients.matchAll({ type: 'window' });
  if (client) {
    try {
      await client.focus();
      if (await client.navigate(url.href)) return;
    } catch {
      // not possible for this window: open a new one
    }
  }
  await self.clients.openWindow(url.href);
}
