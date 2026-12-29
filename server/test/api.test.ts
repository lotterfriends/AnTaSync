import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { createApp } from '../src/app.ts';
import { Mail, parseMailUrl } from '../src/mail.ts';
import { Store } from '../src/store.ts';
import { createTestDatabase, type TestDatabase } from './database.ts';
import { startMailSink, type MailSink } from './smtp.ts';

const SETUP = 'setup-token-for-the-tests';
const LIMIT = 200;
const HOUR = 60 * 60 * 1000;
const id = (): string => randomBytes(32).toString('base64url');
const hex = (): string => randomBytes(16).toString('hex');
const spec = JSON.parse(readFileSync(join(import.meta.dirname, '../site/docs/openapi.json'), 'utf8'));
type Access = 'public' | 'read' | 'write' | 'device';
const operations: { method: string; path: string; access: Access; responses: Record<string, any> }[] = Object.entries<any>(spec.paths).flatMap(
  ([path, methods]) => Object.entries<any>(methods).map(([method, operation]) => ({ method: method.toUpperCase(), path, access: operation['x-access'], responses: operation.responses })),
);

let dir: string;
let database: TestDatabase;
let store: Store;
let server: Server;
let base: string;
let sink: MailSink;

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-api-'));
  database = await createTestDatabase();
  store = await Store.open(dir, database.url);
  sink = await startMailSink();
  const mail = new Mail(store, parseMailUrl(`smtp://127.0.0.1:${sink.port}`, 'mail@example.org'));
  server = createServer(createApp(store, SETUP, { mail, requestsPerMinute: LIMIT }).handler);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  sink.stop();
  await store.close();
  await database.drop();
  rmSync(dir, { recursive: true });
});

interface Answer {
  status: number;
  json: any;
  headers: Headers;
}

async function call(method: string, path: string, token?: string, body?: object | Buffer): Promise<Answer> {
  const res = await fetch(base + path, {
    method,
    headers: token ? { authorization: `Bearer ${token}` } : {},
    ...(body && { body: Buffer.isBuffer(body) ? new Uint8Array(body) : JSON.stringify(body) }),
  });
  const raw = await res.text();
  return { status: res.status, json: res.headers.get('content-type') === 'application/json' ? JSON.parse(raw) : raw, headers: res.headers };
}

async function newVault(): Promise<{ vaultId: string; deviceId: string; token: string }> {
  const vaultId = hex();
  return { vaultId, ...(await store.createVault(vaultId, hex(), 'eA'))! };
}

async function newKey(token: string, access: string, expiresAt: number | null = null): Promise<{ deviceId: string; token: string }> {
  const { status, json } = await call('POST', '/keys', token, { deviceId: hex(), encName: 'eA', access, expiresAt });
  assert.equal(status, 201);
  return json;
}

/** Checks what the documentation uses of JSON Schema. Fields that are not documented are a mistake, too. */
function check(schema: any, value: any, where: string): void {
  if (schema.$ref) return check(spec.components.schemas[schema.$ref.split('/').at(-1)], value, where);
  const kind = value === null ? 'null' : Array.isArray(value) ? 'array' : Number.isInteger(value) ? 'integer' : typeof value;
  assert.ok([schema.type].flat().includes(kind), `${where} is ${kind}`);
  if (value === null) return;
  if ('const' in schema) assert.equal(value, schema.const, where);
  if (schema.pattern) assert.match(value, new RegExp(schema.pattern), where);
  if (kind === 'array') for (const item of value) check(schema.items, item, `${where}[]`);
  if (kind === 'object') {
    for (const name of schema.required) assert.ok(name in value, `${where}.${name} is missing`);
    for (const [name, item] of Object.entries(value)) {
      assert.ok(schema.properties[name], `${where}.${name} is not documented`);
      check(schema.properties[name], item, `${where}.${name}`);
    }
  }
}

test('the server does what the documentation says', async () => {
  const done = new Set<string>();
  /** Calls it, and compares the answer with the documentation. */
  async function documented(expected: number, method: string, path: string, token?: string, body?: object | Buffer): Promise<any> {
    const { status, json } = await call(method, path, token, body);
    const [plain] = path.split('?');
    const matches = operations.filter((o) => o.method === method && new RegExp(`^${o.path.replace(/\{\w+\}/g, '[^/]+')}$`).test(plain!));
    const operation = matches.find((o) => !o.path.includes('{')) ?? matches[0]!;
    const name = `${method} ${operation.path}`;
    assert.equal(status, expected, `${name}: ${JSON.stringify(json)}`);
    const response = operation.responses[status];
    assert.ok(response, `${name}: ${status} is not documented`);
    if (status >= 400) assert.ok(response.description.includes(`\`${json.error}\``), `${name}: ${json.error} is not documented`);
    else done.add(name);
    const content = response.content?.['application/json'];
    if (content) check(content.schema, json, name);
    else if (!response.content) assert.equal(json, '', name);
    return json;
  }

  await documented(200, 'GET', '/health');
  const vaultId = hex();
  const first = { vaultId, deviceId: hex(), encName: 'eA' };
  await documented(401, 'POST', '/vaults', 'wrong', first);
  const { token } = await documented(201, 'POST', '/vaults', SETUP, first);
  await documented(409, 'POST', '/vaults', SETUP, { ...first, deviceId: hex() });
  const { invite } = await documented(201, 'POST', '/invites', token);
  const second = await documented(201, 'POST', '/join', undefined, { invite, vaultId, deviceId: hex(), encName: 'eA' });
  await documented(403, 'POST', '/join', undefined, { invite, vaultId, deviceId: hex(), encName: 'eA' });

  const point = Buffer.alloc(65, 4).toString('base64url');
  const pairingId = hex();
  const { slot } = await documented(201, 'POST', '/pairings', token, { pairingId, share: point });
  await documented(200, 'GET', `/pair/${slot}`);
  await documented(200, 'GET', `/pairings/${pairingId}/reply`, token);
  await documented(409, 'PUT', `/pairings/${pairingId}/answer`, token, { box: 'eA' });
  await documented(204, 'PUT', `/pair/${pairingId}/reply`, undefined, { share: point, box: 'eA' });
  await documented(409, 'PUT', `/pair/${pairingId}/reply`, undefined, { share: point, box: 'eQ' });
  await documented(200, 'GET', `/pairings/${pairingId}/reply`, token);
  await documented(200, 'GET', `/pair/${pairingId}/answer`);
  await documented(204, 'PUT', `/pairings/${pairingId}/answer`, token, { box: 'eA' });
  await documented(200, 'GET', `/pair/${pairingId}/answer`);
  await documented(204, 'DELETE', `/pairings/${pairingId}`, token);
  await documented(404, 'GET', `/pair/${pairingId}/answer`);
  await documented(201, 'POST', '/pairings', token, { pairingId, share: point });
  await documented(204, 'PUT', `/pair/${pairingId}/reply`, undefined, { share: point, box: 'eA' });
  await documented(204, 'DELETE', `/pair/${pairingId}`, undefined, { share: point });
  await documented(404, 'DELETE', `/pair/${pairingId}`, undefined, { share: point });

  const key = await documented(201, 'POST', '/keys', token, { deviceId: hex(), encName: 'eA', access: 'write', expiresAt: Date.now() + HOUR });
  await documented(400, 'POST', '/keys', token, { deviceId: hex(), encName: 'eA', access: 'all', expiresAt: null });
  await documented(200, 'GET', '/key', key.token);
  await documented(200, 'GET', '/key', token);
  await documented(200, 'GET', '/devices', token);

  /** The files of the vault, and then those of a shared folder. */
  async function files(prefix: string): Promise<void> {
    const [file, chunk] = [id(), id()];
    const version = { baseRev: 0, meta: 'bWV0YQ', chunks: [chunk] };
    await documented(200, 'POST', `${prefix}/chunks/missing`, key.token, { ids: [chunk] });
    await documented(422, 'PUT', `${prefix}/files/${file}`, key.token, version);
    await documented(204, 'PUT', `${prefix}/chunks/${chunk}`, key.token, randomBytes(100));
    await documented(200, 'PUT', `${prefix}/files/${file}`, key.token, version);
    await documented(409, 'PUT', `${prefix}/files/${file}`, key.token, version);
    await documented(200, 'GET', `${prefix}/changes?since=0`, key.token);
    await documented(200, 'GET', `${prefix}/files/${file}`, key.token);
    await documented(404, 'GET', `${prefix}/files/${id()}`, key.token);
    await documented(200, 'GET', `${prefix}/files/${file}/history`, key.token);
    await documented(200, 'GET', `${prefix}/chunks/${chunk}`, key.token);
    await documented(404, 'GET', `${prefix}/chunks/${id()}`, key.token);
    await documented(204, 'PUT', `${prefix}/files/${file}/versioned`, token, { versioned: false });
    await documented(204, 'DELETE', `${prefix}/files/${file}/history`, token);
    if (prefix) return;
    const secret = id();
    const share = { shareId: createHash('sha256').update(secret).digest('base64url'), info: 'eA', content: 'eA', chunks: [chunk], expiresAt: null };
    await documented(201, 'POST', '/shares', token, share);
    await documented(409, 'POST', '/shares', token, share);
    await documented(200, 'GET', '/shares', token);
    await documented(200, 'GET', '/shared', secret);
    await documented(200, 'GET', `/shared/chunks/${chunk}`, secret);
    await documented(204, 'DELETE', `/shares/${share.shareId}`, token);
    await documented(404, 'GET', '/shared', secret);
  }
  await files('');
  await documented(200, 'GET', '/usage', key.token);
  await documented(204, 'DELETE', '/history', token);

  const folderId = hex();
  const folder = { folderId, memberId: hex(), sealed: 'eA', encName: 'eA' };
  await documented(201, 'POST', '/folders', token, folder);
  await documented(409, 'POST', '/folders', token, folder);
  await documented(200, 'GET', '/folders', key.token);
  await documented(204, 'PUT', `/folders/${folderId}`, token, { before: 'eA', sealed: 'eQ', encName: 'eA' });
  await documented(200, 'GET', '/changes?since=0&folders=', key.token);
  await files(`/folders/${folderId}`);

  const link = id();
  const other = await newVault();
  await documented(403, 'GET', `/folders/${folderId}/changes`, other.token);
  await documented(201, 'POST', `/folders/${folderId}/invites`, token, { token: link, box: 'eA', days: 7 });
  await documented(200, 'POST', '/folder-invites', other.token, { token: link });
  await documented(404, 'POST', '/folder-invites', other.token, { token: id() });
  await documented(201, 'PUT', '/folder-invites', other.token, { token: link, memberId: hex(), sealed: 'eA', encName: 'eA' });
  await documented(403, 'POST', `/folders/${folderId}/invites`, other.token, { token: id(), box: 'eA', days: 7 });
  const email = await documented(201, 'POST', `/folders/${folderId}/invites`, token, { email: 'x@example.org', server: base.replace('/v1', '') });
  await documented(204, 'DELETE', `/folders/${folderId}/invites/${email.id}`, token);
  await documented(201, 'POST', `/folders/${folderId}/invites`, token, { email: 'y@example.org', server: base.replace('/v1', '') });
  const third = await newVault();
  const accepted = sink.messages.map(({ text }) => /#m\.([\w-]{43})/.exec(text)?.[1]).filter(Boolean).at(-1)!;
  const publicKey = Buffer.concat([Buffer.from([4]), randomBytes(64)]).toString('base64url');
  const memberId = hex();
  await documented(201, 'PUT', '/folder-invites', third.token, { token: accepted, memberId, sealed: 'eA', publicKey });
  await documented(200, 'GET', `/folders/${folderId}/members`, token);
  await documented(204, 'PUT', `/folders/${folderId}/members/${memberId}`, token, { publicKey, grant: 'eA' });
  await documented(200, 'GET', '/folders', third.token);
  await documented(204, 'DELETE', `/folders/${folderId}/members/${memberId}`, token);
  await documented(204, 'DELETE', `/folders/${folderId}`, token);

  await documented(204, 'DELETE', `/devices/${second.deviceId}`, token);
  await documented(404, 'DELETE', `/devices/${second.deviceId}`, token);
  await documented(204, 'DELETE', '/vault', token, { vaultId });
  await documented(401, 'GET', '/key', key.token);

  assert.deepEqual(operations.map(({ method, path }) => `${method} ${path}`).filter((name) => !done.has(name)), []);
});

test('a key can do what the documentation says, and nothing else', async () => {
  const { token } = await newVault();
  for (const access of ['read', 'write'] as const) {
    const key = await newKey(token, access);
    for (const { method, path, access: needed } of operations) {
      if (needed === 'public') continue;
      const real = path.replace(/\{(\w+)\}/g, (_, name: string) => (['fileId', 'chunkId', 'shareId'].includes(name) ? id() : hex()));
      const { json } = await call(method, real, key.token, method === 'GET' ? undefined : {});
      const isAllowed = needed === 'read' || needed === access;
      assert.equal(json.error === 'not-allowed', !isAllowed, `${access} key: ${method} ${path}`);
    }
    for (const [method, path] of [['PATCH', '/changes'], ['GET', '/new'], ['GET', '/keys'], ['GET', `/folders/${hex()}/files`]]) {
      assert.equal((await call(method!, path!, key.token)).json.error, 'not-allowed', path);
    }
  }
});

test('a key ends when it expires, or is removed', async () => {
  const { vaultId, token } = await newVault();
  assert.equal((await call('POST', '/keys', token, { deviceId: hex(), encName: 'eA', access: 'read', expiresAt: 1 })).json.detail, 'expiresAt');
  const short = await newKey(token, 'read', Date.now() + 300);
  const long = await newKey(token, 'read');
  assert.match(long.token, /^antasync_[\w-]{43}$/);
  assert.equal((await call('GET', '/key', short.token)).json.vaultId, vaultId);
  const keys = (await call('GET', '/devices', token)).json.devices.filter((d: any) => d.access);
  const wasUsed = (deviceId: string): boolean => keys.some((d: any) => d.deviceId === deviceId && d.lastSeen > d.createdAt);
  assert.deepEqual([short, long].map((key) => wasUsed(key.deviceId)), [true, false], 'the first use shows at once');
  // The operator only counts real devices.
  assert.equal((await store.describeVaults([vaultId]))[0]!.devices, 1);
  await new Promise((done) => setTimeout(done, 310));
  assert.equal((await call('GET', '/key', short.token)).status, 401);
  const { devices } = (await call('GET', '/devices', token)).json;
  assert.deepEqual(new Set(devices.map((d: any) => d.access)), new Set([null, 'read']));
  await store.cleanup(HOUR, HOUR);
  assert.equal((await call('GET', '/key', long.token)).status, 200);

  const waiting = call('GET', '/changes?since=0&wait=1', long.token);
  assert.equal((await call('DELETE', `/devices/${long.deviceId}`, token)).status, 204);
  assert.equal((await waiting).status, 401);

  const own = await newKey(token, 'read');
  assert.equal((await call('DELETE', `/devices/${own.deviceId}`, own.token)).status, 204);
  assert.equal((await call('GET', '/key', own.token)).status, 401);
});

test('the keys of a device go with it, also when it removes itself', async () => {
  const { vaultId, token } = await newVault();
  const join = async (): Promise<{ deviceId: string; token: string }> => {
    const { invite } = (await call('POST', '/invites', token)).json;
    return (await call('POST', '/join', undefined, { invite, vaultId, deviceId: hex(), encName: 'eA' })).json;
  };
  const [thief, friend] = [await join(), await join()];
  const [stolen, kept, own] = [await newKey(thief.token, 'write'), await newKey(friend.token, 'read'), await newKey(token, 'read')];
  const statusOf = async (key: { token: string }): Promise<number> => (await call('GET', '/key', key.token)).status;

  // Removing a key leaves the pairing codes alone.
  const { invite } = (await call('POST', '/invites', token)).json;
  assert.equal((await call('DELETE', `/devices/${own.deviceId}`, own.token)).status, 204);
  assert.equal((await call('POST', '/join', undefined, { invite, vaultId, deviceId: hex(), encName: 'eA' })).status, 201);

  assert.equal((await call('DELETE', `/devices/${thief.deviceId}`, token)).status, 204);
  assert.equal((await call('DELETE', `/devices/${friend.deviceId}`, friend.token)).status, 204);
  assert.deepEqual([await statusOf(stolen), await statusOf(kept)], [401, 401]);
});

test('all versions of a file can be listed, however many there are', async () => {
  const { token } = await newVault();
  const file = id();
  for (let baseRev = 0; baseRev < 105; baseRev++) await call('PUT', `/files/${file}`, token, { baseRev, meta: 'eA', chunks: [] });
  const revs = async (query: string): Promise<number[]> => (await call('GET', `/files/${file}/history${query}`, token)).json.versions.map((v: any) => v.rev);
  const newest = await revs('');
  assert.deepEqual([newest.length, newest[0], newest.at(-1)], [100, 105, 6]);
  assert.deepEqual(await revs('?before=6'), [5, 4, 3, 2, 1]);
  assert.deepEqual(await revs('?before=1'), []);
  assert.equal((await call('GET', `/files/${file}/history?before=x`, token)).status, 400);
});

test('a vault has only so many keys, and only its devices create them', async () => {
  const { vaultId, deviceId, token } = await newVault();
  const key = { encName: 'eA', access: 'read', expiresAt: null } as const;
  const results = await Promise.all(Array.from({ length: 52 }, () => store.createKey(vaultId, deviceId, { ...key, deviceId: hex() })));
  assert.equal(results.filter((result) => result === 'too-many').length, 2);
  assert.equal((await call('POST', '/keys', token, { ...key, deviceId: hex() })).json.error, 'too-many');
  const other = await newVault();
  assert.equal(await store.createKey(other.vaultId, deviceId, { ...key, deviceId: hex() }), 'no-device');
});

test('a key that sends too many requests has to wait, but nobody else', async () => {
  const { token } = await newVault();
  const [a, b] = [await newKey(token, 'read'), await newKey(token, 'read')];
  const answers = await Promise.all(Array.from({ length: LIMIT + 5 }, () => call('GET', '/key', a.token)));
  const refused = answers.find(({ status }) => status === 429)!;
  assert.equal(refused.json.error, 'too-many-requests');
  const wait = Number(refused.headers.get('retry-after'));
  assert.ok(wait >= 1 && wait <= 60);
  // Also in the middle of an upload, the answer arrives.
  const uploads = await Promise.all(Array.from({ length: 10 }, () => call('PUT', `/chunks/${id()}`, a.token, randomBytes(4 * 1024 * 1024))));
  assert.deepEqual(new Set(uploads.map(({ status }) => status)), new Set([429]));
  assert.equal((await call('GET', '/key', b.token)).status, 200);
  assert.equal((await call('GET', '/usage', token)).status, 200);
});
