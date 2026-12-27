import { formatClock, formatDay, formatSize, formatTime } from '../ui/format.js';
import { t, translatePage } from '../ui/language.js';
import { $, agree, attempt, drawQr, element, Failure, icon, iconButton, messageOf, showPage, tile } from '../ui/page.js';

translatePage();

const GB = 1e9;
const login = $('#login');
const enter = $('#enter');
const admin = $('#admin');
const editor = $('#edit');
const inviter = $('#invite');
const security = $('#security');
const mail = $('#mail');
const limitsForm = $('#limits form');
const legal = $('#legal');
const canUsePasskeys = 'PublicKeyCredential' in window && !/^[\d.]+$|:/.test(location.hostname);

let defaultQuota = 0;
let limits = {};
let hasMail = false;
/** The user that the dialog is open for. */
let current;

const MESSAGES = {
  'code-required': t('Enter the code from your authenticator app as well.'),
  'wrong-code': t('The code is wrong or was already used.'),
  'too-many-codes': t('Too many wrong codes. Please wait 15 minutes, or use a passkey.'),
  'wrong-passkey': t('This passkey does not work here.'),
  'passkey-exists': t('This passkey was already added.'),
  'already-invited': t('This address already has an invitation. You can send it again.'),
  'user-limit': t('The server has reached its number of users, open invitations included. You can change it under “Limits” in the settings.'),
  'too-large': t('The page is too large.'),
  'mail-off': t('Enter a mail server under “Email” in the settings first.'),
};

/** What the server objects to, by the name of the field. */
const WRONG_FIELDS = {
  email: t('This is not an email address.'),
  host: t('The name of the mail server is not valid. It has no https:// or smtp:// in front.'),
  password: t('Enter the password of the mailbox.'),
  from: t('The sender has to be an email address, or a name with the address in < >.'),
};

async function request(method, path, body, headers = {}) {
  let res;
  try {
    res = await fetch(`/v1/admin${path}`, { method, headers, body: body && JSON.stringify(body) });
  } catch {
    throw new Failure(t('The server cannot be reached.'));
  }
  if (!res.ok) {
    const { error, detail, problem } = await res.json().catch(() => ({}));
    if (error === 'mail-failed') throw new Failure(problem ? t(problem.text, problem.values) : detail);
    if (detail in WRONG_FIELDS) throw new Failure(WRONG_FIELDS[detail]);
    if (error in MESSAGES) throw new Failure(MESSAGES[error], error);
  }
  if (res.status === 401) {
    if (path !== '/session') showLogin();
    throw new Failure(path === '/session' ? t('The password is wrong.') : t('Please sign in again.'));
  }
  if (res.status === 404) throw new Failure(t('This no longer exists. Please reload the page.'));
  if (!res.ok) throw new Failure(t('The server reports an error ({status}).', { status: res.status }));
  return res.status === 204 ? undefined : res.json();
}

/** The app shows the user the same beginning of the id. */
const shortId = (user) => user.vaultId.slice(0, 8);
const describeLimit = (bytes) => (bytes ? formatSize(bytes) : t('unlimited'));
/** From here on, the user or the operator should do something. */
const isNearly = (used, limit) => limit > 0 && used >= limit * 0.95;

function showLogin() {
  for (const dialog of document.querySelectorAll('dialog')) dialog.close();
  // Nothing about the users stays in the page.
  for (const list of ['#user-list', '#invited ul', '#log-entries', '#passkeys']) $(list).replaceChildren();
  for (const text of ['#edit code', '#question-title', '#question p']) $(text).textContent = '';
  for (const dialog of [editor, inviter]) $('form', dialog).reset();
  current = undefined;
  logEntries = [];
  admin.hidden = true;
  login.hidden = false;
  askForCode(false);
  enter.elements.password.focus();
}

function askForCode(ask) {
  const { code } = enter.elements;
  $('#code').hidden = code.disabled = !ask;
  code.value = '';
  if (ask) code.focus();
}

// --- Users ---

function showStorage(progress, used, limit) {
  progress.hidden = !limit;
  if (limit) progress.value = Math.min(1, used / limit);
  progress.classList.toggle('full', isNearly(used, limit));
}

function userRow(user) {
  const limit = user.quota ?? defaultQuota;
  const line = (className, textContent) => (textContent ? [element('span', { className, textContent })] : []);
  const devices = user.devices === 1 ? t('1 device') : t('{count} devices', { count: user.devices });
  const seen =
    user.lastSeen === null ? t('since {time}', { time: formatTime(user.createdAt) }) : t('last seen {time}', { time: formatTime(user.lastSeen) });
  const name = element('span', { className: 'name', textContent: user.name || t('No name') });
  name.classList.toggle('nameless', !user.name);
  if (!user.approved) name.append(' ', element('span', { className: 'badge', textContent: t('Waiting for approval') }));

  const progress = element('progress', { max: 1 });
  progress.setAttribute('aria-label', t('Storage in use'));
  showStorage(progress, user.used, limit);
  const values = { used: formatSize(user.used), limit: formatSize(limit) };

  const vault = element('span', { title: user.vaultId, textContent: t('Vault {id}', { id: shortId(user) }) });
  const open = element(
    'button',
    { type: 'button', className: 'user' },
    element('span', { className: 'avatar', ariaHidden: 'true' }, user.name || user.email ? Array.from(user.name || user.email)[0].toUpperCase() : icon('person')),
    element(
      'span',
      { className: 'about' },
      name,
      ...line('hint', user.email && user.emailConfirmed ? t('{email} (confirmed)', { email: user.email }) : user.email),
      element('span', { className: 'hint' }, vault, `, ${devices}, ${seen}`),
      ...line('hint note', user.note),
    ),
    element('span', { className: 'storage' }, progress, element('span', { className: 'hint', textContent: limit ? t('{used} of {limit}', values) : t('{used}, unlimited', values) })),
  );
  open.addEventListener('click', () => openEditor(user));

  const row = element('li', {}, open);
  if (!user.approved) {
    const approve = element('button', { type: 'button', className: 'primary', textContent: t('Approve') });
    approve.addEventListener('click', () =>
      attempt(admin, async () => {
        await request('PATCH', `/vaults/${user.vaultId}`, { approved: true });
        await load();
      }),
    );
    row.append(approve);
  }
  if (user.email) {
    const label = t('Write an email to {email}', { email: user.email });
    const write = element('a', { className: 'round', href: `mailto:${encodeURIComponent(user.email)}`, title: label }, icon('mail'));
    write.setAttribute('aria-label', label);
    row.append(write);
  } else {
    row.append(element('span', { className: 'gap' }));
  }
  return row;
}

async function load() {
  const result = await request('GET', '/vaults');
  defaultQuota = result.defaultQuota;
  limits = result.limits;
  hasMail = result.mail;
  // Whoever waits comes first.
  const list = result.vaults.sort((a, b) => a.approved - b.approved);
  const waiting = list.filter((user) => !user.approved).length;
  const used = list.reduce((sum, user) => sum + user.used, 0);
  $('#user-list').replaceChildren(...list.map(userRow));
  $('#empty').hidden = list.length > 0;
  $('#summary').hidden = list.length === 0;
  $('#user-count').textContent = limits.users ? t('{used} of {limit}', { used: list.length, limit: limits.users }) : list.length;
  $('#waiting-count').textContent = waiting ? t('{count} without approval', { count: waiting }) : '';
  $('#storage-sum').textContent = limits.storage ? t('{used} of {limit}', { used: formatSize(used), limit: formatSize(limits.storage) }) : formatSize(used);
  showStorage($('#summary progress'), used, limits.storage);
  $('#device-sum').textContent = list.reduce((sum, user) => sum + user.devices, 0);
  $('#invited').hidden = result.invitations.length === 0;
  $('#invited ul').replaceChildren(...result.invitations.map(invitationRow));

  $('#legal-tile').hidden = !result.legal;
  showSettings();
  login.hidden = true;
  admin.hidden = false;
}

/** What the list of settings says about each of them. */
function showSettings() {
  $('#mail-hint').textContent = hasMail ? t('On') : t('Off');
  $('#limits-hint').textContent =
    [
      limits.users && t('{count} users', { count: limits.users }),
      limits.storage && t('{size} of storage', { size: formatSize(limits.storage) }),
    ]
      .filter(Boolean)
      .join(', ') || t('No limit');
  $('#legal-hint').textContent = unsavedPages().length > 0 ? t('There are changes that are not saved') : t('Legal notice and privacy');
}

const refreshOn = {
  users: () => attempt(admin, load),
  log: () => attempt(admin, loadLog),
  settings: showSettings,
};

for (const button of document.querySelectorAll('#tabs button')) {
  button.addEventListener('click', () => {
    showPage(button.value);
    refreshOn[button.value]();
  });
}

for (const button of document.querySelectorAll('.back')) {
  button.addEventListener('click', () => {
    showPage('settings');
    showSettings();
  });
}

/** Opens one of the settings once `prepare` has put the current ones there. */
function openSetting(name, prepare) {
  return attempt(admin, async () => {
    await prepare();
    for (const text of $(`#${name}`).querySelectorAll('.error, .sent')) text.textContent = '';
    showPage(name, 'settings');
  });
}

function openEditor(user) {
  current = user;
  const { name, email, note, approved } = $('form', editor).elements;
  for (const text of editor.querySelectorAll('.error, .sent')) text.textContent = '';
  $('code', editor).textContent = user.vaultId;
  $('#edit-hint').hidden = !hasMail;
  name.value = user.name;
  email.value = user.email;
  note.value = user.note;
  approved.checked = user.approved;
  showQuota(editor, user.quota);
  editor.showModal();
}

function showQuota(dialog, quota) {
  const { limit, gigabytes } = $('form', dialog).elements;
  limit.options[0].textContent = t('Default ({limit})', { limit: describeLimit(defaultQuota) });
  limit.value = quota === null ? 'default' : quota === 0 ? 'none' : 'own';
  gigabytes.value = (quota || defaultQuota || GB) / GB;
  showGigabytes(dialog);
}

function showGigabytes(dialog) {
  const { limit, gigabytes } = $('form', dialog).elements;
  gigabytes.disabled = $('.gigabytes', dialog).hidden = limit.value !== 'own';
}

function quotaFrom({ limit, gigabytes }) {
  if (limit.value === 'default') return null;
  return limit.value === 'none' ? 0 : Math.round(gigabytes.valueAsNumber * GB);
}

for (const dialog of [editor, inviter]) {
  $('form', dialog).elements.limit.addEventListener('change', () => showGigabytes(dialog));
}

$('form', editor).addEventListener('submit', (event) => {
  event.preventDefault();
  const fields = event.target.elements;
  attempt(editor, async () => {
    await request('PATCH', `/vaults/${current.vaultId}`, {
      name: fields.name.value,
      email: fields.email.value,
      note: fields.note.value,
      quota: quotaFrom(fields),
      approved: fields.approved.checked,
    });
    await load();
    editor.close();
  });
});

$('form', editor).elements.delete.addEventListener('click', async () => {
  const user = current;
  editor.close();
  const text = t(
    'All encrypted files, older versions and devices of this user are erased from the server: {size}. This cannot be undone. Files on ' +
      'the user’s own devices stay there.',
    { size: formatSize(user.used) },
  );
  const title = t('Delete {name}?', { name: user.name || user.email || t('Vault {id}', { id: shortId(user) }) });
  if (!(await agree(title, text, t('Delete for good')))) return;
  attempt(admin, async () => {
    await request('DELETE', `/vaults/${user.vaultId}`);
    await load();
  });
});

$('form', editor).elements.signin.addEventListener('click', async () => {
  const user = current;
  const text = t(
    'All browsers are signed out, and the authenticator app and passkeys are removed. Do this if the right recovery key is refused. ' +
      'Whoever then signs in first with a code from the email address decides which recovery key counts.',
  );
  $('.sent', editor).textContent = '';
  if (!(await agree(t('Reset how this user signs in on the page for users?'), text, t('Reset sign-in')))) return;
  attempt(editor, async () => {
    await request('DELETE', `/vaults/${user.vaultId}/login`);
    // The dialog stays open, because there may be changes that are not saved yet.
    $('.sent', editor).textContent = t('The sign-in was reset. Other changes here are only saved with “Save”.');
  });
});

for (const dialog of [editor, inviter]) $('form', dialog).elements.cancel.addEventListener('click', () => dialog.close());

// --- Limits ---

$('#open-limits').addEventListener('click', () =>
  openSetting('limits', () => {
    const { users, storage } = limitsForm.elements;
    users.value = limits.users ?? '';
    storage.value = limits.storage === null ? '' : limits.storage / GB;
  }),
);

limitsForm.addEventListener('submit', (event) => {
  event.preventDefault();
  const { users, storage } = limitsForm.elements;
  $('.sent', limitsForm).textContent = '';
  attempt($('#limits'), async () => {
    await request('PUT', '/limits', {
      users: users.value ? users.valueAsNumber : null,
      storage: storage.value ? Math.round(storage.valueAsNumber * GB) : null,
    });
    await load();
    $('.sent', limitsForm).textContent = t('Saved.');
  });
});

// --- Signing in ---

const digits = (input) => input.value.replace(/\s/g, '');

enter.addEventListener('submit', (event) => {
  event.preventDefault();
  const { password, code } = enter.elements;
  attempt(enter, async () => {
    // Other characters cannot be in the password, nor in a header.
    if (!/^[!-~]+$/.test(password.value)) throw new Failure(t('The password is wrong.'));
    try {
      const body = code.disabled ? {} : { code: digits(code) };
      await request('POST', '/session', body, { authorization: `Bearer ${password.value}` });
    } catch (problem) {
      if (problem.code === 'code-required' || problem.code === 'wrong-code') askForCode(true);
      throw problem;
    }
    password.value = '';
    askForCode(false);
    await showAdmin();
  });
});

$('#sign-out').addEventListener('click', () =>
  attempt(admin, async () => {
    await request('DELETE', '/session');
    await start();
  }),
);

// --- Email ---

for (const link of document.querySelectorAll('.account-page')) {
  link.href = '/account';
  link.textContent = `${location.host}/account`;
}

const mailServer = $('#mail-server');
const PORTS = { tls: 465, starttls: 587 };
/** What these ports are made for. Others can be either. */
const SECURITY = { 465: 'tls', 587: 'starttls', 25: 'starttls' };
let savedMail = {};

async function loadMail() {
  const state = await request('GET', '/mail');
  savedMail = state;
  const { host, port, security, user, password, from, reset } = mailServer.elements;
  hasMail = state.source !== null;
  showSettings();
  $('#mail-state').textContent = {
    page: t('On.'),
    environment: t('On, with the settings from ANTASYNC_SMTP_URL. If you save others here, those apply instead.'),
    null: t('Off. Your mail provider tells you what to enter.'),
  }[state.source];
  host.value = state.host ?? '';
  security.value = state.security ?? 'tls';
  port.value = state.port ?? PORTS.tls;
  user.value = state.user ?? '';
  from.value = state.from ?? '';
  password.value = '';
  reset.hidden = state.source !== 'page';
  $('#mail-test').hidden = !hasMail;
  showMailChanges();
}

/** Tells whether the saved password still counts, and that a test does not use what is not saved. */
function showMailChanges() {
  const { host, port, security, user, password, from } = mailServer.elements;
  const saved = savedMail;
  const same = host.value.trim().toLowerCase() === saved.host && port.valueAsNumber === saved.port && user.value.trim() === saved.user;
  password.required = !same && user.value.trim() !== '';
  password.placeholder = same && saved.user ? t('Unchanged') : '';
  $('#password-again').hidden = !password.required || !saved.user;
  $('#unsaved').hidden = same && !password.value && security.value === saved.security && from.value.trim() === saved.from;
}

const openMail = () => openSetting('mail', loadMail);
$('#open-mail').addEventListener('click', openMail);

mailServer.addEventListener('input', ({ target }) => {
  const { port, security } = mailServer.elements;
  if (target === security) port.value = PORTS[security.value];
  if (target === port) security.value = SECURITY[port.value] ?? security.value;
  showMailChanges();
});

mailServer.addEventListener('submit', (event) => {
  event.preventDefault();
  $('.sent', mailServer).textContent = '';
  attempt(mailServer, async () => {
    const { host, port, security, user, password, from } = mailServer.elements;
    await request('PUT', '/mail', {
      host: host.value,
      port: port.valueAsNumber,
      security: security.value,
      user: user.value,
      from: from.value,
      ...(password.value && { password: password.value }),
    });
    await loadMail();
    $('.sent', mailServer).textContent = t('Saved. The mail server accepts the login.');
  });
});

mailServer.elements.reset.addEventListener('click', async () => {
  const text = t('The server then sends no more invitations and codes, unless it was started with other settings.');
  if (!(await agree(t('Remove the email settings from this server?'), text, t('Remove')))) return;
  $('.sent', mailServer).textContent = '';
  attempt(mailServer, async () => {
    await request('DELETE', '/mail');
    await loadMail();
  });
});

$('#mail-test').addEventListener('submit', (event) => {
  event.preventDefault();
  const form = event.target;
  const email = form.elements.email.value;
  $('.sent', form).textContent = '';
  attempt(form, async () => {
    await request('POST', '/mail/test', { email });
    $('.sent', form).textContent = t('Sent to {email}. If it does not arrive, look into the spam folder.', { email });
  });
});

// --- Invitations ---

$('#invite-user').addEventListener('click', () => {
  // Without email there is no way to deliver the code.
  if (!hasMail) return openMail();
  $('form', inviter).reset();
  $('.error', inviter).textContent = '';
  showQuota(inviter, null);
  inviter.showModal();
});

$('form', inviter).addEventListener('submit', (event) => {
  event.preventDefault();
  const fields = event.target.elements;
  attempt(inviter, async () => {
    await request('POST', '/invitations', { email: fields.email.value, name: fields.name.value, quota: quotaFrom(fields) });
    await load();
    inviter.close();
  });
});

function invitationRow({ id, name, email, expiresAt }) {
  const again = iconButton('send', t('Send again'), () =>
    attempt(admin, async () => {
      await request('POST', `/invitations/${id}`, {});
      await load();
    }),
  );
  const withdraw = iconButton('close', t('Withdraw'), async () => {
    if (!(await agree(t('Withdraw the invitation for {email}?', { email }), t('The code then no longer works.'), t('Withdraw')))) return;
    attempt(admin, async () => {
      await request('DELETE', `/invitations/${id}`);
      await load();
    });
  });
  const until = expiresAt > Date.now() ? t('Valid until {time}', { time: formatTime(expiresAt) }) : t('Expired');
  return tile('mail', name ? `${name}, ${email}` : email, until, element('div', { className: 'buttons' }, again, withdraw));
}

// --- Legal pages ---

const legalForm = $('form', legal);
/** Name of the page → HTML. */
let savedPages = {};
let editedPages = {};
const unsavedPages = () => Object.keys(savedPages).filter((name) => editedPages[name] !== savedPages[name]);

function showLegalPage() {
  const { page, html, file } = legalForm.elements;
  html.value = editedPages[page.value];
  file.value = '';
  const link = $('.buttons a', legal);
  link.href = `/${page.value}.html`;
  link.hidden = !savedPages[page.value];
}

function clearLegalMessages() {
  for (const text of legal.querySelectorAll('.error, .sent')) text.textContent = '';
}

$('#open-legal').addEventListener('click', () =>
  openSetting('legal', async () => {
    // Changes that were not saved are still there, also after signing in again.
    const kept = Object.fromEntries(unsavedPages().map((name) => [name, editedPages[name]]));
    const pages = await request('GET', '/legal');
    // As a text field has them. Otherwise, every page with other line breaks would seem changed.
    for (const name of Object.keys(pages)) pages[name] = pages[name].replace(/\r\n?/g, '\n');
    savedPages = pages;
    editedPages = { ...pages, ...kept };
    showLegalPage();
  }),
);

legalForm.elements.page.addEventListener('change', () => {
  clearLegalMessages();
  showLegalPage();
});

legalForm.elements.html.addEventListener('input', ({ target }) => {
  editedPages[legalForm.elements.page.value] = target.value;
  $('.sent', legal).textContent = '';
});

legalForm.elements.file.addEventListener('change', () =>
  attempt(legal, async () => {
    const { page, html, file } = legalForm.elements;
    const name = page.value;
    const [chosen] = file.files;
    if (!chosen) return;
    if (chosen.size > html.maxLength) throw new Failure(MESSAGES['too-large']);
    const text = (await chosen.text()).replace(/\r\n?/g, '\n');
    editedPages[name] = text;
    if (page.value === name) html.value = text;
    $('.sent', legal).textContent = t('Took the text from {name}. It is not saved yet.', { name: chosen.name });
  }),
);

legalForm.addEventListener('submit', async (event) => {
  event.preventDefault();
  const name = legalForm.elements.page.value;
  const html = editedPages[name].trim() && editedPages[name];
  if (!html && savedPages[name]) {
    const title = t('Remove {file} from the server?', { file: `${name}.html` });
    if (!(await agree(title, t('There is no text for this page.'), t('Remove')))) return;
  }
  clearLegalMessages();
  attempt(legal, async () => {
    await request('PUT', `/legal/${name}`, { html });
    savedPages[name] = html;
    // Someone may have gone on typing meanwhile.
    if (!editedPages[name].trim()) editedPages[name] = '';
    if (legalForm.elements.page.value !== name) return;
    $('.buttons a', legal).hidden = !html;
    $('.sent', legal).textContent = html ? t('Saved. Visitors see it from now on.') : t('Removed.');
  });
});

addEventListener('beforeunload', (event) => {
  if (unsavedPages().length > 0) event.preventDefault();
});

// --- Log ---

const LEVELS = { warn: t('Warning'), error: t('Error') };
let logEntries = [];

async function loadLog() {
  const { entries, isKept } = await request('GET', '/log');
  logEntries = entries.reverse();
  $('#log-state').textContent = isKept
    ? t('The newest messages come first. Click one to see all of it.')
    : t('The messages since the server was started, the newest first. Click one to see all of it. To keep them for longer, set ANTASYNC_LOG_FILE.');
  showLog();
}

/** A single line. Clicking it shows the whole message. */
function logRow({ time, level, text }) {
  const message = element('span', {});
  if (level in LEVELS) message.append(element('strong', { textContent: LEVELS[level] }), ' ');
  message.append(text);
  return element('details', { className: `is-${level}` }, element('summary', {}, element('time', { dateTime: time, textContent: formatClock(time) }), message));
}

function showLog() {
  const onlyProblems = $('#only-problems').checked;
  // A file can have lines from before the server noted how serious they are.
  const shown = logEntries.filter(({ level }) => !onlyProblems || level !== 'info');
  const rows = [];
  let day;
  for (const entry of shown) {
    const next = formatDay(entry.time);
    if (next !== day) rows.push(element('h2', { textContent: next }));
    day = next;
    rows.push(logRow(entry));
  }
  $('#log-entries').replaceChildren(...rows);
  $('#log-empty').hidden = shown.length > 0;
  $('#log-empty').textContent = onlyProblems ? t('No warnings or errors.') : t('No messages yet.');
}

$('#reload-log').addEventListener('click', refreshOn.log);
$('#only-problems').addEventListener('change', showLog);
// Selecting text to copy it is no click.
$('#log-entries').addEventListener('click', (event) => {
  if (!getSelection().isCollapsed) event.preventDefault();
});

// --- Passkeys ---

function encode(buffer) {
  const text = Array.from(new Uint8Array(buffer), (byte) => String.fromCharCode(byte)).join('');
  return btoa(text).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
}

const decode = (text) => Uint8Array.from(atob(text.replaceAll('-', '+').replaceAll('_', '/')), (c) => c.charCodeAt(0));

async function askBrowser(method, options) {
  const { challenge } = await request('GET', '/challenge');
  try {
    return await navigator.credentials[method]({ publicKey: { ...options, challenge: decode(challenge) } });
  } catch (problem) {
    if (problem.name === 'InvalidStateError') throw new Failure(MESSAGES['passkey-exists']);
    if (problem.name === 'NotAllowedError' || problem.name === 'AbortError') throw new Failure(t('That was cancelled or took too long.'));
    throw problem;
  }
}

$('#use-passkey').addEventListener('click', () =>
  attempt(enter, async () => {
    const { rawId, response } = await askBrowser('get', { userVerification: 'required' });
    await request('POST', '/session/passkey', {
      credentialId: encode(rawId),
      clientData: encode(response.clientDataJSON),
      authenticatorData: encode(response.authenticatorData),
      signature: encode(response.signature),
    });
    enter.elements.password.value = '';
    await showAdmin();
  }),
);

$('#add-passkey').addEventListener('submit', (event) => {
  event.preventDefault();
  const form = event.target;
  attempt(security, async () => {
    const { passkeys } = await request('GET', '/security');
    const { rawId, response } = await askBrowser('create', {
      rp: { name: 'AnTaSync' },
      user: { id: new TextEncoder().encode('antasync-admin'), name: 'admin', displayName: 'Administrator' },
      // ES256, EdDSA and RS256.
      pubKeyCredParams: [-7, -8, -257].map((alg) => ({ type: 'public-key', alg })),
      excludeCredentials: passkeys.map(({ credentialId }) => ({ type: 'public-key', id: decode(credentialId) })),
      authenticatorSelection: { residentKey: 'required', userVerification: 'required' },
    });
    await request('POST', '/passkeys', {
      name: form.elements.name.value,
      credentialId: encode(rawId),
      clientData: encode(response.clientDataJSON),
      authenticatorData: encode(response.getAuthenticatorData()),
      publicKey: encode(response.getPublicKey()),
    });
    form.reset();
    await loadSecurity();
  });
});

// --- One-time codes ---

/** The secret that is being set up. */
let secret;

$('#otp-start').addEventListener('click', () =>
  attempt(security, async () => {
    const setup = await request('POST', '/otp');
    secret = setup.secret;
    drawQr($('#otp-setup svg'), setup.qr);
    $('#otp-setup a').href = setup.link;
    $('#otp-setup code').textContent = secret.match(/.{4}/g).join(' ');
    $('#otp-setup').reset();
    $('#otp-setup').hidden = false;
    $('#otp-start').hidden = true;
    $('#otp-setup').scrollIntoView({ block: 'nearest' });
  }),
);

$('#otp-setup').addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(security, async () => {
    await request('PUT', '/otp', { secret, code: digits(event.target.elements.code) });
    await loadSecurity();
  });
});

$('#otp-stop').addEventListener('click', async () => {
  if (!(await agree(t('Turn off codes?'), t('The password alone is then enough to sign in.'), t('Turn off')))) return;
  attempt(security, async () => {
    await request('DELETE', '/otp');
    await loadSecurity();
  });
});

async function loadSecurity() {
  const { otp, passkeys } = await request('GET', '/security');
  secret = undefined;
  $('#otp-setup').hidden = true;
  $('#otp-start').hidden = otp;
  $('#otp-stop').hidden = !otp;
  $('#otp-state').textContent = otp
    ? t('On. Signing in with the password also needs a code from your authenticator app.')
    : t('Off. When on, signing in with the password also needs a code from an authenticator app.');
  $('#no-passkeys').hidden = canUsePasskeys;
  $('#add-passkey').hidden = !canUsePasskeys;
  $('#passkeys').replaceChildren(
    ...passkeys.map(({ id, name, createdAt, lastUsed }) => {
      const remove = iconButton('close', t('Remove'), async () => {
        if (!(await agree(t('Remove the passkey “{name}”?', { name }), t('You cannot sign in with it any more.'), t('Remove')))) return;
        attempt(security, async () => {
          await request('DELETE', `/passkeys/${id}`);
          await loadSecurity();
        });
      });
      const details = lastUsed ? t('Last used {time}', { time: formatTime(lastUsed) }) : t('Added {time}', { time: formatTime(createdAt) });
      return tile('fingerprint', name, details, remove);
    }),
  );
}

$('#open-security').addEventListener('click', () => openSetting('security', loadSecurity));

async function showAdmin() {
  await load();
  showPage('users');
}

async function start() {
  try {
    const { signedIn, passkeys } = await request('GET', '/session');
    $('#use-passkey').hidden = !passkeys || !canUsePasskeys;
    if (signedIn) await showAdmin();
    else showLogin();
  } catch (problem) {
    showLogin();
    $('.error', enter).textContent = messageOf(problem);
  }
}

void start();
