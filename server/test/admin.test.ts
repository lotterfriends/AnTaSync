import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { createApp } from '../src/app.ts';
import { loadSite } from '../src/site.ts';
import { Store } from '../src/store.ts';

const SETUP = 'setup-token-for-the-tests';
const PASSWORD = 'password-for-the-tests';
const hex = (): string => randomBytes(16).toString('hex');

let dir: string;
let store: Store;
let server: Server;
let base: string;
let cookie: string;

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-admin-'));
  // Always SQLite: the other tests may be using the database server. They cover the queries there.
  store = await Store.open(dir, undefined, 1000);
  server = createServer(createApp(store, SETUP, loadSite(dir, { homepage: false, admin: true }), PASSWORD).handler);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  const res = await signIn(PASSWORD);
  assert.equal(res.status, 204);
  cookie = res.headers.get('set-cookie')!.split(';')[0]!;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  await store.close();
  rmSync(dir, { recursive: true });
});

const signIn = (password: string, headers = {}): Promise<Response> =>
  fetch(`${base}/v1/admin/session`, { method: 'POST', headers: { authorization: `Bearer ${password}`, ...headers } });

const admin = (method: string, path: string, body?: object, headers = {}): Promise<Response> =>
  fetch(`${base}/v1/admin${path}`, { method, headers: { cookie, ...headers }, ...(body && { body: JSON.stringify(body) }) });

const device = (method: string, path: string, token: string, body?: object): Promise<Response> =>
  fetch(`${base}/v1${path}`, { method, headers: { authorization: `Bearer ${token}` }, ...(body && { body: JSON.stringify(body) }) });

async function newVault(): Promise<{ vaultId: string; token: string }> {
  const vaultId = hex();
  const res = await device('POST', '/vaults', SETUP, { vaultId, deviceId: hex(), encName: 'eA' });
  assert.equal(res.status, 201);
  return { vaultId, token: ((await res.json()) as { token: string }).token };
}

async function find(vaultId: string): Promise<any> {
  const { vaults } = (await (await admin('GET', '/vaults')).json()) as { vaults: { vaultId: string }[] };
  return vaults.find((v) => v.vaultId === vaultId);
}

test('only the password opens the administration', async () => {
  assert.equal((await signIn('wrong')).status, 401);
  assert.equal((await signIn(SETUP)).status, 401);
  const { vaultId, token } = await newVault();
  const [expires, signature] = cookie.split('=')[1]!.split('.');
  const later = `antasync-admin=${Number(expires) + 1}.${signature}`;
  const past = `antasync-admin=1.${signature}`;
  for (const wrong of ['', 'antasync-admin=', later, past]) {
    assert.equal((await admin('GET', '/vaults', undefined, { cookie: wrong })).status, 401, wrong);
    assert.equal((await admin('DELETE', `/vaults/${vaultId}`, undefined, { cookie: wrong })).status, 401, wrong);
  }
  assert.equal((await device('GET', '/admin/vaults', token)).status, 401);
  assert.ok(await find(vaultId));
});

test('the session is kept from scripts and other sites', async () => {
  const plain = (await signIn(PASSWORD)).headers.get('set-cookie')!;
  assert.match(plain, /; HttpOnly; SameSite=Strict$/);
  const secure = (await signIn(PASSWORD, { origin: 'https://example.org' })).headers.get('set-cookie')!;
  assert.match(secure, /; Secure$/);
  assert.equal((await admin('GET', '/vaults', undefined, { 'sec-fetch-site': 'same-site' })).status, 403);
  assert.equal((await admin('GET', '/vaults', undefined, { 'sec-fetch-site': 'same-origin' })).status, 200);
  assert.match((await admin('DELETE', '/session')).headers.get('set-cookie')!, /^antasync-admin=;.*Max-Age=0/);
});

test('a new vault waits for approval, and can be locked again', async () => {
  const { vaultId, token } = await newVault();
  const refused = await device('GET', '/changes', token);
  assert.equal(refused.status, 403);
  assert.deepEqual(await refused.json(), { error: 'not-approved', vaultId });
  assert.equal((await find(vaultId)).approved, false);

  assert.equal((await admin('PATCH', `/vaults/${vaultId}`, { approved: true })).status, 204);
  assert.equal((await device('GET', '/changes', token)).status, 200);

  // A device that waits for changes learns about it at once.
  const waiting = device('GET', '/changes?wait=30', token);
  await new Promise((done) => setTimeout(done, 100));
  assert.equal((await admin('PATCH', `/vaults/${vaultId}`, { approved: false })).status, 204);
  assert.equal((await waiting).status, 403);

  assert.equal((await device('DELETE', '/vault', token, { vaultId })).status, 204, 'leaving is always possible');
  assert.equal(await find(vaultId), undefined);
});

test('name, address and storage can be changed one by one', async () => {
  const { vaultId } = await newVault();
  const { lastSeen, createdAt, ...rest } = await find(vaultId);
  assert.ok(lastSeen >= createdAt);
  assert.deepEqual(rest, { vaultId, approved: false, name: '', address: '', devices: 1, used: 0, quota: null });

  const address = 'Musterstraße 1\n12345 Köln 🏠';
  await admin('PATCH', `/vaults/${vaultId}`, { name: ' Jörg Müller ', address: address.replace('\n', '\r\n') });
  await admin('PATCH', `/vaults/${vaultId}`, { quota: 5000 });
  const changed = await find(vaultId);
  assert.deepEqual([changed.name, changed.address, changed.quota, changed.approved], ['Jörg Müller', address, 5000, false]);
  assert.equal((await store.usage(vaultId)).limit, 5000);

  await admin('PATCH', `/vaults/${vaultId}`, { quota: null, address: '' });
  assert.equal((await store.usage(vaultId)).limit, 1000);
  assert.deepEqual([(await find(vaultId)).name, (await find(vaultId)).address], ['Jörg Müller', '']);
});

test('invalid changes are refused as a whole', async () => {
  const { vaultId } = await newVault();
  const wrong = [{ quota: -1 }, { quota: 1.5 }, { quota: '5' }, { approved: 1 }, { name: 'a\nb' }, { name: 'a\u0000' }, { address: 'a'.repeat(1001) }];
  for (const change of wrong) {
    assert.equal((await admin('PATCH', `/vaults/${vaultId}`, { name: 'x', ...change })).status, 400, JSON.stringify(change));
  }
  assert.equal((await find(vaultId)).name, '');
  assert.equal((await admin('PATCH', `/vaults/${hex()}`, { name: 'x' })).status, 404);
  assert.equal((await admin('PATCH', '/vaults/x', { name: 'x' })).status, 400);
});

test('deleting a user erases the vault', async () => {
  const { vaultId, token } = await newVault();
  assert.equal((await admin('DELETE', `/vaults/${vaultId}`)).status, 204);
  assert.equal((await admin('DELETE', `/vaults/${vaultId}`)).status, 404);
  assert.equal((await device('GET', '/changes', token)).status, 401);
});

test('the pages are there without the homepage', async () => {
  const page = await fetch(`${base}/admin`);
  assert.equal(page.status, 200);
  const sources = [await page.text(), await (await fetch(`${base}/admin/style.css`)).text()].join();
  const paths = [...sources.matchAll(/(?:(?:href|src)="|url\()(\/[^")]*)/g)].map((match) => match[1]!);
  assert.ok(paths.length > 5);
  for (const path of paths) assert.equal((await fetch(base + path)).status, 200, path);
  assert.equal((await fetch(base)).status, 404);
});
