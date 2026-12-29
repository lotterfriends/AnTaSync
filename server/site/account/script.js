import { formatAge, formatSize, formatTime } from '../ui/format.js';
import { t, translatePage } from '../ui/language.js';
import { $, agree, attempt, drawQr, element, Failure, icon, iconButton, isBusy, messageOf, showPage as showOnly, tile, updateButtons } from '../ui/page.js';
import { fileIcon, folderIcon } from './icons.js';
import { makeLink, openLink } from './links.js';
import { renderMarkdown } from './markdown.js';
import { canUsePasskeys, makePasskey, usePasskey } from './passkey.js';
import { search } from './search.js';
import { CHUNK_SIZE, decodeRecoveryKey, openMasterKey, sealMasterKey, VaultKeys } from './vault.js';
import { browserName, ORDERS, sortEntries } from './view.js';

translatePage(async () => {
  // Otherwise, the key is still there afterwards, or was not entered yet.
  if (!ask.elements.key.value && (!keys || remembered.get())) return true;
  return agree(t('Change the language?'), t('The page is then loaded anew, and you have to enter your recovery key again.'), t('Change'), false);
});

const ask = $('#ask');
const enter = $('#enter');
const account = $('#account');
const unlock = $('#unlock');
const browser = $('#browser');
const preview = $('#preview');
const searchField = $('#search');
const menu = $('#menu');
const question = $('#question');
const shareDialog = $('#share');
const newLink = $('#new-link');
const security = $('#security');
const otpDialog = $('#new-otp');
const passkeyDialog = $('#new-passkey');
const keyDialog = $('#key-dialog');
const newKey = $('#new-key');
/** What the dialog is about to share. */
let sharing;

/** Only shown as `<img>`, where nothing in the file can run. Other kinds of files are downloaded. */
const PICTURES = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', avif: 'image/avif', bmp: 'image/bmp', svg: 'image/svg+xml' };
/** As in app/lib/text_page.dart. */
const MARKDOWN = new Set(['md', 'markdown']);
const TEXTS = new Set(['txt', 'text', 'csv', 'tsv', 'log', 'json', 'xml', 'yaml', 'yml', 'ini', 'conf', 'cfg', 'toml', 'properties', 'env']);
const MAX_PREVIEW = 20e6;
/** What the list shows a small version of. Each has to be loaded as a whole for that, so large ones only get an icon. */
const THUMBNAILS = new Set(['png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp']);
const MAX_THUMBNAIL = 5e6;
const MAX_PIXELS = 25e6;
const MAX_EDIT = 1e6;
/** The code of a failure that may be over soon. */
const UNREACHABLE = 'unreachable';
/** Proxies end requests that take a minute. */
const WAIT_SECONDS = 45;

/**
 * The second step of signing in: `ticket` from the first one, `ways` to go on, the `way` that is shown, and `request` for the
 * code that was sent. Kept in the tab, because a phone may drop the page while the user looks at the email. The key is not.
 */
const pending = {
  get: () => JSON.parse(sessionStorage.getItem('pending') ?? 'null'),
  set: (value) => sessionStorage.setItem('pending', JSON.stringify(value)),
  clear: () => sessionStorage.removeItem('pending'),
};
/** More would only make the page slow. Another word leads there faster than scrolling. */
const MAX_FOUND = 200;
const TICKET_MS = 15 * 60 * 1000;

let vault;
let email;
/** What the server knows about this browser: `browserId`, `unlockKey` and `isNamed`. */
let session;
/** Of the recovery key that was entered for signing in, until the second step is done. */
let entered;
/** The secret for the authenticator app that is being set up. */
let secret;
/** Only here for as long as the page is open. */
let keys;
let files = [];
/** How many shared folders do not decrypt. */
let unreadable = 0;
let folder = '';
/** How the files are shown. */
let order = 'name';
let isReversed = false;
let isGrid = false;
/** The page that the links were opened from. */
let linksFrom = 'files';
/**
 * The vault, followed by the shared folders in it. Each has keys of its own, and `route` is where its files are on the
 * server. `known` has the latest version by file id, undefined if it is damaged, and `cursor` is how far the changes of
 * the server are known.
 */
let spaces = [];
/** What the preview shows: the version `file` and, for a text, `text`, `lineEnd`, `editable` and, while editing, `editor`. */
let opened;
/** Ends following the changes on the server. */
let following;
/** What is in the list of files, by what the user sees of it. */
let rows = new Map();
/** The folder that the trail leads to. */
let trailTo;
/** Counts the files that were clicked, so that one that loads slowly does not take the place of a later one. */
let clicks = 0;

const MESSAGES = {
  'wrong-login': t('Email address or recovery key do not match. The operator of this server has to note down your address first.'),
  'login-expired': t('This took too long, or something has changed. Please go back and start again.'),
  'wrong-code': t('The code is wrong, too old, or was used or tried too often.'),
  'too-many-codes': t('Too many wrong codes. Please wait 15 minutes, or use another way.'),
  'wrong-passkey': t('This passkey does not work here.'),
  'passkey-exists': t('This passkey was already added.'),
  'too-many-requests': t('Too many codes were sent. Please wait an hour.'),
  'mail-off': t('This server cannot send email at the moment. Please ask its operator.'),
  'mail-failed': t('The email could not be sent. Please try again later, or ask the operator of this server.'),
  'not-approved': t('The operator of this server has to approve you first.'),
  'missing-chunks': t('The files were changed in the meantime. Please try again.'),
  'too-large': t('These are too many files for one link.'),
  'too-many': t('There are too many keys. Remove one that you no longer need.'),
  'quota-exceeded': t('There is no room left for this in your storage.'),
  'storage-full': t('The server is out of storage.'),
};

/** What fails in the background does not lead to the page for signing in. */
async function send(method, path, body, isInBackground = false, signal) {
  let res;
  try {
    res = await fetch(`/v1/account${path}`, { method, body: body instanceof Uint8Array ? body : body && JSON.stringify(body), signal });
  } catch {
    throw new Failure(t('The server cannot be reached.'), UNREACHABLE);
  }
  if (res.ok) return res;
  const { error, detail } = await res.json().catch(() => ({}));
  if (error in MESSAGES) throw new Failure(MESSAGES[error]);
  if (detail === 'email') throw new Failure(t('This is not an email address.'));
  if (error === 'conflict') throw new Failure(t('This file was changed in the meantime.'), error);
  if (res.status === 401 && !isInBackground) {
    // Signing in would close the file, and the text would be lost.
    if (isUnsaved()) throw new Failure(t('You are not signed in any more. Copy your text, then reload the page and sign in again.'));
    endSession();
    throw new Failure(t('Please sign in again.'));
  }
  throw new Failure(res.status === 404 ? t('This no longer exists. Please reload the page.') : t('The server reports an error ({status}).', { status: res.status }), res.status >= 500 ? UNREACHABLE : undefined);
}

const get = async (path) => (await send('GET', path)).json();

let menuAnchor;

/** Shows `items` next to `anchor`, or on a phone at the bottom. `head` says there what they are for. */
function showMenu(anchor, head, items) {
  $('#menu-head').replaceChildren(...head);
  $('ul', menu).replaceChildren(
    ...items.map(({ name, label, isChosen, action }) => {
      const button = element('button', { type: 'button' }, name ? icon(name) : '', label);
      if (isChosen) button.setAttribute('aria-current', 'true');
      button.addEventListener('click', () => {
        menu.close();
        action();
      });
      return element('li', {}, button);
    }),
  );
  menuAnchor = anchor;
  menu.showModal();
  placeMenu();
}

function placeMenu() {
  // What it belongs to may be gone by now.
  if (!menu.open || !menuAnchor.isConnected) return;
  const { left, right, top, bottom } = menuAnchor.getBoundingClientRect();
  const { offsetWidth: width, offsetHeight: height } = menu;
  menu.style.left = `${left + width > innerWidth - 8 ? Math.max(8, right - width) : left}px`;
  menu.style.top = `${bottom + height > innerHeight - 8 ? Math.max(8, top - height) : bottom}px`;
}

// A click next to it.
menu.addEventListener('click', ({ target }) => target === menu && menu.close());
// Closing it would also do so when the keyboard of a phone disappears.
window.addEventListener('resize', placeMenu);

/** `tab` is where the page belongs in the navigation. */
function showPage(name, tab = name) {
  // A file that is still loading does not open on another page.
  clicks++;
  showOnly(name, tab);
}

for (const button of document.querySelectorAll('#tabs button')) button.addEventListener('click', () => showPage(button.value));

function openLinks(from) {
  linksFrom = from;
  showPage('links', from);
}

$('#open-links').addEventListener('click', () => openLinks('files'));
$('#links-tile button').addEventListener('click', () => openLinks('settings'));
$('#leave-links').addEventListener('click', () => showPage(linksFrom));

// --- Signing in ---

function forget() {
  following?.abort();
  keys = entered = secret = sharing = trailTo = undefined;
  clicks++;
  files = [];
  spaces = [];
  folder = '';
  searchField.value = '';
  thumbnails.clear();
  rows.clear();
  stopThumbnails();
  for (const dialog of [preview, shareDialog, otpDialog, passkeyDialog, keyDialog, menu, question]) dialog.close();
  unlock.reset();
  ask.elements.key.value = '';
  forgetSecret();
  $('#files h1').textContent = 'AnTaSync';
  $('#up').hidden = true;
  // Nothing that was decrypted stays in the page. The buttons to copy hold the links, with their secrets.
  for (const node of ['#trail', '#found', '#entries', '#damaged', '#device-list', '#key-list', '#shares', '#share-title', '#made-link h2', '#preview-title', '#menu-head', '#question p', '#question-title']) $(node).replaceChildren();
}

/**
 * The master key, encrypted with a key that only the server has. So it is of no use any more once this browser was signed
 * out, also from elsewhere, and the server cannot read it either.
 */
const remembered = {
  get: () => localStorage.getItem('antasync-key'),
  set: (sealed) => localStorage.setItem('antasync-key', sealed),
  clear: () => localStorage.removeItem('antasync-key'),
};

function endSession() {
  remembered.clear();
  showLogin();
}

function showLogin() {
  forget();
  vault = email = session = undefined;
  account.hidden = enter.hidden = $('#deleted').hidden = true;
  $('#login').hidden = ask.hidden = false;
  ask.elements.email.focus();
}

async function readKey(form) {
  if (!crypto.subtle) throw new Failure(t('The browser can only decrypt files on a page with HTTPS.'));
  const master = await decodeRecoveryKey(form.elements.key.value);
  if (!master) throw new Failure(t('There is a typing mistake in the recovery key.'));
  return { master, derived: await VaultKeys.derive(master) };
}

/** The ways to confirm a sign-in. `length` is that of the code. */
const WAYS = {
  passkey: { label: t('Use a passkey'), action: t('Use passkey'), text: () => t('Use the passkey that you added for this page.') },
  otp: { label: t('Use the authenticator app'), action: t('Sign in'), length: 6, text: () => t('Enter the code that your authenticator app shows for AnTaSync.') },
  mail: {
    label: t('Get a code by email'),
    action: t('Sign in'),
    length: 8,
    text: (address) => t('A message with a code is on its way to {address}. It can take a minute. Look in the spam folder too.', { address }),
  },
};

ask.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(ask, async () => {
    const address = ask.elements.email.value.trim();
    const opened = await readKey(ask);
    const { derived } = opened;
    const answer = await (await send('POST', '/login', { email: address, vaultId: derived.vaultId, loginKey: derived.login })).json();
    const { ticket, passkeys } = answer;
    const ways = [passkeys.length > 0 && canUsePasskeys && 'passkey', answer.otp && 'otp', answer.email && 'mail'].filter(Boolean);
    if (!ways.length) throw new Failure(MESSAGES['mail-off']);
    pending.set({ email: address, ticket, passkeys, ways, until: Date.now() + TICKET_MS });
    entered = opened;
    await chooseWay(ways[0]);
  });
});

/** Shows one way for the second step. For an email, it has to be sent first. */
async function chooseWay(way) {
  if (way === 'mail') {
    const { request } = await (await send('POST', '/code', { ticket: pending.get()?.ticket })).json();
    pending.set({ ...pending.get(), request });
  }
  pending.set({ ...pending.get(), way });
  showEnter();
}

function showEnter() {
  const { email: address, way, ways } = pending.get();
  const { action, length, text } = WAYS[way];
  const { code } = enter.elements;
  $('#how').textContent = text(address);
  code.value = '';
  $('#code').hidden = code.disabled = !length;
  if (length) {
    code.pattern = `\\s*[0-9]{${length / 2}}\\s?[0-9]{${length / 2}}\\s*`;
    code.title = t('{length} digits', { length });
  }
  $('.primary', enter).textContent = action;
  $('#other-ways').replaceChildren(
    // Another email can be sent, in case the first one got lost.
    ...ways
      .filter((other) => other !== way || way === 'mail')
      .map((other) => {
        const button = element('button', { type: 'button', textContent: other === way ? t('Send another code') : WAYS[other].label });
        button.addEventListener('click', () => attempt(enter, () => chooseWay(other)));
        return button;
      }),
  );
  updateButtons();
  $('.error', enter).textContent = '';
  ask.hidden = true;
  enter.hidden = false;
  (length ? code : $('.primary', enter)).focus();
}

enter.elements.back.addEventListener('click', () => {
  pending.clear();
  showLogin();
});

/** Runs a dialog of the browser about a passkey. */
async function withPasskey(work) {
  const { challenge } = await get('/challenge');
  try {
    return await work(challenge);
  } catch (problem) {
    if (problem.name === 'InvalidStateError') throw new Failure(MESSAGES['passkey-exists']);
    if (problem.name === 'NotAllowedError' || problem.name === 'AbortError') throw new Failure(t('That was cancelled or took too long.'));
    throw problem;
  }
}

const digitsOf = (field) => field.value.replace(/\s/g, '');

enter.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(enter, async () => {
    const { ticket, request, passkeys, way } = pending.get() ?? {};
    if (!ticket) throw new Failure(MESSAGES['login-expired']);
    const code = digitsOf(enter.elements.code);
    const proof =
      way === 'passkey' ? await withPasskey((challenge) => usePasskey(challenge, passkeys)) : way === 'otp' ? { otp: code } : { request, code };
    await send('POST', '/session', { ticket, ...proof, remember: enter.elements.remember.checked });
    pending.clear();
    await start();
  });
});

$('#sign-out').addEventListener('click', () =>
  attempt(account, async () => {
    await send('DELETE', '/session');
    endSession();
  }),
);

// --- The account ---

const visit = async () => (await send('POST', '/visit')).json();

async function load() {
  vault = await get(`/vaults/${session.vaultId}`);
  await show();
}

async function show() {
  if (!vault.approved && !($('#links').hidden && $('#api').hidden)) showPage('files');
  $('#waiting').hidden = vault.approved;
  unlock.hidden = !vault.approved || keys !== undefined;
  browser.hidden = !vault.approved || keys === undefined;
  $('#name').textContent = vault.name || '–';
  $('#vault-id').textContent = vault.vaultId;

  showUsage();
  const devices = vault.devices.filter(({ access }) => access === null);
  const names = await Promise.all(devices.map((d) => keys?.openDeviceName(d.deviceId, d.encName)));
  $('#device-list').replaceChildren(
    ...devices.map((device, i) => {
      const values = { number: i + 1 };
      const unknown = device.browser
        ? keys ? t('Unknown browser') : t('Browser {number}, name encrypted', values)
        : keys ? t('Unknown device') : t('Device {number}, name encrypted', values);
      const name = names[i] ?? unknown;
      const details = t('Last connected {time}', { time: formatTime(device.lastSeen) });
      if (device.deviceId === session.browserId) return tile('language', t('{name} (this browser)', { name }), details);
      const [action, title, text] = device.browser
        ? [t('Sign out'), t('Sign out {name}?', { name }), t('This browser has to sign in again before it can load or change anything. Files that were downloaded there stay. API keys that were created there are removed.')]
        : [t('Lock out'), t('Lock out {name}?', { name }), t('From now on the device cannot load or change anything. It keeps the files and encryption keys it already has. API keys that it created are removed.')];
      const remove = iconButton('block', action, async () => {
        if (!(await agree(title, text, action))) return;
        attempt(account, async () => {
          await send('DELETE', `/vaults/${vault.vaultId}/devices/${device.deviceId}`);
          await load();
        });
      });
      return tile(device.browser ? 'language' : 'devices', name, details, remove);
    }),
  );
  $('#no-devices').hidden = devices.length > 0;
  await showKeys();
  await showLinks();
  showSecurity();
}

function showUsage() {
  const { used, old, limit } = vault.usage;
  const progress = $('#settings progress');
  progress.hidden = limit === null;
  if (limit !== null) progress.value = Math.min(1, used / limit);
  const values = { used: formatSize(used), limit: formatSize(limit ?? 0), old: formatSize(old) };
  $('#usage').textContent =
    (limit === null ? t('{used} used', values) : t('{used} of {limit} used', values)) +
    (old ? t(', {old} of it by older versions and deleted files', values) : '');
}

$('#delete').addEventListener('click', async () => {
  const text = t(
    'This erases {size}: your files, their older versions, your devices, and what the operator noted down about you. The files on ' +
      'your devices stay there. This cannot be undone.',
    { size: formatSize(vault.usage.used) },
  );
  if (!(await agree(t('Delete all data on the server?'), text, t('Delete everything')))) return;
  attempt(account, async () => {
    await send('DELETE', `/vaults/${vault.vaultId}`);
    endSession();
    $('#deleted').hidden = false;
  });
});

// --- The second step when signing in ---

$('#security-tile button').addEventListener('click', () => showPage('security', 'settings'));
$('#leave-security').addEventListener('click', () => showPage('settings'));

function showSecurity() {
  const { otp, passkeys } = vault.security;
  const count = passkeys.length;
  $('#security-state').textContent = [t('Email'), otp && t('authenticator app'), count && (count === 1 ? t('1 passkey') : t('{count} passkeys', { count }))].filter(Boolean).join(', ');
  $('#otp-state').textContent = otp ? t('On. Click to turn it off.') : t('Off. Click to set it up.');
  $('#add-passkey').hidden = !canUsePasskeys;
  $('#no-passkeys').hidden = canUsePasskeys;
  $('#passkeys').replaceChildren(
    ...passkeys.map(({ id, name, createdAt, lastUsed }) => {
      const remove = iconButton('close', t('Remove'), async () => {
        if (!(await agree(t('Remove the passkey “{name}”?', { name }), t('You cannot confirm a sign-in with it any more.'), t('Remove')))) return;
        attempt(security, async () => {
          await send('DELETE', `/vaults/${vault.vaultId}/passkeys/${id}`);
          await load();
        });
      });
      return tile('fingerprint', name, lastUsed ? t('Last used {time}', { time: formatTime(lastUsed) }) : t('Added {time}', { time: formatTime(createdAt) }), remove);
    }),
  );
}

$('#otp').addEventListener('click', async () => {
  if (vault.security.otp) {
    if (!(await agree(t('Turn off the authenticator app?'), t('You cannot confirm a sign-in with its codes any more.'), t('Turn off')))) return;
    return attempt(security, async () => {
      await send('DELETE', `/vaults/${vault.vaultId}/otp`);
      await load();
    });
  }
  attempt(security, async () => {
    const setup = await (await send('POST', `/vaults/${vault.vaultId}/otp`)).json();
    secret = setup.secret;
    drawQr($('svg', otpDialog), setup.qr);
    $('a', otpDialog).href = setup.link;
    $('code', otpDialog).textContent = secret.match(/.{4}/g).join(' ');
    $('.error', otpDialog).textContent = '';
    otpDialog.showModal();
  });
});

/** Nothing of a setup stays in the page. */
function forgetSecret() {
  secret = undefined;
  $('form', otpDialog).reset();
  $('a', otpDialog).removeAttribute('href');
  $('code', otpDialog).textContent = '';
  $('svg', otpDialog).replaceChildren();
}

otpDialog.addEventListener('close', forgetSecret);

$('form', otpDialog).addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(otpDialog, async () => {
    await send('PUT', `/vaults/${vault.vaultId}/otp`, { secret, code: digitsOf(event.target.elements.code) });
    otpDialog.close();
    await load();
  });
});

$('#add-passkey button').addEventListener('click', () => {
  $('form', passkeyDialog).reset();
  $('.error', passkeyDialog).textContent = '';
  passkeyDialog.showModal();
});

$('form', passkeyDialog).addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(passkeyDialog, async () => {
    const known = vault.security.passkeys.map(({ credentialId }) => credentialId);
    const made = await withPasskey((challenge) => makePasskey(challenge, vault.vaultId, email, known));
    await send('POST', `/vaults/${vault.vaultId}/passkeys`, { name: event.target.elements.name.value, ...made });
    passkeyDialog.close();
    await load();
  });
});

for (const dialog of [otpDialog, passkeyDialog]) $('[name=cancel]', dialog).addEventListener('click', () => dialog.close());

// --- Keys for programs ---

$('#keys-tile button').addEventListener('click', () => showPage('api', 'settings'));
$('#leave-api').addEventListener('click', () => showPage('settings'));

async function showKeys() {
  $('#keys-tile').hidden = !vault.approved;
  // Without the recovery key, the new one could not get a name.
  $('#add-key').hidden = keys === undefined;
  const known = vault.devices.filter(({ access }) => access !== null);
  const names = await Promise.all(known.map((key) => keys?.openDeviceName(key.deviceId, key.encName)));
  $('#key-list').replaceChildren(
    ...known.map(({ deviceId, access, expiresAt, createdAt, lastSeen }, i) => {
      const name = names[i] ?? (keys ? t('Unknown') : t('Key {number}, name encrypted', { number: i + 1 }));
      const details = [
        access === 'read' ? t('Only read files') : t('Read, change and delete files'),
        expiresAt === null ? t('No end') : t('Until {time}', { time: formatTime(expiresAt) }),
        lastSeen > createdAt ? t('Last used {time}', { time: formatTime(lastSeen) }) : t('Not used yet'),
      ].join(' · ');
      const remove = iconButton('close', t('Remove'), async () => {
        const text = t('Programs with this key cannot load or change anything from now on. They keep what they already have.');
        if (!(await agree(t('Remove the key “{name}”?', { name }), text, t('Remove')))) return;
        attempt($('#api'), async () => {
          await send('DELETE', `/vaults/${vault.vaultId}/devices/${deviceId}`);
          await load();
        });
      });
      return tile('code-filled', name, details, remove);
    }),
  );
}

$('#add-key button').addEventListener('click', () => {
  newKey.reset();
  $('.error', newKey).textContent = '';
  newKey.hidden = false;
  $('#made-key').hidden = true;
  keyDialog.showModal();
});

newKey.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(newKey, async () => {
    const { name, access, days } = newKey.elements;
    const deviceId = [...crypto.getRandomValues(new Uint8Array(16))].map((byte) => byte.toString(16).padStart(2, '0')).join('');
    const end = Number(days.value);
    const res = await send('POST', `/vaults/${vault.vaultId}/keys`, {
      deviceId,
      encName: await keys.sealDeviceName(deviceId, name.value.trim()),
      access: access.value,
      expiresAt: end ? Date.now() + end * 24 * 60 * 60 * 1000 : null,
    });
    const { token } = await res.json();
    // Signed out in the meantime.
    if (!vault) return;
    $('#made-key code').textContent = token;
    newKey.hidden = true;
    $('#made-key').hidden = false;
    // The key is there, whatever happens to the rest of the page.
    attempt(account, load);
  });
});

/** The answer with the key comes only once, so the dialog stays open until then. */
const isMakingKey = () => vault && !newKey.hidden && newKey.elements.cancel.disabled;
keyDialog.addEventListener('cancel', (event) => {
  if (isMakingKey()) event.preventDefault();
});
newKey.elements.cancel.addEventListener('click', () => keyDialog.close());
$('[name=close]', keyDialog).addEventListener('click', () => keyDialog.close());
$('[name=copy]', keyDialog).addEventListener('click', ({ target }) => copy($('#made-key code').textContent, target));
keyDialog.addEventListener('close', () => {
  if (isMakingKey()) keyDialog.showModal();
  else $('#made-key code').textContent = '';
});

// --- Files ---

unlock.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(unlock, async () => {
    const opened = await readKey(unlock);
    if (opened.derived.vaultId !== vault.vaultId) throw new Failure(t('This is the recovery key of another vault.'));
    await openVault(opened);
  });
});

async function openVault({ master, derived }) {
  await introduceBrowser(master, derived);
  spaces = [newSpace(`/vaults/${derived.vaultId}`, '', derived)];
  await refresh();
  keys = derived;
  unlock.reset();
  await show();
  openFolder('');
  void follow();
}

let refreshing = Promise.resolve();

/** Runs one after the other what changes `known`, or a late answer would look like an old version from the server. */
function inTurn(work) {
  const next = refreshing.then(work);
  refreshing = next.catch(() => {});
  return next;
}

/** Fetches what has changed since the last time. Returns whether there was anything. */
const refresh = () => inTurn(fetchChanges);

async function fetchChanges() {
  const before = JSON.stringify(spaces.map(({ route, path, cursor }) => [route, path, cursor]));
  const [main, ...shared] = spaces;
  if (!main) throw new Failure(t('Please open your files again.'));
  const { folders } = await get(`${main.route}/folders`);
  const found = await Promise.allSettled(
    folders.map(async (folder) => {
      const opened = await main.keys.openFolder(folder);
      if (!opened) return undefined;
      const route = `${main.route}/folders/${folder.folderId}`;
      const space = shared.find((other) => other.route === route) ?? newSpace(route, '', opened.keys);
      space.path = opened.path;
      try {
        await refreshSpace(space);
        space.problem = undefined;
      } catch (problem) {
        // The others are still there, for example if the owner of this one is locked.
        if (!(problem instanceof Failure)) throw problem;
        space.problem = problem;
      }
      return space;
    }),
  );
  await refreshSpace(main);
  // The user has signed out, and the page has forgotten everything.
  if (spaces[0] !== main) throw new Failure(t('Please open your files again.'));
  spaces = [main, ...found.flatMap(({ value }) => value ?? [])];
  unreadable = found.filter(({ status }) => status === 'rejected').length;
  updateFiles();
  return JSON.stringify(spaces.map(({ route, path, cursor }) => [route, path, cursor])) !== before;
}

// --- Changes by others ---

/** Ends after `ms`, or as soon as `signal` does. */
const pause = (ms, signal) =>
  new Promise((done) => {
    const end = () => {
      clearTimeout(timer);
      signal.removeEventListener('abort', end);
      done();
    };
    const timer = setTimeout(end, ms);
    signal.addEventListener('abort', end);
  });

const untilVisible = () =>
  new Promise((done) => {
    const check = () => {
      if (document.visibilityState !== 'visible') return;
      document.removeEventListener('visibilitychange', check);
      done();
    };
    document.addEventListener('visibilitychange', check);
    check();
  });

/** Keeps what the page shows up to date, until the user signs out. */
async function follow() {
  following?.abort();
  const { signal } = (following = new AbortController());
  const { route } = spaces[0];
  let known = '';
  let failures = 0;
  while (!signal.aborted) {
    // Nobody looks at it, and a browser only has a few connections for all its tabs.
    await untilVisible();
    if (signal.aborted) return;
    const look = new AbortController();
    const stop = () => document.visibilityState === 'visible' || look.abort();
    document.addEventListener('visibilitychange', stop);
    try {
      // The connection can be gone without the browser noticing, for example after the computer has slept.
      const ends = AbortSignal.any([signal, look.signal, AbortSignal.timeout((WAIT_SECONDS + 15) * 1000)]);
      const { state } = await (await send('GET', `${route}/state?wait=${WAIT_SECONDS}&state=${known}`, undefined, true, ends)).json();
      if (state !== known) {
        await refresh();
        if (signal.aborted) return;
        openFolder(folder);
        void updateOpened();
        // A shared folder that could not be reached is tried again.
        const lost = spaces.find(({ problem }) => problem?.code === UNREACHABLE);
        if (lost) throw lost.problem;
        known = state;
        await updateUsage();
      }
      failures = 0;
      // A device that uploads many files reports each of them.
      await pause(1000, signal);
    } catch (problem) {
      if (signal.aborted) return;
      if (look.signal.aborted) continue;
      if (!(problem instanceof Failure)) console.error(problem);
      await checkSession();
      await pause(Math.min(5000 * 2 ** failures++, 60_000), signal);
    } finally {
      document.removeEventListener('visibilitychange', stop);
    }
  }
}

async function updateUsage() {
  const before = vault;
  const answer = await send('GET', `/vaults/${vault.vaultId}`, undefined, true).catch(() => undefined);
  if (!answer) return;
  const { usage } = await answer.json();
  if (vault !== before) return;
  vault.usage = usage;
  showUsage();
}

let isUpdating = false;

/** Shows the latest version of the file that is open. A text that is being edited stays as it is. */
async function updateOpened() {
  // The one that is running looks again at the end.
  if (isUpdating) return;
  isUpdating = true;
  let current;
  try {
    while (opened && !opened.editor) {
      current = opened;
      const { space, fileId, rev } = current.file;
      const version = space.known.get(fileId);
      // The space is a new one if the folder was shared in the meantime.
      if (!spaces.includes(space) || !version || version.deleted) throw new Failure(t('This file no longer exists.'));
      if (version.rev === rev || version.size > MAX_PREVIEW) return;
      const file = inSpace(space, version);
      const content = await readFile(file, true);
      // The user has closed it, or started to edit it.
      if (opened !== current || current.editor) continue;
      const place = $('#content').firstElementChild?.scrollTop;
      showFile(file, content);
      const shown = $('#content').firstElementChild;
      if (shown && place) shown.scrollTop = place;
    }
  } catch (problem) {
    if (!(problem instanceof Failure)) console.error(problem);
    if (opened !== current || current.editor) return;
    $('.sent', preview).textContent = '';
    $('.error', preview).textContent = messageOf(problem);
  } finally {
    isUpdating = false;
  }
}

const newSpace = (route, path, keys) => ({ route, path, keys, known: new Map(), cursor: 0 });

async function refreshSpace(space) {
  for (let more = true; more; ) {
    const page = await get(`${space.route}/changes?since=${space.cursor}`);
    const versions = await Promise.allSettled(page.changes.map((change) => space.keys.openVersion(change)));
    versions.forEach(({ value }, i) => {
      const { fileId } = page.changes[i];
      // An older version than before must come from the server, not from a device.
      space.known.set(fileId, value?.rev < space.known.get(fileId)?.rev ? undefined : value);
    });
    ({ cursor: space.cursor, more } = page);
  }
}

/** The path of a file in a shared folder starts at that folder, but the user sees where the folder is. */
const inSpace = (space, file) => ({ ...file, space, inner: file.path, path: space.path ? `${space.path}/${file.path}` : file.path });

function updateFiles() {
  const shared = spaces.slice(1);
  // Until every device has noticed that a folder is shared, some of its files may be in the vault as well.
  const isHidden = (space, path) => !space.path && shared.some((other) => path.startsWith(`${other.path}/`));
  files = spaces.flatMap((space) =>
    [...space.known.values()].filter((file) => file && !file.deleted && !isHidden(space, file.path)).map((file) => inSpace(space, file)),
  );
  const damaged = spaces.flatMap((space) => [...space.known.values()]).filter((file) => !file).length;
  $('#damaged').textContent = [
    damaged && t('{count} files are damaged or were altered on the server, and are not shown.', { count: damaged }),
    unreadable && t('{count} shared folders are damaged or were altered on the server, and are not shown.', { count: unreadable }),
    ...shared.filter((space) => space.problem).map((space) => t('The shared folder “{path}” is not up to date: {problem}', { path: space.path, problem: space.problem.message })),
  ]
    .filter(Boolean)
    .join(' ');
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
  const found = search(files, searchField.value);
  $('#trail').hidden = $('#quick').hidden = found !== undefined;
  $('#end-search').hidden = found === undefined;
  $('#up').hidden = !path && !found;
  $('#files h1').textContent = found ? t('Search') : path ? path.split('/').at(-1) : 'AnTaSync';
  $('#found').textContent = found ? describeFound(found) : '';
  if (found) return showRows([...found.folders.map(([path]) => folderAt(path)), ...found.files], true);
  const depth = path ? path.split('/').length : 0;
  const folders = new Set();
  const here = [];
  for (const file of files) {
    if (path && !file.path.startsWith(`${path}/`)) continue;
    const parts = file.path.split('/');
    if (parts.length === depth + 1) here.push(file);
    else folders.add(parts[depth]);
  }
  const byName = new Intl.Collator(undefined, { numeric: true }).compare;

  const crumbs = path ? path.split('/') : [];
  const trail = ['AnTaSync', ...crumbs].map((name, i) => {
    const button = element('button', { type: 'button', }, i ? '' : icon('home'), name);
    button.addEventListener('click', () => goTo(crumbs.slice(0, i).join('/')));
    if (i === crumbs.length) button.setAttribute('aria-current', 'page');
    return button;
  });
  // Those that are there may have the focus.
  if (trailTo !== path) $('#trail').replaceChildren(...trail.flatMap((button, i) => (i ? [icon('chevron-right'), button] : [button])));
  trailTo = path;

  showRows([
    ...[...folders].sort(byName).map((name) => folderAt(path ? `${path}/${name}` : name)),
    ...here.sort((a, b) => byName(a.path, b.path)),
  ]);
}

const folderAt = (path) => ({ path, isFolder: true, isShared: spaces.slice(1).some((space) => space.path === path) });

function describeFound({ folders, files }) {
  const count = folders.length + files.length;
  if (!count) return '';
  return count > MAX_FOUND ? t('The first {max} of {count} results', { max: MAX_FOUND, count }) : count === 1 ? t('1 result') : t('{count} results', { count });
}

/** `entries` come sorted by name. */
function showRows(entries, isFound = false) {
  $('#no-files').hidden = entries.length > 0;
  $('#no-files').textContent = isFound ? t('Nothing found.') : t('This folder is empty.');
  $('#sort').replaceChildren(ORDERS[order], icon(isReversed ? 'arrow-downward' : 'arrow-upward'));
  const layout = $('#layout');
  layout.replaceChildren(icon(isGrid ? 'view-agenda' : 'grid-view'));
  layout.title = isGrid ? t('Show as a list') : t('Show as a grid');
  layout.setAttribute('aria-label', layout.title);
  const list = $('#entries');
  list.classList.toggle('grid', isGrid);
  const shown = sortEntries(entries, order, isReversed);
  // What has not changed stays in the page, with the focus and the place on the screen, when news come in.
  const before = rows;
  rows = new Map();
  for (const entry of isFound ? shown.slice(0, MAX_FOUND) : shown) {
    const { path, isFolder, isShared, space, fileId, rev } = entry;
    const what = isFolder ? [isShared] : [space.route, fileId, rev];
    const key = JSON.stringify([isGrid, isFound, path, canShare(path), detailsOf(entry, isFound), ...what]);
    rows.set(key, before.get(key) ?? rowOf(entry, isFound));
  }
  for (const [key, row] of before) {
    if (rows.has(key)) continue;
    for (const target of row.querySelectorAll('.entry-icon')) {
      onScreen.unobserve(target);
      waiting.delete(target);
    }
    row.remove();
  }
  let next = list.firstElementChild;
  for (const row of rows.values()) {
    if (row === next) next = next.nextElementSibling;
    else list.insertBefore(row, next);
  }
}

/** Opens a folder because the user wants to see it. */
function goTo(path) {
  // A file that is still loading does not open over another folder.
  clicks++;
  searchField.value = '';
  $('.error', browser).textContent = '';
  openFolder(path);
  scrollTo(0, 0);
}

searchField.addEventListener('input', () => {
  openFolder(folder);
  scrollTo(0, 0);
});
$('#end-search').addEventListener('click', () => goTo(folder));
$('#up').addEventListener('click', () => goTo(searchField.value.trim() ? folder : parentOf(folder)));

$('#sort').addEventListener('click', ({ currentTarget }) => {
  const items = Object.entries(ORDERS).map(([value, label]) => ({
    label,
    isChosen: value === order,
    action: () => {
      isReversed = value === order && !isReversed;
      order = value;
      openFolder(folder);
    },
  }));
  showMenu(currentTarget, [t('Sort by')], items);
});

$('#layout').addEventListener('click', () => {
  isGrid = !isGrid;
  openFolder(folder);
});

const detailsOf = ({ path, isFolder, size, modified }, isFound) =>
  [
    ...(isFound ? [parentOf(path) || 'AnTaSync'] : []),
    ...(isFolder ? [] : [formatSize(size), ...(isGrid ? [] : [t('changed {age}', { age: formatAge(modified) })])]),
  ].join(', ');

function rowOf(entry, isFound) {
  const { path, isFolder } = entry;
  const name = nameOf(entry);
  const parent = parentOf(path);
  const details = detailsOf(entry, isFound);
  const text = element('span', {}, element('span', { className: 'name', textContent: name }));
  if (details) text.append(element('span', { className: 'hint', textContent: details }));
  const open = element('button', { type: 'button', className: 'entry' }, isFolder ? folderIcon(entry.isShared) : pictureOrIcon(entry), text);
  open.addEventListener('click', () => (isFolder ? goTo(path) : attempt(browser, () => openFile(entry))));

  const actions = [];
  if (!isFolder) {
    actions.push({ name: 'file-download', label: t('Download'), action: () => attempt(browser, async () => save(await latest(entry))) });
  }
  if (canShare(path)) actions.push({ name: 'link', label: t('Create a download link'), action: () => share(path, Boolean(isFolder)) });
  if (isFound) actions.push({ name: 'folder', label: t('Show in its folder'), action: () => goTo(parent) });
  const row = element('li', {}, open);
  if (actions.length) {
    const button = iconButton('more-vert', t('Actions'), () =>
      showMenu(button, [isFolder ? folderIcon(entry.isShared) : fileIcon(typeOf(entry)), element('span', { textContent: name })], actions),
    );
    button.setAttribute('aria-label', t('Actions for {name}', { name }));
    row.append(button);
  }
  return row;
}

// --- Small versions of pictures ---

/** The finished ones, by content. Null for what the browser cannot show. */
const thumbnails = new Map();
const MAX_THUMBNAILS = 300;
/** Those that are loading, by content. The list may be made anew in the meantime. */
const loadingContents = new Map();
/** The size in the grid, on a screen with two pixels for each. */
const THUMBNAIL_PIXELS = 144;
/** The icons on the screen that wait for their picture, with the file. */
const waiting = new Map();
const fileOfIcon = new WeakMap();
let loadingThumbnails = 0;

const onScreen = new IntersectionObserver((changes) => {
  for (const { target, isIntersecting } of changes) {
    if (isIntersecting) waiting.set(target, fileOfIcon.get(target));
    else waiting.delete(target);
  }
  loadThumbnails();
});

function stopThumbnails() {
  onScreen.disconnect();
  waiting.clear();
}

const contentOf = (file) => `${file.space.route} ${file.chunks.join()}`;

function pictureOrIcon(file) {
  const type = typeOf(file);
  const known = thumbnails.get(contentOf(file));
  if (known) return squareOf(known, known.width, known.height);
  const result = fileIcon(type);
  if (known === null || !THUMBNAILS.has(type) || file.size > MAX_THUMBNAIL || navigator.connection?.saveData) return result;
  fileOfIcon.set(result, file);
  onScreen.observe(result);
  return result;
}

/** Two at a time, so that what the user clicks does not have to wait for all of them. */
function loadThumbnails() {
  while (loadingThumbnails < 2 && waiting.size) {
    const [[target, file]] = waiting;
    waiting.delete(target);
    onScreen.unobserve(target);
    loadingThumbnails++;
    loadThumbnail(target, file)
      // The icon stays. The user did not ask for the picture, so there is nothing to report.
      .catch(() => {})
      .finally(() => {
        loadingThumbnails--;
        loadThumbnails();
      });
  }
}

function keepThumbnail(content, picture) {
  if (thumbnails.size >= MAX_THUMBNAILS) thumbnails.delete(thumbnails.keys().next().value);
  thumbnails.set(content, picture);
}

async function loadThumbnail(target, file) {
  const content = contentOf(file);
  if (!thumbnails.has(content)) {
    if (!loadingContents.has(content)) {
      const loading = fetchFile(file, PICTURES[typeOf(file)], true).then(shrink);
      loadingContents.set(content, loading.finally(() => loadingContents.delete(content)));
    }
    const loaded = await loadingContents.get(content);
    if (spaces.includes(file.space)) keepThumbnail(content, loaded);
  }
  const picture = thumbnails.get(content);
  if (picture) target.replaceWith(squareOf(picture, picture.width, picture.height));
}

/** The middle of `source`. */
function squareOf(source, width, height) {
  const side = Math.min(width, height);
  const canvas = element('canvas', { className: 'entry-icon', width: THUMBNAIL_PIXELS, height: THUMBNAIL_PIXELS });
  canvas.setAttribute('aria-hidden', 'true');
  const context = canvas.getContext('2d');
  context.imageSmoothingQuality = 'high';
  context.drawImage(source, (width - side) / 2, (height - side) / 2, side, side, 0, 0, THUMBNAIL_PIXELS, THUMBNAIL_PIXELS);
  return canvas;
}

/** A small version of a picture. Null if the browser cannot show it. */
async function shrink(blob) {
  const url = URL.createObjectURL(blob);
  try {
    const picture = new Image();
    await new Promise((done, fail) => {
      picture.onload = done;
      picture.onerror = fail;
      picture.src = url;
    });
    const { naturalWidth: width, naturalHeight: height } = picture;
    // A small file can hold a picture that does not fit into the memory: it takes four bytes for each pixel.
    if (width * height > MAX_PIXELS) return null;
    return squareOf(picture, width, height);
  } catch {
    return null;
  } finally {
    URL.revokeObjectURL(url);
  }
}

// --- Loading files ---

/** The file as it is on the server now. It may have changed since the list was loaded. */
async function latest({ space, fileId }) {
  if (await refresh()) openFolder(folder);
  const file = spaces.includes(space) ? space.known.get(fileId) : undefined;
  if (!file || file.deleted) throw new Failure(t('This file no longer exists.'));
  return inSpace(space, file);
}

/**
 * Fetches and decrypts a file. Each part is checked, so what comes out is what a device of the user put in. In the
 * background, the user does not see that it is loading.
 */
async function fetchFile(file, type, isInBackground = false) {
  const parts = [];
  const state = $('#progress');
  let size = 0;
  try {
    for (const [i, id] of file.chunks.entries()) {
      if (!isInBackground) state.textContent = t('Loading {path}: {percent} %', { path: file.path, percent: Math.round((i / file.chunks.length) * 100) });
      const res = await send('GET', `${file.space.route}/chunks/${id}`, undefined, isInBackground);
      const sealed = new Uint8Array(await res.arrayBuffer());
      const content = await file.space.keys.openChunk(id, sealed).catch(() => {
        throw new Failure(t('This file is damaged or was altered on the server.'));
      });
      size += content.length;
      // Browsers can move blobs out of memory, which matters for large files.
      parts.push(new Blob([content]));
    }
  } finally {
    if (!isInBackground) state.textContent = '';
  }
  if (size !== file.size) throw new Failure(t('This file is damaged or was altered on the server.'));
  return new Blob(parts, { type });
}

async function save(file) {
  const url = URL.createObjectURL(await fetchFile(file, 'application/octet-stream'));
  element('a', { href: url, download: nameOf(file) }).click();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

// --- Looking at files and editing them ---

/** Shows what the browser can show, and downloads everything else. */
async function openFile(chosen) {
  const click = ++clicks;
  const file = await latest(chosen);
  if (file.size > MAX_PREVIEW || !(isText(file) || typeOf(file) in PICTURES)) return save(file);
  const content = await readFile(file);
  if (click !== clicks || $('dialog[open]')) return;
  showFile(file, content);
  preview.showModal();
  // It may have changed while it was loading.
  void updateOpened();
}

const isText = (file) => TEXTS.has(typeOf(file)) || MARKDOWN.has(typeOf(file));

/** What the preview needs of a file: see `readText`, or for a picture `picture`. */
async function readFile(file, isInBackground = false) {
  const blob = await fetchFile(file, PICTURES[typeOf(file)] ?? 'text/plain', isInBackground);
  return isText(file) ? readText(await blob.arrayBuffer()) : { picture: blob };
}

function showFile(file, { picture, ...content }) {
  opened = { file, ...content };
  showOpened(picture);
  $('.error', preview).textContent = '';
  $('.sent', preview).textContent = opened.reason ?? '';
}

/** Some texts are only shown, because saving would damage them. `reason` says why. */
function readText(bytes) {
  try {
    const text = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes);
    // A text area only knows \n.
    const lineEnds = new Set(text.match(/\r\n?|\n/g));
    const reason =
      bytes.byteLength > MAX_EDIT
        ? t('This file is too large to edit it here.')
        : lineEnds.size > 1
          ? t('This file has several kinds of line ends, so it cannot be edited here.')
          : undefined;
    return { text: text.replace(/\r\n?/g, '\n'), lineEnd: [...lineEnds][0] ?? '\n', editable: !reason, reason };
  } catch {
    return { text: new TextDecoder().decode(bytes), editable: false, reason: t('This file is not in UTF-8, so it cannot be edited here.') };
  }
}

/** Shows the opened file, to be looked at. `picture` is its content, if it is one. */
function showOpened(picture) {
  const { file, text, editable } = opened;
  opened.editor = undefined;
  $('#preview-title').textContent = nameOf(file);
  $('[name=edit]', preview).hidden = !editable;
  $('[name=save]', preview).hidden = true;
  $('[name=close]', preview).textContent = t('Close');
  $('#content').replaceChildren(picture ? pictureOf(picture, nameOf(file)) : textOf(file, text));
}

function pictureOf(blob, name) {
  const url = URL.createObjectURL(blob);
  const picture = element('img', { alt: name });
  const done = () => URL.revokeObjectURL(url);
  picture.addEventListener('load', done);
  picture.addEventListener('error', () => {
    done();
    picture.replaceWith(t('The browser cannot show this picture.'));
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
  $('[name=close]', preview).textContent = t('Cancel');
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
        ? t('Saved. Your devices get the change with their next sync.')
        : t('The file was changed elsewhere in the meantime. Your text is next to it, as “{name}”.', { name: nameOf(saved) });
  } finally {
    editor.readOnly = false;
  }
}

/**
 * Encrypts and uploads a new version of `file`, and returns it. If someone else changed the file since it was opened, both
 * are kept, as the apps do it.
 */
async function storeFile(file, content) {
  const { space } = file;
  const chunks = [];
  for (let start = 0; start < content.length; start += CHUNK_SIZE) {
    const { id, sealed } = await space.keys.sealChunk(content.subarray(start, start + CHUNK_SIZE));
    await send('PUT', `${space.route}/chunks/${id}`, sealed);
    chunks.push(id);
  }
  const next = { ...file, size: content.length, modified: Date.now(), chunks, device: 'Browser' };
  try {
    return await inTurn(() => commit(next));
  } catch (problem) {
    if (problem.code !== 'conflict') throw problem;
  }
  await refresh();
  const current = space.known.get(file.fileId);
  // The answer to an earlier attempt was lost.
  if (current && !current.deleted && current.chunks.join() === chunks.join()) return inSpace(space, current);
  // A change beats a deletion.
  if (current?.deleted) return inTurn(() => commit({ ...next, rev: current.rev }));
  const inner = conflictPath(file.inner);
  const fileId = await space.keys.fileId(inner);
  return inTurn(() => commit({ ...next, inner, fileId, rev: 0, extra: {} }));
}

/** Stores the version that follows `file.rev`. Only in turn with `refresh`. */
async function commit({ space, inner, ...file }) {
  const rev = file.rev + 1;
  const stored = { ...file, path: inner, rev, deleted: false };
  const meta = await space.keys.sealVersion(file.fileId, rev, stored);
  await send('PUT', `${space.route}/files/${file.fileId}`, { baseRev: file.rev, meta, chunks: file.chunks });
  space.known.set(file.fileId, stored);
  updateFiles();
  return inSpace(space, stored);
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
async function leave() {
  if (isUnsaved() && !(await agree(t('Close without saving?'), t('Your changes to this file will be lost.'), t('Close')))) return;
  if (!opened?.editor) return preview.close();
  showOpened();
  // Someone else may have changed the file in the meantime.
  void updateOpened();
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

/** A link leads to files of the vault. Those in shared folders have other keys. */
const canShare = (path) =>
  !spaces.slice(1).some((shared) => `${path}/`.startsWith(`${shared.path}/`) || `${shared.path}/`.startsWith(`${path}/`));

/** Asks for how long the link should work. */
function share(path, isFolder) {
  sharing = { path, isFolder };
  newLink.reset();
  $('.error', newLink).textContent = '';
  $('#share-title').textContent = t('Download link for {name}', { name: path.split('/').at(-1) });
  $('#share-text').textContent = isFolder
    ? t('Anybody with the link can download everything in this folder as it is now, without an account. Later changes are not included.')
    : t('Anybody with the link can download this file as it is now, without an account. Later changes are not included.');
  newLink.hidden = false;
  $('#made-link').hidden = true;
  shareDialog.showModal();
}

newLink.addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(newLink, async () => {
    const { path, isFolder } = sharing;
    // The link should not lead to something that a device has deleted since the list was loaded.
    await refresh();
    if (!canShare(path)) throw new Failure(t('Links do not work with shared folders yet.'));
    const chosen = files.filter((file) => (isFolder ? file.path.startsWith(`${path}/`) : file.path === path));
    if (chosen.length === 0) throw new Failure(t('This no longer exists.'));
    const days = Number(newLink.elements.days.value);
    const expiresAt = days ? Date.now() + days * 24 * 60 * 60 * 1000 : null;
    const { link, request } = await makeLink(keys, path, isFolder, chosen, expiresAt);
    await send('POST', `/vaults/${vault.vaultId}/shares`, request);
    // Signed out in the meantime.
    if (!sharing) return;
    $('#made-link h2').textContent = t('The link to {name} is ready', { name: path.split('/').at(-1) });
    $('#made-link code').textContent = link;
    newLink.hidden = true;
    $('#made-link').hidden = false;
    // The link is there, whatever happens to the rest of the page.
    attempt(account, async () => {
      openFolder(folder);
      await load();
    });
  });
});

/**
 * Closing the dialog does not stop the server from making the link, so it stays open until then. Browsers close it at
 * the second press of Escape even so.
 */
const isMaking = () => sharing && !newLink.hidden && newLink.elements.cancel.disabled;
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

const copied = new Set();

async function copy(link, button) {
  // Still shows the result of the last time.
  if (copied.has(button)) return;
  copied.add(button);
  const before = [...button.childNodes];
  try {
    await navigator.clipboard.writeText(link);
    button.textContent = t('Copied');
  } catch {
    button.textContent = t('Not possible');
  }
  setTimeout(() => {
    button.replaceChildren(...before);
    copied.delete(button);
  }, 2000);
}

async function showLinks() {
  const { shares, approved } = vault;
  $('#links-tile').hidden = !approved;
  $('#no-links').hidden = shares.length > 0;
  const opened = await Promise.all(shares.map((share) => keys && openLink(keys, share)));
  $('#shares').replaceChildren(
    ...shares.map(({ shareId, expiresAt }, i) => {
      const { path, isFolder, link } = opened[i] ?? {};
      const name = path ?? (keys ? t('Unknown') : t('Link {number}, name encrypted', { number: i + 1 }));
      const buttons = element('div', { className: 'buttons' });
      if (link) {
        const button = iconButton('content-copy', t('Copy link'), () => copy(link, button));
        buttons.append(button);
      }
      const withdraw = iconButton('link-off', t('Withdraw'), async () => {
        const text = t('Nobody can download anything with it from now on. Files that somebody already downloaded stay with them.');
        if (!(await agree(t('Withdraw this link?'), text, t('Withdraw')))) return;
        attempt($('#links'), async () => {
          await send('DELETE', `/vaults/${vault.vaultId}/shares/${shareId}`);
          await load();
        });
      });
      buttons.append(withdraw);
      const until = expiresAt === null ? t('Works until you withdraw it') : t('Until {time}', { time: formatTime(expiresAt) });
      return tile(isFolder ? 'folder-filled' : 'insert-drive-file', name, until, buttons);
    }),
  );
}

async function start() {
  try {
    session = await visit();
    if (!session.email) {
      endSession();
      const waiting = pending.get();
      if (waiting?.way && waiting.until > Date.now()) showEnter();
      return;
    }
    ({ email } = session);
    $('#email').textContent = email;
    showPage('files');
    await load();
    $('#login').hidden = true;
    account.hidden = false;
  } catch (problem) {
    showLogin();
    $('.error', ask).textContent = messageOf(problem);
    return;
  }
  // The recovery key was entered just now, or this browser is remembered.
  const opened = entered ?? (await recallKey());
  entered = undefined;
  ask.elements.key.value = '';
  if (opened && vault.approved) await attempt(unlock, () => openVault(opened));
}

/** The key as `introduceBrowser` left it, or undefined. */
async function recallKey() {
  const { browserId, unlockKey } = session;
  if (!remembered.get() || !unlockKey) return undefined;
  try {
    const master = await openMasterKey(unlockKey, browserId, remembered.get());
    const derived = await VaultKeys.derive(master);
    return derived.vaultId === vault.vaultId ? { master, derived } : undefined;
  } catch {
    // The user can still enter it.
    return undefined;
  }
}

/** Keeps the key for the next visit if the user wants that, and gives this browser a name in the list of devices. */
async function introduceBrowser(master, derived) {
  const { browserId, unlockKey, isNamed } = session;
  if (unlockKey) remembered.set(await sealMasterKey(unlockKey, browserId, master));
  if (isNamed) return;
  await send('PUT', `/vaults/${vault.vaultId}/devices/${browserId}`, { encName: await derived.sealDeviceName(browserId, browserName()) });
  session.isNamed = true;
  vault = await get(`/vaults/${session.vaultId}`);
}

// Someone may have signed this browser out from elsewhere, or signed in as another user in another tab.
async function checkSession() {
  if (document.visibilityState !== 'visible' || !vault || isBusy() || isUnsaved()) return;
  const now = await visit().catch(() => session);
  if (!vault || isUnsaved()) return;
  if (!now.email) endSession();
  else if (now.browserId !== session?.browserId) location.reload();
}

document.addEventListener('visibilitychange', checkSession);

void start();
