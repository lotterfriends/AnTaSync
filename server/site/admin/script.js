const GB = 1e9;
const $ = (selector, root = document) => root.querySelector(selector);
const login = $('#login');
const users = $('#users');
const editor = $('#edit');
const remover = $('#delete');
const security = $('#security');
const mail = $('#mail');
const canUsePasskeys = 'PublicKeyCredential' in window && !/^[\d.]+$|:/.test(location.hostname);

let defaultQuota = 0;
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
    if (error === 'mail-failed') throw new Failure(`The mail server did not accept it: ${detail}`);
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
  hasMail = result.mail;
  // Whoever waits comes first.
  const list = result.vaults.sort((a, b) => a.approved - b.approved);
  const waiting = list.filter((user) => !user.approved).length;
  $('tbody').replaceChildren(...list.map(row));
  $('table').hidden = list.length === 0;
  $('#empty').hidden = list.length > 0;
  $('#summary').textContent = waiting ? `${waiting} of ${list.length} without approval` : '';
  login.hidden = true;
  users.hidden = $('#menu').hidden = false;
}

function openEditor(user) {
  current = user;
  const { name, email, note, limit, gigabytes, approved } = $('form', editor).elements;
  $('.error', editor).textContent = '';
  $('code', editor).textContent = user.vaultId;
  $('.hint', editor).hidden = !hasMail;
  name.value = user.name;
  email.value = user.email;
  note.value = user.note;
  approved.checked = user.approved;
  limit.options[0].textContent = `Default (${describeLimit(defaultQuota)})`;
  limit.value = user.quota === null ? 'default' : user.quota === 0 ? 'none' : 'own';
  gigabytes.value = (user.quota || defaultQuota || GB) / GB;
  showGigabytes();
  editor.showModal();
}

function showGigabytes() {
  const { limit, gigabytes } = $('form', editor).elements;
  gigabytes.disabled = $('#gigabytes').hidden = limit.value !== 'own';
}

function quotaFrom({ limit, gigabytes }) {
  if (limit.value === 'default') return null;
  return limit.value === 'none' ? 0 : Math.round(gigabytes.valueAsNumber * GB);
}

$('form', editor).elements.limit.addEventListener('change', showGigabytes);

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

$('form', remover).addEventListener('submit', (event) => {
  event.preventDefault();
  attempt(remover, async () => {
    await request('DELETE', `/vaults/${current.vaultId}`);
    await load();
    remover.close();
  });
});

for (const dialog of [editor, remover]) {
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

$('#open-mail').addEventListener('click', () => {
  $('#mail-on').hidden = $('form', mail).elements.email.parentElement.hidden = $('form', mail).elements.send.hidden = !hasMail;
  $('#mail-off').hidden = hasMail;
  $('.error', mail).textContent = $('.sent', mail).textContent = '';
  mail.showModal();
});

$('form', mail).addEventListener('submit', (event) => {
  event.preventDefault();
  const email = event.target.elements.email.value;
  $('.sent', mail).textContent = '';
  attempt(mail, async () => {
    await request('POST', '/mail', { email });
    $('.sent', mail).textContent = `Sent to ${email}. If it does not arrive, look into the spam folder.`;
  });
});
$('form', mail).elements.close.addEventListener('click', () => mail.close());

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
