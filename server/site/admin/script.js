const GB = 1e9;
const $ = (selector, root = document) => root.querySelector(selector);
const login = $('#login');
const users = $('#users');
const editor = $('#edit');
const remover = $('#delete');

let defaultQuota = 0;
/** The user that a dialog is open for. */
let current;

class Failure extends Error {}

async function request(method, path, body, headers = {}) {
  let res;
  try {
    res = await fetch(`/v1/admin${path}`, { method, headers, body: body && JSON.stringify(body) });
  } catch {
    throw new Failure('The server cannot be reached.');
  }
  if (res.status === 401) {
    if (path !== '/session') showLogin();
    throw new Failure(path === '/session' ? 'The password is wrong.' : 'Please sign in again.');
  }
  if (res.status === 404) throw new Failure('This user no longer exists. Please reload the page.');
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
  $('tbody').replaceChildren();
  users.hidden = $('#sign-out').hidden = true;
  login.hidden = false;
  login.elements.password.focus();
}

function row(user) {
  const tr = $('#row').content.cloneNode(true).firstElementChild;
  const name = $('.name', tr);
  name.textContent = user.name || 'No name';
  name.classList.toggle('nameless', !user.name);
  $('.address', tr).textContent = user.address;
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
  // Whoever waits comes first.
  const list = result.vaults.sort((a, b) => a.approved - b.approved);
  const waiting = list.filter((user) => !user.approved).length;
  $('tbody').replaceChildren(...list.map(row));
  $('table').hidden = list.length === 0;
  $('#empty').hidden = list.length > 0;
  $('#summary').textContent = waiting ? `${waiting} of ${list.length} without approval` : '';
  login.hidden = true;
  users.hidden = $('#sign-out').hidden = false;
}

function openEditor(user) {
  current = user;
  const { name, address, limit, gigabytes, approved } = $('form', editor).elements;
  $('.error', editor).textContent = '';
  $('code', editor).textContent = user.vaultId;
  name.value = user.name;
  address.value = user.address;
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
      address: fields.address.value,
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

login.addEventListener('submit', (event) => {
  event.preventDefault();
  const { password } = login.elements;
  attempt(login, async () => {
    // Other characters cannot be in the password, nor in a header.
    if (!/^[!-~]+$/.test(password.value)) throw new Failure('The password is wrong.');
    await request('POST', '/session', undefined, { authorization: `Bearer ${password.value}` });
    password.value = '';
    await load();
  });
});

$('#sign-out').addEventListener('click', () =>
  attempt(users, async () => {
    await request('DELETE', '/session');
    showLogin();
  }),
);

load().catch((problem) => {
  if (!login.hidden) return;
  showLogin();
  $('.error', login).textContent = problem instanceof Failure ? problem.message : 'Something went wrong.';
});
