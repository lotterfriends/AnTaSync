import assert from 'node:assert/strict';
import { createHash, createSign, generateKeyPairSync, randomBytes } from 'node:crypto';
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
import { otpCode, otpStep } from '../src/otp.ts';
import { LegalPages } from '../src/legal.ts';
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
  const site = loadSite(new LegalPages(dir), { homepage: true, admin: false, account: true });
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
const call = (method: string, path: string, body?: object, cookie = '', headers: object = {}): Promise<Response> =>
  fetch(`${base}/v1/account${path}`, { method, headers: { cookie, 'x-forwarded-for': hex(), ...headers }, ...(body && { body: JSON.stringify(body) }) });

const errorOf = async (res: Response): Promise<string> => ((await res.json()) as { error: string }).error;
const cookieOf = (res: Response): string => res.headers.get('set-cookie')!.split(';')[0]!;

interface User {
  email: string;
  vaultId: string;
  /** Derived from the recovery key by the browser. */
  loginKey: string;
  deviceId: string;
  token: string;
}

async function newUser(): Promise<User> {
  const [email, vaultId, deviceId] = [`${hex()}@example.org`, hex(), hex()];
  const { token } = (await store.createVault(vaultId, deviceId, 'eA'))!;
  await store.updateVault(vaultId, { email, name: 'Test' });
  return { email, vaultId, loginKey: id(), deviceId, token };
}

async function waitForMail(email: string): Promise<string> {
  for (let i = 0; i < 100; i++) {
    const mail = sink.messages.find(({ to }) => to === email);
    if (mail) return /(\d{4}) (\d{4})/.exec(mail.text)!.slice(1).join('');
    await new Promise((done) => setTimeout(done, 10));
  }
  throw new Error('No mail');
}

const showKey = ({ email, vaultId, loginKey }: User): Promise<Response> => call('POST', '/login', { email, vaultId, loginKey });

interface Ways {
  ticket: string;
  email: boolean;
  otp: boolean;
  passkeys: string[];
}

async function ticketFor(user: User): Promise<Ways> {
  const res = await showKey(user);
  assert.equal(res.status, 200);
  return (await res.json()) as Ways;
}

async function askForCode(user: User): Promise<{ ticket: string; request: string; code: string }> {
  const { ticket } = await ticketFor(user);
  sink.messages.length = 0;
  const res = await call('POST', '/code', { ticket });
  assert.equal(res.status, 200);
  const { request } = (await res.json()) as { request: string };
  return { ticket, request, code: await waitForMail(user.email.trim().toLowerCase()) };
}

async function signIn(user: User): Promise<string> {
  const res = await call('POST', '/session', await askForCode(user));
  assert.equal(res.status, 204);
  return cookieOf(res);
}

const wrongFor = (code: string): string => (code === '00000000' ? '11111111' : '00000000');

test('a user signs in with the login key and a code from an email', async () => {
  const user = await newUser();
  const proof = await askForCode({ ...user, email: ` ${user.email.toUpperCase()} ` });
  assert.equal(await errorOf(await call('POST', '/session', { ...proof, code: wrongFor(proof.code) })), 'wrong-code');
  const res = await call('POST', '/session', proof);
  assert.match(res.headers.get('set-cookie')!, /^antasync-account=.*; Path=\/v1\/account; HttpOnly; SameSite=Strict$/);
  const cookie = cookieOf(res);
  const session = (await (await call('POST', '/visit', undefined, cookie)).json()) as any;
  assert.deepEqual([session.email, session.unlockKey, session.isNamed], [user.email, null, false]);
  assert.ok((await store.vaultsOf(user.email))[0]!.emailConfirmed);

  const vault = (await (await call('GET', `/vaults/${user.vaultId}`, undefined, cookie)).json()) as any;
  assert.deepEqual([vault.vaultId, vault.name, vault.devices.length], [user.vaultId, 'Test', 2]);
  assert.deepEqual(vault.security, { otp: false, passkeys: [] });

  const again = await askForCode(user);
  assert.equal((await call('POST', '/session', again)).status, 204);
  assert.equal(await errorOf(await call('POST', '/session', again)), 'wrong-code', 'works only once');
});

test('without the right login key there is no second step', async () => {
  const user = await newUser();
  await signIn(user);
  const other = await newUser();
  sink.messages.length = 0;
  for (const wrong of [{ loginKey: id() }, { email: other.email }, { vaultId: other.vaultId }, { vaultId: hex() }]) {
    assert.equal(await errorOf(await showKey({ ...user, ...wrong })), 'wrong-login');
  }
  assert.equal((await showKey({ ...user, email: 'x' })).status, 400);
  assert.equal((await showKey({ ...user, loginKey: 'x' })).status, 400);

  const { ticket } = await ticketFor(user);
  const [vaultId, keyHash, expires, signature] = ticket.split('.');
  const forged = [
    'x',
    `${other.vaultId}.${keyHash}.${expires}.${signature}`,
    `${vaultId}.${'0'.repeat(64)}.${expires}.${signature}`,
    `${vaultId}.${keyHash}.${Number(expires) + 1}.${signature}`,
  ];
  for (const wrong of forged) {
    assert.equal(await errorOf(await call('POST', '/code', { ticket: wrong })), 'login-expired');
    assert.equal(await errorOf(await call('POST', '/session', { ticket: wrong, code: '12345678' })), 'login-expired');
  }
  assert.equal((await call('POST', '/code', { email: user.email })).status, 400);
  assert.equal((await call('GET', `/vaults/${user.vaultId}`, undefined, `antasync-account=${ticket}`)).status, 401);
  assert.equal(sink.messages.length, 0);
});

test('the first sign-in decides about the login key', async () => {
  const user = await newUser();
  const stranger = { ...user, loginKey: id() };
  // Before that, the server cannot know the key. It still takes the code from the email.
  const { ticket } = await ticketFor(stranger);
  assert.equal((await call('POST', '/session', { ticket, otp: '000000' })).status, 401);
  await signIn(user);
  assert.equal(await errorOf(await showKey(stranger)), 'wrong-login');
  // Also not with a ticket from before.
  sink.messages.length = 0;
  const { request } = (await (await call('POST', '/code', { ticket })).json()) as { request: string };
  const code = await waitForMail(user.email);
  assert.equal(await errorOf(await call('POST', '/session', { ticket, request, code })), 'login-expired');
});

test('a reset of the sign-in also ends what has begun', async () => {
  const user = await newUser();
  const stranger = { ...user, loginKey: id() };
  await signIn(stranger);
  assert.equal(await errorOf(await showKey(user)), 'wrong-login');
  const begun = await askForCode(stranger);
  await store.resetLogin(user.vaultId);
  assert.equal(await errorOf(await call('POST', '/session', begun)), 'login-expired');
  const { ticket } = await ticketFor(stranger);
  assert.equal(await errorOf(await call('POST', '/session', { ...begun, ticket })), 'wrong-code');
  await signIn(user);
  assert.equal(await errorOf(await showKey(stranger)), 'wrong-login');
});

test('signing in again replaces the browser from before', async () => {
  const user = await newUser();
  const cookie = await signIn(user);
  assert.equal((await call('POST', '/session', await askForCode(user), cookie)).status, 204);
  assert.equal((await call('GET', `/vaults/${user.vaultId}`, undefined, cookie)).status, 401);
  assert.equal((await store.listDevices(user.vaultId)).length, 2);
});

test('a code from an authenticator app is a second step', async () => {
  const user = await newUser();
  const cookie = await signIn(user);
  assert.equal((await call('POST', `/vaults/${user.vaultId}/otp`)).status, 401);
  const setup = (await (await call('POST', `/vaults/${user.vaultId}/otp`, undefined, cookie)).json()) as { secret: string; link: string; qr: string[] };
  assert.match(setup.link, /^otpauth:\/\/totp\/AnTaSync:.*%40example\.org\?secret=/);
  assert.equal((await ticketFor(user)).otp, false, 'nothing is stored yet');
  const now = otpStep();
  assert.equal((await call('PUT', `/vaults/${user.vaultId}/otp`, { secret: setup.secret, code: 'x' }, cookie)).status, 422);
  const enabled = await call('PUT', `/vaults/${user.vaultId}/otp`, { secret: setup.secret, code: otpCode(setup.secret, now) }, cookie);
  assert.equal(enabled.status, 204);

  const { ticket, otp, email } = await ticketFor(user);
  assert.deepEqual([otp, email], [true, true]);
  const enter = (code: unknown) => call('POST', '/session', { ticket, otp: code });
  assert.equal(await errorOf(await enter(otpCode(setup.secret, now))), 'wrong-code', 'used for the setup');
  const next = otpCode(setup.secret, now + 1);
  assert.equal((await enter(next)).status, 204);
  assert.equal(await errorOf(await enter(next)), 'wrong-code', 'works only once');
  const tries = await Promise.all(Array.from({ length: 12 }, () => enter('000000').then(errorOf)));
  assert.equal(tries.filter((error) => error === 'too-many-codes').length, 8);

  await signIn(user);
  // The wrong codes of one user do not lock out another.
  const { ticket: theirs } = await ticketFor(await newUser());
  assert.equal(await errorOf(await call('POST', '/session', { ticket: theirs, otp: '000000' })), 'wrong-code');

  assert.equal((await call('DELETE', `/vaults/${user.vaultId}/otp`, undefined, cookie)).status, 204);
  assert.equal((await ticketFor(user)).otp, false);
  assert.equal(await errorOf(await enter(otpCode(setup.secret, now + 1))), 'wrong-code', 'also with a ticket from before');
});

test('a passkey is a second step, for its own vault', async () => {
  const origin = 'https://sync.example.org';
  const { publicKey, privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const credential = randomBytes(32);
  const challenge = async (): Promise<string> => ((await (await call('GET', '/challenge')).json()) as { challenge: string }).challenge;
  const client = async (type: string): Promise<Buffer> =>
    Buffer.from(JSON.stringify({ type: `webauthn.${type}`, challenge: await challenge(), origin }));
  const authenticator = (flags: number): Buffer =>
    Buffer.concat([createHash('sha256').update('sync.example.org').digest(), Buffer.from([flags, 0, 0, 0, 0])]);
  const registration = async () => ({
    name: 'Phone',
    credentialId: credential.toString('base64url'),
    clientData: (await client('create')).toString('base64url'),
    authenticatorData: Buffer.concat([authenticator(0x45), randomBytes(16), Buffer.from([0, 32]), credential]).toString('base64url'),
    publicKey: publicKey.export({ format: 'der', type: 'spki' }).toString('base64url'),
  });
  const answer = async () => {
    const clientData = await client('get');
    const data = authenticator(5);
    const hash = createHash('sha256').update(clientData).digest();
    return {
      credentialId: credential.toString('base64url'),
      clientData: clientData.toString('base64url'),
      authenticatorData: data.toString('base64url'),
      signature: createSign('sha256').update(data).update(hash).sign(privateKey).toString('base64url'),
    };
  };

  const [user, other] = [await newUser(), await newUser()];
  const cookie = await signIn(user);
  assert.equal((await call('POST', `/vaults/${user.vaultId}/passkeys`, await registration(), '', { origin })).status, 401);
  assert.equal((await call('POST', `/vaults/${user.vaultId}/passkeys`, await registration(), cookie, { origin: 'https://example.org' })).status, 400);
  const added = await call('POST', `/vaults/${user.vaultId}/passkeys`, await registration(), cookie, { origin });
  assert.equal(added.status, 204);
  assert.equal((await call('POST', `/vaults/${user.vaultId}/passkeys`, await registration(), cookie, { origin })).status, 409);

  const { ticket, passkeys } = await ticketFor(user);
  assert.deepEqual(passkeys, [credential.toString('base64url')]);
  const good = await answer();
  assert.equal((await call('POST', '/session', good)).status, 400, 'not without the login key');
  const { ticket: theirs } = await ticketFor(other);
  assert.equal(await errorOf(await call('POST', '/session', { ticket: theirs, ...good })), 'wrong-passkey');
  assert.equal((await call('POST', '/session', { ticket, ...good })).status, 204);
  assert.equal(await errorOf(await call('POST', '/session', { ticket, ...good })), 'wrong-passkey', 'works only once');

  const { security } = (await (await call('GET', `/vaults/${user.vaultId}`, undefined, cookie)).json()) as any;
  assert.ok(security.passkeys[0].name === 'Phone' && security.passkeys[0].lastUsed > 0);
  const path = `/vaults/${user.vaultId}/passkeys/${security.passkeys[0].id}`;
  assert.equal((await call('DELETE', path, undefined, await signIn(other))).status, 404);
  assert.equal((await call('DELETE', path, undefined, cookie)).status, 204);
  assert.deepEqual((await ticketFor(user)).passkeys, []);
  assert.equal((await call('DELETE', `/vaults/${user.vaultId}`, undefined, cookie)).status, 204);
});

test('without a valid session, nothing is shown', async () => {
  const user = await newUser();
  const cookie = await signIn(user);
  for (const forged of ['', 'x', user.token]) {
    assert.equal((await call('GET', `/vaults/${user.vaultId}`, undefined, `antasync-account=${forged}`)).status, 401, forged);
  }
  // The operator noted down another address: the old one has no access any more.
  await store.updateVault(user.vaultId, { email: 'new@example.org' });
  assert.equal((await call('GET', `/vaults/${user.vaultId}`, undefined, cookie)).status, 401);
  assert.equal((await call('DELETE', `/vaults/${user.vaultId}`, undefined, cookie)).status, 401);
});

test('a browser is remembered like a device, until it is signed out from elsewhere', async () => {
  const user = await newUser();
  const other = await signIn(user);
  const signedIn = await call('POST', '/session', { ...(await askForCode(user)), remember: true });
  assert.match(signedIn.headers.get('set-cookie')!, /Max-Age=7776000;/);
  const cookie = cookieOf(signedIn);
  const visit = await call('POST', '/visit', undefined, cookie);
  assert.match(visit.headers.get('set-cookie')!, /Max-Age=7776000;/, 'every visit renews it');
  assert.equal(cookieOf(visit), cookie);
  const encrypted = await call('POST', '/visit', undefined, cookie, { origin: 'https://sync.example.org' });
  assert.match(encrypted.headers.get('set-cookie')!, /; Secure$/);
  const { browserId, unlockKey } = (await visit.json()) as { browserId: string; unlockKey: string };
  assert.equal((await call('PUT', `/vaults/${user.vaultId}/devices/${browserId}`, { encName: 'QnJvd3Nlcg' }, cookie)).status, 204);
  assert.equal((await call('PUT', `/vaults/${user.vaultId}/devices/${browserId}`, { encName: 'ü' }, cookie)).status, 400);
  const again = (await (await call('POST', '/visit', undefined, cookie)).json()) as object;
  assert.deepEqual(again, { email: user.email, vaultId: user.vaultId, browserId, unlockKey, isNamed: true });
  assert.equal((await call('POST', '/visit', undefined, other)).headers.get('set-cookie'), null);

  // The apps see it among the devices, and can sign it out.
  const headers = { authorization: `Bearer ${user.token}` };
  const { devices } = (await (await fetch(`${base}/v1/devices`, { headers })).json()) as { devices: any[] };
  assert.deepEqual(devices.find((device) => device.deviceId === browserId).encName, 'QnJvd3Nlcg');
  assert.deepEqual(devices.map(({ browser }) => browser), [false, true, true]);
  const stranger = await newUser();
  assert.equal((await fetch(`${base}/v1/devices/${browserId}`, { method: 'DELETE', headers: { authorization: `Bearer ${stranger.token}` } })).status, 404);
  assert.equal((await fetch(`${base}/v1/devices/${browserId}`, { method: 'DELETE', headers })).status, 204);
  assert.equal((await call('GET', `/vaults/${user.vaultId}`, undefined, cookie)).status, 401);
  assert.deepEqual(await (await call('POST', '/visit', undefined, cookie)).json(), { email: null });

  assert.equal((await call('GET', `/vaults/${user.vaultId}`, undefined, other)).status, 200);
  await call('DELETE', '/session', undefined, other);
  assert.equal((await call('GET', `/vaults/${user.vaultId}`, undefined, other)).status, 401);
});

test('a user gets at the own vault, and at no other', async () => {
  const [a, b] = [await newUser(), await newUser()];
  const cookie = await signIn(a);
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
  assert.equal(await status('GET', `/vaults/${b.vaultId}`), 404);
  assert.equal(await status('DELETE', `/vaults/${b.vaultId}/otp`), 404);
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
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}`), 401);
});

test('the page hears about changes in the vault and in shared folders', async () => {
  const [a, b] = [await newUser(), await newUser()];
  const cookie = await signIn(a);
  const look = (state = '', wait = 20) => call('GET', `/vaults/${a.vaultId}/state?wait=${wait}&state=${state}`, undefined, cookie);
  const stateOf = async (res: Promise<Response>) => ((await (await res).json()) as { state: string }).state;
  /** Starts to wait, and does something in the meantime. */
  const during = async (state: string, change: () => Promise<unknown>) => {
    const waiting = look(state);
    await new Promise((done) => setTimeout(done, 100));
    await change();
    return waiting;
  };
  const device = (user: User, method: string, path: string, body: object) =>
    fetch(`${base}/v1${path}`, { method, headers: { authorization: `Bearer ${user.token}` }, body: JSON.stringify(body) });
  const version = { baseRev: 0, meta: 'eA', chunks: [] };

  const first = await stateOf(look());
  assert.equal(await stateOf(look(first, 0)), first);
  const second = await stateOf(during(first, () => device(a, 'PUT', `/files/${id()}`, version)));
  assert.notEqual(second, first);
  assert.equal(await stateOf(look(first)), second, 'does not wait for what is there already');

  const folderId = hex();
  await device(b, 'POST', '/folders', { folderId, memberId: hex(), sealed: 'eA', encName: 'eA' });
  const token = id();
  await device(b, 'POST', `/folders/${folderId}/invites`, { token, box: 'eA', days: 1 });
  const third = await stateOf(during(second, () => device(a, 'PUT', '/folder-invites', { token, memberId: hex(), sealed: 'eA', encName: 'eA' })));
  assert.notEqual(third, second);
  const fourth = await stateOf(during(third, () => device(b, 'PUT', `/folders/${folderId}/files/${id()}`, version)));
  assert.notEqual(fourth, third);
  await store.updateVault(b.vaultId, { approved: false });
  assert.notEqual(await stateOf(look(fourth)), fourth, 'the folder is locked with its owner');

  assert.equal((await call('GET', `/vaults/${b.vaultId}/state`, undefined, cookie)).status, 404);
  assert.equal((await look('', -1)).status, 400);
  const { browserId } = (await (await call('POST', '/visit', undefined, cookie)).json()) as { browserId: string };
  const other = await signIn(a);
  const signedOut = await during(await stateOf(look()), () => call('DELETE', `/vaults/${a.vaultId}/devices/${browserId}`, undefined, other));
  assert.equal(signedOut.status, 401);
  assert.equal((await look()).status, 401);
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
  const { decodeRecoveryKey, openMasterKey, sealMasterKey, VaultKeys, toBase64url, fromBase64url } = await import(file);
  const master = await decodeRecoveryKey(` ${v.recoveryKey.toLowerCase()} `);
  assert.equal(toBase64url(master), v.masterKey);
  assert.equal(await decodeRecoveryKey(v.recoveryKey.replace('AAAQE', 'AAAQF')), undefined);
  assert.equal(await decodeRecoveryKey('AAAQE'), undefined);
  const keys = await VaultKeys.derive(master);
  assert.equal(keys.vaultId, v.vaultId);
  assert.equal(keys.login, v.loginKey);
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
  assert.equal(await keys.openDeviceName(v.deviceName.deviceId, await keys.sealDeviceName(v.deviceName.deviceId, 'Zoë')), 'Zoë');

  const [unlockKey, browserId] = [id(), hex()];
  const kept = await sealMasterKey(unlockKey, browserId, master);
  assert.deepEqual(await openMasterKey(unlockKey, browserId, kept), master);
  await assert.rejects(openMasterKey(id(), browserId, kept));
  await assert.rejects(openMasterKey(unlockKey, hex(), kept));
});

test('a code is good for a few tries, and an address gets only some codes', async () => {
  const user = await newUser();
  const proof = await askForCode(user);
  for (let n = 0; n < 5; n++) await call('POST', '/session', { ...proof, code: wrongFor(proof.code) });
  assert.equal(await errorOf(await call('POST', '/session', proof)), 'wrong-code');
  for (let n = 1; n < 15; n++) assert.equal((await call('POST', '/code', { ticket: proof.ticket })).status, 200);
  assert.equal(await errorOf(await call('POST', '/code', { ticket: proof.ticket })), 'too-many-requests');
});

test('a code that could not be sent does not count', async () => {
  const user = await newUser();
  const { ticket } = await ticketFor(user);
  sink.refusal = 'Refused, as this test wants it';
  for (let i = 0; i < 101; i++) assert.equal(await errorOf(await call('POST', '/code', { ticket })), 'mail-failed');
  sink.refusal = undefined;
  await signIn(user);
});

test('a client gets only some codes, so nobody else can use up those of a user', async () => {
  const user = await newUser();
  const attacker = { 'x-forwarded-for': hex() };
  const { ticket } = await ticketFor({ ...user, loginKey: id() });
  for (let i = 0; i < 5; i++) assert.equal((await call('POST', '/code', { ticket }, '', attacker)).status, 200);
  assert.equal(await errorOf(await call('POST', '/code', { ticket }, '', attacker)), 'too-many-requests');
  await signIn(user);
});

test('all spellings of an address are the same', async () => {
  assert.equal(normalizeEmail('Info@Müller.de'), 'info@xn--mller-kva.de');
  assert.equal(normalizeEmail('info@xn--mller-kva.de'), 'info@xn--mller-kva.de');
  assert.equal(normalizeEmail('a@localhost'), 'a@localhost');
});

test('a user creates keys for programs, for the own vault only', async () => {
  const user = await newUser();
  const cookie = await signIn(user);
  const body = { deviceId: hex(), encName: 'eA', access: 'read', expiresAt: null };
  assert.equal((await call('POST', `/vaults/${user.vaultId}/keys`, body)).status, 401);
  assert.equal((await call('POST', `/vaults/${(await newUser()).vaultId}/keys`, body, cookie)).status, 404);
  const res = await call('POST', `/vaults/${user.vaultId}/keys`, body, cookie);
  assert.equal(res.status, 201);
  const { token } = (await res.json()) as { token: string };
  const own = async (): Promise<any> => (await fetch(`${base}/v1/key`, { headers: { authorization: `Bearer ${token}` } })).json();
  assert.deepEqual(await own(), { vaultId: user.vaultId, deviceId: body.deviceId, access: 'read', expiresAt: null });
  // The key does not open the page.
  assert.equal((await call('GET', `/vaults/${user.vaultId}`, undefined, `antasync-account=${token}`)).status, 401);
  assert.equal((await call('DELETE', `/vaults/${user.vaultId}/devices/${body.deviceId}`, undefined, cookie)).status, 204);
  assert.equal((await own()).error, 'unauthorized');
  await store.updateVault(user.vaultId, { approved: false });
  assert.equal((await call('POST', `/vaults/${user.vaultId}/keys`, body, cookie)).status, 403);
});

test('keys end when their browser is signed out from elsewhere, or the sign-in is reset', async () => {
  const user = await newUser();
  const newKey = async (cookie: string): Promise<string> => {
    const res = await call('POST', `/vaults/${user.vaultId}/keys`, { deviceId: hex(), encName: 'eA', access: 'write', expiresAt: null }, cookie);
    return ((await res.json()) as { token: string }).token;
  };
  const works = async (token: string): Promise<boolean> => (await store.authenticate(token)) !== undefined;
  const browserOf = async (cookie: string): Promise<string> => ((await (await call('POST', '/visit', undefined, cookie)).json()) as any).browserId;

  const first = await signIn(user);
  const early = await newKey(first);
  // Signing in again in the same browser does not cut the connection to its keys.
  const second = cookieOf(await call('POST', '/session', await askForCode(user), first));
  const other = await signIn(user);
  const late = await newKey(other);
  assert.equal((await call('DELETE', `/vaults/${user.vaultId}/devices/${await browserOf(second)}`, undefined, other)).status, 204);
  assert.deepEqual([await works(early), await works(late)], [false, true]);

  assert.equal((await call('DELETE', '/session', undefined, other)).status, 204);
  assert.equal(await works(late), true, 'signing out does not stop the programs');
  await store.resetLogin(user.vaultId);
  assert.deepEqual([await works(late), await works(user.token)], [false, true]);

  const moved = await newKey(await signIn({ ...user, loginKey: id() }));
  await store.updateVault(user.vaultId, { email: `${hex()}@example.org` });
  assert.equal(await works(moved), false);
});

test('a user makes and withdraws links of the own vault only', async () => {
  const [a, b] = [await newUser(), await newUser()];
  const cookie = await signIn(a);
  const chunk = id();
  await store.putChunk(a.vaultId, chunk, randomBytes(100));
  await store.putChunk(b.vaultId, chunk, randomBytes(100));
  const body = { shareId: id(), info: 'aW5mbw', content: 'eA', chunks: [chunk], expiresAt: null };
  const status = async (method: string, path: string, json?: object, as = cookie) => (await call(method, path, json, as)).status;
  assert.equal(await status('POST', `/vaults/${b.vaultId}/shares`, body), 404);
  assert.equal(await status('POST', `/vaults/${a.vaultId}/shares`, body, ''), 401);
  assert.equal(await status('POST', `/vaults/${a.vaultId}/shares`, body), 201);
  assert.equal(await status('POST', `/vaults/${a.vaultId}/shares`, body), 409);
  const { shares } = (await (await call('GET', `/vaults/${a.vaultId}`, undefined, cookie)).json()) as { shares: any[] };
  assert.deepEqual(shares.map((share: any) => [share.shareId, share.info, share.expiresAt]), [[body.shareId, body.info, null]]);

  const other = { ...body, shareId: id() };
  assert.equal((await store.addShare(b.vaultId, other)).status, 'ok');
  assert.equal(await status('DELETE', `/vaults/${b.vaultId}/shares/${other.shareId}`), 404);
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}/shares/${other.shareId}`), 404);
  assert.equal((await store.listShares(b.vaultId)).length, 1);
  assert.equal(await status('DELETE', `/vaults/${a.vaultId}/shares/${body.shareId}`), 204);
  assert.deepEqual(await store.listShares(a.vaultId), []);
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
