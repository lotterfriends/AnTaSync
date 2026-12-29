import assert from 'node:assert/strict';
import { createDecipheriv, createECDH, createHash, createHmac, createPrivateKey, createPublicKey, diffieHellman, hkdfSync } from 'node:crypto';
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
  assert.equal(derive('login').toString('base64url'), v.loginKey);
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

/** The generator of CPACE-P256_XMD:SHA-256_SSWU_NU_-SHA256, with the formulas of RFC 9380 as they are written there. */
function generator(code: string, context: string, sid: Buffer): Buffer {
  const p = 2n ** 256n - 2n ** 224n + 2n ** 192n + 2n ** 96n - 1n;
  const [a, z] = [-3n, -10n];
  const b = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604bn;
  const mod = (n: bigint): bigint => ((n % p) + p) % p;
  const power = (n: bigint, e: bigint): bigint => {
    let result = 1n;
    for (n = mod(n); e > 0n; e >>= 1n, n = mod(n * n)) if (e & 1n) result = mod(result * n);
    return result;
  };
  const inverse = (n: bigint): bigint => power(n, p - 2n);
  const number = (data: Buffer): bigint => BigInt(`0x${data.toString('hex')}`);
  const sha = (...parts: (Buffer | string | number[])[]): Buffer => createHash('sha256').update(Buffer.concat(parts.map((part) => Buffer.from(part as string)))).digest();

  const dsi = 'CPaceP256_XMD:SHA-256_SSWU_NU_';
  const parts = [dsi, code, Buffer.alloc(64 - code.length - 1 - dsi.length - 1 - 1), context, sid];
  const message = Buffer.concat(parts.flatMap((part) => [Buffer.from([part.length]), Buffer.from(part as string)]));
  const tag = Buffer.from(`${dsi}_DST${String.fromCharCode(dsi.length + 4)}`);
  const b0 = sha(Buffer.alloc(64), message, [0, 48, 0], tag);
  const b1 = sha(b0, [1], tag);
  const b2 = sha([...b0].map((byte, i) => byte ^ b1[i]!), [2], tag);
  const u = mod(number(Buffer.concat([b1, b2]).subarray(0, 48)));

  const g = (x: bigint): bigint => mod(x ** 3n + a * x + b);
  const x1 = mod(-b * inverse(a) * (1n + inverse(z * z * u ** 4n + z * u * u)));
  const x = power(g(x1), (p - 1n) / 2n) === 1n ? x1 : mod(z * u * u * x1);
  const y = power(g(x), (p + 1n) / 4n);
  const signed = y % 2n === u % 2n ? y : p - y;
  return Buffer.from(`04${x.toString(16).padStart(64, '0')}${signed.toString(16).padStart(64, '0')}`, 'hex');
}

test('pairing with a short code', () => {
  const { code, pairingId, old, new: young, request, answer, ...expected } = v.shortCode;
  const sid = Buffer.from(pairingId, 'hex');
  const secretOf = (side: { secret: string }): ReturnType<typeof createECDH> => {
    const ecdh = createECDH('prime256v1');
    const { d } = createPrivateKey({ key: bytes(side.secret), format: 'der', type: 'pkcs8' }).export({ format: 'jwk' });
    ecdh.setPrivateKey(bytes(d!));
    return ecdh;
  };
  const start = generator(code.replaceAll('-', '').slice(3), 'antasync/v1/pair', sid);
  assert.equal(start.toString('base64url'), expected.generator);
  for (const [mine, theirs] of [[old, young], [young, old]]) {
    const secret = secretOf(mine);
    assert.deepEqual(secret.computeSecret(start), bytes(mine.share).subarray(1, 33));
    const parts = [Buffer.from('CPaceP256_XMD:SHA-256_SSWU_NU__ISK'), sid, secret.computeSecret(bytes(theirs.share)), bytes(old.share), Buffer.alloc(0), bytes(young.share), Buffer.alloc(0)];
    const hash = createHash('sha256');
    for (const part of parts) hash.update(Buffer.from([part.length])).update(part);
    assert.equal(hash.digest('base64url'), expected.key);
  }
  const key = bytes(expected.key);
  assert.equal(open(derive('pair-request', 32, key), bytes(request.box), `antasync/v1/pair-request\0${pairingId}`).toString(), request.json);
  assert.equal(open(derive('pair-answer', 32, key), bytes(answer.box), `antasync/v1/pair-answer\0${pairingId}`).toString(), answer.json);
});
