import assert from 'node:assert/strict';
import { createDecipheriv, createHash, createHmac, createPrivateKey, createPublicKey, diffieHellman, hkdfSync } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

// The server never decrypts anything. This checks docs/PROTOCOL.md against a second, independent
// implementation, so that the Dart clients cannot drift away from the document unnoticed.
const v = JSON.parse(readFileSync(new URL('../../docs/test-vectors.json', import.meta.url), 'utf8'));

const bytes = (text: string): Buffer => Buffer.from(text, 'base64url');
const master = bytes(v.masterKey);
const derive = (label: string, length = 32, key = master): Buffer => Buffer.from(hkdfSync('sha256', key, 'antasync/v1', label, length));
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

test('shared folders', () => {
  const { id, key, place, member, link, grant } = v.folder;
  const folder = bytes(key);
  assert.equal(derive('vault-id', 16, folder).toString('hex'), id);
  assert.equal(open(derive('folder'), bytes(place.sealed), `antasync/v1/folder\0${id}`).toString(), place.json);
  const name = open(derive('folder-member', 32, folder), bytes(member.sealed), `antasync/v1/folder-member\0${member.id}`);
  assert.equal(name.toString(), member.name);

  const secret = bytes(link.url.split('#')[1]);
  assert.equal(derive('folder-access', 32, secret).toString('base64url'), link.token);
  assert.equal(open(derive('folder-key', 32, secret), bytes(link.box), `antasync/v1/folder-link\0${id}`).toString(), link.json);

  const privateKey = createPrivateKey({ key: bytes(grant.privateKey), format: 'der', type: 'pkcs8' });
  const { publicKey: sender, box } = JSON.parse(bytes(grant.sealed).toString());
  const [x, y] = [bytes(sender).subarray(1, 33), bytes(sender).subarray(33)].map((part) => part.toString('base64url'));
  const publicKey = createPublicKey({ key: { kty: 'EC', crv: 'P-256', x: x!, y: y! }, format: 'jwk' });
  const shared = diffieHellman({ privateKey, publicKey });
  const boxKey = derive(`folder-grant\0${id}\0${sender}\0${grant.publicKey}`, 32, shared);
  assert.equal(open(boxKey, bytes(box), `antasync/v1/folder-grant\0${id}`).toString(), link.json);
  const digest = createHash('sha256').update(`antasync/v1/folder-code\0${id}\0`).update(bytes(grant.publicKey)).digest();
  const digits = digest.readBigUInt64BE(0).toString().padStart(20, '0');
  assert.equal(digits.match(/.{5}/g)!.join(' '), grant.code);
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
