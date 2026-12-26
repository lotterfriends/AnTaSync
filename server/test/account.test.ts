import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { createApp } from '../src/app.ts';
import { loadSite } from '../src/site.ts';
import { Store } from '../src/store.ts';

const id = (): string => randomBytes(32).toString('base64url');
const hex = (): string => randomBytes(16).toString('hex');

let dir: string;
let store: Store;
let server: Server;
let base: string;
const mails: { to: string; text: string }[] = [];

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-account-'));
  store = await Store.open(dir);
  const sendMail = async (to: string, _subject: string, text: string): Promise<void> => void mails.push({ to, text });
  const site = loadSite(dir, { homepage: true, admin: false, account: true });
  server = createServer(createApp(store, 'setup-token-for-the-tests', { site, sendMail }).handler);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  await store.close();
  rmSync(dir, { recursive: true });
});

const call = (method: string, path: string, body?: object, cookie = ''): Promise<Response> =>
  fetch(`${base}/v1/account${path}`, { method, headers: { cookie }, ...(body && { body: JSON.stringify(body) }) });

async function newUser(): Promise<{ email: string; vaultId: string; deviceId: string; token: string }> {
  const [email, vaultId, deviceId] = [`${hex()}@example.org`, hex(), hex()];
  const { token } = (await store.createVault(vaultId, deviceId, 'eA'))!;
  await store.updateVault(vaultId, { email, name: 'Test' });
  return { email, vaultId, deviceId, token };
}

async function waitForMail(email: string): Promise<string> {
  for (let i = 0; i < 100; i++) {
    const mail = mails.find(({ to }) => to === email);
    if (mail) return /(\d{4}) (\d{4})/.exec(mail.text)!.slice(1).join('');
    await new Promise((done) => setTimeout(done, 10));
  }
  throw new Error('No mail');
}

async function signIn(email: string): Promise<string> {
  assert.equal((await call('POST', '/code', { email })).status, 204);
  const res = await call('POST', '/session', { email, code: await waitForMail(email) });
  assert.equal(res.status, 204);
  return res.headers.get('set-cookie')!.split(';')[0]!;
}

test('a user signs in with a code from an email', async () => {
  const user = await newUser();
  assert.equal((await call('POST', '/code', { email: ` ${user.email.toUpperCase()} ` })).status, 204);
  const code = await waitForMail(user.email);
  const wrong = code === '00000000' ? '11111111' : '00000000';
  assert.equal((await call('POST', '/session', { email: user.email, code: wrong })).status, 401);
  const res = await call('POST', '/session', { email: user.email, code });
  assert.match(res.headers.get('set-cookie')!, /^antasync-account=.*; Path=\/v1\/account; Max-Age=86400; HttpOnly; SameSite=Strict$/);
  const cookie = res.headers.get('set-cookie')!.split(';')[0]!;
  assert.equal((await call('POST', '/session', { email: user.email, code })).status, 401, 'works only once');
  assert.deepEqual(await (await call('GET', '/session', undefined, cookie)).json(), { email: user.email });
  assert.ok((await store.vaultsOf(user.email))[0]!.emailConfirmed);

  const { vaults } = (await (await call('GET', '/vaults', undefined, cookie)).json()) as { vaults: any[] };
  assert.deepEqual(vaults.map((v) => [v.vaultId, v.name, v.devices.length]), [[user.vaultId, 'Test', 1]]);
  // A second request within a minute sends nothing.
  await call('POST', '/code', { email: user.email });
  await new Promise((done) => setTimeout(done, 50));
  assert.equal(mails.filter(({ to }) => to === user.email).length, 1);
});

test('an unknown address gets the same answer, but no mail', async () => {
  const email = `${hex()}@example.org`;
  assert.equal((await call('POST', '/code', { email })).status, 204);
  assert.equal((await call('POST', '/session', { email, code: '12345678' })).status, 401);
  assert.equal((await call('POST', '/code', { email: 'x' })).status, 400);
  await new Promise((done) => setTimeout(done, 50));
  assert.ok(!mails.some(({ to }) => to === email));
});

test('without a valid session, nothing is shown', async () => {
  const user = await newUser();
  const cookie = await signIn(user.email);
  const [address, expires, signature] = cookie.split('=')[1]!.split('.');
  const other = Buffer.from('someone@example.org').toString('base64url');
  for (const forged of ['', `${other}.${expires}.${signature}`, `${address}.${Number(expires) + 1}.${signature}`, `${address}.1.${signature}`]) {
    assert.equal((await call('GET', '/vaults', undefined, `antasync-account=${forged}`)).status, 401, forged);
  }
  // The operator noted down another address: the old one has no access any more.
  await store.updateVault(user.vaultId, { email: 'new@example.org' });
  assert.deepEqual(await (await call('GET', '/vaults', undefined, cookie)).json(), { vaults: [] });
  assert.equal((await call('DELETE', `/vaults/${user.vaultId}`, undefined, cookie)).status, 404);
});

test('a user gets at the own vault, and at no other', async () => {
  const [a, b] = [await newUser(), await newUser()];
  const cookie = await signIn(a.email);
  const chunk = id();
  const content = randomBytes(100);
  for (const { vaultId } of [a, b]) {
    await store.putChunk(vaultId, chunk, content);
    await store.commit(vaultId, id(), 0, 'eA', [chunk]);
  }
  const status = async (method: string, path: string) => (await call(method, path, undefined, cookie)).status;
  const page = (await (await call('GET', `/vaults/${a.vaultId}/changes?since=0`, undefined, cookie)).json()) as { changes: object[] };
  assert.equal(page.changes.length, 1);
  const loaded = await call('GET', `/vaults/${a.vaultId}/chunks/${chunk}`, undefined, cookie);
  assert.deepEqual(Buffer.from(await loaded.arrayBuffer()), content);
  assert.equal(await status('GET', `/vaults/${a.vaultId}/chunks/${id()}`), 404);
  assert.equal(await status('GET', `/vaults/${a.vaultId}/chunks/x`), 400);

  for (const path of [`/changes`, `/chunks/${chunk}`]) assert.equal(await status('GET', `/vaults/${b.vaultId}${path}`), 404);
  assert.equal(await status('DELETE', `/vaults/${b.vaultId}/devices/${b.deviceId}`), 404);
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}/devices/${b.deviceId}`), 404);
  assert.equal(await status('DELETE', `/vaults/${b.vaultId}`), 404);
  assert.ok(await store.authenticate(b.token));

  await store.updateVault(a.vaultId, { approved: false });
  assert.equal(await status('GET', `/vaults/${a.vaultId}/changes`), 403);
  assert.equal(await status('GET', `/vaults/${a.vaultId}/chunks/${chunk}`), 403);
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}/devices/${a.deviceId}`), 204);
  assert.equal(await store.authenticate(a.token), undefined);
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}`), 204);
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}`), 404);
});

test('the page is linked from the homepage, and may show decrypted pictures', async () => {
  assert.match(await (await fetch(base)).text(), /<a href="\/account\/">/);
  const page = await fetch(`${base}/account`);
  assert.match(page.headers.get('content-security-policy')!, /img-src 'self' blob:;/);
  for (const [, path] of (await page.text()).matchAll(/(?:href|src)="(\/[^"]*)"/g)) {
    assert.equal((await fetch(base + path)).status, 200, path);
  }
  assert.equal((await fetch(`${base}/account/vault.js`)).status, 200);
});

test('the browser decrypts what docs/PROTOCOL.md describes', async () => {
  const v = JSON.parse(readFileSync(new URL('../../docs/test-vectors.json', import.meta.url), 'utf8'));
  const file: string = '../site/account/vault.js';
  const { decodeRecoveryKey, VaultKeys, toBase64url, fromBase64url } = await import(file);
  const master = await decodeRecoveryKey(` ${v.recoveryKey.toLowerCase()} `);
  assert.equal(toBase64url(master), v.masterKey);
  assert.equal(await decodeRecoveryKey(v.recoveryKey.replace('AAAQE', 'AAAQF')), undefined);
  assert.equal(await decodeRecoveryKey('AAAQE'), undefined);
  const keys = await VaultKeys.derive(master);
  assert.equal(keys.vaultId, v.vaultId);
  const version = { fileId: v.fileId, rev: v.meta.rev, meta: v.meta.sealed };
  assert.deepEqual(await keys.openVersion(version), { ...JSON.parse(v.meta.json), deleted: false });
  await assert.rejects(keys.openVersion({ ...version, rev: 8 }));
  await assert.rejects(keys.openVersion({ ...version, fileId: id() }));
  assert.equal(toBase64url(await keys.openChunk(v.chunk.id, fromBase64url(v.chunk.sealed))), v.chunk.plaintext);
  await assert.rejects(keys.openChunk(id(), fromBase64url(v.chunk.sealed)));
  assert.equal(await keys.openDeviceName(v.deviceName.deviceId, v.deviceName.sealed), v.deviceName.name);
  assert.equal(await keys.openDeviceName(hex(), v.deviceName.sealed), undefined);
});
