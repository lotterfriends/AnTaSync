import assert from 'node:assert/strict';
import { createDecipheriv, createHash, createHmac, hkdfSync } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

// The server never decrypts anything. This checks docs/PROTOCOL.md against a second, independent
// implementation, so that the Dart clients cannot drift away from the document unnoticed.
const v = JSON.parse(readFileSync(new URL('../../docs/test-vectors.json', import.meta.url), 'utf8'));

const bytes = (text: string): Buffer => Buffer.from(text, 'base64url');
const master = bytes(v.masterKey);
const derive = (label: string, length = 32): Buffer => Buffer.from(hkdfSync('sha256', master, 'antasync/v1', label, length));
const hmac = (key: Buffer, data: Buffer | string): Buffer => createHmac('sha256', key).update(data).digest();

function open(key: Buffer, sealed: Buffer, aad: Buffer | string): Buffer {
  const decipher = createDecipheriv('aes-256-gcm', key, sealed.subarray(0, 12));
  decipher.setAAD(Buffer.from(aad));
  decipher.setAuthTag(sealed.subarray(-16));
  return Buffer.concat([decipher.update(sealed.subarray(12, -16)), decipher.final()]);
}

test('ids', () => {
  assert.equal(derive('vault-id', 16).toString('hex'), v.vaultId);
  assert.equal(hmac(derive('path-id'), v.path).toString('base64url'), v.fileId);
  assert.equal(hmac(derive('chunk-id'), bytes(v.chunk.plaintext)).toString('base64url'), v.chunk.id);
});

test('sealed values', () => {
  const id = bytes(v.chunk.id);
  assert.deepEqual(open(hmac(derive('chunk-key'), id), bytes(v.chunk.sealed), id), bytes(v.chunk.plaintext));
  const context = `antasync/v1/meta\0${v.fileId}\0${v.meta.rev}`;
  assert.equal(open(derive('metadata'), bytes(v.meta.sealed), context).toString(), v.meta.json);
  const device = `antasync/v1/device-name\0${v.deviceName.deviceId}`;
  assert.equal(open(derive('device-name'), bytes(v.deviceName.sealed), device).toString(), v.deviceName.name);
});

test('pairing code and recovery key', () => {
  const code = JSON.parse(bytes(v.pairing.code.replace(/^antasync1:/, '')).toString());
  assert.deepEqual(code, { s: v.pairing.server, k: v.masterKey, i: v.pairing.invite });

  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  const raw = Buffer.concat([master, createHash('sha256').update(master).digest().subarray(0, 2)]);
  const bits = [...raw].map((b) => b.toString(2).padStart(8, '0')).join('');
  const base32 = bits.match(/.{1,5}/g)!.map((five) => alphabet[parseInt(five.padEnd(5, '0'), 2)]).join('');
  assert.equal(base32.match(/.{1,5}/g)!.join('-'), v.recoveryKey);
});

test('links for downloads', async () => {
  const secret = bytes(v.share.link.split('#')[1]);
  const fromSecret = (label: string): Buffer => Buffer.from(hkdfSync('sha256', secret, 'antasync/v1', label, 32));
  assert.equal(fromSecret('share-access').toString('base64url'), v.share.token);
  assert.equal(createHash('sha256').update(v.share.token).digest('base64url'), v.share.id);
  assert.equal(open(fromSecret('share-content'), bytes(v.share.content.sealed), 'antasync/v1/share').toString(), v.share.content.json);
  const context = `antasync/v1/share-info\0${v.share.id}`;
  assert.equal(open(derive('share-info'), bytes(v.share.info.sealed), context).toString(), v.share.info.json);
  const [id, key] = JSON.parse(v.share.content.json).files[0].chunks[0];
  assert.equal(id, v.chunk.id);
  assert.equal(key, hmac(derive('chunk-key'), bytes(id)).toString('base64url'));

  // The page in the browser.
  const file: string = '../site/share/share.js';
  const { openSharedChunk, parseSecret, ShareKeys } = await import(file);
  const keys = await ShareKeys.derive(parseSecret(new URL(v.share.link).hash));
  assert.equal(keys.token, v.share.token);
  const share = await keys.openContent(v.share.content.sealed);
  assert.deepEqual(share, { ...JSON.parse(v.share.content.json), folder: false });
  assert.deepEqual(Buffer.from(await openSharedChunk(id, key, bytes(v.chunk.sealed))), bytes(v.chunk.plaintext));
  const altered = bytes(v.chunk.sealed);
  altered[20]! ^= 1;
  await assert.rejects(openSharedChunk(id, key, altered));
  await assert.rejects((await ShareKeys.derive(master)).openContent(v.share.content.sealed));
  assert.equal(keys.shareId, v.share.id);
  assert.deepEqual(await keys.openContent(await keys.sealContent(JSON.parse(v.share.content.json))), share);
  const module: string = '../site/account/vault.js';
  const vault = await (await import(module)).VaultKeys.derive(master);
  assert.equal(await vault.exportChunkKey(id), key);
  const info = JSON.parse(v.share.info.json);
  assert.deepEqual(await vault.openShareInfo(v.share.id, v.share.info.sealed), info);
  assert.deepEqual(await vault.openShareInfo(v.share.id, await vault.sealShareInfo(v.share.id, info)), info);
  await assert.rejects(vault.openShareInfo(v.chunk.id, v.share.info.sealed));
  assert.equal(parseSecret(new URL(v.share.link).hash.slice(0, -1)), undefined);
  assert.equal(parseSecret(''), undefined);
});
