import assert from 'node:assert/strict';
import { createHash, createSign, generateKeyPairSync, randomBytes } from 'node:crypto';
import { mkdtempSync, readdirSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { createApp, type AppOptions } from '../src/app.ts';
import { Mail } from '../src/mail.ts';
import { otpCode, otpStep } from '../src/otp.ts';
import { LegalPages } from '../src/legal.ts';
import { loadSite } from '../src/site.ts';
import { Store } from '../src/store.ts';
import { startMailSink, type MailSink } from './smtp.ts';

const SETUP = 'setup-token-for-the-tests';
const PASSWORD = 'password-for-the-tests';
const hex = (): string => randomBytes(16).toString('hex');

let dir: string;
let store: Store;
let server: Server;
let base: string;
let cookie: string;
let sink: MailSink;

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-admin-'));
  // Always SQLite: the other tests may be using the database server. They cover the queries there.
  store = await Store.open(dir, undefined, 1000);
  sink = await startMailSink();
  const mail = new Mail(store);
  server = createServer(createApp(store, SETUP, { site: loadSite(new LegalPages(dir), { homepage: false, admin: true, account: true }), adminPassword: PASSWORD, mail }).handler);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  const res = await signIn(PASSWORD);
  assert.equal(res.status, 204);
  cookie = res.headers.get('set-cookie')!.split(';')[0]!;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  sink.stop();
  await store.close();
  rmSync(dir, { recursive: true });
});

const signIn = (password: string, headers = {}, body = {}): Promise<Response> =>
  fetch(`${base}/v1/admin/session`, {
    method: 'POST',
    headers: { authorization: `Bearer ${password}`, ...headers },
    body: JSON.stringify(body),
  });

const cookieOf = (res: Response): string => res.headers.get('set-cookie')!.split(';')[0]!;
const errorOf = async (res: Response): Promise<string> => ((await res.json()) as { error: string }).error;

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

  // Leaving is always possible.
  const joining = { vaultId, deviceId: hex(), encName: 'eA', invite: (await store.createInvite(vaultId, 60_000))!.invite };
  const second = ((await (await device('POST', '/join', '-', joining)).json()) as { token: string }).token;
  const [first] = await store.listDevices(vaultId);
  assert.equal((await device('DELETE', `/devices/${first!.deviceId}`, second)).status, 403, 'but not removing others');
  assert.equal((await device('DELETE', `/devices/${joining.deviceId}`, second)).status, 204);
  assert.equal((await device('DELETE', '/vault', token, { vaultId })).status, 204);
  assert.equal(await find(vaultId), undefined);
});

test('name, note and storage can be changed one by one', async () => {
  const { vaultId } = await newVault();
  const { lastSeen, createdAt, ...rest } = await find(vaultId);
  assert.ok(lastSeen >= createdAt);
  assert.deepEqual(rest, { vaultId, approved: false, name: '', email: '', emailConfirmed: null, note: '', devices: 1, used: 0, quota: null });

  const note = 'Musterstraße 1\n12345 Köln 🏠';
  await admin('PATCH', `/vaults/${vaultId}`, { name: ' Jörg Müller ', note: note.replace('\n', '\r\n') });
  await admin('PATCH', `/vaults/${vaultId}`, { quota: 5000, email: 'joerg@example.org' });
  const changed = await find(vaultId);
  assert.deepEqual([changed.name, changed.note, changed.quota, changed.approved], ['Jörg Müller', note, 5000, false]);
  assert.equal(changed.email, 'joerg@example.org');
  assert.equal((await store.usage(vaultId)).limit, 5000);

  await admin('PATCH', `/vaults/${vaultId}`, { quota: null, note: '' });
  assert.equal((await store.usage(vaultId)).limit, 1000);
  assert.deepEqual([(await find(vaultId)).name, (await find(vaultId)).note], ['Jörg Müller', '']);
});

test('invalid changes are refused as a whole', async () => {
  const { vaultId } = await newVault();
  const wrong = [{ quota: -1 }, { quota: 1.5 }, { quota: '5' }, { approved: 1 }, { email: 'x' }, { email: 'a b@c' }, { name: 'a\nb' }, { name: 'a\u0000' }, { note: 'a'.repeat(1001) }];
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
  const sources = [await page.text(), await (await fetch(`${base}/manage.css`)).text()].join();
  const paths = [...sources.matchAll(/(?:(?:href|src)="|url\()(\/[^")]*)/g)].map((match) => match[1]!);
  assert.ok(paths.length > 5);
  for (const path of paths) assert.equal((await fetch(base + path)).status, 200, path);
  assert.equal((await fetch(base)).status, 404);
});

test('with one-time codes, the password alone is not enough', async () => {
  const { secret, qr, link } = (await (await admin('POST', '/otp')).json()) as { secret: string; qr: string[]; link: string };
  assert.ok(link.includes(secret) && qr.length > 20 && qr.every((row) => row.length === qr.length));
  assert.equal((await signIn(PASSWORD)).status, 204, 'not on before a code was entered');
  const now = otpStep();
  assert.equal((await admin('PUT', '/otp', { secret, code: otpCode(secret, now - 100) })).status, 422);
  const old = cookie;
  const enabled = await admin('PUT', '/otp', { secret, code: otpCode(secret, now) });
  assert.equal(enabled.status, 204);
  cookie = cookieOf(enabled);
  assert.equal((await admin('GET', '/vaults')).status, 200);
  assert.equal((await admin('GET', '/vaults', undefined, { cookie: old })).status, 401, 'other sessions have ended');

  assert.equal(await errorOf(await signIn(PASSWORD)), 'code-required');
  assert.equal(await errorOf(await signIn('wrong')), 'unauthorized');
  assert.equal(await errorOf(await signIn(PASSWORD, {}, { code: otpCode(secret, now) })), 'wrong-code', 'used for the setup');
  const next = otpCode(secret, now + 1);
  assert.equal((await signIn(PASSWORD, {}, { code: next })).status, 204);
  assert.equal(await errorOf(await signIn(PASSWORD, {}, { code: next })), 'wrong-code', 'works only once');

  const tries = await Promise.all(Array.from({ length: 12 }, () => signIn(PASSWORD, {}, { code: '000000' }).then(errorOf)));
  assert.equal(tries.filter((error) => error === 'wrong-code').length, 4);
  assert.equal(tries.filter((error) => error === 'too-many-codes').length, 8);

  // Another password cannot open the secret, so codes are off then.
  const other = createServer(createApp(store, SETUP, { adminPassword: 'another-password-here' }).handler);
  await new Promise<void>((done) => other.listen(0, '127.0.0.1', done));
  const url = `http://127.0.0.1:${(other.address() as AddressInfo).port}/v1/admin/session`;
  const res = await fetch(url, { method: 'POST', headers: { authorization: 'Bearer another-password-here' }, body: '{}' });
  assert.equal(res.status, 204);
  other.close();

  const disabled = await admin('DELETE', '/otp');
  cookie = cookieOf(disabled);
  assert.equal((await signIn(PASSWORD)).status, 204);
});

test('a passkey signs in on its own page, and each answer only once', async () => {
  const origin = 'https://sync.example.org';
  const { publicKey, privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const credential = randomBytes(32);
  const b64 = (data: Buffer | string): string => Buffer.from(data).toString('base64url');
  const challenge = async (): Promise<string> =>
    ((await (await admin('GET', '/challenge')).json()) as { challenge: string }).challenge;
  const client = (type: string, value: string, from = origin): Buffer =>
    Buffer.from(JSON.stringify({ type: `webauthn.${type}`, challenge: value, origin: from }));
  const authenticator = (flags: number, host = 'sync.example.org'): Buffer =>
    Buffer.concat([createHash('sha256').update(host).digest(), Buffer.from([flags, 0, 0, 0, 0])]);
  const length = Buffer.from([0, credential.length]);

  const registration = async (flags: number) => ({
    name: 'Phone',
    credentialId: b64(credential),
    clientData: b64(client('create', await challenge())),
    authenticatorData: b64(Buffer.concat([authenticator(flags), randomBytes(16), length, credential])),
    publicKey: b64(publicKey.export({ format: 'der', type: 'spki' })),
  });
  const add = async (flags = 0x45, headers: object = { origin }) =>
    (await admin('POST', '/passkeys', await registration(flags), headers)).status;
  assert.equal(await add(0x41), 400, 'without checking the person');
  assert.equal(await add(0x45, { origin: 'https://example.org' }), 400, 'another page');
  assert.equal(await add(0x45, { origin, cookie: '' }), 401);
  assert.equal(await add(), 204);
  assert.equal(await add(), 409);

  const answer = (clientData: Buffer, data = authenticator(5)) => ({
    credentialId: b64(credential),
    clientData: b64(clientData),
    authenticatorData: b64(data),
    signature: b64(
      createSign('sha256').update(data).update(createHash('sha256').update(clientData).digest()).sign(privateKey),
    ),
  });
  const use = async (body: object) => (await admin('POST', '/session/passkey', body, { cookie: '' })).status;
  const good = answer(client('get', await challenge()));
  assert.equal(await use({ ...good, signature: b64(randomBytes(70)) }), 401);
  assert.equal(await use(answer(client('get', await challenge(), 'https://evil.example'))), 401);
  assert.equal(await use(answer(client('get', b64('9999999999999.x.y')))), 401);
  assert.equal(await use(answer(client('create', await challenge()))), 401);
  assert.equal(await use(answer(client('get', await challenge()), authenticator(1))), 401);
  assert.equal(await use(answer(client('get', await challenge()), authenticator(5, 'evil.example'))), 401);
  assert.equal(await use(good), 204);
  assert.equal(await use(good), 401);

  // Another password voids it, so that nobody keeps a way in.
  const other = createServer(createApp(store, SETUP, { adminPassword: 'another-password-here' }).handler);
  await new Promise<void>((done) => other.listen(0, '127.0.0.1', done));
  const url = `http://127.0.0.1:${(other.address() as AddressInfo).port}/v1/admin`;
  assert.equal(((await (await fetch(`${url}/session`)).json()) as { passkeys: boolean }).passkeys, false);
  const { challenge: theirs } = (await (await fetch(`${url}/challenge`)).json()) as { challenge: string };
  const refused = await fetch(`${url}/session/passkey`, { method: 'POST', body: JSON.stringify(answer(client('get', theirs))) });
  assert.equal(refused.status, 401);
  other.close();

  const { passkeys } = (await (await admin('GET', '/security')).json()) as { passkeys: { id: string; name: string; lastUsed: number }[] };
  assert.equal(passkeys.length, 1);
  assert.ok(passkeys[0]!.name === 'Phone' && passkeys[0]!.lastUsed > 0);
  cookie = cookieOf(await admin('DELETE', `/passkeys/${passkeys[0]!.id}`));
  assert.equal(await use(answer(client('get', await challenge()))), 401);
  assert.equal((await admin('GET', '/vaults')).status, 200);
});

test('codes are those of RFC 6238', () => {
  // The secret of the RFC, "12345678901234567890".
  const secret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';
  assert.equal(otpCode(secret, otpStep(59_000)), '287082');
  assert.equal(otpCode(secret, otpStep(1111111109_000)), '081804');
  assert.equal(otpCode(secret, otpStep(20000000000_000)), '353130');
});

interface Invited {
  id: string;
  email: string;
  name: string;
  quota: number | null;
  createdAt: number;
  expiresAt: number;
}

const overview = async () =>
  (await (await admin('GET', '/vaults')).json()) as { mail: boolean; invitations: Invited[]; vaults: { vaultId: string }[] };
const mailState = async () => (await (await admin('GET', '/mail')).json()) as Record<string, unknown>;
const mailServer = () => ({
  host: '127.0.0.1', port: sink.port, security: 'starttls', user: 'mail@example.org', from: 'AnTaSync <mail@example.org>',
});

test('the mail server is set up on the page', async () => {
  for (const [method, path] of [['GET', '/mail'], ['PUT', '/mail'], ['DELETE', '/mail'], ['POST', '/mail/test'], ['POST', '/invitations']] as const) {
    assert.equal((await fetch(`${base}/v1/admin${path}`, { method, ...(method !== 'GET' && { body: '{}' }) })).status, 401);
  }
  assert.deepEqual(await mailState(), { source: null });
  assert.equal((await overview()).mail, false);
  assert.equal(await errorOf(await admin('POST', '/mail/test', { email: 'a@example.org' })), 'mail-off');
  // Users who sign in learn that there are no codes by email.
  const user = { vaultId: randomBytes(16).toString('hex'), loginKey: randomBytes(32).toString('base64url'), email: 'a@example.org' };
  await store.createVault(user.vaultId, randomBytes(16).toString('hex'), 'eA');
  await store.updateVault(user.vaultId, { email: user.email });
  const ask = (path: string, body: object) => fetch(`${base}/v1/account${path}`, { method: 'POST', body: JSON.stringify(body) });
  const { ticket, email } = (await (await ask('/login', user)).json()) as { ticket: string; email: boolean };
  assert.equal(email, false);
  const asked = await ask('/code', { ticket });
  assert.deepEqual([asked.status, await errorOf(asked)], [503, 'mail-off']);
  // A user whose recovery key is refused can start over.
  const signIn = { keyHash: 'a'.repeat(64), email: user.email, round: 0, isRemembered: true, ttlMs: 1000, before: '' };
  assert.ok(await store.signIn(user.vaultId, signIn));
  assert.equal(await errorOf(await ask('/login', user)), 'wrong-login');
  assert.equal((await fetch(`${base}/v1/admin/vaults/${user.vaultId}/login`, { method: 'DELETE' })).status, 401);
  assert.equal((await admin('DELETE', `/vaults/${user.vaultId}/login`)).status, 204);
  assert.equal((await ask('/login', user)).status, 200);
  await store.deleteVault(user.vaultId);

  for (const wrong of [{ host: 'smtps://x' }, { port: 0 }, { port: '465' }, { security: 'none' }, { from: 'nobody' }, { from: 'A <a@b.c> x' }, { user: 'a\nb' }]) {
    assert.equal((await admin('PUT', '/mail', { ...mailServer(), password: 'x', ...wrong })).status, 400, JSON.stringify(wrong));
  }
  // Settings that do not work are not kept, and the page shows what the mail server says.
  sink.refusal = '5.7.8 authentication failed';
  const refused = await admin('PUT', '/mail', { ...mailServer(), password: 'wrong' });
  sink.refusal = undefined;
  assert.equal(refused.status, 502);
  assert.match(((await refused.json()) as { detail: string }).detail, /5\.7\.8 authentication failed/);
  assert.equal((await mailState())['source'], null);

  assert.equal((await admin('PUT', '/mail', { ...mailServer(), password: 'a#b/ü' })).status, 204);
  assert.deepEqual(await mailState(), { source: 'page', ...mailServer() });
  assert.deepEqual(sink.login, ['mail@example.org', 'a#b/ü']);
  // The password stays if none is given, but does not go to another server.
  assert.equal((await admin('PUT', '/mail', { ...mailServer(), from: 'mail@example.org' })).status, 204);
  assert.deepEqual(sink.login, ['mail@example.org', 'a#b/ü']);
  const other = await startMailSink();
  const moved = await admin('PUT', '/mail', { ...mailServer(), port: other.port });
  assert.deepEqual([moved.status, await moved.json()], [400, { error: 'bad-request', detail: 'password' }]);
  assert.deepEqual(other.login, []);
  // Settings that do not fit together: the page says what to change.
  const problem = async (changes: object): Promise<string> => {
    const res = await admin('PUT', '/mail', { ...mailServer(), password: 'x', ...changes });
    assert.equal(res.status, 502);
    return ((await res.json()) as { detail: string }).detail;
  };
  assert.match(await problem({ security: 'tls' }), /does not work with TLS\. Choose STARTTLS/);
  other.stop();
  assert.match(await problem({ port: other.port }), /accepts no connections on port/);

  await admin('PUT', '/mail', { ...mailServer(), password: 'a#b/ü' });
  assert.equal((await admin('POST', '/mail/test', { email: 'a@example.org' })).status, 204);
  assert.equal(sink.messages.at(-1)?.to, 'a@example.org');
});

test('the server takes no more users than allowed', async () => {
  const limit = (users: unknown, storage: unknown = null) => admin('PUT', '/limits', { users, storage });
  for (const wrong of [0, -1, 1.5, '5', undefined]) assert.equal((await limit(wrong)).status, 400, String(wrong));
  const origin = 'https://sync.example.org';
  const count = (await overview()).vaults.length;
  assert.equal((await limit(count + 2, 5e9)).status, 204);
  const { limits } = (await (await admin('GET', '/vaults')).json()) as { limits: object };
  assert.deepEqual(limits, { users: count + 2, storage: 5e9 });

  // One place goes to an invitation, and one to the setup token.
  const invite = (email: string) => admin('POST', '/invitations', { email, name: '', quota: null }, { origin });
  assert.equal((await invite('limit@example.org')).status, 204);
  const code = /^Your code is (\S+)$/m.exec(sink.messages.at(-1)!.text)![1]!;
  await newVault();
  const refused = await device('POST', '/vaults', SETUP, { vaultId: hex(), deviceId: hex(), encName: 'eA' });
  assert.deepEqual([refused.status, await errorOf(refused)], [507, 'user-limit']);
  assert.equal(await errorOf(await invite('more@example.org')), 'user-limit');

  // Below what is there: nobody has to go, and the code stays valid.
  await limit(1);
  const create = () => device('POST', '/vaults', code, { vaultId: hex(), deviceId: hex(), encName: 'eA' });
  assert.equal(await errorOf(await create()), 'user-limit');
  assert.equal((await overview()).vaults.length, count + 1);
  await limit(count + 2);
  assert.equal((await create()).status, 201);
  assert.equal((await limit(null)).status, 204);
  await newVault();
});

test('an invitation lets one person in', async () => {
  const origin = 'https://sync.example.org';
  const invite = (body: object, headers = { origin }): Promise<Response> => admin('POST', '/invitations', body, headers);
  const create = (code: string, vaultId = hex()): Promise<Response> =>
    device('POST', '/vaults', code, { vaultId, deviceId: hex(), encName: 'eA' });
  const sentCode = (): string => {
    const { text } = sink.messages.at(-1)!;
    const code = /^Your code is (\S+)$/m.exec(text)![1]!;
    assert.ok(text.includes(`${origin}/join/#${code}\n`), text);
    return code;
  };

  const erika = { email: 'Erika@example.org', name: 'Erika', quota: 5000 };
  assert.equal((await invite(erika)).status, 204);
  const first = sentCode();
  assert.match(sink.messages.at(-1)!.text, /Hello Erika,/);
  assert.equal(await errorOf(await invite({ ...erika, email: 'erika@EXAMPLE.org' })), 'already-invited');
  assert.equal((await invite({ ...erika, email: 'x' })).status, 400);
  assert.equal((await admin('POST', '/invitations', { ...erika, email: 'b@example.org' })).status, 400, 'no origin');
  const { invitations } = await overview();
  assert.equal(invitations.length, 1);
  const { id, createdAt, expiresAt, ...rest } = invitations[0]!;
  assert.deepEqual(rest, erika);
  assert.equal(expiresAt - createdAt, 14 * 24 * 60 * 60 * 1000);

  // Sending again fails: the first code still works. Then it succeeds: only the new one does.
  sink.refusal = 'no';
  assert.equal((await admin('POST', `/invitations/${id}`, {}, { origin })).status, 502);
  assert.equal((await invite({ ...erika, email: 'c@example.org' })).status, 502);
  sink.refusal = undefined;
  assert.equal((await overview()).invitations.length, 1, 'one that could not be sent is not kept');
  assert.equal((await admin('POST', `/invitations/${id}`, {}, { origin })).status, 204);
  const code = sentCode();
  assert.notEqual(code, first);
  assert.equal((await create(first)).status, 401);

  // An attempt that fails for another reason does not use up the code.
  const existing = await newVault();
  assert.equal((await create(code, existing.vaultId)).status, 409);
  const vaultId = hex();
  const results = await Promise.all([create(code.toLowerCase().replaceAll('-', ''), vaultId), create(code), create(code)]);
  assert.deepEqual(results.map(({ status }) => status).sort(), [201, 401, 401]);
  const [vault] = (await store.describeVaults()).filter(({ email }) => email === erika.email);
  assert.deepEqual([vault?.approved, vault?.name, vault?.quota], [true, 'Erika', 5000]);
  assert.ok(vault?.emailConfirmed);
  assert.deepEqual((await overview()).invitations, []);
  const { token } = (await results.find(({ status }) => status === 201)!.json()) as { token: string };
  assert.equal((await device('GET', '/changes', token)).status, 200);

  await invite({ email: 'd@example.org', name: '', quota: null });
  const withdrawn = sentCode();
  const [open] = (await overview()).invitations;
  assert.equal((await admin('DELETE', `/invitations/${open!.id}`)).status, 204);
  assert.equal((await create(withdrawn)).status, 401);
  assert.equal((await admin('DELETE', `/invitations/${open!.id}`)).status, 404);
  assert.equal((await admin('POST', `/invitations/${open!.id}`, {}, { origin })).status, 404);
});

test('the legal pages are changed on the page', async () => {
  const folder = join(dir, 'legal');
  const legal = new LegalPages(folder);
  const serve = async (options: AppOptions): Promise<string> => {
    const other = createServer(createApp(store, SETUP, { adminPassword: PASSWORD, ...options }).handler);
    await new Promise<void>((done) => other.listen(0, '127.0.0.1', done));
    after(() => other.close());
    return `http://127.0.0.1:${(other.address() as AddressInfo).port}`;
  };
  const url = await serve({ site: loadSite(legal), legal });
  const save = (name: string, html: unknown, headers: object = { cookie }) =>
    fetch(`${url}/v1/admin/legal/${name}`, { method: 'PUT', headers: { ...headers }, body: JSON.stringify({ html }) });
  const pages = async () => (await fetch(`${url}/v1/admin/legal`, { headers: { cookie } })).json();

  assert.equal((await save('imprint', 'x', {})).status, 401);
  assert.equal((await fetch(`${url}/v1/admin/legal`)).status, 401);
  assert.deepEqual(await pages(), { imprint: '', privacy: '' });
  assert.equal((await save('imprint', '<h1>Müller</h1>\n')).status, 204);
  assert.deepEqual(await pages(), { imprint: '<h1>Müller</h1>\n', privacy: '' });
  assert.equal(await (await fetch(`${url}/imprint.html`)).text(), '<h1>Müller</h1>\n');
  assert.match(await (await fetch(url)).text(), /href="\/imprint\.html"/);

  for (const name of ['other', 'toString', '..%2fx', '__proto__']) assert.equal((await save(name, 'x')).status, 404, name);
  assert.equal((await save('imprint', 5)).status, 400);
  assert.equal((await save('imprint', 'x'.repeat(500_001))).status, 413);
  assert.equal((await save('privacy', '"\n€'.repeat(166_666))).status, 204);
  assert.deepEqual(readdirSync(folder).sort(), ['imprint.html', 'privacy.html']);

  assert.equal((await save('imprint', ' \n')).status, 204);
  assert.equal((await fetch(`${url}/imprint.html`)).status, 404);
  assert.equal((await save('imprint', '')).status, 204);

  // Nobody would see them.
  const hidden = await serve({});
  assert.equal((await fetch(`${hidden}/v1/admin/legal`, { headers: { cookie } })).status, 404);
});

test('the log is only for the operator', async () => {
  const log = { isKept: true, read: async () => [{ time: '2026-12-27T00:00:00.000Z', level: 'error' as const, text: 'Oops' }] };
  const other = createServer(createApp(store, SETUP, { adminPassword: PASSWORD, log }).handler);
  await new Promise<void>((done) => other.listen(0, '127.0.0.1', done));
  after(() => other.close());
  const url = `http://127.0.0.1:${(other.address() as AddressInfo).port}/v1/admin/log`;
  assert.equal((await fetch(url)).status, 401);
  assert.deepEqual(await (await fetch(url, { headers: { cookie } })).json(), { isKept: true, entries: await log.read() });
});
