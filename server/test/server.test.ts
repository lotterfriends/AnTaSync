import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { cpSync, mkdtempSync, readdirSync, renameSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { after, before, test } from 'node:test';
import { createApp, MAX_CHUNK_BYTES } from '../src/app.ts';
import { QuotaError, Store, UserLimitError } from '../src/store.ts';

const HOUR = 60 * 60 * 1000;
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
  const { status, json } = await call('POST', '/vaults', SETUP, { vaultId, deviceId: vault(), encName: 'bmFtZQ' });
  assert.equal(status, 201);
  return { vaultId, ...json };
}

test('only the setup token creates vaults, and a vault only once', async () => {
  const body = { vaultId: vault(), deviceId: vault(), encName: 'eA' };
  assert.equal((await call('POST', '/vaults', 'wrong', body)).status, 401);
  assert.equal((await call('POST', '/vaults', undefined, body)).status, 401);
  assert.equal((await call('POST', '/vaults', SETUP, body)).status, 201);
  assert.equal((await call('POST', '/vaults', SETUP, body)).status, 409);
});

test('an invite works once and only for its vault', async () => {
  const a = await newVault();
  const b = await newVault();
  const { json } = await call('POST', '/invites', a.token);
  const join = (vaultId: string) => call('POST', '/join', undefined, { invite: json.invite, vaultId, deviceId: vault(), encName: 'eA' });
  assert.equal((await join(b.vaultId)).status, 403);
  assert.equal((await join(a.vaultId)).status, 201);
  assert.equal((await join(a.vaultId)).status, 403);

  const expired = await store.createInvite(a.vaultId, -1);
  assert.equal(await store.redeemInvite(expired!.invite, a.vaultId, vault(), 'eA'), undefined);
});

test('a removed device loses access', async () => {
  const a = await newVault();
  assert.equal((await call('GET', '/devices', a.token)).json.devices.length, 1);
  assert.equal((await call('DELETE', `/devices/${a.deviceId}`, a.token)).status, 204);
  assert.equal((await call('GET', '/devices', a.token)).status, 401);
});

test('removing a device withdraws the open invites', async () => {
  const a = await newVault();
  const join = async (token: string) => {
    const { json } = await call('POST', '/invites', token);
    return { invite: json.invite, vaultId: a.vaultId, deviceId: vault(), encName: 'eA' };
  };
  const thief = await call('POST', '/join', undefined, await join(a.token));
  const wayBack = await join(thief.json.token);
  assert.equal((await call('DELETE', `/devices/${thief.json.deviceId}`, a.token)).status, 204);
  assert.equal((await call('POST', '/join', undefined, wayBack)).status, 403);
  assert.equal(await store.createInvite(a.vaultId, 1000, thief.json.deviceId), undefined);
});

test('a device id is only given once, and a refused one does not use up the invite', async () => {
  const a = await newVault();
  const { json } = await call('POST', '/invites', a.token);
  const body = { invite: json.invite, vaultId: a.vaultId, encName: 'eA' };
  assert.equal((await call('POST', '/join', undefined, body)).status, 400);
  const taken = await call('POST', '/join', undefined, { ...body, deviceId: a.deviceId });
  assert.deepEqual([taken.status, taken.json.error], [409, 'device-exists']);
  const deviceId = vault();
  assert.equal((await call('POST', '/join', undefined, { ...body, deviceId })).json.deviceId, deviceId);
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

test('a file without versioning only keeps the current version, and its last content after a deletion', async () => {
  const { vaultId, token } = await newVault();
  const [file, shared, ...chunks] = Array.from({ length: 6 }, id) as [string, string, ...string[]];
  for (const chunk of [shared, ...chunks]) await store.putChunk(vaultId, chunk, randomBytes(1000));
  const commit = (baseRev: number, chunks: string[]) => call('PUT', `/files/${file}`, token, { baseRev, meta: 'eA', chunks });
  const set = async (versioned: unknown) => (await call('PUT', `/files/${file}/versioned`, token, { versioned })).status;
  const history = async () => {
    const { versions, versioned } = (await call('GET', `/files/${file}/history`, token)).json;
    return [versioned, ...versions.map((v: any) => v.rev)];
  };
  const held = () => Promise.all([shared, ...chunks].map((chunk) => store.hasChunk(vaultId, chunk)));
  // Chunks marked in this very moment stay for the cleanup.
  const tick = () => new Promise((done) => setTimeout(done, 5));

  assert.equal(await set(false), 404);
  await commit(0, [shared, chunks[0]!]);
  await commit(1, [shared, chunks[1]!]);
  assert.deepEqual(await history(), [true, 2, 1]);
  assert.equal(await set('no'), 400);

  await tick();
  assert.equal(await set(false), 204);
  assert.deepEqual(await history(), [false, 2]);
  assert.deepEqual(await held(), [true, false, true, true, true]);
  const { used } = await store.usage(vaultId);
  await tick();
  await commit(2, [shared, chunks[2]!]);
  assert.deepEqual(await history(), [false, 3]);
  assert.deepEqual(await held(), [true, false, false, true, true]);
  assert.equal((await store.usage(vaultId)).used, used - 1000, 'the room is free at once');

  await commit(3, []);
  await commit(4, []);
  assert.deepEqual(await history(), [false, 5, 3], 'the last content can be restored');
  assert.equal(await set(false), 204);
  assert.deepEqual(await history(), [false, 5, 3]);
  assert.ok(await store.hasChunk(vaultId, chunks[2]!));

  await commit(5, [chunks[3]!]);
  assert.deepEqual(await history(), [false, 6], 'also after a deletion');
  assert.equal(await set(true), 204);
  await commit(6, [chunks[3]!]);
  assert.deepEqual(await history(), [true, 7, 6]);
});

test('a chunk moves from a file without versioning to another one', async () => {
  const { vaultId } = await newVault();
  for (let i = 0; i < 20; i++) {
    const [log, rotated, old, next] = [id(), id(), id(), id()];
    for (const chunk of [old, next]) await store.putChunk(vaultId, chunk, randomBytes(50));
    await store.commit(vaultId, log, 0, 'eA', [old]);
    await store.setVersioned(vaultId, log, false);
    const [, moved] = await Promise.all([
      store.commit(vaultId, log, 1, 'eA', [next]),
      store.commit(vaultId, rotated, 0, 'eA', [old]),
    ]);
    assert.equal(moved.status === 'ok', await store.hasChunk(vaultId, old), 'what a version refers to is there');
  }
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
  assert.equal((await call('POST', '/join', undefined, { invite: json.invite, vaultId: a.vaultId, deviceId: vault(), encName: 'eA' })).status, 403);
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

/** Runs `work` with an SQLite store of its own, whatever database the other tests use. */
async function withStore<T>(folder: string, work: (own: Store) => Promise<T>): Promise<T> {
  const own = await Store.open(folder, undefined, 1000);
  try {
    return await work(own);
  } finally {
    await own.close();
  }
}

test('a database that does not belong to the data folder is refused, and no chunk is lost', async (t) => {
  const folder = mkdtempSync(join(tmpdir(), 'antasync-'));
  const other = mkdtempSync(join(tmpdir(), 'antasync-'));
  t.after(() => [folder, other].forEach((d) => rmSync(d, { recursive: true })));
  const [vaultId, chunk] = [vault(), id()];
  await withStore(folder, async (own) => {
    await own.createVault(vaultId, vault(), 'eA');
    await own.putChunk(vaultId, chunk, randomBytes(50));
  });

  renameSync(join(folder, 'antasync.db'), join(other, 'antasync.db'));
  await assert.rejects(Store.open(folder), /does not belong/, 'empty database, full folder');
  await assert.rejects(Store.open(other), /does not belong/, 'full database, empty folder');
  rmSync(join(folder, 'antasync.db'));
  renameSync(join(other, 'antasync.db'), join(folder, 'antasync.db'));
  await withStore(folder, async (own) => {
    await own.cleanup(0, 60_000);
    assert.ok(await own.openChunk(vaultId, chunk).then((c) => c?.file.close().then(() => true)));
  });
});

test('data from version 0.1, without the marks, is taken over', async (t) => {
  const folder = mkdtempSync(join(tmpdir(), 'antasync-'));
  t.after(() => rmSync(folder, { recursive: true }));
  const vaultId = vault();
  await withStore(folder, async (own) => {
    await own.createVault(vaultId, vault(), 'eA');
    await own.putChunk(vaultId, id(), randomBytes(50));
  });
  const db = new DatabaseSync(join(folder, 'antasync.db'));
  db.exec('DROP TABLE info; DROP TABLE epochs; DROP TABLE deleted_vaults; ALTER TABLE vaults DROP COLUMN quota; ALTER TABLE files DROP COLUMN versioned');
  for (const column of ['approved', 'name', 'email', 'email_confirmed', 'address']) db.exec(`ALTER TABLE vaults DROP COLUMN ${column}`);
  db.close();
  rmSync(join(folder, 'instance'));
  await withStore(folder, async (own) => {
    assert.equal((await own.commit(vaultId, id(), 0, 'eA', [])).status, 'ok');
    assert.equal((await own.changes(vaultId, 0, ''))?.changes.length, 1);
    assert.deepEqual(await own.usage(vaultId), { used: 50 + 202, old: 0, limit: 1000 });
    assert.equal((await own.describeVaults())[0]?.approved, true);
  });
});

test('a database of a newer server is refused', async (t) => {
  const folder = mkdtempSync(join(tmpdir(), 'antasync-'));
  t.after(() => rmSync(folder, { recursive: true }));
  await withStore(folder, async () => {});
  const db = new DatabaseSync(join(folder, 'antasync.db'));
  db.exec("UPDATE info SET value = '999' WHERE name = 'schema'");
  db.close();
  await assert.rejects(Store.open(folder), /newer version/);
});

test('a restored backup is noticed, even if the server has caught up since', async (t) => {
  const folder = mkdtempSync(join(tmpdir(), 'antasync-'));
  const backup = `${folder}-backup`;
  t.after(() => [folder, backup].forEach((d) => rmSync(d, { recursive: true })));
  const [vaultId, file] = [vault(), id()];
  const seen = await withStore(folder, async (own) => {
    await own.createVault(vaultId, vault(), 'eA');
    await own.commit(vaultId, file, 0, 'eA', []);
    // Made while the server runs, so that the backup already knows the epoch.
    cpSync(folder, backup, { recursive: true });
    const before = (await own.changes(vaultId, 0))!;
    await own.commit(vaultId, file, 1, 'eA', []);
    return { before, after: (await own.changes(vaultId, before.cursor, before.epoch))! };
  });
  await withStore(folder, async (own) => {
    assert.ok(await own.changes(vaultId, seen.after.cursor, seen.after.epoch), 'a restart alone changes nothing');
  });

  rmSync(folder, { recursive: true });
  cpSync(backup, folder, { recursive: true });
  await withStore(folder, async (own) => {
    for (const rev of [1, 2]) await own.commit(vaultId, file, rev, 'eQ', []);
    assert.equal(await own.changes(vaultId, seen.after.cursor, seen.after.epoch), undefined);
    assert.equal((await own.changes(vaultId, seen.before.cursor, seen.before.epoch))?.changes.length, 1);
  });
});

test('the request for changes checks the epoch', async () => {
  const { vaultId, token } = await newVault();
  assert.equal((await call('GET', '/changes?since=0&epoch=', token)).json.epoch, '');
  await store.commit(vaultId, id(), 0, 'eA', []);
  const { json } = await call('GET', '/changes?since=0', token);
  assert.match(json.epoch, /^[0-9a-f]{32}$/);
  assert.equal((await call('GET', `/changes?since=1&epoch=${json.epoch}`, token)).status, 200);
  const wrong = await call('GET', `/changes?since=1&epoch=${vault()}`, token);
  assert.deepEqual([wrong.status, wrong.json.error], [409, 'rolled-back']);
});

test('a full vault takes no more content until something is deleted', async () => {
  const { vaultId, token } = await newVault();
  const usage = async () => (await call('GET', '/usage', token)).json;
  const put = (chunk: string, size: number) => call('PUT', `/chunks/${chunk}`, token, randomBytes(size));
  const commit = async (file: string, baseRev: number, chunks: string[]) =>
    (await call('PUT', `/files/${file}`, token, { baseRev, meta: 'eA', chunks })).status;
  const [withChunk, without] = [2 + 200 + 150, 2 + 200];
  assert.deepEqual(await usage(), { used: 0, old: 0, limit: null });
  assert.equal((await call('POST', '/chunks/missing', token, { ids: [] })).json.free, null);

  assert.equal(await store.setQuota(vaultId, 2000), true);
  assert.equal(await store.setQuota(vault(), 2000), false);
  const [first, second, file, renamed] = [id(), id(), id(), id()];
  assert.equal((await put(first, 600)).status, 204);
  assert.equal((await put(first, 600)).status, 204, 'the same chunk again takes no more room');
  assert.equal(await commit(file, 0, [first]), 200);
  const free = 2000 - 600 - withChunk;
  assert.deepEqual(await usage(), { used: 2000 - free, old: 0, limit: 2000 });
  assert.deepEqual((await call('POST', '/chunks/missing', token, { ids: [second] })).json, { missing: [second], free });

  const refused = await put(second, free + 1);
  assert.deepEqual([refused.status, refused.json.error], [507, 'quota-exceeded']);
  assert.equal(await store.hasChunk(vaultId, second), false);
  assert.equal((await put(second, free)).status, 204);

  // Renaming and deleting get through. The room is there once the old versions are gone.
  assert.equal(await commit(file, 1, []), 200);
  assert.equal(await commit(renamed, 0, [first]), 200);
  assert.equal(await commit(renamed, 1, []), 200);
  assert.deepEqual(await usage(), { used: 2000 + 2 * without + withChunk, old: 600 + 2 * withChunk, limit: 2000 });
  assert.equal((await call('DELETE', '/history', token)).status, 204);
  assert.deepEqual(await usage(), { used: free + 2 * without, old: 0, limit: 2000 });
  assert.equal(await store.hasChunk(vaultId, first), false);
  assert.ok(await store.hasChunk(vaultId, second), 'an unfinished upload stays');
  assert.deepEqual((await store.history(vaultId, file)).map((v) => v.rev), [2]);

  await store.deleteOldVersions(vaultId, -1);
  assert.equal(await store.hasChunk(vaultId, second), false, 'unless it was given up');
  await store.setQuota(vaultId, null);
  assert.equal((await usage()).limit, null);
});

test('all vaults together stay within the limit of the server', async () => {
  const [a, b] = [await newVault(), await newVault()];
  let before = 0;
  for (const { used } of await store.describeVaults()) before += used;
  await store.setServerLimits({ users: null, storage: before + 1000 });
  try {
    // At the same time, from both.
    let refused = 0;
    const uploads = Array.from({ length: 10 }, (_, i) =>
      store.putChunk((i % 2 ? a : b).vaultId, id(), randomBytes(300)).catch((error: unknown) => {
        assert.ok(error instanceof QuotaError);
        refused++;
      }),
    );
    await Promise.all(uploads);
    assert.equal(refused, 7);
    assert.equal((await call('POST', '/chunks/missing', a.token, { ids: [] })).json.free, 100);
    const { status, json } = await call('PUT', `/chunks/${id()}`, a.token, randomBytes(101));
    assert.deepEqual([status, json.error], [507, 'quota-exceeded']);

    // Deleting has to work on a full server, and makes room for others. So does sending a chunk again.
    const known = id();
    await store.putChunk(a.vaultId, known, randomBytes(50));
    await store.setServerLimits({ users: null, storage: 1 });
    await store.putChunk(a.vaultId, known, randomBytes(50));
    assert.equal((await store.commit(a.vaultId, id(), 0, 'eA', [])).status, 'ok');
    assert.equal(await store.free(b.vaultId), 0);
    // But not without end, even without a limit for the vault.
    const commit = () => store.commit(b.vaultId, id(), 0, 'e'.repeat(1_000_000), []);
    for (let n = 0; n < 15; n++) await commit();
    await assert.rejects(commit, QuotaError);
    await store.deleteVault(b.vaultId);
    await store.setServerLimits({ users: null, storage: before + 1000 });
    await store.deleteVault(a.vaultId);
    assert.equal(await store.free((await newVault()).vaultId), 1000);
  } finally {
    await store.setServerLimits({ users: null, storage: null });
  }
});

test('new users at the same time do not share the last place', async () => {
  const taken = (await store.listVaults()).length + (await store.listInvitations()).filter((i) => i.expiresAt > Date.now()).length;
  await store.setServerLimits({ users: taken + 1, storage: null });
  try {
    const results = await Promise.allSettled(Array.from({ length: 5 }, () => store.createVault(vault(), vault(), 'eA')));
    assert.equal(results.filter(({ status }) => status === 'fulfilled').length, 1);
    for (const result of results) assert.ok(result.status === 'fulfilled' || result.reason instanceof UserLimitError, String((result as any).reason));
  } finally {
    await store.setServerLimits({ users: null, storage: null });
  }
});

test('versions cannot be used to get around the limit', async () => {
  const { vaultId } = await newVault();
  await store.setQuota(vaultId, 1000);
  const commits = async (meta: string, chunks: string[]) => {
    for (let n = 0; n < 1000; n++) {
      try {
        await store.commit(vaultId, id(), 0, meta, chunks);
      } catch (error) {
        assert.ok(error instanceof QuotaError);
        return n;
      }
    }
    return Infinity;
  };
  assert.equal(await commits('e'.repeat(1_000_000), []), 15);

  const other = await newVault();
  await store.setQuota(other.vaultId, 1_000_000);
  const chunks = Array.from({ length: 1500 }, id);
  for (const chunk of chunks) await store.putChunk(other.vaultId, chunk, randomBytes(29));
  const before = (await store.usage(other.vaultId)).used;
  await store.commit(other.vaultId, id(), 0, 'eA', chunks);
  assert.equal((await store.usage(other.vaultId)).used, before + 202 + 1500 * 150);
});

test('old versions leave the chunks that the current ones share', async () => {
  const { vaultId } = await newVault();
  const [shared, old, file] = [id(), id(), id()];
  for (const chunk of [shared, old]) await store.putChunk(vaultId, chunk, randomBytes(100));
  await store.commit(vaultId, file, 0, 'eA', [shared, old]);
  await store.commit(vaultId, file, 1, 'eA', [shared]);
  assert.equal((await store.usage(vaultId)).old, 100 + 202 + 2 * 150);
  await store.deleteOldVersions(vaultId);
  assert.deepEqual(await store.missingChunks(vaultId, [shared, old]), [old]);
  assert.equal((await store.usage(vaultId)).used, 100 + 202 + 150);
});

test('uploads at the same time do not get past the limit together, even while it is counted anew', async () => {
  const { vaultId } = await newVault();
  await store.setQuota(vaultId, 1000);
  const uploads: Promise<unknown>[] = [];
  for (let i = 0; i < 20; i++) {
    uploads.push(
      store.putChunk(vaultId, id(), randomBytes(300)).catch((error: unknown) => assert.ok(error instanceof QuotaError)),
    );
    if (i % 3 === 0) await store.deleteOldVersions(vaultId);
  }
  await Promise.all(uploads);
  await store.cleanup(60_000, 60_000);
  const { used } = await store.usage(vaultId);
  assert.ok(used === 900 || used === 600, `${used}`);
  await store.cleanup(60_000, -1);
  assert.equal((await store.usage(vaultId)).used, 0);
});

test('the operator can note down whom a vault belongs to, and lock it', async () => {
  const { vaultId, token } = await newVault();
  const info = async () => (await store.describeVaults()).find((v) => v.vaultId === vaultId)!;
  const { createdAt, lastSeen, ...fresh } = await info();
  assert.ok(createdAt > 0 && lastSeen! >= createdAt);
  assert.deepEqual(fresh, { vaultId, approved: true, name: '', email: '', emailConfirmed: null, note: '', devices: 1, used: 0, quota: null });
  const changes = { approved: false, name: 'Zoë 🏠', email: 'zoe@example.org', note: 'Köln\n東京', quota: 5e12 };
  assert.equal(await store.updateVault(vaultId, changes), true);
  assert.deepEqual(await info(), { ...fresh, createdAt, lastSeen, ...changes });
  assert.equal((await store.authenticate(token))?.approved, false);
  assert.equal(await store.updateVault(vaultId, { quota: null }), true);
  assert.deepEqual([(await info()).quota, (await info()).name], [null, 'Zoë 🏠']);
  assert.equal(await store.updateVault(vault(), changes), false);
});

test('settings and passkeys of the operator', async () => {
  await store.changeSettings({ 'test-a': '001', 'test-b': 'x'.repeat(64) });
  assert.equal(await store.advanceSetting('test-a', '001'), false);
  assert.equal(await store.advanceSetting('test-a', '002'), true);
  await store.changeSettings({ 'test-b': undefined });
  assert.deepEqual([await store.setting('test-a'), await store.setting('test-b')], ['002', undefined]);
  await store.changeSettings({ 'test-a': undefined });

  const passkey = { credentialId: randomBytes(1000).toString('base64url'), publicKey: randomBytes(91), origin: 'https://example.org' };
  assert.equal(await store.addPasskey(passkey, 'Zoë 🔑', 'mac'), true);
  assert.equal(await store.addPasskey(passkey, 'again', 'mac'), false);
  const added = (await store.listPasskeys()).find((p) => p.credentialId === passkey.credentialId)!;
  assert.deepEqual([added.name, added.publicKey, added.origin, added.mac, added.lastUsed], ['Zoë 🔑', passkey.publicKey, passkey.origin, 'mac', null]);
  assert.equal(await store.markPasskeyUsed(added.id), true);
  assert.equal(await store.removePasskey(added.id), true);
  assert.equal(await store.removePasskey(added.id), false);
});

test('how a user signs in', async (t) => {
  const vaultId = vault();
  const email = 'login@example.org';
  const signIn = (key: string, changes = {}) =>
    store.signIn(vaultId, { keyHash: key.repeat(64), email, round: 0, isRemembered: true, ttlMs: 60_000, before: '', ...changes });
  assert.equal(await signIn('a'), undefined, 'no such vault');
  await store.createVault(vaultId, vault(), 'eA');
  await store.updateVault(vaultId, { email });
  assert.equal(await store.findLogin(vaultId), undefined);
  assert.equal(await signIn('a', { email: 'old@example.org' }), undefined, 'the address has changed');
  const started = await Promise.all(['a', 'b', 'c'].map((key) => signIn(key)));
  assert.equal(started.filter(Boolean).length, 1, 'the first key stays');
  const login = (await store.findLogin(vaultId))!;
  const key = login.keyHash![0]!;
  assert.deepEqual([login.otpSecret, login.passkeys], [undefined, []]);

  const secret = 'A'.repeat(32);
  await store.setOtp(vaultId, secret, 10);
  assert.equal(await store.useOtp(vaultId, secret, 10), false);
  assert.equal(await store.useOtp(vaultId, 'B'.repeat(32), 11), false);
  assert.equal(await store.useOtp(vaultId, secret, 11), true);
  assert.equal((await store.findLogin(vaultId))!.otpSecret, secret);
  await store.setOtp(vaultId, null);
  assert.equal(await store.useOtp(vaultId, secret, 12), false);

  const passkey = { credentialId: randomBytes(1000).toString('base64url'), publicKey: randomBytes(91), origin: 'https://example.org' };
  assert.equal(await store.addUserPasskey(vaultId, passkey, 'Zoë 🔑'), true);
  assert.equal(await store.addUserPasskey(vaultId, passkey, 'again'), false);
  const [added] = (await store.findLogin(vaultId))!.passkeys;
  assert.deepEqual([added!.name, added!.publicKey, added!.lastUsed], ['Zoë 🔑', passkey.publicKey, null]);
  assert.equal(await store.markUserPasskeyUsed(vault(), added!.id), false);
  assert.equal(await store.markUserPasskeyUsed(vaultId, added!.id), true);
  assert.equal(await store.removeUserPasskey(vault(), added!.id), false);

  const [kept, short, expired] = [
    (await signIn(key, { before: started.find(Boolean) }))!,
    (await signIn(key, { isRemembered: false }))!,
    (await signIn(key, { ttlMs: -1 }))!,
  ];
  const find = (token: string) => store.findBrowser(token, 120_000);
  assert.equal(await find(expired), undefined);
  assert.equal((await find(short))!.unlockKey, null);
  const { id: browserId, unlockKey } = (await find(kept))!;
  assert.match(unlockKey!, /^[A-Za-z0-9_-]{43}$/);
  await store.nameBrowser(browserId, 'eQ');
  const devices = await store.listDevices(vaultId);
  assert.deepEqual(devices.map(({ encName, browser }) => [encName, browser]).sort(), [['', true], ['eA', false], ['eQ', true]]);
  // Only one that is remembered stays signed in for longer than the minute.
  const later = Date.now();
  t.mock.timers.enable({ apis: ['Date'], now: later });
  const long = (await signIn(key, { ttlMs: 90_000 }))!;
  const once = (await signIn(key, { isRemembered: false, ttlMs: 90_000 }))!;
  t.mock.timers.setTime(later + 80_000);
  assert.deepEqual([Boolean(await find(long)), Boolean(await find(once))], [true, true]);
  t.mock.timers.setTime(later + 100_000);
  assert.deepEqual([Boolean(await find(long)), await find(once)], [true, undefined]);
  await store.cleanup(1e12, 1e12);
  assert.equal((await store.listDevices(vaultId)).length, 2);
  t.mock.timers.reset();

  assert.equal(await store.resetLogin(vaultId), true);
  assert.equal(await store.resetLogin(vault()), false);
  assert.equal(await find(long), undefined);
  assert.equal(await signIn('d'), undefined, 'begun before the reset');
  assert.ok(await signIn('d', { round: 1 }));
  assert.equal(await store.deleteVault(vaultId), true);
  assert.equal(await store.findLogin(vaultId), undefined);
});

test('an invitation is good for one vault, until it expires', async () => {
  const code = 'ABCDEFGHIJKLMNOPQRST';
  const now = Date.now();
  const invitation = { id: vault(), email: 'zoe@example.org', name: 'Zoë 🏠', quota: 5e12, createdAt: now, expiresAt: now - 1 };
  await store.addInvitation(invitation, 'OLD');
  assert.deepEqual((await store.listInvitations()).filter(({ id }) => id === invitation.id), [invitation]);
  assert.equal(await store.createInvitedVault('OLD', vault(), vault(), 'eA'), null);
  assert.equal(await store.renewInvitation(invitation.id, code, now + 60_000), true);
  const vaultId = vault();
  const made = await Promise.all([vaultId, vaultId, vaultId].map((id) => store.createInvitedVault(code, id, vault(), 'eA')));
  assert.equal(made.filter(Boolean).length, 1);
  const [info] = await store.describeVaults([vaultId]);
  assert.deepEqual([info?.approved, info?.name, info?.email, info?.quota], [true, 'Zoë 🏠', 'zoe@example.org', 5e12]);
  await store.deleteVault(vaultId);

  await store.addInvitation({ ...invitation, id: vault(), quota: null, expiresAt: now - 40 * 24 * 60 * 60 * 1000 }, code);
  await store.cleanup(1e12, 1e12);
  assert.ok(!(await store.listInvitations()).some(({ email }) => email === invitation.email));

  assert.equal(await store.longSetting('test'), undefined);
  await store.changeLongSetting('test', 'x'.repeat(5000));
  await store.changeLongSetting('test', 'ü🏠'.repeat(1000));
  assert.equal(await store.longSetting('test'), 'ü🏠'.repeat(1000));
  await store.changeLongSetting('test', undefined);
  assert.equal(await store.longSetting('test'), undefined);
});

test('a code from an email works once, and confirms the address', async () => {
  const { vaultId } = await newVault();
  const email = `${vault()}@example.org`;
  const [one, two, three] = [id(), id(), id()];
  const check = { maxTries: 3, validMs: 60_000 };
  await store.updateVault(vaultId, { email: email.toUpperCase() });
  const info = async () => (await store.vaultsOf(email))[0];
  assert.equal((await info())?.emailConfirmed, null);
  assert.equal(await store.redeemEmailCode(one, email, '', check), false);
  assert.equal(await store.saveEmailCode(one, email, '1', 2), true);
  assert.equal(await store.redeemEmailCode(one, email, '2', check), false);
  assert.equal(await store.redeemEmailCode(two, email, '1', check), false, 'another browser');
  assert.equal(await store.redeemEmailCode(one, 'x@example.org', '1', check), false, 'another address');
  assert.equal(await store.redeemEmailCode(one, email, '1', { ...check, validMs: -1 }), false);
  assert.equal(await store.redeemEmailCode(one, email, '1', check), true);
  assert.equal(await store.redeemEmailCode(one, email, '1', check), false);
  assert.ok((await info())!.emailConfirmed! > 0);
  await store.updateVault(vaultId, { email: email.toUpperCase() });
  assert.ok((await info())!.emailConfirmed, 'the same address stays confirmed');

  assert.equal(await store.saveEmailCode(two, email, '3', 2), true);
  assert.equal(await store.saveEmailCode(three, email, '4', 2), false);
  const tries = await Promise.all(['5', '6', '7', '8'].map((code) => store.redeemEmailCode(two, email, code, check)));
  assert.ok(!tries.includes(true));
  assert.equal(await store.redeemEmailCode(two, email, '3', check), false, 'too many tries');
  await store.forgetEmailCode(two);
  assert.equal(await store.saveEmailCode(three, email, '4', 2), true);

  await store.updateVault(vaultId, { email: 'jörg@example.org' });
  assert.equal((await store.vaultsOf('jorg@example.org')).length, 0);
  assert.equal((await store.vaultsOf('jörg@example.org')).find((v) => v.vaultId === vaultId)?.emailConfirmed, null);
  await store.deleteVault(vaultId);
});

test('a link leads to its own chunks, until it is withdrawn', async () => {
  const a = await newVault();
  const b = await newVault();
  const [shared, other] = [id(), id()];
  const content = randomBytes(100);
  await call('PUT', `/chunks/${shared}`, a.token, content);
  await call('PUT', `/chunks/${other}`, a.token, content);
  await call('PUT', `/files/${id()}`, a.token, { baseRev: 0, meta: 'eA', chunks: [shared, other] });
  const token = id();
  const shareId = createHash('sha256').update(token).digest('base64url');
  const body = { shareId, info: 'aW5mbw', content: 'Y29udGVudA', chunks: [shared, shared], expiresAt: null };

  assert.equal((await call('POST', '/shares', undefined, body)).status, 401);
  assert.equal((await call('POST', '/shares', a.token, { ...body, expiresAt: Date.now() - 1 })).status, 400);
  assert.equal((await call('POST', '/shares', a.token, { ...body, expiresAt: undefined })).status, 400);
  assert.deepEqual((await call('POST', '/shares', b.token, body)).json, { error: 'missing-chunks', missing: [shared] });
  assert.equal((await call('GET', '/shared', token)).status, 404);
  assert.equal((await call('POST', '/shares', a.token, body)).status, 201);
  assert.equal((await call('POST', '/shares', a.token, body)).status, 409);

  assert.deepEqual((await call('GET', '/shared', token)).json, { content: body.content });
  const load = async (chunk: string, bearer = token) => (await fetch(`${base}/shared/chunks/${chunk}`, { headers: { authorization: `Bearer ${bearer}` } }));
  assert.deepEqual(Buffer.from(await (await load(shared)).arrayBuffer()), content);
  assert.equal((await load(other)).status, 404, 'not part of the link');
  assert.equal((await load(shared, shareId)).status, 404, 'the id is no token');
  assert.equal((await load('x')).status, 400);
  assert.equal((await fetch(`${base}/shared`)).status, 401);
  assert.equal((await call('GET', '/changes', token)).status, 401);
  assert.equal((await call('GET', '/shared', a.token)).status, 404);

  const [listed] = (await call('GET', '/shares', a.token)).json.shares;
  assert.deepEqual([listed.shareId, listed.info, listed.expiresAt], [shareId, body.info, null]);
  assert.deepEqual((await call('GET', '/shares', b.token)).json, { shares: [] });

  await store.updateVault(a.vaultId, { approved: false });
  assert.equal((await call('GET', '/shared', token)).status, 404);
  assert.equal((await load(shared)).status, 404);
  await store.updateVault(a.vaultId, { approved: true });

  assert.equal((await call('DELETE', `/shares/${shareId}`, b.token)).status, 404);
  assert.equal((await call('GET', '/shared', token)).status, 200);
  assert.equal((await call('DELETE', `/shares/${shareId}`, a.token)).status, 204);
  assert.equal((await call('DELETE', `/shares/${shareId}`, a.token)).status, 404);
  assert.equal((await call('GET', '/shared', token)).status, 404);
  assert.equal((await load(shared)).status, 404);
  assert.ok(await store.hasChunk(a.vaultId, shared), 'the file still needs it');
});

test('what a link leads to stays until it ends, and counts', async () => {
  const { vaultId, token } = await newVault();
  const [file, chunk, second] = [id(), id(), id()];
  await store.putChunk(vaultId, chunk, randomBytes(1000));
  await store.putChunk(vaultId, second, randomBytes(1000));
  await store.commit(vaultId, file, 0, 'eA', [chunk, second]);
  const before = (await store.usage(vaultId)).used;
  const share = async (chunks: string[], expiresAt: number | null = null): Promise<[string, string]> => {
    const secret = id();
    const shareId = createHash('sha256').update(secret).digest('base64url');
    assert.deepEqual(await store.addShare(vaultId, { shareId, info: 'aW5mbw', content: 'eA', chunks, expiresAt }), { status: 'ok' });
    return [secret, shareId];
  };
  const [, shareId] = await share([chunk]);
  const used = (await store.usage(vaultId)).used;
  assert.ok(used > before);
  await store.commit(vaultId, file, 1, 'eA', []);
  await store.cleanup(-1, -1);
  assert.equal((await store.usage(vaultId)).old, 0, 'making room does not touch links');
  await store.deleteOldVersions(vaultId, -1);
  assert.deepEqual([await store.hasChunk(vaultId, chunk), await store.hasChunk(vaultId, second)], [true, false]);
  await new Promise((done) => setTimeout(done, 5));
  await store.removeShare(vaultId, shareId);
  assert.equal(await store.hasChunk(vaultId, chunk), false);

  await store.putChunk(vaultId, chunk, randomBytes(1000));
  const [secret] = await share([chunk], Date.now() + 200);
  assert.ok(await store.openShare(secret));
  await new Promise((done) => setTimeout(done, 250));
  assert.equal(await store.openShare(secret), undefined);
  assert.equal(await store.vaultOfSharedChunk(secret, chunk), undefined);
  assert.deepEqual(await store.listShares(vaultId), []);
  await store.cleanup(HOUR, 0);
  assert.equal(await store.hasChunk(vaultId, chunk), false);

  await store.setQuota(vaultId, 1);
  const full = await call('POST', '/shares', token, { shareId: id(), info: 'eA', content: 'eA', chunks: [], expiresAt: null });
  assert.deepEqual([full.status, full.json.error], [507, 'quota-exceeded']);
  await store.setQuota(vaultId, null);
  const [last] = await share([]);
  assert.ok(await store.deleteVault(vaultId));
  assert.equal(await store.openShare(last), undefined);
});
