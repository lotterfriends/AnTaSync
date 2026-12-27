// Opens and makes links for downloads, as described in docs/PROTOCOL.md. The secret never leaves this page.
import { fromBase64url, isBadPath, seal, toBase64url } from '../account/vault.js';

const text = new TextEncoder();
const CONTEXT = text.encode('antasync/v1/share');

/** The secret from the part of the link behind the #, or undefined if it is not complete. */
export function parseSecret(hash) {
  const value = hash.replace(/^#/, '');
  // The last letter only carries four bits.
  return /^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/.test(value) ? fromBase64url(value) : undefined;
}

async function open(key, sealed, additionalData) {
  const iv = sealed.subarray(0, 12);
  return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv, additionalData }, key, sealed.subarray(12)));
}

export class ShareKeys {
  static async derive(secret) {
    const base = await crypto.subtle.importKey('raw', secret, 'HKDF', false, ['deriveBits', 'deriveKey']);
    const hkdf = (label) => ({ name: 'HKDF', hash: 'SHA-256', salt: text.encode('antasync/v1'), info: text.encode(label) });
    const keys = new ShareKeys();
    /** Shows the server that somebody has the link. It does not reveal the secret. */
    keys.token = toBase64url(await crypto.subtle.deriveBits(hkdf('share-access'), base, 256));
    keys.content = await crypto.subtle.deriveKey(hkdf('share-content'), base, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
    /** What the server knows the link by. */
    keys.shareId = toBase64url(await crypto.subtle.digest('SHA-256', text.encode(keys.token)));
    return keys;
  }

  async sealContent(content) {
    return toBase64url(await seal(this.content, text.encode(JSON.stringify(content)), CONTEXT));
  }

  /** Throws if the list of files is damaged, or was not made by whoever made the link. */
  async openContent(sealed) {
    const plain = await open(this.content, fromBase64url(sealed), CONTEXT);
    const { name, folder, expires, files } = JSON.parse(new TextDecoder().decode(plain));
    const valid =
      typeof name === 'string' &&
      !name.includes('/') &&
      !isBadPath(name) &&
      Array.isArray(files) &&
      files.every((f) => typeof f.path === 'string' && !isBadPath(f.path) && Number.isSafeInteger(f.size) && Number.isFinite(f.modified) && Array.isArray(f.chunks));
    if (!valid || (folder !== true && files.length !== 1)) throw new Error('Incomplete list of files');
    return { name, folder: folder === true, expires: expires ?? null, files };
  }
}

/** `id` and `key` belong together, and only devices of the vault know the key, so nobody else can have made the chunk. */
export async function openSharedChunk(id, key, sealed) {
  const imported = await crypto.subtle.importKey('raw', fromBase64url(key), 'AES-GCM', false, ['decrypt']);
  return open(imported, sealed, fromBase64url(id));
}
