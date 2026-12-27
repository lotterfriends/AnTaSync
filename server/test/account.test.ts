import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer, type IncomingMessage, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { clientOf } from '../src/account.ts';
import { createApp } from '../src/app.ts';
import { normalizeEmail } from '../src/email.ts';
import { Mail, parseMailUrl } from '../src/mail.ts';
import { loadSite } from '../src/site.ts';
import { Store } from '../src/store.ts';
import { startMailSink, type MailSink } from './smtp.ts';

const id = (): string => randomBytes(32).toString('base64url');
const hex = (): string => randomBytes(16).toString('hex');

let dir: string;
let store: Store;
let server: Server;
let base: string;
let sink: MailSink;

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-account-'));
  store = await Store.open(dir);
  sink = await startMailSink();
  const mail = new Mail(store, parseMailUrl(`smtp://127.0.0.1:${sink.port}`, 'mail@example.org'));
  const site = loadSite(dir, { homepage: true, admin: false, account: true });
  server = createServer(createApp(store, 'setup-token-for-the-tests', { site, mail }).handler);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  sink.stop();
  await store.close();
  rmSync(dir, { recursive: true });
});

/** Every request comes from another client, unless it says so. */
const call = (method: string, path: string, body?: object, cookie = '', client = hex()): Promise<Response> =>
  fetch(`${base}/v1/account${path}`, { method, headers: { cookie, 'x-forwarded-for': client }, ...(body && { body: JSON.stringify(body) }) });

async function newUser(): Promise<{ email: string; vaultId: string; deviceId: string; token: string }> {
  const [email, vaultId, deviceId] = [`${hex()}@example.org`, hex(), hex()];
  const { token } = (await store.createVault(vaultId, deviceId, 'eA'))!;
  await store.updateVault(vaultId, { email, name: 'Test' });
  return { email, vaultId, deviceId, token };
}

async function waitForMail(email: string): Promise<string> {
  for (let i = 0; i < 100; i++) {
    const mail = sink.messages.find(({ to }) => to === email);
    if (mail) return /(\d{4}) (\d{4})/.exec(mail.text)!.slice(1).join('');
    await new Promise((done) => setTimeout(done, 10));
  }
  throw new Error('No mail');
}

async function ask(email: string, client?: string): Promise<string> {
  const res = await call('POST', '/code', { email }, '', client);
  assert.equal(res.status, 200);
  return ((await res.json()) as { request: string }).request;
}

async function signIn(email: string): Promise<string> {
  const request = await ask(email);
  const res = await call('POST', '/session', { email, request, code: await waitForMail(email) });
  assert.equal(res.status, 204);
  return res.headers.get('set-cookie')!.split(';')[0]!;
}

test('a user signs in with a code from an email', async () => {
  const user = await newUser();
  const request = await ask(` ${user.email.toUpperCase()} `);
  const code = await waitForMail(user.email);
  const wrong = code === '00000000' ? '11111111' : '00000000';
  assert.equal((await call('POST', '/session', { email: user.email, request, code: wrong })).status, 401);
  const res = await call('POST', '/session', { email: user.email, request, code });
  assert.match(res.headers.get('set-cookie')!, /^antasync-account=.*; Path=\/v1\/account; Max-Age=86400; HttpOnly; SameSite=Strict$/);
  const cookie = res.headers.get('set-cookie')!.split(';')[0]!;
  assert.equal((await call('POST', '/session', { email: user.email, request, code })).status, 401, 'works only once');
  assert.deepEqual(await (await call('GET', '/session', undefined, cookie)).json(), { email: user.email });
  assert.ok((await store.vaultsOf(user.email))[0]!.emailConfirmed);

  const { vaults } = (await (await call('GET', '/vaults', undefined, cookie)).json()) as { vaults: any[] };
  assert.deepEqual(vaults.map((v) => [v.vaultId, v.name, v.devices.length]), [[user.vaultId, 'Test', 1]]);
});

test('an unknown address gets the same answer, but no mail', async () => {
  const email = `${hex()}@example.org`;
  const request = await ask(email);
  assert.equal((await call('POST', '/session', { email, request, code: '12345678' })).status, 401);
  assert.equal((await call('POST', '/session', { email, code: '12345678' })).status, 400);
  assert.equal((await call('POST', '/code', { email: 'x' })).status, 400);
  await new Promise((done) => setTimeout(done, 50));
  assert.ok(!sink.messages.some(({ to }) => to === email));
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

  const file = id();
  const other = id();
  const put = (vaultId: string, path: string, body: object) => call('PUT', `/vaults/${vaultId}${path}`, body, cookie);
  const version = (baseRev: number) => ({ baseRev, meta: 'eA', chunks: [other] });
  assert.equal((await put(b.vaultId, `/chunks/${other}`, { sealed: 'by the browser, long enough' })).status, 404);
  assert.equal((await put(b.vaultId, `/files/${file}`, version(0))).status, 404);
  assert.equal((await put(a.vaultId, `/files/${file}`, version(0))).status, 422);
  assert.equal((await put(a.vaultId, '/chunks/x', { sealed: 'by the browser, long enough' })).status, 400);
  assert.equal((await put(a.vaultId, `/chunks/${other}`, { sealed: 'by the browser, long enough' })).status, 204);
  assert.equal((await put(a.vaultId, '/files/x', version(0))).status, 400);
  const waiting = fetch(`${base}/v1/changes?since=1&wait=20`, { headers: { authorization: `Bearer ${a.token}` } });
  assert.equal((await (await put(a.vaultId, `/files/${file}`, version(0))).json() as { rev: number }).rev, 1);
  assert.equal(((await (await waiting).json()) as { changes: object[] }).changes.length, 1, 'the devices learn about it');
  assert.equal((await put(a.vaultId, `/files/${file}`, version(0))).status, 409);

  await store.updateVault(a.vaultId, { approved: false });
  assert.equal((await put(a.vaultId, `/files/${file}`, version(1))).status, 403);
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
  const opened = await keys.openVersion(version);
  assert.deepEqual(opened, { ...JSON.parse(v.meta.json), fileId: v.fileId, rev: v.meta.rev, deleted: false, extra: {} });
  await assert.rejects(keys.openVersion({ ...version, rev: 8 }));
  await assert.rejects(keys.openVersion({ ...version, fileId: id() }));
  assert.equal(toBase64url(await keys.openChunk(v.chunk.id, fromBase64url(v.chunk.sealed))), v.chunk.plaintext);
  await assert.rejects(keys.openChunk(id(), fromBase64url(v.chunk.sealed)));

  // What the browser writes itself. The apps read it the same way.
  assert.equal(await keys.fileId(v.path), v.fileId);
  const chunk = await keys.sealChunk(fromBase64url(v.chunk.plaintext));
  assert.equal(chunk.id, v.chunk.id);
  assert.equal(toBase64url(await keys.openChunk(chunk.id, chunk.sealed)), v.chunk.plaintext);
  const next = { ...opened, rev: 8, size: 0, chunks: [], extra: { later: [1] } };
  const meta = await keys.sealVersion(v.fileId, 8, next);
  assert.deepEqual(await keys.openVersion({ fileId: v.fileId, rev: 8, meta }), next);
  await assert.rejects(keys.openVersion({ fileId: v.fileId, rev: 9, meta }));

  const shared = await keys.openFolder({ folderId: v.folder.id, sealed: v.folder.place.sealed });
  assert.deepEqual([shared.path, shared.keys.vaultId], ['Reisen/Rom', v.folder.id]);
  await assert.rejects(keys.openFolder({ folderId: hex(), sealed: v.folder.place.sealed }));

  assert.equal(await keys.openDeviceName(v.deviceName.deviceId, v.deviceName.sealed), v.deviceName.name);
  assert.equal(await keys.openDeviceName(hex(), v.deviceName.sealed), undefined);
});

test('nobody else can use up the codes of a user', async () => {
  const { email } = await newUser();
  const attacker = hex();
  for (let i = 0; i < 5; i++) {
    const request = await ask(email, attacker);
    for (let n = 0; n < 5; n++) await call('POST', '/session', { email, request, code: '00000000' });
  }
  assert.equal((await call('POST', '/code', { email }, '', attacker)).status, 429);
  while (sink.messages.filter(({ to }) => to === email).length < 5) await new Promise((done) => setTimeout(done, 10));
  sink.messages.length = 0;
  await signIn(email);
});

test('a code that could not be sent does not count', async () => {
  const { email } = await newUser();
  sink.refusal = 'Refused, as this test wants it';
  for (let i = 0; i < 16; i++) await ask(email);
  await new Promise((done) => setTimeout(done, 100));
  sink.refusal = undefined;
  await signIn(email);
});

test('all spellings of an address are the same', async () => {
  assert.equal(normalizeEmail('Info@Müller.de'), 'info@xn--mller-kva.de');
  assert.equal(normalizeEmail('info@xn--mller-kva.de'), 'info@xn--mller-kva.de');
  assert.equal(normalizeEmail('a@localhost'), 'a@localhost');
});

test('the client is only taken from a proxy nearby', () => {
  const from = (remoteAddress: string | undefined, forwarded?: string) =>
    clientOf({ socket: { remoteAddress }, headers: { 'x-forwarded-for': forwarded } } as unknown as IncomingMessage);
  assert.equal(from('203.0.113.5', '198.51.100.1'), '203.0.113.5');
  assert.equal(from('::ffff:127.0.0.1', '198.51.100.1, 203.0.113.5'), '203.0.113.5');
  assert.equal(from('172.18.0.2', '203.0.113.5'), '203.0.113.5');
  assert.equal(from('172.32.0.2', '203.0.113.5'), '172.32.0.2');
  assert.equal(from(undefined, '203.0.113.5'), '203.0.113.5');
  assert.equal(from('127.0.0.1'), '127.0.0.1');
  assert.equal(from('2001:db8:1:2:3:4:5:6'), '2001:db8:1:2');
  assert.equal(from('2001:db8::1'), '2001:db8:0:0');
});

test('a user makes and withdraws links of the own vault only', async () => {
  const [a, b] = [await newUser(), await newUser()];
  const cookie = await signIn(a.email);
  const chunk = id();
  await store.putChunk(a.vaultId, chunk, randomBytes(100));
  await store.putChunk(b.vaultId, chunk, randomBytes(100));
  const body = { shareId: id(), info: 'aW5mbw', content: 'eA', chunks: [chunk], expiresAt: null };
  const status = async (method: string, path: string, json?: object, as = cookie) => (await call(method, path, json, as)).status;
  assert.equal(await status('POST', `/vaults/${b.vaultId}/shares`, body), 404);
  assert.equal(await status('POST', `/vaults/${a.vaultId}/shares`, body, ''), 401);
  assert.equal(await status('POST', `/vaults/${a.vaultId}/shares`, body), 201);
  assert.equal(await status('POST', `/vaults/${a.vaultId}/shares`, body), 409);
  const { vaults } = (await (await call('GET', '/vaults', undefined, cookie)).json()) as { vaults: any[] };
  assert.deepEqual(vaults[0].shares.map((share: any) => [share.shareId, share.info, share.expiresAt]), [[body.shareId, body.info, null]]);

  const other = { ...body, shareId: id() };
  assert.equal((await store.addShare(b.vaultId, other)).status, 'ok');
  assert.equal(await status('DELETE', `/vaults/${b.vaultId}/shares/${other.shareId}`), 404);
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}/shares/${other.shareId}`), 404);
  assert.equal((await store.listShares(b.vaultId)).length, 1);
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}/shares/${body.shareId}`), 204);
  assert.deepEqual(await store.listShares(a.vaultId), []);
});
