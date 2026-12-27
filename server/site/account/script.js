import { makeLink, openLink } from './links.js';
import { decodeRecoveryKey, VaultKeys } from './vault.js';

const $ = (selector, root = document) => root.querySelector(selector);
const ask = $('#ask');
const enter = $('#enter');
const account = $('#account');
const unlock = $('#unlock');
const browser = $('#browser');
const preview = $('#preview');
const shareDialog = $('#share');
const newLink = $('#new-link');
/** What the dialog is about to share. */
let sharing;

/** Other kinds of files could run scripts with the rights of this page, so they are only downloaded. */
const PICTURES = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', avif: 'image/avif' };
const TEXTS = new Set(['txt', 'md', 'csv', 'log', 'json', 'xml', 'yaml', 'yml', 'ini', 'conf', 'toml']);
const MAX_PREVIEW = 20e6;

/** The code that was asked for. Kept in the tab, because a phone may drop the page while the user looks at the email. */
const pending = {
  get: () => JSON.parse(sessionStorage.getItem('pending') ?? 'null'),
  set: (value) => sessionStorage.setItem('pending', JSON.stringify(value)),
  clear: () => sessionStorage.removeItem('pending'),
};
const CODE_MS = 15 * 60 * 1000;

let vaults = [];
let vault;
/** Only here for as long as the page is open. */
let keys;
let files = [];
let folder = '';

class Failure extends Error {}

const MESSAGES = {
  'wrong-code': 'The code is wrong, too old, or was tried too often. Go back to ask for a new one.',
  'too-many-requests': 'You asked for too many codes. Please wait an hour.',
  'mail-off': 'This server cannot send email at the moment, so nobody can sign in here. Please ask its operator.',
  'not-approved': 'The operator of this server has to approve you first.',
  'missing-chunks': 'The files were changed in the meantime. Please try again.',
  'too-large': 'These are too many files for one link.',
  'quota-exceeded': 'There is no room left for this in your storage.',
};

async function send(method, path, body) {
  let res;
  try {
    res = await fetch(`/v1/account${path}`, { method, body: body && JSON.stringify(body) });
  } catch {
    throw new Failure('The server cannot be reached.');
  }
  if (res.ok) return res;
  const { error, detail } = await res.json().catch(() => ({}));
  if (error in MESSAGES) throw new Failure(MESSAGES[error]);
  if (detail === 'email') throw new Failure('This is not an email address.');
  if (res.status === 401) {
    showLogin();
    throw new Failure('Please sign in again.');
  }
  throw new Failure(res.status === 404 ? 'This no longer exists. Please reload the page.' : `The server reports an error (${res.status}).`);
}

const get = async (path) => (await send('GET', path)).json();

/** Runs `work` with the buttons of `area` turned off, and shows there what went wrong. */
async function attempt(area, work) {
  const error = $('.error', area);
  const buttons = [...area.querySelectorAll('button')];
  error.textContent = '';
  for (const button of buttons) button.disabled = true;
  try {
    await work();
  } catch (problem) {
    if (!(problem instanceof Failure)) console.error(problem);
    error.textContent = problem instanceof Failure ? problem.message : 'Something went wrong.';
  } finally {
    for (const button of buttons) button.disabled = false;
  }
}

function formatSize(bytes) {
  const units = ['bytes', 'KB', 'MB', 'GB', 'TB'];
  let unit = 0;
  for (; bytes >= 1000 && unit < units.length - 1; unit++) bytes /= 1000;
  return `${bytes.toLocaleString('en', { maximumFractionDigits: unit && bytes < 100 ? 1 : 0 })} ${units[unit]}`;
}

const formatTime = (time) => new Date(time).toLocaleString('en-GB', { dateStyle: 'medium', timeStyle: 'short' });

function element(tag, properties = {}, ...children) {
  const node = Object.assign(document.createElement(tag), properties);
  node.append(...children);
  return node;
}

// --- Signing in ---

function forget() {
  keys = sharing = undefined;
  files = [];
  folder = '';
  preview.close();
  shareDialog.close();
  unlock.reset();
  // The buttons to copy hold the links, with their secrets.
  for (const node of ['#entries', '#shares', '#share-title', '#made-link h2']) $(node).replaceChildren();
}

function showLogin() {
  forget();
  vaults = [];
  vault = undefined;
  account.hidden = $('#menu').hidden = enter.hidden = true;
  $('#login').hidden = ask.hidden = false;
  ask.elements.email.focus();
}

function showEnter(email) {
  $('strong', enter).textContent = email;
  enter.reset();
  $('.error', enter).textContent = '';
  ask.hidden = true;
  enter.hidden = false;
  enter.elements.code.focus();
}

ask.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(ask, async () => {
    const email = ask.elements.email.value.trim();
    const { request } = await (await send('POST', '/code', { email })).json();
    pending.set({ email, request, until: Date.now() + CODE_MS });
    showEnter(email);
  });
});

enter.elements.back.addEventListener('click', () => {
  pending.clear();
  showLogin();
});

enter.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(enter, async () => {
    const code = enter.elements.code.value.replace(/\s/g, '');
    const { email, request } = pending.get() ?? {};
    if (!request) throw new Failure(MESSAGES['wrong-code']);
    await send('POST', '/session', { email, request, code });
    pending.clear();
    await start();
  });
});

$('#sign-out').addEventListener('click', () =>
  attempt(account, async () => {
    await send('DELETE', '/session');
    showLogin();
  }),
);

// --- The account ---

async function load() {
  ({ vaults } = await get('/vaults'));
  $('#none').hidden = vaults.length > 0;
  $('#choice').hidden = vaults.length < 2;
  $('#choice select').replaceChildren(
    ...vaults.map((v) => element('option', { value: v.vaultId, textContent: `${v.vaultId.slice(0, 8)}, since ${formatTime(v.createdAt)}` })),
  );
  await show(vaults.find((v) => v.vaultId === vault?.vaultId) ?? vaults[0]);
}

async function show(chosen) {
  if (keys && keys.vaultId !== chosen?.vaultId) forget();
  vault = chosen;
  $('#vault').hidden = !vault;
  if (!vault) return;
  $('#choice select').value = vault.vaultId;
  $('#waiting').hidden = vault.approved;
  unlock.hidden = !vault.approved || keys !== undefined;
  browser.hidden = !vault.approved || keys === undefined;
  $('#name').textContent = vault.name || '–';
  $('#vault-id').textContent = vault.vaultId;

  const { used, old, limit } = vault.usage;
  const progress = $('#vault progress');
  progress.hidden = limit === null;
  if (limit !== null) progress.value = Math.min(1, used / limit);
  $('#usage').textContent =
    `${formatSize(used)}${limit === null ? '' : ` of ${formatSize(limit)}`} used` +
    (old ? `, ${formatSize(old)} of it by older versions and deleted files` : '');

  const names = await Promise.all(vault.devices.map((d) => keys?.openDeviceName(d.deviceId, d.encName)));
  $('#devices').replaceChildren(
    ...vault.devices.map((device, i) => {
      const name = names[i] ?? (keys ? 'Unknown device' : `Device ${i + 1}, name encrypted`);
      const remove = element('button', { type: 'button', className: 'danger', textContent: 'Remove' });
      remove.addEventListener('click', () => {
        if (!confirm(`Remove “${name}”? It loses access to the server. The files on it stay there.`)) return;
        attempt(account, async () => {
          await send('DELETE', `/vaults/${vault.vaultId}/devices/${device.deviceId}`);
          await load();
        });
      });
      const seen = element('p', { className: 'seen', textContent: `Last seen ${formatTime(device.lastSeen)}` });
      return element('li', {}, element('div', {}, element('p', { className: 'entry', textContent: name }), seen), remove);
    }),
    ...(vault.devices.length ? [] : [element('li', { textContent: 'No device is connected.' })]),
  );
  await showLinks();
}

$('#choice select').addEventListener('change', (event) =>
  attempt(account, () => show(vaults.find((v) => v.vaultId === event.target.value))),
);

$('#delete').addEventListener('click', () => {
  if (!confirm(`Delete all ${formatSize(vault.usage.used)} on the server for good? This cannot be undone.`)) return;
  attempt(account, async () => {
    await send('DELETE', `/vaults/${vault.vaultId}`);
    await load();
  });
});

// --- Files ---

unlock.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(unlock, async () => {
    if (!crypto.subtle) throw new Failure('The browser can only decrypt files on a page with HTTPS.');
    const master = await decodeRecoveryKey(unlock.elements.key.value);
    if (!master) throw new Failure('There is a typing mistake in the recovery key.');
    const derived = await VaultKeys.derive(master);
    const match = vaults.find((v) => v.vaultId === derived.vaultId);
    if (!match) throw new Failure('This is the recovery key of another vault.');
    if (match !== vault) await show(match);
    if (!vault.approved) throw new Failure(MESSAGES['not-approved']);
    await listFiles(derived);
    keys = derived;
    unlock.reset();
    await show(vault);
    openFolder('');
  });
});

async function listFiles(derived) {
  /** The latest version by file. A file that changes meanwhile comes again on a later page. */
  const found = new Map();
  for (let since = 0, more = true; more; ) {
    const page = await get(`/vaults/${derived.vaultId}/changes?since=${since}`);
    const opened = await Promise.allSettled(page.changes.map((change) => derived.openVersion(change)));
    opened.forEach(({ value }, i) => found.set(page.changes[i].fileId, value));
    ({ cursor: since, more } = page);
  }
  const latest = [...found.values()];
  files = latest.filter((file) => file && !file.deleted);
  const damaged = latest.filter((file) => !file).length;
  $('#damaged').textContent = damaged ? `${damaged} files are damaged or were altered on the server, and are not shown.` : '';
}

function openFolder(path) {
  folder = path;
  const depth = path ? path.split('/').length : 0;
  const folders = new Map();
  const here = [];
  for (const file of files) {
    if (path && !file.path.startsWith(`${path}/`)) continue;
    const parts = file.path.split('/');
    if (parts.length === depth + 1) here.push(file);
    else folders.set(parts[depth], (folders.get(parts[depth]) ?? 0) + 1);
  }
  const byName = new Intl.Collator(undefined, { numeric: true }).compare;

  const crumbs = path ? path.split('/') : [];
  const trail = ['All files', ...crumbs].map((name, i) => {
    const button = element('button', { type: 'button', textContent: name });
    button.addEventListener('click', () => openFolder(crumbs.slice(0, i).join('/')));
    if (i === crumbs.length) button.setAttribute('aria-current', 'page');
    return button;
  });
  $('#trail').replaceChildren(...trail.flatMap((button, i) => (i ? ['/', button] : [button])));

  $('#entries').replaceChildren(
    ...[...folders].sort(([a], [b]) => byName(a, b)).map(([name, count]) => {
      const button = element('button', { type: 'button', className: 'entry', textContent: `${name}/` });
      button.addEventListener('click', () => openFolder(path ? `${path}/${name}` : name));
      const details = element('p', { className: 'seen', textContent: count === 1 ? '1 file' : `${count} files` });
      const share = shareButton(path ? `${path}/${name}` : name, true);
      return element('li', {}, element('div', {}, button, details), element('div', { className: 'buttons' }, share));
    }),
    ...here.sort((a, b) => byName(a.path, b.path)).map((file) => fileRow(file, file.path.split('/').at(-1))),
  );
  $('#no-files').hidden = files.length > 0;
}

function fileRow(file, name) {
  const type = name.split('.').at(-1).toLowerCase();
  const buttons = element('div', { className: 'buttons' });
  if (file.size <= MAX_PREVIEW && (type in PICTURES || TEXTS.has(type))) {
    const view = element('button', { type: 'button', textContent: 'View' });
    view.addEventListener('click', () => attempt(browser, () => openPreview(file, name, PICTURES[type])));
    buttons.append(view);
  }
  const download = element('button', { type: 'button', textContent: 'Download' });
  download.addEventListener('click', () => attempt(browser, () => save(file, name)));
  buttons.append(shareButton(file.path, false), download);
  const details = element('p', { className: 'seen', textContent: `${formatSize(file.size)}, ${formatTime(file.modified)}` });
  return element('li', {}, element('div', {}, element('p', { className: 'entry', textContent: name }), details), buttons);
}

/** Fetches and decrypts a file. Each part is checked, so what comes out is what a device of the user put in. */
async function fetchFile(file, type) {
  const parts = [];
  const state = $('#progress');
  let size = 0;
  try {
    for (const [i, id] of file.chunks.entries()) {
      state.textContent = `Loading ${file.path}: ${Math.round((i / file.chunks.length) * 100)} %`;
      const res = await send('GET', `/vaults/${vault.vaultId}/chunks/${id}`);
      const sealed = new Uint8Array(await res.arrayBuffer());
      const content = await keys.openChunk(id, sealed).catch(() => {
        throw new Failure('This file is damaged or was altered on the server.');
      });
      size += content.length;
      // Browsers can move blobs out of memory, which matters for large files.
      parts.push(new Blob([content]));
    }
  } finally {
    state.textContent = '';
  }
  if (size !== file.size) throw new Failure('This file is damaged or was altered on the server.');
  return new Blob(parts, { type });
}

async function save(file, name) {
  const url = URL.createObjectURL(await fetchFile(file, 'application/octet-stream'));
  element('a', { href: url, download: name }).click();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

async function openPreview(file, name, pictureType) {
  const blob = await fetchFile(file, pictureType ?? 'text/plain');
  const content = $('#content');
  if (pictureType) {
    const url = URL.createObjectURL(blob);
    const picture = element('img', { alt: name });
    picture.addEventListener('load', () => URL.revokeObjectURL(url));
    picture.src = url;
    content.replaceChildren(picture);
  } else {
    content.replaceChildren(element('pre', { textContent: await blob.text() }));
  }
  $('#preview-title').textContent = name;
  preview.showModal();
}

$('[name=close]', preview).addEventListener('click', () => preview.close());
preview.addEventListener('close', () => $('#content').replaceChildren());

// --- Links for downloads ---

function shareButton(path, isFolder) {
  const button = element('button', { type: 'button', textContent: 'Share' });
  button.setAttribute('aria-label', `Share ${path}`);
  button.addEventListener('click', () => {
    sharing = { path, isFolder };
    newLink.reset();
    $('.error', newLink).textContent = '';
    $('#share-title').textContent = `Download link for ${path.split('/').at(-1)}`;
    $('#share-text').textContent =
      `Anybody with the link can download ${isFolder ? 'everything in this folder' : 'this file'} as it is now, without an ` +
      'account. Later changes are not included.';
    newLink.hidden = false;
    $('#made-link').hidden = true;
    shareDialog.showModal();
  });
  return button;
}

newLink.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(newLink, async () => {
    const { path, isFolder } = sharing;
    // The link should not lead to something that a device has deleted since the list was loaded.
    await listFiles(keys);
    const chosen = files.filter((file) => (isFolder ? file.path.startsWith(`${path}/`) : file.path === path));
    if (chosen.length === 0) throw new Failure('This no longer exists.');
    const days = Number(newLink.elements.days.value);
    const expiresAt = days ? Date.now() + days * 24 * 60 * 60 * 1000 : null;
    const { link, request } = await makeLink(keys, path, isFolder, chosen, expiresAt);
    await send('POST', `/vaults/${vault.vaultId}/shares`, request);
    // Signed out in the meantime.
    if (!sharing) return;
    $('#made-link h2').textContent = `The link to ${path.split('/').at(-1)} is ready`;
    $('#made-link code').textContent = link;
    newLink.hidden = true;
    $('#made-link').hidden = false;
    // The link is there, whatever happens to the rest of the page.
    await attempt(account, async () => {
      openFolder(folder);
      await load();
    });
  });
});

/**
 * Closing the dialog does not stop the server from making the link, so it stays open until then. Browsers close it at
 * the second press of Escape even so.
 */
const isMaking = () => sharing && newLink.elements.cancel.disabled;
shareDialog.addEventListener('cancel', (event) => {
  if (isMaking()) event.preventDefault();
});
newLink.elements.cancel.addEventListener('click', () => shareDialog.close());
$('[name=close]', shareDialog).addEventListener('click', () => shareDialog.close());
$('[name=copy]', shareDialog).addEventListener('click', ({ target }) => copy($('#made-link code').textContent, target));
shareDialog.addEventListener('close', () => {
  if (isMaking()) shareDialog.showModal();
  else $('#made-link code').textContent = '';
});

async function copy(link, button) {
  try {
    await navigator.clipboard.writeText(link);
    button.textContent = 'Copied';
  } catch {
    button.textContent = 'Not possible';
  }
  setTimeout(() => (button.textContent = 'Copy link'), 2000);
}

async function showLinks() {
  const { shares, approved } = vault;
  $('#links').hidden = !approved;
  const opened = await Promise.all(shares.map((share) => keys && openLink(keys, share)));
  $('#shares').replaceChildren(
    ...shares.map(({ shareId, createdAt, expiresAt }, i) => {
      const { path, isFolder, link } = opened[i] ?? {};
      const name = path ? `${path}${isFolder ? '/' : ''}` : keys ? 'Unknown' : `Link ${i + 1}, name encrypted`;
      const buttons = element('div', { className: 'buttons' });
      if (link) {
        const button = element('button', { type: 'button', textContent: 'Copy link' });
        button.addEventListener('click', () => copy(link, button));
        buttons.append(button);
      }
      const remove = element('button', { type: 'button', className: 'danger', textContent: 'Withdraw' });
      remove.addEventListener('click', () => {
        if (!confirm(`Withdraw the link to “${name}”? Nobody can download anything with it any more. Files that somebody already downloaded stay with them.`)) return;
        attempt($('#links'), async () => {
          await send('DELETE', `/vaults/${vault.vaultId}/shares/${shareId}`);
          await load();
        });
      });
      buttons.append(remove);
      const details = `Made ${formatTime(createdAt)}, ${expiresAt === null ? 'works until you withdraw it' : `works until ${formatTime(expiresAt)}`}`;
      return element('li', {}, element('div', {}, element('p', { className: 'entry', textContent: name }), element('p', { className: 'seen', textContent: details })), buttons);
    }),
    ...(shares.length ? [] : [element('li', { textContent: 'There are no links.' })]),
  );
}

async function start() {
  try {
    const { email } = await get('/session');
    if (!email) {
      showLogin();
      const waiting = pending.get();
      if (waiting?.until > Date.now()) showEnter(waiting.email);
      return;
    }
    $('#email').textContent = email;
    await load();
    $('#login').hidden = true;
    account.hidden = $('#menu').hidden = false;
  } catch (problem) {
    showLogin();
    $('.error', ask).textContent = problem instanceof Failure ? problem.message : 'Something went wrong.';
  }
}

void start();
