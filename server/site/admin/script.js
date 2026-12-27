const GB = 1e9;
const $ = (selector, root = document) => root.querySelector(selector);
const login = $('#login');
const users = $('#users');
const editor = $('#edit');
const remover = $('#delete');
const security = $('#security');
const mail = $('#mail');
const limitsDialog = $('#limits');
const inviter = $('#invite');
const legal = $('#legal');
const log = $('#log');
const canUsePasskeys = 'PublicKeyCredential' in window && !/^[\d.]+$|:/.test(location.hostname);

let defaultQuota = 0;
let limits = {};
let hasMail = false;
/** The user that a dialog is open for. */
let current;

class Failure extends Error {
  constructor(message, code) {
    super(message);
    this.code = code;
  }
}

const MESSAGES = {
  'code-required': 'Enter the code from your authenticator app as well.',
  'wrong-code': 'The code is wrong or was already used.',
  'too-many-codes': 'Too many wrong codes. Please wait 15 minutes, or use a passkey.',
  'wrong-passkey': 'This passkey does not work here.',
  'passkey-exists': 'This passkey was already added.',
  'already-invited': 'This address already has an invitation. You can send it again.',
  'user-limit': 'The server has reached its number of users, open invitations included. You can change it under “Limits”.',
  'too-large': 'The page is too large.',
  'mail-off': 'Enter a mail server under “Email” first.',
};

/** What the server objects to, by the name of the field. */
const WRONG_FIELDS = {
  email: 'This is not an email address.',
  host: 'The name of the mail server is not valid. It has no https:// or smtp:// in front.',
  password: 'Enter the password of the mailbox.',
  from: 'The sender has to be an email address, or a name with the address in < >.',
};

async function request(method, path, body, headers = {}) {
  let res;
  try {
    res = await fetch(`/v1/admin${path}`, { method, headers, body: body && JSON.stringify(body) });
  } catch {
    throw new Failure('The server cannot be reached.');
  }
  if (!res.ok) {
    const { error, detail } = await res.json().catch(() => ({}));
    if (error === 'mail-failed') throw new Failure(detail);
    if (detail in WRONG_FIELDS) throw new Failure(WRONG_FIELDS[detail]);
    if (error in MESSAGES) throw new Failure(MESSAGES[error], error);
  }
  if (res.status === 401) {
    if (path !== '/session') showLogin();
    throw new Failure(path === '/session' ? 'The password is wrong.' : 'Please sign in again.');
  }
  if (res.status === 404) throw new Failure('This no longer exists. Please reload the page.');
  if (!res.ok) throw new Failure(`The server reports an error (${res.status}).`);
  return res.status === 204 ? undefined : res.json();
}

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
/** The app shows the user the same beginning of the id. */
const shortId = (user) => user.vaultId.slice(0, 8);
const describeLimit = (bytes) => (bytes ? formatSize(bytes) : 'unlimited');

function showLogin() {
  editor.close();
  remover.close();
  security.close();
  mail.close();
  inviter.close();
  limitsDialog.close();
  legal.close();
  log.close();
  $('#log-entries').replaceChildren();
  $('tbody').replaceChildren();
  users.hidden = $('#menu').hidden = true;
  login.hidden = false;
  askForCode(false);
  login.elements.password.focus();
}

function askForCode(ask) {
  const { code } = login.elements;
  $('#code').hidden = code.disabled = !ask;
  code.value = '';
  if (ask) code.focus();
}

function row(user) {
  const tr = $('#row').content.cloneNode(true).firstElementChild;
  const name = $('.name', tr);
  name.textContent = user.name || 'No name';
  name.classList.toggle('nameless', !user.name);
  const email = $('.email a', tr);
  email.textContent = user.email;
  email.href = `mailto:${encodeURIComponent(user.email)}`;
  email.parentElement.hidden = !user.email;
  $('.email span', tr).textContent = user.emailConfirmed ? '(confirmed)' : '';
  $('.note', tr).textContent = user.note;
  $('code', tr).textContent = shortId(user);
  $('code', tr).title = user.vaultId;

  const limit = user.quota ?? defaultQuota;
  const progress = $('progress', tr);
  if (limit) progress.value = Math.min(1, user.used / limit);
  else progress.hidden = true;
  tr.classList.toggle('full', limit > 0 && user.used >= limit * 0.95);
  $('.storage', tr).textContent = limit ? `${formatSize(user.used)} of ${formatSize(limit)}` : `${formatSize(user.used)}, unlimited`;

  $('.devices', tr).textContent = user.devices === 1 ? '1 device' : `${user.devices} devices`;
  $('.seen', tr).textContent = user.lastSeen === null ? `Since ${formatTime(user.createdAt)}` : `Last seen ${formatTime(user.lastSeen)}`;

  const approve = $('.approve', tr);
  approve.hidden = user.approved;
  approve.addEventListener('click', () =>
    attempt(users, async () => {
      await request('PATCH', `/vaults/${user.vaultId}`, { approved: true });
      await load();
    }),
  );
  $('.edit', tr).addEventListener('click', () => openEditor(user));
  return tr;
}

async function load() {
  const result = await request('GET', '/vaults');
  defaultQuota = result.defaultQuota;
  limits = result.limits;
  hasMail = result.mail;
  $('#open-legal').hidden = !result.legal;
  // Whoever waits comes first.
  const list = result.vaults.sort((a, b) => a.approved - b.approved);
  const waiting = list.filter((user) => !user.approved).length;
  $('tbody').replaceChildren(...list.map(row));
  $('table').hidden = list.length === 0;
  $('#invited').hidden = result.invitations.length === 0;
  $('#invited ul').replaceChildren(...result.invitations.map(invitationRow));
  $('#empty').hidden = list.length > 0;
  const used = list.reduce((sum, user) => sum + user.used, 0);
  $('#summary').textContent = [
    limits.users ? `${list.length} of ${limits.users} users` : list.length === 1 ? '1 user' : `${list.length} users`,
    limits.storage ? `${formatSize(used)} of ${formatSize(limits.storage)}` : formatSize(used),
    ...(waiting ? [`${waiting} without approval`] : []),
  ].join(', ');
  $('#summary').classList.toggle('full', limits.storage !== null && used >= limits.storage * 0.95);
  login.hidden = true;
  users.hidden = $('#menu').hidden = false;
}

function openEditor(user) {
  current = user;
  const { name, email, note, approved } = $('form', editor).elements;
  for (const text of editor.querySelectorAll('.error, .sent')) text.textContent = '';
  $('code', editor).textContent = user.vaultId;
  $('.hint', editor).hidden = !hasMail;
  name.value = user.name;
  email.value = user.email;
  note.value = user.note;
  approved.checked = user.approved;
  showQuota(editor, user.quota);
  editor.showModal();
}

function showQuota(dialog, quota) {
  const { limit, gigabytes } = $('form', dialog).elements;
  limit.options[0].textContent = `Default (${describeLimit(defaultQuota)})`;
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

$('form', editor).elements.delete.addEventListener('click', () => {
  editor.close();
  $('.error', remover).textContent = '';
  $('.what', remover).textContent =
    `${current.name || 'No name'}, vault ${shortId(current)}, ${formatSize(current.used)} on the server.`;
  remover.showModal();
});

$('form', editor).elements.reset.addEventListener('click', () => {
  const text =
    'Reset how this user signs in on the page for users? All browsers are signed out, and the authenticator app and passkeys are removed. ' +
    'Do this if the right recovery key is refused. Whoever then signs in first with a code from the email address decides which recovery key counts.';
  $('.sent', editor).textContent = '';
  if (!confirm(text)) return;
  attempt(editor, async () => {
    await request('DELETE', `/vaults/${current.vaultId}/login`);
    // The dialog stays open, because there may be changes that are not saved yet.
    $('.sent', editor).textContent = 'The sign-in was reset. Other changes here are only saved with “Save”.';
  });
});

$('form', remover).addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(remover, async () => {
    await request('DELETE', `/vaults/${current.vaultId}`);
    await load();
    remover.close();
  });
});

$('#open-limits').addEventListener('click', () => {
  const { users: count, storage } = $('form', limitsDialog).elements;
  $('.error', limitsDialog).textContent = '';
  count.value = limits.users ?? '';
  storage.value = limits.storage === null ? '' : limits.storage / GB;
  limitsDialog.showModal();
});

$('form', limitsDialog).addEventListener('submit', (event) => {
  event.preventDefault();
  const { users: count, storage } = event.target.elements;
  attempt(limitsDialog, async () => {
    await request('PUT', '/limits', {
      users: count.value ? count.valueAsNumber : null,
      storage: storage.value ? Math.round(storage.valueAsNumber * GB) : null,
    });
    await load();
    limitsDialog.close();
  });
});

for (const dialog of [editor, remover, inviter, limitsDialog]) {
  $('form', dialog).elements.cancel.addEventListener('click', () => dialog.close());
}

const digits = (input) => input.value.replace(/\s/g, '');

login.addEventListener('submit', (event) => {
  event.preventDefault();
  const { password, code } = login.elements;
  attempt(login, async () => {
    // Other characters cannot be in the password, nor in a header.
    if (!/^[!-~]+$/.test(password.value)) throw new Failure('The password is wrong.');
    try {
      const body = code.disabled ? {} : { code: digits(code) };
      await request('POST', '/session', body, { authorization: `Bearer ${password.value}` });
    } catch (problem) {
      if (problem.code === 'code-required' || problem.code === 'wrong-code') askForCode(true);
      throw problem;
    }
    password.value = '';
    askForCode(false);
    await load();
  });
});

$('#sign-out').addEventListener('click', () =>
  attempt(users, async () => {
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
  $('#mail-state').textContent = {
    page: 'On.',
    environment: 'On, with the settings from ANTASYNC_SMTP_URL. If you save others here, those apply instead.',
    null: 'Off. Your mail provider tells you what to enter.',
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
  password.placeholder = same && saved.user ? 'Unchanged' : '';
  $('#password-again').hidden = !password.required || !saved.user;
  $('#unsaved').hidden = same && !password.value && security.value === saved.security && from.value.trim() === saved.from;
}

function openMail() {
  return attempt(users, async () => {
    await loadMail();
    for (const text of mail.querySelectorAll('.error, .sent')) text.textContent = '';
    mail.showModal();
  });
}

$('#open-mail').addEventListener('click', openMail);
$('#close-mail').addEventListener('click', () => mail.close());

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
    $('.sent', mailServer).textContent = 'Saved. The mail server accepts the login.';
  });
});

mailServer.elements.reset.addEventListener('click', () => {
  if (!confirm('Remove the email settings from this server?')) return;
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
    $('.sent', form).textContent = `Sent to ${email}. If it does not arrive, look into the spam folder.`;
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

function invitationRow(invitation) {
  const li = $('#invitation-row').content.cloneNode(true).firstElementChild;
  const { id, name, email, expiresAt } = invitation;
  $('.name', li).textContent = name ? `${name}, ${email}` : email;
  $('.seen', li).textContent = expiresAt > Date.now() ? `Valid until ${formatTime(expiresAt)}` : 'Expired';
  $('.again', li).addEventListener('click', () =>
    attempt(users, async () => {
      await request('POST', `/invitations/${id}`, {});
      await load();
    }),
  );
  $('.danger', li).addEventListener('click', () => {
    if (!confirm(`Withdraw the invitation for ${email}? The code then no longer works.`)) return;
    attempt(users, async () => {
      await request('DELETE', `/invitations/${id}`);
      await load();
    });
  });
  return li;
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

function closeLegal(event) {
  // The file chooser has an event of this name as well.
  if (event.type === 'cancel' && event.target !== legal) return;
  event.preventDefault();
  if (unsavedPages().length > 0) {
    if (!confirm('Close without saving your changes?')) return;
    editedPages = { ...savedPages };
  }
  legal.close();
}

$('#open-legal').addEventListener('click', () =>
  attempt(users, async () => {
    // After signing in again, changes that were not saved are still there.
    const kept = Object.fromEntries(unsavedPages().map((name) => [name, editedPages[name]]));
    const pages = await request('GET', '/legal');
    // As a text field has them. Otherwise, every page with other line breaks would seem changed.
    for (const name of Object.keys(pages)) pages[name] = pages[name].replace(/\r\n?/g, '\n');
    savedPages = pages;
    editedPages = { ...pages, ...kept };
    clearLegalMessages();
    showLegalPage();
    legal.showModal();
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
    $('.sent', legal).textContent = `Took the text from ${chosen.name}. It is not saved yet.`;
  }),
);

legalForm.addEventListener('submit', (event) => {
  event.preventDefault();
  const name = legalForm.elements.page.value;
  const html = editedPages[name].trim() && editedPages[name];
  if (!html && savedPages[name] && !confirm(`Remove ${name}.html from the server?`)) return;
  clearLegalMessages();
  attempt(legal, async () => {
    await request('PUT', `/legal/${name}`, { html });
    savedPages[name] = html;
    // Someone may have gone on typing meanwhile.
    if (!editedPages[name].trim()) editedPages[name] = '';
    if (legalForm.elements.page.value !== name) return;
    $('.buttons a', legal).hidden = !html;
    $('.sent', legal).textContent = html ? 'Saved. Visitors see it from now on.' : 'Removed.';
  });
});

legalForm.elements.cancel.addEventListener('click', closeLegal);
// The Escape key.
legal.addEventListener('cancel', closeLegal);
addEventListener('beforeunload', (event) => {
  if (unsavedPages().length > 0) event.preventDefault();
});

// --- Log ---

const LEVELS = { warn: 'Warning', error: 'Error' };
let logEntries = [];

async function loadLog() {
  const { entries, isKept } = await request('GET', '/log');
  logEntries = entries.reverse();
  $('#log-state').textContent = isKept
    ? 'The latest messages of the server, the newest first.'
    : 'The messages since the server was started, the newest first. To keep them for longer, set ANTASYNC_LOG_FILE.';
  showLog();
}

function showLog() {
  const onlyProblems = $('#only-problems').checked;
  // A file can have lines from before the server noted how serious they are.
  const shown = logEntries.filter(({ level }) => !onlyProblems || level !== 'info');
  $('#log-entries').replaceChildren(
    ...shown.map(({ time, level, text }) => {
      const li = $('#log-row').content.cloneNode(true).firstElementChild;
      $('time', li).textContent = new Date(time).toLocaleString('en-GB', { dateStyle: 'medium', timeStyle: 'medium' });
      $('time', li).dateTime = time;
      $('strong', li).textContent = LEVELS[level] ?? '';
      li.classList.toggle('problem', level === 'error');
      $('pre', li).textContent = text;
      return li;
    }),
  );
  $('#log-entries').hidden = shown.length === 0;
  $('#log-empty').hidden = shown.length > 0;
  $('#log-empty').textContent = onlyProblems ? 'No warnings or errors.' : 'No messages yet.';
}

$('#open-log').addEventListener('click', () =>
  attempt(users, async () => {
    await loadLog();
    $('.error', log).textContent = '';
    log.showModal();
  }),
);
$('#reload-log').addEventListener('click', () => attempt(log, loadLog));
$('#only-problems').addEventListener('change', showLog);
$('#close-log').addEventListener('click', () => log.close());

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
    if (problem.name === 'NotAllowedError' || problem.name === 'AbortError') throw new Failure('That was cancelled or took too long.');
    throw problem;
  }
}

$('#use-passkey').addEventListener('click', () =>
  attempt(login, async () => {
    const { rawId, response } = await askBrowser('get', { userVerification: 'required' });
    await request('POST', '/session/passkey', {
      credentialId: encode(rawId),
      clientData: encode(response.clientDataJSON),
      authenticatorData: encode(response.authenticatorData),
      signature: encode(response.signature),
    });
    login.elements.password.value = '';
    await load();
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

function drawQr(rows) {
  const svg = $('#otp-setup svg');
  const path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
  const modules = rows.flatMap((row, y) => [...row].map((dark, x) => (dark === '1' ? `M${x} ${y}h1v1h-1z` : '')));
  path.setAttribute('d', modules.join(''));
  svg.setAttribute('viewBox', `-4 -4 ${rows.length + 8} ${rows.length + 8}`);
  svg.setAttribute('shape-rendering', 'crispEdges');
  svg.replaceChildren(path);
}

$('#otp-start').addEventListener('click', () =>
  attempt(security, async () => {
    const setup = await request('POST', '/otp');
    secret = setup.secret;
    drawQr(setup.qr);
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

$('#otp-stop').addEventListener('click', () => {
  if (!confirm('Turn off codes? The password alone is then enough to sign in.')) return;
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
    ? 'On. Signing in with the password also needs a code from your authenticator app.'
    : 'Off. When on, signing in with the password also needs a code from an authenticator app.';
  $('#no-passkeys').hidden = canUsePasskeys;
  $('#add-passkey').hidden = !canUsePasskeys;
  $('#passkeys').replaceChildren(
    ...passkeys.map((passkey) => {
      const li = $('#passkey-row').content.cloneNode(true).firstElementChild;
      $('.name', li).textContent = passkey.name;
      $('.seen', li).textContent = passkey.lastUsed
        ? `Last used ${formatTime(passkey.lastUsed)}`
        : `Added ${formatTime(passkey.createdAt)}`;
      $('button', li).addEventListener('click', () => {
        if (!confirm(`Remove the passkey “${passkey.name}”?`)) return;
        attempt(security, async () => {
          await request('DELETE', `/passkeys/${passkey.id}`);
          await loadSecurity();
        });
      });
      return li;
    }),
  );
}

$('#open-security').addEventListener('click', () =>
  attempt(users, async () => {
    await loadSecurity();
    $('.error', security).textContent = '';
    security.showModal();
  }),
);
$('#close-security').addEventListener('click', () => security.close());

async function start() {
  try {
    const { signedIn, passkeys } = await request('GET', '/session');
    $('#use-passkey').hidden = !passkeys || !canUsePasskeys;
    if (signedIn) await load();
    else showLogin();
  } catch (problem) {
    showLogin();
    $('.error', login).textContent = problem instanceof Failure ? problem.message : 'Something went wrong.';
  }
}

void start();
