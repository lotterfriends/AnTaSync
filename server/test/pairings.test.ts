import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { createApp } from '../src/app.ts';
import { createPairings } from '../src/pairings.ts';
import { Store } from '../src/store.ts';
import { createTestDatabase, type TestDatabase } from './database.ts';

const hex = (): string => randomBytes(16).toString('hex');
const point = (): string => randomBytes(65).toString('base64url');

let dir: string;
let database: TestDatabase;
let store: Store;
let server: Server;
let base: string;

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-pairings-'));
  database = await createTestDatabase();
  store = await Store.open(dir, database.url);
  server = createServer(createApp(store, 'setup-token').handler);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  await store.close();
  await database.drop();
  rmSync(dir, { recursive: true });
});

async function call(method: string, path: string, token?: string, body?: object, at = base): Promise<{ status: number; json: any }> {
  const res = await fetch(at + path, {
    method,
    headers: token ? { authorization: `Bearer ${token}` } : {},
    ...(body && { body: JSON.stringify(body) }),
  });
  const raw = await res.text();
  return { status: res.status, json: raw ? JSON.parse(raw) : undefined };
}

async function newVault(): Promise<{ vaultId: string; deviceId: string; token: string }> {
  const vaultId = hex();
  return { vaultId, ...(await store.createVault(vaultId, hex(), 'eA'))! };
}

async function start(token: string): Promise<{ id: string; share: string; slot: string }> {
  const [id, share] = [hex(), point()];
  const { status, json } = await call('POST', '/pairings', token, { pairingId: id, share });
  assert.equal(status, 201);
  assert.match(json.slot, /^[0-9]{3}$/);
  return { id, share, slot: json.slot };
}

test('passes the messages on to the device that waits for them', async () => {
  const { token } = await newVault();
  const { id, share, slot } = await start(token);
  assert.deepEqual((await call('GET', `/pair/${slot}`)).json, { pairingId: id, share });

  const waiting = call('GET', `/pairings/${id}/reply?wait=20`, token);
  const reply = { share: point(), box: 'cmVwbHk' };
  assert.equal((await call('PUT', `/pair/${id}/reply`, undefined, reply)).status, 204);
  assert.deepEqual((await waiting).json, { reply });

  const wants = call('GET', `/pair/${id}/answer?wait=20`);
  assert.equal((await call('PUT', `/pairings/${id}/answer`, token, { box: 'YW5zd2Vy' })).status, 204);
  assert.deepEqual((await wants).json, { box: 'YW5zd2Vy' });
});

test('a pairing takes one reply, and is not found any more afterwards', async () => {
  const { token } = await newVault();
  const { id, slot } = await start(token);
  const reply = { share: point(), box: 'eA' };
  assert.equal((await call('PUT', `/pair/${id}/reply`, undefined, reply)).status, 204);
  assert.equal((await call('PUT', `/pair/${id}/reply`, undefined, reply)).status, 204, 'the same again, after a lost response');
  assert.equal((await call('PUT', `/pair/${id}/reply`, undefined, { ...reply, share: point() })).status, 409);
  assert.equal((await call('GET', `/pair/${slot}`)).status, 404);
  assert.deepEqual((await call('GET', `/pairings/${id}/reply`, token)).json, { reply });
});

test('the new device can withdraw, but nobody else for it', async () => {
  const { token } = await newVault();
  const { id, share } = await start(token);
  const reply = { share: point(), box: 'eA' };
  assert.equal((await call('DELETE', `/pair/${id}`, undefined, { share })).status, 404, 'before a reply');
  await call('PUT', `/pair/${id}/reply`, undefined, reply);
  assert.equal((await call('DELETE', `/pair/${id}`, undefined, { share })).status, 404);
  assert.equal((await call('DELETE', `/pair/${id}`, undefined, { share: reply.share })).status, 204);
  assert.equal((await call('PUT', `/pairings/${id}/answer`, token, { box: 'eA' })).status, 404);
});

test('the code of a device that was locked out leads nowhere', async () => {
  const { vaultId, deviceId, token } = await newVault();
  const { id, slot } = await start(token);
  const waiting = call('GET', `/pairings/${id}/reply?wait=1`, token);
  await new Promise((done) => setTimeout(done, 100));
  await store.removeDevice(vaultId, deviceId);
  assert.equal((await call('PUT', `/pair/${id}/reply`, undefined, { share: point(), box: 'eA' })).status, 404);
  assert.equal((await call('GET', `/pair/${slot}`)).status, 404);
  assert.notEqual((await waiting).status, 200);
});

test('a refusal ends the waiting of the new device', async () => {
  const { token } = await newVault();
  const { id } = await start(token);
  await call('PUT', `/pair/${id}/reply`, undefined, { share: point(), box: 'eA' });
  const wants = call('GET', `/pair/${id}/answer?wait=20`);
  await new Promise((done) => setTimeout(done, 50));
  assert.equal((await call('DELETE', `/pairings/${id}`, token)).status, 204);
  assert.equal((await wants).status, 404);
});

test('a new code replaces the one before, and other vaults have no say', async () => {
  const [a, b] = [await newVault(), await newVault()];
  const first = await start(a.token);
  const other = await start(b.token);
  assert.equal((await call('GET', `/pairings/${first.id}/reply`, b.token)).status, 404);
  assert.equal((await call('PUT', `/pairings/${first.id}/answer`, b.token, { box: 'eA' })).status, 404);
  assert.equal((await call('DELETE', `/pairings/${first.id}`, b.token)).status, 404);
  assert.equal((await call('POST', '/pairings', b.token, { pairingId: first.id, share: point() })).status, 400);
  assert.equal((await call('GET', `/pair/${first.slot}`)).json.pairingId, first.id);

  const second = await start(a.token);
  assert.equal((await call('GET', `/pairings/${first.id}/reply`, a.token)).status, 404);
  assert.equal((await call('GET', `/pair/${second.slot}`)).json.pairingId, second.id);
  assert.equal((await call('GET', `/pair/${other.slot}`)).json.pairingId, other.id);
});

test('a new code leaves a device alone that has replied to the one before', async () => {
  const { token } = await newVault();
  const reply = { share: point(), box: 'eA' };
  const first = await start(token);
  await call('PUT', `/pair/${first.id}/reply`, undefined, reply);
  await call('PUT', `/pairings/${first.id}/answer`, token, { box: 'eA' });
  for (let i = 1; i < 10; i++) {
    const { id } = await start(token);
    assert.equal((await call('PUT', `/pair/${id}/reply`, undefined, reply)).status, 204);
  }
  assert.deepEqual((await call('GET', `/pair/${first.id}/answer`)).json, { box: 'eA' });
  assert.equal((await call('POST', '/pairings', token, { pairingId: hex(), share: point() })).json.error, 'too-many');
});

test('refuses what is not a pairing', async () => {
  const { token } = await newVault();
  assert.equal((await call('POST', '/pairings', undefined, { pairingId: hex(), share: point() })).status, 401);
  assert.equal((await call('POST', '/pairings', token, { pairingId: hex(), share: 'eA' })).status, 400);
  assert.equal((await call('GET', '/pair/12')).status, 400);
  assert.equal((await call('GET', `/pair/${hex()}/answer`)).status, 404);
  const { id } = await start(token);
  assert.equal((await call('PUT', `/pair/${id}/reply`, undefined, { share: point(), box: 'e'.repeat(5000) })).status, 400);
  assert.equal((await call('PUT', `/pairings/${id}/answer`, token, { box: 'eA' })).status, 409, 'before there is a reply');
  assert.equal((await call('PATCH', `/pairings/${id}`, token)).status, 404);
});

test('codes end after ten minutes, and there are only so many', async () => {
  let time = 0;
  const pairings = createPairings(() => ({ changed: Promise.resolve(), stop: () => {} }), () => {}, async () => true, () => time);
  const small = createServer((req, res) => {
    const [, place, ...parts] = req.url!.split('/');
    const vaultId = String(req.headers.authorization).slice(7);
    const query = new URLSearchParams();
    const done = place === 'pair' ? pairings.forNewDevice(req, res, parts, query) : pairings.forDevice(req, res, parts, { vaultId, deviceId: 'x' }, query, async () => {});
    done.catch((error) => res.writeHead(error.status ?? 500).end(JSON.stringify({ error: error.code })));
  });
  await new Promise<void>((done) => small.listen(0, '127.0.0.1', done));
  const at = `http://127.0.0.1:${(small.address() as AddressInfo).port}`;
  const create = (vaultId: string, id = hex()) => call('POST', '/pairings', vaultId, { pairingId: id, share: point() }, at);
  try {
    const ids = Array.from({ length: 1000 }, hex);
    const slots = new Set<string>();
    for (const [i, id] of ids.entries()) slots.add((await create(`v${i}`, id)).json.slot);
    assert.equal(slots.size, 1000);
    assert.deepEqual(await create('late'), { status: 409, json: { error: 'too-many' } });

    time = 10 * 60 * 1000 - 1;
    const { pairingId } = (await call('GET', '/pair/000', undefined, undefined, at)).json;
    assert.equal((await call('PUT', `/pair/${pairingId}/reply`, undefined, { share: point(), box: 'eA' }, at)).status, 204);
    time++;
    assert.equal((await call('GET', '/pair/001', undefined, undefined, at)).status, 404);
    assert.equal((await call('GET', `/pair/${pairingId}/answer`, undefined, undefined, at)).status, 200, 'the user can still agree');
    assert.equal((await create('late')).status, 201);
    time += 4 * 60 * 1000;
    const owner = `v${ids.indexOf(pairingId)}`;
    assert.equal((await call('PUT', `/pairings/${pairingId}/answer`, owner, { box: 'eA' }, at)).status, 204);
    time += 5 * 60 * 1000 - 1;
    assert.deepEqual((await call('GET', `/pair/${pairingId}/answer`, undefined, undefined, at)).json, { box: 'eA' });
    time++;
    assert.equal((await call('GET', `/pair/${pairingId}/answer`, undefined, undefined, at)).status, 404);
  } finally {
    small.closeAllConnections();
    small.close();
  }
});
