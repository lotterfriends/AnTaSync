import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer, get, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { createApp } from '../src/app.ts';
import { LegalPages } from '../src/legal.ts';
import { loadSite, type Site } from '../src/site.ts';
import type { Store } from '../src/store.ts';

// None of these requests gets as far as the store.
const noStore = {} as Store;
const servers: Server[] = [];
const legalDir = mkdtempSync(join(tmpdir(), 'antasync-legal-'));
let withSite: string;
let withoutSite: string;

async function start(site?: Site): Promise<string> {
  const server = createServer(createApp(noStore, 'setup-token-for-the-tests', { site }).handler);
  servers.push(server);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

before(async () => {
  withSite = await start(loadSite(new LegalPages(legalDir)));
  withoutSite = await start();
});

after(() => {
  for (const server of servers) {
    server.closeAllConnections();
    server.close();
  }
  rmSync(legalDir, { recursive: true });
});

test('the homepage is delivered at /, next to the protocol', async () => {
  const page = await fetch(withSite);
  assert.equal(page.status, 200);
  assert.equal(page.headers.get('content-type'), 'text/html; charset=utf-8');
  assert.match(page.headers.get('content-security-policy') ?? '', /default-src 'none'/);
  assert.match(await page.text(), /<h1>/);
  assert.equal((await fetch(`${withSite}/v1/health`)).status, 200);
});

test('every file the homepage refers to exists', async () => {
  const sources = await Promise.all(['/', '/style.css'].map(async (path) => (await fetch(withSite + path)).text()));
  const paths = sources.flatMap((text) => [
    ...text.matchAll(/(?:(?:href|src)="|url\(|content="https:\/\/antasync\.de)(\/[^")]*)/g),
  ].map((match) => match[1]!));
  assert.ok(paths.length > 8);
  for (const path of new Set(paths)) {
    const res = await fetch(withSite + path);
    await res.arrayBuffer();
    assert.equal(res.status, 200, path);
    assert.notEqual(res.headers.get('content-type'), 'application/octet-stream', path);
  }
});

test('an unchanged file is not sent again', async () => {
  const first = await fetch(`${withSite}/style.css`);
  await first.arrayBuffer();
  const again = await fetch(`${withSite}/style.css`, { headers: { 'if-none-match': first.headers.get('etag')! } });
  assert.equal(again.status, 304);
});

test('HEAD has no body, and other methods and paths are not found', async () => {
  const head = await fetch(withSite, { method: 'HEAD' });
  assert.equal(head.status, 200);
  assert.equal(await head.text(), '');
  assert.equal((await fetch(withSite, { method: 'POST' })).status, 404);
  assert.equal((await fetch(`${withSite}/src/main.ts`)).status, 404);
  assert.equal((await fetch(`${withSite}/..%2fpackage.json`)).status, 404);
  // Only with a password for it.
  assert.equal((await fetch(`${withSite}/admin/`)).status, 404);
  assert.equal((await fetch(`${withSite}/v1/admin/vaults`)).status, 401);
});

test('the homepage can be switched off', async () => {
  assert.equal((await fetch(withoutSite)).status, 404);
  assert.equal((await fetch(`${withoutSite}/style.css`)).status, 404);
  assert.equal((await fetch(`${withoutSite}/v1/health`)).status, 200);
});

test('the page for invitations to shared folders is there for users as well', async () => {
  const base = await start(loadSite(new LegalPages(legalDir), { homepage: false, admin: false, account: true }));
  const page = await fetch(`${base}/folder/`);
  assert.equal(page.status, 200);
  for (const [, path] of (await page.text()).matchAll(/(?:href|src)="(\/[^"]*)"/g)) {
    assert.equal((await fetch(base + path)).status, 200, path);
  }
  assert.equal((await fetch(`${withoutSite}/folder/`)).status, 404);
});

test('the documentation needs nothing from the homepage', async () => {
  const base = await start(loadSite(new LegalPages(legalDir), { homepage: false, admin: false, account: true }));
  assert.match(await (await fetch(`${base}/docs`)).text(), /<h1>/);
  const sources = await Promise.all(['', 'style.css', 'script.js'].map(async (name) => (await fetch(`${base}/docs/${name}`)).text()));
  const paths = sources.flatMap((text) => [...text.matchAll(/(?:(?:href|src)="|url\(|fetch\(')(\/[^")'#]*)/g)].map((match) => match[1]!));
  assert.ok(paths.includes('/docs/openapi.json') && paths.includes('/docs/example.py'));
  for (const path of new Set(paths)) assert.equal((await fetch(base + path)).status, 200, path);
  assert.equal((await fetch(`${base}/docs/openapi.json`)).headers.get('content-type'), 'application/json');
  const off = await start(loadSite(new LegalPages(legalDir), { homepage: false, admin: true, account: false }));
  assert.equal((await fetch(`${off}/docs/`)).status, 404);
});

test('the legal pages of the operator are linked if they exist', async () => {
  assert.doesNotMatch(await (await fetch(withSite)).text(), /imprint|privacy\.html/);
  assert.equal((await fetch(`${withSite}/imprint.html`)).status, 404);

  writeFileSync(join(legalDir, 'imprint.html'), 'Operator');
  const base = await start(loadSite(new LegalPages(legalDir)));
  const home = await (await fetch(base)).text();
  assert.match(home, /<a href="\/imprint\.html">/);
  assert.doesNotMatch(home, /privacy\.html/);
  const page = await fetch(`${base}/imprint.html`);
  assert.equal(await page.text(), 'Operator');
  assert.match(page.headers.get('content-security-policy')!, /script-src 'none'/);

  // Without a restart. Another process may have made the change.
  writeFileSync(join(legalDir, 'privacy.html'), 'Data');
  rmSync(join(legalDir, 'imprint.html'));
  assert.match(await (await fetch(base)).text(), /<a href="\/privacy\.html">/);
  assert.doesNotMatch(await (await fetch(`${base}/share/`)).text(), /imprint/);
  assert.equal((await fetch(`${base}/imprint.html`)).status, 404);
});

test('a legal page that cannot be read does not affect the others', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'antasync-legal-'));
  t.after(() => rmSync(dir, { recursive: true }));
  const report = t.mock.method(console, 'error', () => {});
  writeFileSync(join(dir, 'imprint.html'), 'Operator');
  mkdirSync(join(dir, 'privacy.html'));
  const base = await start(loadSite(new LegalPages(dir), { homepage: true, admin: false, account: true }));
  for (let i = 0; i < 3; i++) {
    const home = await (await fetch(base)).text();
    assert.match(home, /imprint\.html/);
    assert.match(home, /Sign in/);
    assert.doesNotMatch(home, /privacy\.html/);
  }
  assert.equal(report.mock.callCount(), 1);
  rmSync(join(dir, 'privacy.html'), { recursive: true });
  writeFileSync(join(dir, 'privacy.html'), 'Data');
  assert.match(await (await fetch(base)).text(), /privacy\.html/);
});

test('unusual request targets are no server errors', async () => {
  // Without fetch, which would tidy them up.
  const status = (path: string) =>
    new Promise<number | undefined>((resolve, reject) => {
      const { port } = new URL(withSite);
      get({ host: '127.0.0.1', port, path }, (res) => {
        res.resume();
        resolve(res.statusCode);
      }).on('error', reject);
    });
  assert.equal(await status('//'), 404);
  assert.equal(await status('//v1/health'), 404);
  assert.equal(await status('//['), 404);
  assert.equal(await status('http://['), 400);
  assert.equal(await status('*'), 400);
  assert.equal(await status('http://antasync.de/v1/health'), 200);
});

test('the page for downloads is there even without the homepage', async () => {
  const base = await start(loadSite(new LegalPages(legalDir), { homepage: false, admin: false, account: false }));
  const page = await fetch(`${base}/share/`);
  assert.equal(page.status, 200);
  assert.equal(page.headers.get('referrer-policy'), 'no-referrer');
  const paths = [...(await page.text()).matchAll(/(?:href|src)="(\/[^"]*)"/g)].map((match) => match[1]!);
  for (const path of [...paths, '/share/share.js', '/share/zip.js', '/account/vault.js']) {
    assert.equal((await fetch(base + path)).status, 200, path);
  }
  for (const path of ['/', '/style.css', '/account/', '/admin/', '/join/']) {
    assert.equal((await fetch(base + path)).status, 404, path);
  }
});
