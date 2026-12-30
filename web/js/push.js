// Notifications on this device (Web Push): asks the browser for permission,
// registers it with the server and keeps the registration up to date.

import { api } from './api.js';

/** What this browser was registered for, to renew it when the browser drops it. */
const KEY = 'lumo.push';

const isIos = () => /iP(hone|ad|od)/.test(navigator.userAgent)
  || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1); // iPad

const isInstalled = () => matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;

/**
 * Why notifications cannot be switched on here, or null if they can:
 * insecure (no HTTPS), homescreen (iPhone/iPad: only as installed app),
 * denied (blocked in the browser), unsupported.
 */
export function pushProblem() {
  if (!window.isSecureContext) return 'insecure';
  if (!('serviceWorker' in navigator) || !('PushManager' in window) || !('Notification' in window)) {
    return isIos() && !isInstalled() ? 'homescreen' : 'unsupported';
  }
  return Notification.permission === 'denied' ? 'denied' : null;
}

/** Name of this device for the list in the settings. */
function deviceName() {
  const ua = navigator.userAgent;
  if (/iPhone/.test(ua)) return 'iPhone';
  if (isIos()) return 'iPad';
  const system = [[/Android/, 'Android'], [/Windows/, 'Windows'], [/Mac OS/, 'Mac'], [/Linux/, 'Linux']]
    .find(([p]) => p.test(ua))?.[1];
  const browser = [[/Edg/, 'Edge'], [/Firefox/, 'Firefox'], [/OPR/, 'Opera'], [/Chrome/, 'Chrome'], [/Safari/, 'Safari']]
    .find(([p]) => p.test(ua))?.[1];
  return [browser ?? 'Browser', system && `(${system})`].filter(Boolean).join(' ');
}

function remembered() {
  try {
    return JSON.parse(localStorage.getItem(KEY) ?? 'null');
  } catch {
    return null;
  }
}

function remember(value) {
  try {
    if (value) localStorage.setItem(KEY, JSON.stringify(value)); else localStorage.removeItem(KEY);
  } catch {
    // storage unavailable: the registration is just not renewed by itself
  }
}

const toBytes = (base64url) =>
  Uint8Array.from(atob(base64url.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0));

/** Id under which the server lists [subscription]: start of the SHA-256 of its endpoint. */
async function idOf(subscription) {
  const hash = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(subscription.endpoint));
  return Array.from(new Uint8Array(hash), (b) => b.toString(16).padStart(2, '0')).join('').slice(0, 16);
}

/** Whether [subscription] was made for the server's current key. */
function madeFor(subscription, publicKey) {
  const key = subscription.options?.applicationServerKey;
  if (!key) return true; // not told by the browser
  const a = new Uint8Array(key);
  const b = toBytes(publicKey);
  return a.length === b.length && a.every((x, i) => x === b[i]);
}

async function currentSubscription() {
  const registration = await navigator.serviceWorker.getRegistration('/');
  return (await registration?.pushManager.getSubscription()) ?? null;
}

async function subscribe(publicKey) {
  await navigator.serviceWorker.register('/sw.js');
  const { pushManager } = await navigator.serviceWorker.ready;
  const old = await pushManager.getSubscription();
  if (old) {
    if (madeFor(old, publicKey)) return old;
    await old.unsubscribe();
  }
  return pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: toBytes(publicKey) });
}

/** Sends the registration to the server. [accounts]: ids of the children, null = all. */
async function register(subscription, accounts) {
  const { endpoint, keys } = subscription.toJSON();
  const device = await api('/api/push/subscriptions', {
    method: 'POST', body: { endpoint, keys, name: deviceName(), accounts },
  });
  remember({ accounts });
  return device;
}

/** The server's devices and which of them is this browser (null = off here). */
export async function pushState() {
  const { publicKey, devices } = await api('/api/push');
  let own = null;
  if (!pushProblem()) {
    const subscription = await currentSubscription();
    if (subscription) {
      const id = await idOf(subscription);
      own = devices.find((d) => d.id === id) ?? null;
    }
  }
  return { publicKey, devices, own };
}

/**
 * Switches notifications on for this device; call it from a click (the browser
 * asks for permission). False if the permission was not given.
 */
export async function enablePush(publicKey) {
  if (await Notification.requestPermission() !== 'granted') return false;
  await register(await subscribe(publicKey), null);
  return true;
}

/** Changes the children this device is notified about (null = all). */
export async function choosePushAccounts(accounts) {
  const subscription = await currentSubscription();
  if (subscription) await register(subscription, accounts);
}

/** Gives a device of the list another name. */
export const renamePushDevice = (id, name) =>
  api(`/api/push/subscriptions/${id}`, { method: 'PUT', body: { name } });

/** Switches notifications off for this device. */
export async function disablePush() {
  remember(null);
  const subscription = await currentSubscription();
  if (!subscription) return;
  const id = await idOf(subscription);
  await subscription.unsubscribe();
  await api(`/api/push/subscriptions/${id}`, { method: 'DELETE' }).catch((err) => {
    if (err.code !== 'not_found') throw err;
  });
}

/**
 * At every start of the app: registers again when the browser replaced the
 * subscription, the server has a new key or the login is a new one. A device
 * that the server no longer lists was removed there (list of devices, logout,
 * new password): then it is switched off here too.
 */
export async function syncPush() {
  const saved = remembered();
  if (!saved || pushProblem() || Notification.permission !== 'granted') return;
  try {
    const { publicKey, devices } = await api('/api/push');
    const subscription = await currentSubscription();
    if (subscription && madeFor(subscription, publicKey)) {
      const id = await idOf(subscription);
      const own = devices.find((d) => d.id === id);
      if (own?.currentSession) return;
      if (own) {
        await register(subscription, own.accounts);
      } else {
        remember(null);
        await subscription.unsubscribe();
      }
      return;
    }
    await register(await subscribe(publicKey), saved.accounts ?? null);
  } catch {
    // offline, or a child of the choice is gone: next start
  }
}

/** Opens the page of a notification that was tapped while the app is open (sent by sw.js). */
export function openFromNotifications() {
  if (!('serviceWorker' in navigator)) return;
  navigator.serviceWorker.addEventListener('message', (e) => {
    if (e.data?.type !== 'open') return;
    const url = new URL(e.data.url, location.origin);
    if (url.origin !== location.origin) return;
    e.ports[0]?.postMessage('ok');
    location.assign(url.href); // a full load: the link can belong to another child
  });
  navigator.serviceWorker.startMessages();
}
