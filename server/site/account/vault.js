// Decrypts a vault in the browser, as described in docs/PROTOCOL.md. The key never leaves this page.

const ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
const text = new TextEncoder();

export function toBase64url(bytes) {
  const binary = Array.from(new Uint8Array(bytes), (byte) => String.fromCharCode(byte)).join('');
  return btoa(binary).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
}

export function fromBase64url(value) {
  const binary = atob(value.replaceAll('-', '+').replaceAll('_', '/'));
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

/** Returns the master key, or undefined if there is a typing mistake. */
export async function decodeRecoveryKey(input) {
  const letters = input.toUpperCase().replace(/[\s-]/g, '');
  if (!/^[A-Z2-7]{55}$/.test(letters)) return undefined;
  const bits = Array.from(letters, (letter) => ALPHABET.indexOf(letter).toString(2).padStart(5, '0')).join('');
  const bytes = Uint8Array.from(bits.match(/.{8}/g), (byte) => parseInt(byte, 2));
  const master = bytes.slice(0, 32);
  const check = new Uint8Array(await crypto.subtle.digest('SHA-256', master));
  return bytes[32] === check[0] && bytes[33] === check[1] ? master : undefined;
}

/** A path that leads out of the folder, or that no client may write. */
export const isBadPath = (path) => path.includes('\0') || path.split('/').some((part) => part === '' || part === '.' || part === '..');

const shareContext = (shareId) => text.encode(`antasync/v1/share-info\0${shareId}`);

export async function seal(key, content, additionalData) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const sealed = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData }, key, content);
  return new Uint8Array(await new Blob([iv, sealed]).arrayBuffer());
}

export class VaultKeys {
  static async derive(masterKey) {
    const master = await crypto.subtle.importKey('raw', masterKey, 'HKDF', false, ['deriveBits', 'deriveKey']);
    const hkdf = (label) => ({ name: 'HKDF', hash: 'SHA-256', salt: text.encode('antasync/v1'), info: text.encode(label) });
    const hmac = (label) =>
      crypto.subtle.deriveKey(hkdf(label), master, { name: 'HMAC', hash: 'SHA-256', length: 256 }, false, ['sign']);
    const aes = (label) => crypto.subtle.deriveKey(hkdf(label), master, { name: 'AES-GCM', length: 256 }, false, ['decrypt']);
    const keys = new VaultKeys();
    const id = new Uint8Array(await crypto.subtle.deriveBits(hkdf('vault-id'), master, 128));
    keys.vaultId = Array.from(id, (byte) => byte.toString(16).padStart(2, '0')).join('');
    [keys.pathId, keys.chunkId, keys.chunkKey] = await Promise.all(['path-id', 'chunk-id', 'chunk-key'].map(hmac));
    [keys.metadata, keys.deviceName] = await Promise.all(['metadata', 'device-name'].map(aes));
    const usages = ['encrypt', 'decrypt'];
    keys.shareInfo = await crypto.subtle.deriveKey(hkdf('share-info'), master, { name: 'AES-GCM', length: 256 }, false, usages);
    return keys;
  }

  async #open(key, sealed, additionalData) {
    const iv = sealed.subarray(0, 12);
    return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv, additionalData }, key, sealed.subarray(12)));
  }

  /** Throws if the version is damaged or does not belong to this file. */
  async openVersion({ fileId, rev, meta }) {
    const context = text.encode(`antasync/v1/meta\0${fileId}\0${rev}`);
    const version = JSON.parse(new TextDecoder().decode(await this.#open(this.metadata, fromBase64url(meta), context)));
    const { path, size, modified, chunks } = version;
    if (typeof path !== 'string' || !Number.isSafeInteger(size) || !Number.isFinite(modified) || !Array.isArray(chunks)) {
      throw new Error('Incomplete metadata');
    }
    const id = toBase64url(await crypto.subtle.sign('HMAC', this.pathId, text.encode(path)));
    if (id !== fileId || isBadPath(path)) throw new Error('Metadata of another file');
    return { path, size, modified, chunks, device: version.device, deleted: version.deleted === true };
  }

  async openChunk(chunkId, sealed) {
    const id = fromBase64url(chunkId);
    const raw = await crypto.subtle.sign('HMAC', this.chunkKey, id);
    const key = await crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['decrypt']);
    const content = await this.#open(key, sealed, id);
    if (toBase64url(await crypto.subtle.sign('HMAC', this.chunkId, content)) !== chunkId) throw new Error('Another chunk');
    return content;
  }

  /** Opens this one chunk, and nothing else. For links. */
  async exportChunkKey(chunkId) {
    return toBase64url(await crypto.subtle.sign('HMAC', this.chunkKey, fromBase64url(chunkId)));
  }

  async sealShareInfo(shareId, info) {
    return toBase64url(await seal(this.shareInfo, text.encode(JSON.stringify(info)), shareContext(shareId)));
  }

  async openShareInfo(shareId, sealed) {
    return JSON.parse(new TextDecoder().decode(await this.#open(this.shareInfo, fromBase64url(sealed), shareContext(shareId))));
  }

  /** Returns undefined for a name that does not decrypt. */
  async openDeviceName(deviceId, encName) {
    try {
      const context = text.encode(`antasync/v1/device-name\0${deviceId}`);
      return new TextDecoder().decode(await this.#open(this.deviceName, fromBase64url(encName), context));
    } catch {
      return undefined;
    }
  }
}
