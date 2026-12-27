import { openSharedChunk, parseSecret, ShareKeys } from './share.js';
import { MAX_ZIP_BYTES, MAX_ZIP_FILES, ZipWriter } from './zip.js';

const $ = (selector) => document.querySelector(selector);

class Failure extends Error {}

const GONE = 'This link does not work any more. It has expired, or whoever sent it has withdrawn it.';
const DAMAGED = 'The files are damaged or were altered on the server.';

function formatSize(bytes) {
  const units = ['bytes', 'KB', 'MB', 'GB', 'TB'];
  let unit = 0;
  for (; bytes >= 1000 && unit < units.length - 1; unit++) bytes /= 1000;
  return `${bytes.toLocaleString('en', { maximumFractionDigits: unit && bytes < 100 ? 1 : 0 })} ${units[unit]}`;
}

function element(tag, properties = {}, ...children) {
  const node = Object.assign(document.createElement(tag), properties);
  node.append(...children);
  return node;
}

async function load(token, path = '') {
  let res;
  try {
    res = await fetch(`/v1/shared${path}`, { headers: { authorization: `Bearer ${token}` }, cache: 'no-store' });
  } catch {
    throw new Failure('The server cannot be reached.');
  }
  if (res.status === 404) throw new Failure(GONE);
  if (!res.ok) throw new Failure(`The server reports an error (${res.status}).`);
  return res;
}

/** Fetches and decrypts a file, piece by piece. */
async function* contentOf(file, token, loaded) {
  let size = 0;
  for (const [id, key] of file.chunks) {
    const res = await load(token, `/chunks/${id}`);
    let sealed;
    try {
      sealed = new Uint8Array(await res.arrayBuffer());
    } catch {
      throw new Failure('The connection was interrupted.');
    }
    const content = await openSharedChunk(id, key, sealed).catch(() => {
      throw new Failure(DAMAGED);
    });
    size += content.length;
    loaded(content.length);
    yield content;
  }
  if (size !== file.size) throw new Failure(DAMAGED);
}

function save(blob, name) {
  const url = URL.createObjectURL(blob);
  element('a', { href: url, download: name }).click();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

/** Runs `work` with all buttons turned off, and shows how far it is and what went wrong. */
async function attempt(total, work) {
  const buttons = [...document.querySelectorAll('button')].filter((button) => !button.disabled);
  const progress = $('#progress');
  let done = 0;
  const loaded = (bytes) => {
    done += bytes;
    progress.textContent = `Loading: ${total ? Math.floor((done / total) * 100) : 100} %`;
  };
  $('#share .error').textContent = '';
  for (const button of buttons) button.disabled = true;
  loaded(0);
  try {
    await work(loaded);
  } catch (problem) {
    if (!(problem instanceof Failure)) console.error(problem);
    $('#share .error').textContent = problem instanceof Failure ? problem.message : 'Something went wrong.';
  } finally {
    progress.textContent = '';
    for (const button of buttons) button.disabled = false;
  }
}

function show({ name, folder, expires, files }, token) {
  const total = files.reduce((sum, file) => sum + file.size, 0);
  const saveFile = (file) =>
    attempt(file.size, async (loaded) => {
      const parts = [];
      // Browsers can move blobs out of memory, which matters for large files.
      for await (const part of contentOf(file, token, loaded)) parts.push(new Blob([part]));
      // Never shown here: it could run scripts with the rights of this page.
      save(new Blob(parts, { type: 'application/octet-stream' }), file.path.split('/').at(-1));
    });
  const saveAll = () =>
    attempt(total, async (loaded) => {
      const zip = new ZipWriter();
      for (const file of files) await zip.add(`${name}/${file.path}`, file.modified, contentOf(file, token, loaded));
      save(zip.finish(), `${name}.zip`);
    });

  const facts = [formatSize(total)];
  if (folder) facts.unshift(files.length === 1 ? '1 file' : `${files.length} files`);
  if (expires !== null) {
    facts.push(`available until ${new Date(expires).toLocaleString('en-GB', { dateStyle: 'medium', timeStyle: 'short' })}`);
  }
  document.title = `${name} – AnTaSync`;
  $('#name').textContent = name;
  $('#facts').textContent = facts.join(', ');
  const button = $('#download');
  if (folder) {
    const fits = files.length <= MAX_ZIP_FILES && total <= MAX_ZIP_BYTES;
    button.disabled = !fits;
    button.textContent = fits ? 'Download all as ZIP' : 'Too large to download at once';
    $('#files').replaceChildren(
      ...files.map((file) => {
        const download = element('button', { type: 'button', textContent: 'Download' });
        download.setAttribute('aria-label', `Download ${file.path}`);
        download.addEventListener('click', () => saveFile(file));
        const text = element('div', {}, element('p', { className: 'entry', textContent: file.path }), element('p', { className: 'seen', textContent: formatSize(file.size) }));
        return element('li', {}, text, download);
      }),
    );
  }
  button.addEventListener('click', () => (folder ? saveAll() : saveFile(files[0])));
  $('#state').hidden = true;
  $('#share').hidden = false;
}

async function start() {
  try {
    const secret = parseSecret(location.hash);
    if (!secret) throw new Failure('This link is not complete. Please open it again, or copy all of it.');
    if (!crypto.subtle) throw new Failure('The browser can only decrypt files on a page with HTTPS.');
    const keys = await ShareKeys.derive(secret);
    const { content } = await (await load(keys.token)).json();
    const share = await keys.openContent(content).catch(() => {
      throw new Failure(DAMAGED);
    });
    if (share.expires !== null && share.expires <= Date.now()) throw new Failure(GONE);
    show(share, keys.token);
  } catch (problem) {
    if (!(problem instanceof Failure)) console.error(problem);
    $('#state').textContent = problem instanceof Failure ? problem.message : 'Something went wrong.';
  }
}

// Another link in the same tab only changes the part behind the #.
addEventListener('hashchange', () => location.reload());
void start();
