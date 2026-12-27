import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { createApp } from '../src/app.ts';
import { Mail, parseMailUrl } from '../src/mail.ts';
import { LegalPages } from '../src/legal.ts';
import { loadSite } from '../src/site.ts';
import { QuotaError, Store } from '../src/store.ts';
import { createTestDatabase, type TestDatabase } from './database.ts';
import { startMailSink, type MailSink } from './smtp.ts';

const id = (): string => randomBytes(32).toString('base64url');
const hex = (): string => randomBytes(16).toString('hex');
/** Like that of a key pair for ECDH with P-256. */
const publicKey = Buffer.concat([Buffer.from([4]), randomBytes(64)]).toString('base64url');
const chunk = (): Buffer => randomBytes(1000);

let dir: string;
let database: TestDatabase;
let store: Store;
let server: Server;
let origin: string;
let sink: MailSink;

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-folders-'));
  database = await createTestDatabase();
  store = await Store.open(dir, database.url);
  sink = await startMailSink();
  const mail = new Mail(store, parseMailUrl(`smtp://127.0.0.1:${sink.port}`, 'mail@example.org'));
  server = createServer(createApp(store, 'setup-token-for-the-tests', { site: loadSite(new LegalPages(dir)), mail }).handler);
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  sink.stop();
  await store.close();
  await database.drop();
  rmSync(dir, { recursive: true });
});

interface User {
  vaultId: string;
  call(method: string, path: string, body?: object | Buffer): Promise<{ status: number; json: any }>;
}

async function newUser(): Promise<User> {
  const vaultId = hex();
  const { token } = (await store.createVault(vaultId, hex(), 'eA'))!;
  return {
    vaultId,
    async call(method, path, body) {
      const res = await fetch(`${origin}/v1${path}`, {
        method,
        headers: { authorization: `Bearer ${token}` },
        ...(body && { body: Buffer.isBuffer(body) ? new Uint8Array(body) : JSON.stringify(body) }),
      });
      const raw = await res.text();
      return { status: res.status, json: res.headers.get('content-type') === 'application/json' ? JSON.parse(raw) : raw };
    },
  };
}

async function share(owner: User): Promise<string> {
  const folderId = hex();
  assert.equal((await owner.call('POST', '/folders', { folderId, memberId: hex(), sealed: 'c2VhbGVk', encName: 'QW5uYQ' })).status, 201);
  return folderId;
}

async function link(owner: User, folderId: string): Promise<string> {
  const token = id();
  const { status } = await owner.call('POST', `/folders/${folderId}/invites`, { token, box: 'Ym94', days: 7 });
  assert.equal(status, 201);
  return token;
}

const accept = (user: User, token: string, extra = {}) =>
  user.call('PUT', '/folder-invites', { token, memberId: hex(), sealed: 'bWluZQ', encName: 'QmVu', ...extra });

async function upload(user: User, at: string, fileId = id(), baseRev = 0): Promise<{ fileId: string; chunkId: string; status: number }> {
  const chunkId = id();
  const put = await user.call('PUT', `${at}/chunks/${chunkId}`, chunk());
  if (put.status !== 204) return { fileId, chunkId, status: put.status };
  const { status } = await user.call('PUT', `${at}/files/${fileId}`, { baseRev, meta: 'bWV0YQ', chunks: [chunkId] });
  return { fileId, chunkId, status };
}

test('whoever has the link can read and change the files of the folder, and nothing else', async () => {
  const [anna, ben, eve] = [await newUser(), await newUser(), await newUser()];
  const folderId = await share(anna);
  const at = `/folders/${folderId}`;
  const mine = await upload(anna, '');
  const { fileId, chunkId, status } = await upload(anna, at);
  assert.equal(status, 200);

  const token = await link(anna, folderId);
  assert.deepEqual((await ben.call('POST', '/folder-invites', { token })).json, { folderId, box: 'Ym94' });
  assert.equal((await ben.call('GET', `${at}/changes?since=0`)).status, 403);
  assert.equal((await accept(ben, token)).status, 201);
  assert.equal((await accept(ben, token)).json.error, 'already-member');
  assert.equal((await accept(anna, token)).json.error, 'already-member');

  assert.equal((await ben.call('GET', `${at}/changes?since=0`)).json.changes[0].fileId, fileId);
  assert.equal((await ben.call('GET', `${at}/chunks/${chunkId}`)).status, 200);
  assert.equal((await upload(ben, at, fileId, 1)).status, 200);
  assert.equal((await anna.call('GET', `${at}/files/${fileId}/history`)).json.versions.length, 2);
  assert.equal((await ben.call('GET', `${at}/chunks/${mine.chunkId}`)).status, 404);
  assert.equal((await ben.call('GET', `/chunks/${chunkId}`)).status, 404);
  assert.equal((await ben.call('GET', '/changes?since=0')).json.changes.length, 0);

  for (const [method, path] of [['GET', 'changes'], ['GET', `chunks/${chunkId}`], ['PUT', `files/${fileId}`], ['GET', 'members'], ['PUT', ''], ['POST', 'invites']]) {
    const { status } = await eve.call(method!, `${at}${path && `/${path}`}`, method === 'GET' ? undefined : {});
    assert.equal(status, 403, `${method} ${path}`);
  }
  assert.equal((await eve.call('DELETE', at)).status, 404);
  // A vault of someone else is no folder.
  assert.equal((await eve.call('GET', `/folders/${anna.vaultId}/changes`)).status, 403);
});

test('the history of a file that moved into a folder can be forgotten', async () => {
  const anna = await newUser();
  const { fileId, chunkId } = await upload(anna, '');
  assert.equal((await anna.call('PUT', `/files/${fileId}`, { baseRev: 1, meta: 'bWV0YQ', chunks: [] })).status, 200);
  assert.equal(await store.hasChunk(anna.vaultId, chunkId), true);
  await new Promise((done) => setTimeout(done, 5));
  assert.equal((await anna.call('DELETE', `/files/${fileId}/history`)).status, 204);
  assert.equal(await store.hasChunk(anna.vaultId, chunkId), false);
  assert.deepEqual((await anna.call('GET', `/files/${fileId}/history`)).json.versions.map((v: any) => v.rev), [2]);
  assert.equal((await anna.call('DELETE', `/files/${id()}/history`)).status, 404);
});

test('only the owner decides who is in', async () => {
  const [anna, ben, carl] = [await newUser(), await newUser(), await newUser()];
  const folderId = await share(anna);
  const token = await link(anna, folderId);
  for (const user of [ben, carl]) assert.equal((await accept(user, token)).status, 201);
  const { members, invites } = (await anna.call('GET', `/folders/${folderId}/members`)).json;
  assert.deepEqual(members.map((m: any) => [m.owner, m.active]), [[true, true], [false, true], [false, true]]);
  assert.equal(invites.length, 1);
  const seen = (await ben.call('GET', `/folders/${folderId}/members`)).json;
  assert.equal(seen.members.length, 3);
  assert.equal(seen.invites.length, 0);

  const [owner, , last] = members.map((m: any) => `/folders/${folderId}/members/${m.memberId}`);
  assert.equal((await ben.call('DELETE', last)).json.error, 'not-owner');
  assert.equal((await ben.call('POST', `/folders/${folderId}/invites`, { token: id(), box: 'eA', days: 1 })).json.error, 'not-owner');
  assert.equal((await anna.call('DELETE', owner)).status, 404);
  assert.equal((await anna.call('DELETE', last)).status, 204);
  assert.equal((await carl.call('GET', `/folders/${folderId}/changes`)).status, 403);
  assert.equal((await carl.call('GET', '/folders')).json.folders.length, 0);
  assert.equal((await accept(carl, token)).status, 404, 'the link ends with the removal');

  assert.equal((await ben.call('DELETE', `/folders/${folderId}`)).status, 204);
  assert.equal((await ben.call('GET', `/folders/${folderId}/changes`)).status, 403);
  assert.equal((await anna.call('GET', `/folders/${folderId}/changes`)).status, 200);
});

test('someone invited by email waits for the owner', async () => {
  const [anna, ben, eve] = [await newUser(), await newUser(), await newUser()];
  await store.updateVault(anna.vaultId, { name: 'Anna', email: 'anna@example.org' });
  const folderId = await share(anna);
  const invites = `/folders/${folderId}/invites`;
  assert.equal((await anna.call('POST', invites, { email: 'nobody', server: origin })).status, 400);
  assert.equal((await anna.call('POST', invites, { email: 'ben@example.org' })).status, 400);
  const elsewhere = await anna.call('POST', invites, { email: 'ben@example.org', server: 'https://a.example' });
  assert.deepEqual([elsewhere.status, elsewhere.json], [503, { error: 'unknown-address' }], 'only links to this server');
  assert.equal((await anna.call('POST', invites, { email: 'ben@example.org', server: 'https://a.example/?x' })).status, 400);
  const invited = await anna.call('POST', invites, { email: 'Ben@Example.org', server: origin });
  assert.equal(invited.status, 201);
  assert.equal(invited.json.token, undefined);
  const { text } = sink.messages.find(({ to }) => to.toLowerCase() === 'ben@example.org')!;
  assert.match(text, /^Anna <anna@example\.org> wants to share/m);
  const [, token] = /\/folder\/#m\.([\w-]{43})/.exec(text)!;

  assert.deepEqual((await ben.call('POST', '/folder-invites', { token })).json, { folderId, box: '' });
  assert.equal((await accept(ben, token!)).status, 404, 'needs a public key');
  assert.equal((await accept(ben, token!, { publicKey: 'A' })).status, 400, 'needs a real one');
  assert.equal((await accept(ben, token!, { publicKey })).status, 201);
  assert.equal((await accept(eve, token!, { publicKey })).status, 404, 'works once');
  assert.equal((await ben.call('GET', `/folders/${folderId}/changes`)).status, 403);
  assert.equal((await anna.call('GET', '/folders')).json.folders[0].waiting, 1);

  const { members } = (await anna.call('GET', `/folders/${folderId}/members`)).json;
  const waiting = members.find((m: any) => !m.active);
  assert.equal(waiting.email, 'ben@example.org');
  const admit = `/folders/${folderId}/members/${waiting.memberId}`;
  assert.equal((await ben.call('PUT', admit, { publicKey, grant: 'eA' })).status, 403);
  assert.equal((await anna.call('PUT', admit, { publicKey: `BB${publicKey.slice(2, -1)}A`, grant: 'eA' })).status, 404);
  assert.equal((await anna.call('PUT', admit, { publicKey, grant: 'Z3JhbnQ' })).status, 204);
  const [folder] = (await ben.call('GET', '/folders')).json.folders;
  assert.deepEqual([folder.active, folder.grant, folder.sealed], [true, 'Z3JhbnQ', 'bWluZQ']);

  const update = (before: string) => ben.call('PUT', `/folders/${folderId}`, { before, sealed: 'bmV3', encName: 'QmVu' });
  assert.equal((await update('b2xk')).status, 409);
  assert.equal((await update('bWluZQ')).status, 204);
  assert.equal((await ben.call('GET', '/folders')).json.folders[0].grant, '');
});

test('the operator can say which address is in the emails', async () => {
  const mail = new Mail(store, parseMailUrl(`smtp://127.0.0.1:${sink.port}`, 'mail@example.org'));
  const other = createServer(createApp(store, 'setup-token-for-the-tests', { mail, publicUrl: 'https://sync.example.org' }).handler);
  await new Promise<void>((done) => other.listen(0, '127.0.0.1', done));
  const [vaultId, folderId] = [hex(), hex()];
  const { token } = (await store.createVault(vaultId, hex(), 'eA'))!;
  await store.createFolder(vaultId, folderId, { memberId: hex(), sealed: 'eA', encName: 'eA' });
  const res = await fetch(`http://127.0.0.1:${(other.address() as AddressInfo).port}/v1/folders/${folderId}/invites`, {
    method: 'POST',
    headers: { authorization: `Bearer ${token}` },
    body: JSON.stringify({ email: 'dora@example.org', server: 'https://evil.example' }),
  });
  assert.equal(res.status, 201);
  assert.match(sink.messages.find(({ to }) => to === 'dora@example.org')!.text, /^https:\/\/sync\.example\.org\/folder\/#m\./m);
  other.closeAllConnections();
  other.close();
});

test('devices hear at once about a folder, and about its end', async () => {
  const [anna, ben] = [await newUser(), await newUser()];
  const folderId = await share(anna);
  const token = await link(anna, folderId);
  const { tag } = (await ben.call('GET', '/folders')).json;
  const watch = ben.call('GET', `/changes?since=0&wait=20&folders=${tag}`);
  await new Promise((done) => setTimeout(done, 50));
  await accept(ben, token);
  const news = await watch;
  assert.notEqual(news.json.folders, tag);
  assert.equal(news.json.folders, (await ben.call('GET', '/folders')).json.tag);

  const files = ben.call('GET', `/folders/${folderId}/changes?since=0&wait=20`);
  await new Promise((done) => setTimeout(done, 50));
  assert.equal((await anna.call('DELETE', `/folders/${folderId}`)).status, 204);
  assert.equal((await files).status, 403);
  assert.equal(await store.deleteVault(folderId), false);
});

test('a folder counts towards the storage of its owner, and goes with the vault', async () => {
  const [anna, ben] = [await newUser(), await newUser()];
  const folderId = await share(anna);
  await accept(ben, await link(anna, folderId));
  await store.setQuota(anna.vaultId, 2600);
  assert.equal((await upload(ben, `/folders/${folderId}`)).status, 200);
  const { used } = await store.usage(anna.vaultId);
  assert.ok(used > 1000);
  assert.equal((await store.usage(ben.vaultId)).used, 0);
  assert.equal(await store.free(folderId), 2600 - used);
  assert.equal((await upload(anna, '')).status, 200);
  await assert.rejects(store.putChunk(folderId, id(), chunk()), QuotaError);
  assert.equal((await store.describeVaults()).some(({ vaultId }) => vaultId === folderId), false);
  assert.equal((await store.listVaults()).includes(folderId), false);

  await store.updateVault(anna.vaultId, { approved: false });
  assert.equal((await ben.call('GET', `/folders/${folderId}/changes`)).status, 403, 'locked with its owner');
  await store.deleteVault(anna.vaultId);
  assert.equal((await ben.call('GET', '/folders')).json.folders.length, 0);
  assert.equal(await store.deleteVault(ben.vaultId), true);
});
