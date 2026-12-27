import { makeLink, openLink } from './links.js';
import { renderMarkdown } from './markdown.js';
import { search } from './search.js';
import { CHUNK_SIZE, decodeRecoveryKey, VaultKeys } from './vault.js';

const $ = (selector, root = document) => root.querySelector(selector);
const ask = $('#ask');
const enter = $('#enter');
const account = $('#account');
const unlock = $('#unlock');
const browser = $('#browser');
const preview = $('#preview');
const searchField = $('#search');
const shareDialog = $('#share');
const newLink = $('#new-link');
/** What the dialog is about to share. */
let sharing;

/** Only shown as `<img>`, where nothing in the file can run. Other kinds of files are downloaded. */
const PICTURES = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', avif: 'image/avif', bmp: 'image/bmp', svg: 'image/svg+xml' };
/** As in app/lib/text_page.dart. */
const MARKDOWN = new Set(['md', 'markdown']);
const TEXTS = new Set(['txt', 'text', 'csv', 'tsv', 'log', 'json', 'xml', 'yaml', 'yml', 'ini', 'conf', 'cfg', 'toml', 'properties', 'env']);
const MAX_PREVIEW = 20e6;
const MAX_EDIT = 1e6;

/** The code that was asked for. Kept in the tab, because a phone may drop the page while the user looks at the email. */
const pending = {
  get: () => JSON.parse(sessionStorage.getItem('pending') ?? 'null'),
  set: (value) => sessionStorage.setItem('pending', JSON.stringify(value)),
  clear: () => sessionStorage.removeItem('pending'),
};
/** More would only make the page slow. Another word leads there faster than scrolling. */
const MAX_FOUND = 200;
const CODE_MS = 15 * 60 * 1000;

let vaults = [];
let vault;
/** Only here for as long as the page is open. */
let keys;
let files = [];
let folder = '';
/** The latest version by file id, undefined if it is damaged, and how far the changes of the server are known. */
let known = new Map();
let cursor = 0;
/** What the preview shows: the version `file` and, for a text, `text`, `lineEnd`, `editable` and, while editing, `editor`. */
let opened;
/** Counts the files that were clicked, so that one that loads slowly does not take the place of a later one. */
let clicks = 0;

class Failure extends Error {}

const MESSAGES = {
  'wrong-code': 'The code is wrong, too old, or was tried too often. Go back to ask for a new one.',
  'too-many-requests': 'You asked for too many codes. Please wait an hour.',
  'mail-off': 'This server cannot send email at the moment, so nobody can sign in here. Please ask its operator.',
  'not-approved': 'The operator of this server has to approve you first.',
  'missing-chunks': 'The files were changed in the meantime. Please try again.',
  'too-large': 'These are too many files for one link.',
  'quota-exceeded': 'There is no room left for this in your storage.',
  'storage-full': 'The server is out of storage.',
};

async function send(method, path, body) {
  let res;
  try {
    res = await fetch(`/v1/account${path}`, { method, body: body instanceof Uint8Array ? body : body && JSON.stringify(body) });
  } catch {
    throw new Failure('The server cannot be reached.');
  }
  if (res.ok) return res;
  const { error, detail } = await res.json().catch(() => ({}));
  if (error in MESSAGES) throw new Failure(MESSAGES[error]);
  if (detail === 'email') throw new Failure('This is not an email address.');
  if (error === 'conflict') throw Object.assign(new Failure('This file was changed in the meantime.'), { code: error });
  if (res.status === 401) {
    // Signing in would close the file, and the text would be lost.
    if (isUnsaved()) throw new Failure('You are not signed in any more. Copy your text, then reload the page and sign in again.');
    showLogin();
    throw new Failure('Please sign in again.');
  }
  throw new Failure(res.status === 404 ? 'This no longer exists. Please reload the page.' : `The server reports an error (${res.status}).`);
}

const get = async (path) => (await send('GET', path)).json();

/** The areas where something is running. One can be here more than once. */
const busy = [];

/** Also for buttons that were made while something is running. */
function updateButtons() {
  for (const button of document.querySelectorAll('button')) button.disabled = busy.some((area) => area.contains(button));
}

/** Runs `work` with the buttons of `area` turned off, and shows there what went wrong. */
async function attempt(area, work) {
  const error = $('.error', area);
  error.textContent = '';
  busy.push(area);
  updateButtons();
  try {
    await work();
  } catch (problem) {
    if (!(problem instanceof Failure)) console.error(problem);
    error.textContent = problem instanceof Failure ? problem.message : 'Something went wrong.';
  } finally {
    busy.splice(busy.indexOf(area), 1);
    updateButtons();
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
  clicks++;
  files = [];
  known = new Map();
  cursor = 0;
  folder = '';
  searchField.value = '';
  preview.close();
  shareDialog.close();
  unlock.reset();
  // Nothing that was decrypted stays in the page. The buttons to copy hold the links, with their secrets.
  for (const node of ['#trail', '#found', '#entries', '#devices', '#shares', '#share-title', '#made-link h2']) $(node).replaceChildren();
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
    known = new Map();
    cursor = 0;
    await refresh(derived);
    keys = derived;
    unlock.reset();
    await show(vault);
    openFolder('');
  });
});

let refreshing = Promise.resolve();

/** Fetches what has changed since the last time. Returns whether there was anything. */
function refresh(derived) {
  // One after the other, or a late answer would look like an old version from the server.
  const next = refreshing.then(() => fetchChanges(derived));
  refreshing = next.catch(() => {});
  return next;
}

async function fetchChanges(derived) {
  const before = cursor;
  for (let more = true; more; ) {
    const page = await get(`/vaults/${derived.vaultId}/changes?since=${cursor}`);
    const versions = await Promise.allSettled(page.changes.map((change) => derived.openVersion(change)));
    versions.forEach(({ value }, i) => {
      const { fileId } = page.changes[i];
      // An older version than before must come from the server, not from a device.
      known.set(fileId, value?.rev < known.get(fileId)?.rev ? undefined : value);
    });
    ({ cursor, more } = page);
  }
  updateFiles();
  return cursor !== before;
}

function updateFiles() {
  const versions = [...known.values()];
  files = versions.filter((file) => file && !file.deleted);
  const damaged = versions.filter((file) => !file).length;
  $('#damaged').textContent = damaged ? `${damaged} files are damaged or were altered on the server, and are not shown.` : '';
}

const nameOf = (file) => file.path.split('/').at(-1);
const typeOf = (file) => nameOf(file).split('.').at(-1).toLowerCase();

const parentOf = (path) => path.split('/').slice(0, -1).join('/');

/** Shows a folder, or what the user searches for. */
function openFolder(path) {
  showEntries(path);
  updateButtons();
}

function showEntries(path) {
  // The folder may be gone, together with the ones above it.
  while (path && !files.some((file) => file.path.startsWith(`${path}/`))) path = parentOf(path);
  folder = path;
  $('#no-files').hidden = files.length > 0;
  const found = search(files, searchField.value);
  $('#trail').hidden = found !== undefined;
  $('#found').textContent = found ? describeFound(found) : '';
  if (found) return showFound(found);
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
    ...[...folders].sort(([a], [b]) => byName(a, b)).map(([name, count]) => folderRow(path ? `${path}/${name}` : name, count)),
    ...here.sort((a, b) => byName(a.path, b.path)).map((file) => fileRow(file, nameOf(file))),
  );
}

function describeFound({ folders, files }) {
  const count = folders.length + files.length;
  if (!count) return 'Nothing found.';
  return count > MAX_FOUND ? `The first ${MAX_FOUND} of ${count} results` : count === 1 ? '1 result' : `${count} results`;
}

function showFound({ folders, files }) {
  const rows = [
    ...folders.map(([path, count]) => [path, () => folderRow(path, count)]),
    ...files.map((file) => [file.path, () => fileRow(file, nameOf(file))]),
  ];
  $('#entries').replaceChildren(
    ...rows.slice(0, MAX_FOUND).map(([path, makeRow]) => {
      const parent = parentOf(path);
      const place = element('button', { type: 'button', className: 'place', textContent: parent || 'All files' });
      place.setAttribute('aria-label', `Open the folder ${parent || 'All files'}`);
      place.addEventListener('click', () => leaveSearch(parent));
      const row = makeRow();
      row.firstElementChild.append(place);
      return row;
    }),
  );
}

function leaveSearch(path) {
  searchField.value = '';
  openFolder(path);
}

searchField.addEventListener('input', () => openFolder(folder));

function folderRow(path, count) {
  const open = element('button', { type: 'button', className: 'entry', textContent: `${path.split('/').at(-1)}/` });
  open.addEventListener('click', () => leaveSearch(path));
  const details = element('p', { className: 'seen', textContent: count === 1 ? '1 file' : `${count} files` });
  return element('li', {}, element('div', {}, open, details), element('div', { className: 'buttons' }, shareButton(path, true)));
}

function fileRow(file, name) {
  const open = element('button', { type: 'button', className: 'entry', textContent: name });
  open.addEventListener('click', () => attempt(browser, () => openFile(file.fileId)));
  const download = element('button', { type: 'button', textContent: 'Download' });
  download.addEventListener('click', () => attempt(browser, async () => save(await latest(file.fileId))));
  const details = element('p', { className: 'seen', textContent: `${formatSize(file.size)}, ${formatTime(file.modified)}` });
  return element('li', {}, element('div', {}, open, details), element('div', { className: 'buttons' }, shareButton(file.path, false), download));
}

/** The file as it is on the server now. It may have changed since the list was loaded. */
async function latest(fileId) {
  if (await refresh(keys)) openFolder(folder);
  const file = known.get(fileId);
  if (!file || file.deleted) throw new Failure('This file no longer exists.');
  return file;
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

async function save(file) {
  const url = URL.createObjectURL(await fetchFile(file, 'application/octet-stream'));
  element('a', { href: url, download: nameOf(file) }).click();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

// --- Looking at files and editing them ---

/** Shows what the browser can show, and downloads everything else. */
async function openFile(fileId) {
  const click = ++clicks;
  const file = await latest(fileId);
  const type = typeOf(file);
  const isText = TEXTS.has(type) || MARKDOWN.has(type);
  if (file.size > MAX_PREVIEW || !(isText || type in PICTURES)) return save(file);
  const blob = await fetchFile(file, PICTURES[type] ?? 'text/plain');
  const content = isText ? readText(await blob.arrayBuffer()) : {};
  if (click !== clicks || preview.open) return;
  opened = { file, ...content };
  showOpened(isText ? undefined : blob);
  $('.error', preview).textContent = '';
  $('.sent', preview).textContent = isText && !opened.editable ? opened.reason : '';
  preview.showModal();
}

/** Some texts are only shown, because saving would damage them. `reason` says why. */
function readText(bytes) {
  try {
    const text = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes);
    // A text area only knows \n.
    const lineEnds = new Set(text.match(/\r\n?|\n/g));
    const reason =
      bytes.byteLength > MAX_EDIT
        ? 'This file is too large to edit it here.'
        : lineEnds.size > 1
          ? 'This file has several kinds of line ends, so it cannot be edited here.'
          : undefined;
    return { text: text.replace(/\r\n?/g, '\n'), lineEnd: [...lineEnds][0] ?? '\n', editable: !reason, reason };
  } catch {
    return { text: new TextDecoder().decode(bytes), editable: false, reason: 'This file is not in UTF-8, so it cannot be edited here.' };
  }
}

/** Shows the opened file, to be looked at. `picture` is its content, if it is one. */
function showOpened(picture) {
  const { file, text, editable } = opened;
  opened.editor = undefined;
  $('#preview-title').textContent = nameOf(file);
  $('[name=edit]', preview).hidden = !editable;
  $('[name=save]', preview).hidden = true;
  $('[name=close]', preview).textContent = 'Close';
  $('#content').replaceChildren(picture ? pictureOf(picture, nameOf(file)) : textOf(file, text));
}

function pictureOf(blob, name) {
  const url = URL.createObjectURL(blob);
  const picture = element('img', { alt: name });
  const done = () => URL.revokeObjectURL(url);
  picture.addEventListener('load', done);
  picture.addEventListener('error', () => {
    done();
    picture.replaceWith('The browser cannot show this picture.');
  });
  picture.src = url;
  return picture;
}

const textOf = (file, text) =>
  MARKDOWN.has(typeOf(file)) && file.size <= MAX_EDIT
    ? element('div', { className: 'markdown', tabIndex: 0 }, ...renderMarkdown(text.replace(/^\uFEFF/, '')))
    : element('pre', { textContent: text, tabIndex: 0 });

function startEditing() {
  const editor = element('textarea', { value: opened.text, spellcheck: false });
  editor.setAttribute('aria-labelledby', 'preview-title');
  opened.editor = editor;
  $('.sent', preview).textContent = '';
  $('[name=edit]', preview).hidden = true;
  $('[name=save]', preview).hidden = false;
  $('[name=close]', preview).textContent = 'Cancel';
  $('#content').replaceChildren(editor);
  editor.setSelectionRange(0, 0);
  editor.focus();
  editor.scrollTop = 0;
}

const isUnsaved = () => opened?.editor !== undefined && opened.editor.value !== opened.text;

async function saveText() {
  const current = opened;
  const { file, editor, lineEnd } = current;
  const text = editor.value;
  editor.readOnly = true;
  try {
    const saved = await storeFile(file, new TextEncoder().encode(text.replaceAll('\n', lineEnd)));
    openFolder(folder);
    // Some browsers let the back button of a phone close the page in any case.
    if (opened !== current) return;
    Object.assign(opened, { file: saved, text });
    showOpened();
    $('.sent', preview).textContent =
      saved.path === file.path
        ? 'Saved. Your devices get the change with their next sync.'
        : `The file was changed elsewhere in the meantime. Your text is next to it, as “${nameOf(saved)}”.`;
  } finally {
    editor.readOnly = false;
  }
}

/**
 * Encrypts and uploads a new version of `file`, and returns it. If someone else changed the file since it was opened, both
 * are kept, as the apps do it.
 */
async function storeFile(file, content) {
  const chunks = [];
  for (let start = 0; start < content.length; start += CHUNK_SIZE) {
    const { id, sealed } = await keys.sealChunk(content.subarray(start, start + CHUNK_SIZE));
    await send('PUT', `/vaults/${vault.vaultId}/chunks/${id}`, sealed);
    chunks.push(id);
  }
  const next = { ...file, size: content.length, modified: Date.now(), chunks, device: 'Browser' };
  try {
    return await commit(next);
  } catch (problem) {
    if (problem.code !== 'conflict') throw problem;
  }
  await refresh(keys);
  const current = known.get(file.fileId);
  // The answer to an earlier attempt was lost.
  if (current && !current.deleted && current.chunks.join() === chunks.join()) return current;
  // A change beats a deletion.
  if (current?.deleted) return commit({ ...next, rev: current.rev });
  const path = conflictPath(file.path);
  return commit({ ...next, path, fileId: await keys.fileId(path), rev: 0, extra: {} });
}

/** Stores the version that follows `file.rev`. */
async function commit(file) {
  const rev = file.rev + 1;
  const meta = await keys.sealVersion(file.fileId, rev, file);
  await send('PUT', `/vaults/${vault.vaultId}/files/${file.fileId}`, { baseRev: file.rev, meta, chunks: file.chunks });
  const stored = { ...file, rev, deleted: false };
  known.set(file.fileId, stored);
  updateFiles();
  return stored;
}

function conflictPath(path) {
  const two = (number) => String(number).padStart(2, '0');
  const now = new Date();
  const day = [now.getFullYear(), two(now.getMonth() + 1), two(now.getDate())].join('-');
  const time = [now.getHours(), now.getMinutes(), now.getSeconds()].map(two).join('-');
  const [, parent, stem, extension = ''] = /^(.*\/)?([^/]+?)(\.[^./]*)?$/s.exec(path);
  const end = ` (conflict Browser ${day} ${time})${extension}`;
  // The devices cannot create longer names.
  const letters = Array.from(stem);
  while (letters.length > 1 && new TextEncoder().encode(letters.join('') + end).length > 255) letters.pop();
  return `${parent ?? ''}${letters.join('')}${end}`;
}

/** Leaves the editor first, then the file. */
function leave() {
  if (isUnsaved() && !confirm('Close without saving your changes?')) return;
  if (opened?.editor) showOpened();
  else preview.close();
}

$('[name=edit]', preview).addEventListener('click', startEditing);
$('[name=save]', preview).addEventListener('click', () => attempt(preview, saveText));
$('[name=close]', preview).addEventListener('click', leave);
preview.addEventListener('keydown', (event) => {
  if (event.key === 'Escape') {
    event.preventDefault();
    // Not while saving.
    if (!$('[name=close]', preview).disabled) leave();
  } else if (event.key === 's' && (event.ctrlKey || event.metaKey) && opened?.editor) {
    event.preventDefault();
    $('[name=save]', preview).click();
  }
});
// The back button of a phone.
preview.addEventListener('cancel', (event) => {
  const isSaving = $('[name=close]', preview).disabled;
  if (!isSaving && !isUnsaved()) return;
  event.preventDefault();
  if (!isSaving) leave();
});
preview.addEventListener('close', () => {
  opened = undefined;
  $('#content').replaceChildren();
});
window.addEventListener('beforeunload', (event) => {
  if (isUnsaved()) event.preventDefault();
});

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
    await refresh(keys);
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
