import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { mkdtempSync, readdirSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { createApp, MAX_CHUNK_BYTES } from '../src/app.ts';
import { Store } from '../src/store.ts';

const SETUP = 'setup-token-for-the-tests';
const id = (): string => randomBytes(32).toString('base64url');
const vault = (): string => randomBytes(16).toString('hex');

let dir: string;
let store: Store;
let server: Server;
let base: string;

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-'));
  store = await Store.open(dir, process.env['TEST_DATABASE_URL']);
  server = createServer(createApp(store, SETUP).handler);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  await store.close();
  rmSync(dir, { recursive: true });
});

async function call(method: string, path: string, token?: string, body?: object | Buffer): Promise<{ status: number; json: any }> {
  const res = await fetch(base + path, {
    method,
    headers: token ? { authorization: `Bearer ${token}` } : {},
    ...(body && { body: Buffer.isBuffer(body) ? new Uint8Array(body) : JSON.stringify(body) }),
  });
  const raw = await res.text();
  return { status: res.status, json: res.headers.get('content-type') === 'application/json' ? JSON.parse(raw) : raw };
}

async function newVault(): Promise<{ vaultId: string; token: string; deviceId: string }> {
  const vaultId = vault();
  const { status, json } = await call('POST', '/vaults', SETUP, { vaultId, encName: 'bmFtZQ' });
  assert.equal(status, 201);
  return { vaultId, ...json };
}

test('only the setup token creates vaults, and a vault only once', async () => {
  const body = { vaultId: vault(), encName: 'eA' };
  assert.equal((await call('POST', '/vaults', 'wrong', body)).status, 401);
  assert.equal((await call('POST', '/vaults', undefined, body)).status, 401);
  assert.equal((await call('POST', '/vaults', SETUP, body)).status, 201);
  assert.equal((await call('POST', '/vaults', SETUP, body)).status, 409);
});

test('an invite works once and only for its vault', async () => {
  const a = await newVault();
  const b = await newVault();
  const { json } = await call('POST', '/invites', a.token);
  const join = (vaultId: string) => call('POST', '/join', undefined, { invite: json.invite, vaultId, encName: 'eA' });
  assert.equal((await join(b.vaultId)).status, 403);
  assert.equal((await join(a.vaultId)).status, 201);
  assert.equal((await join(a.vaultId)).status, 403);

  const expired = await store.createInvite(a.vaultId, -1);
  assert.equal(await store.redeemInvite(expired.invite, a.vaultId, 'eA'), undefined);
});

test('a removed device loses access', async () => {
  const a = await newVault();
  assert.equal((await call('GET', '/devices', a.token)).json.devices.length, 1);
  assert.equal((await call('DELETE', `/devices/${a.deviceId}`, a.token)).status, 204);
  assert.equal((await call('GET', '/devices', a.token)).status, 401);
});

test('commits are compare-and-swap and need their chunks', async () => {
  const { token } = await newVault();
  const file = id();
  const chunk = id();
  const commit = (baseRev: number, chunks: string[]) => call('PUT', `/files/${file}`, token, { baseRev, meta: 'bWV0YQ', chunks });

  const missing = await commit(0, [chunk]);
  assert.equal(missing.status, 422);
  assert.deepEqual(missing.json.missing, [chunk]);

  const data = randomBytes(1000);
  assert.equal((await call('PUT', `/chunks/${chunk}`, token, data)).status, 204);
  assert.deepEqual((await call('POST', '/chunks/missing', token, { ids: [chunk] })).json.missing, []);
  assert.deepEqual((await commit(0, [chunk, chunk])).json, { rev: 1, seq: 1 });

  const conflict = await commit(0, []);
  assert.equal(conflict.status, 409);
  assert.equal(conflict.json.rev, 1);
  assert.deepEqual((await commit(1, [])).json, { rev: 2, seq: 2 });

  const changes = (await call('GET', '/changes?since=0', token)).json;
  assert.deepEqual(changes.changes.map((c: any) => [c.fileId, c.rev]), [[file, 2]]);
  assert.equal(changes.cursor, 2);
  assert.deepEqual((await call('GET', `/files/${file}`, token)).json, { fileId: file, rev: 2, seq: 2, meta: 'bWV0YQ' });
  assert.equal((await call('GET', `/files/${id()}`, token)).status, 404);
  assert.deepEqual((await call('GET', `/files/${file}/history`, token)).json.versions.map((v: any) => v.rev), [2, 1]);
});

test('vaults are isolated from each other', async () => {
  const a = await newVault();
  const b = await newVault();
  const chunk = id();
  const file = id();
  await call('PUT', `/chunks/${chunk}`, a.token, randomBytes(100));
  await call('PUT', `/files/${file}`, a.token, { baseRev: 0, meta: 'eA', chunks: [chunk] });
  assert.equal((await call('GET', `/chunks/${chunk}`, b.token)).status, 404);
  assert.deepEqual((await call('GET', '/changes', b.token)).json.changes, []);
  assert.deepEqual((await call('GET', `/files/${file}/history`, b.token)).json.versions, []);
  assert.equal((await call('DELETE', `/devices/${a.deviceId}`, b.token)).status, 404);
});

test('rejects malformed ids and oversized chunks', async () => {
  const { token } = await newVault();
  assert.equal((await call('GET', '/chunks/..%2F..%2Fantasync.db', token)).status, 400);
  assert.equal((await call('PUT', '/files/short', token, { baseRev: 0, meta: 'eA', chunks: [] })).status, 400);
  assert.equal((await call('GET', '/changes?since=-1', token)).status, 400);
  const tooBig = await call('PUT', `/chunks/${id()}`, token, Buffer.alloc(MAX_CHUNK_BYTES + 1)).catch(() => undefined);
  assert.ok(tooBig === undefined || tooBig.status === 413);
});

test('a waiting change request ends as soon as a file changes', async () => {
  const { token } = await newVault();
  const started = Date.now();
  const waiting = call('GET', '/changes?since=0&wait=20', token);
  await new Promise((done) => setTimeout(done, 100));
  await call('PUT', `/files/${id()}`, token, { baseRev: 0, meta: 'eA', chunks: [] });
  assert.equal((await waiting).json.changes.length, 1);
  assert.ok(Date.now() - started < 5000);
});

test('long change lists come in pages', async () => {
  const { vaultId, token } = await newVault();
  for (let i = 0; i < 501; i++) await store.commit(vaultId, id(), 0, 'eA', []);
  const first = (await call('GET', '/changes?since=0', token)).json;
  assert.deepEqual([first.changes.length, first.more, first.cursor], [500, true, 500]);
  const second = (await call('GET', '/changes?since=500', token)).json;
  assert.deepEqual([second.changes.length, second.more, second.cursor], [1, false, 501]);
});

test('a chunk whose file is lost can be uploaded again', async () => {
  const { vaultId, token } = await newVault();
  const chunk = id();
  await call('PUT', `/chunks/${chunk}`, token, randomBytes(100));
  rmSync(join(dir, 'chunks', vaultId), { recursive: true });
  assert.equal((await call('GET', `/chunks/${chunk}`, token)).status, 404);
  assert.deepEqual((await call('POST', '/chunks/missing', token, { ids: [chunk] })).json.missing, [chunk]);
  await call('PUT', `/chunks/${chunk}`, token, randomBytes(100));
  assert.equal((await call('GET', `/chunks/${chunk}`, token)).status, 200);
});

test('cleanup keeps current versions and drops old ones with their chunks', async () => {
  const { vaultId } = await newVault();
  const [oldChunk, newChunk, file] = [id(), id(), id()];
  await store.putChunk(vaultId, oldChunk, randomBytes(50));
  await store.putChunk(vaultId, newChunk, randomBytes(50));
  await store.commit(vaultId, file, 0, 'eA', [oldChunk]);
  await store.commit(vaultId, file, 1, 'eA', [newChunk]);

  await store.cleanup(60_000, 0);
  assert.ok(await store.hasChunk(vaultId, oldChunk), 'still within the retention');
  await store.cleanup(-1, -1);
  assert.equal(await store.hasChunk(vaultId, oldChunk), false);
  assert.ok(await store.hasChunk(vaultId, newChunk));
  const files = readdirSync(join(dir, 'chunks', vaultId), { recursive: true }).map(String);
  assert.ok(files.some((f) => f.endsWith(newChunk)) && !files.some((f) => f.endsWith(oldChunk)));
  assert.deepEqual((await store.history(vaultId, file)).map((v) => v.rev), [2]);
});

test('of concurrent commits on the same version exactly one wins, and the others take turns', async () => {
  const { vaultId, token } = await newVault();
  const chunks = Array.from({ length: 20 }, id);
  for (const chunk of chunks) await store.putChunk(vaultId, chunk, randomBytes(50));
  const file = id();
  const same = await Promise.all(Array.from({ length: 10 }, () => store.commit(vaultId, file, 0, 'eA', chunks)));
  assert.equal(same.filter((r) => r.status === 'ok').length, 1);
  assert.equal(same.filter((r) => r.status === 'conflict').length, 9);

  const others = await Promise.all(Array.from({ length: 30 }, () => store.commit(vaultId, id(), 0, 'eA', chunks.toReversed())));
  assert.ok(others.every((r) => r.status === 'ok'));
  const { json } = await call('GET', '/changes?since=0', token);
  assert.deepEqual(json.changes.map((c: { seq: number }) => c.seq), Array.from({ length: 31 }, (_, i) => i + 1));
});

test('cleanup and uploads of the same chunk do not get in each other\'s way', async () => {
  const { vaultId } = await newVault();
  const chunk = id();
  for (let i = 0; i < 20; i++) {
    await Promise.all([store.putChunk(vaultId, chunk, randomBytes(50)), store.cleanup(60_000, -1)]);
    const opened = await store.openChunk(vaultId, chunk);
    assert.equal(opened !== undefined, await store.hasChunk(vaultId, chunk));
    await opened?.file.close();
  }
});

test('ids differ by case', async () => {
  const { vaultId } = await newVault();
  const lower = 'a'.repeat(43);
  await store.putChunk(vaultId, lower, randomBytes(50));
  assert.deepEqual(await store.missingChunks(vaultId, [lower, lower.toUpperCase()]), [lower.toUpperCase()]);
});

test('deleting a vault leaves nothing behind and does not touch others', async () => {
  const a = await newVault();
  const b = await newVault();
  const chunk = id();
  for (const v of [a, b]) {
    await store.putChunk(v.vaultId, chunk, randomBytes(50));
    await store.commit(v.vaultId, id(), 0, 'eA', [chunk]);
  }
  const { json } = await call('POST', '/invites', a.token);
  const waiting = call('GET', '/changes?since=1&wait=20', a.token);

  assert.equal((await call('DELETE', '/vault', a.token, { vaultId: b.vaultId })).status, 400);
  assert.equal((await call('DELETE', '/vault', undefined, { vaultId: a.vaultId })).status, 401);
  assert.equal((await call('DELETE', '/vault', a.token, { vaultId: a.vaultId })).status, 204);

  assert.equal((await waiting).status, 401);
  assert.equal((await call('GET', '/changes?since=0', a.token)).status, 401);
  assert.equal((await call('POST', '/join', undefined, { invite: json.invite, vaultId: a.vaultId, encName: 'eA' })).status, 403);
  assert.equal(await store.hasChunk(a.vaultId, chunk), false);
  assert.ok(!readdirSync(join(dir, 'chunks')).includes(a.vaultId));
  assert.ok(!(await store.listVaults()).includes(a.vaultId));
  assert.equal(await store.deleteVault(a.vaultId), false);

  assert.equal((await call('GET', '/changes?since=0', b.token)).json.changes.length, 1);
  assert.equal((await call('GET', `/chunks/${chunk}`, b.token)).status, 200);
});

test('uploads during the deletion of a vault leave no files behind', async () => {
  const { vaultId } = await newVault();
  const uploads = Array.from({ length: 30 }, () => store.putChunk(vaultId, id(), randomBytes(50)));
  const commits = Array.from({ length: 5 }, () => store.commit(vaultId, id(), 0, 'eA', []));
  // Whatever comes too late is refused.
  await Promise.all([store.deleteVault(vaultId), Promise.allSettled([...uploads, ...commits])]);
  await store.cleanup(60_000, 60_000);
  assert.ok(!readdirSync(join(dir, 'chunks')).includes(vaultId));
});
