// Decrypts and encrypts the files of a vault in the browser, as described in docs/PROTOCOL.md. The key never leaves this page.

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
  const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData }, key, content));
  const result = new Uint8Array(iv.length + sealed.length);
  result.set(iv);
  result.set(sealed, iv.length);
  return result;
}

/** Files are split into parts of this size. */
export const CHUNK_SIZE = 4 * 1024 * 1024;

const metaContext = (fileId, rev) => text.encode(`antasync/v1/meta\0${fileId}\0${rev}`);

const rememberedKey = (unlockKey, usage) => crypto.subtle.importKey('raw', fromBase64url(unlockKey), 'AES-GCM', false, [usage]);
const rememberedContext = (browserId) => text.encode(`antasync/v1/remembered-key\0${browserId}`);

/** The master key as a browser keeps it. The server has the `unlockKey`, and forgets it when the browser is signed out. */
export async function sealMasterKey(unlockKey, browserId, master) {
  return toBase64url(await seal(await rememberedKey(unlockKey, 'encrypt'), master, rememberedContext(browserId)));
}

/** Throws if it was sealed for another session. */
export async function openMasterKey(unlockKey, browserId, sealed) {
  const bytes = fromBase64url(sealed);
  const algorithm = { name: 'AES-GCM', iv: bytes.subarray(0, 12), additionalData: rememberedContext(browserId) };
  return new Uint8Array(await crypto.subtle.decrypt(algorithm, await rememberedKey(unlockKey, 'decrypt'), bytes.subarray(12)));
}

export class VaultKeys {
  static async derive(masterKey) {
    const master = await crypto.subtle.importKey('raw', masterKey, 'HKDF', false, ['deriveBits', 'deriveKey']);
    const hkdf = (label) => ({ name: 'HKDF', hash: 'SHA-256', salt: text.encode('antasync/v1'), info: text.encode(label) });
    const hmac = (label) =>
      crypto.subtle.deriveKey(hkdf(label), master, { name: 'HMAC', hash: 'SHA-256', length: 256 }, false, ['sign']);
    const aes = (label) => crypto.subtle.deriveKey(hkdf(label), master, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
    const keys = new VaultKeys();
    const id = new Uint8Array(await crypto.subtle.deriveBits(hkdf('vault-id'), master, 128));
    keys.vaultId = Array.from(id, (byte) => byte.toString(16).padStart(2, '0')).join('');
    // Shows the server that the user knows the recovery key, without telling the key.
    keys.login = toBase64url(await crypto.subtle.deriveBits(hkdf('login'), master, 256));
    [keys.pathId, keys.chunkId, keys.chunkKey] = await Promise.all(['path-id', 'chunk-id', 'chunk-key'].map(hmac));
    [keys.metadata, keys.deviceName, keys.shareInfo, keys.folder] = await Promise.all(['metadata', 'device-name', 'share-info', 'folder'].map(aes));
    return keys;
  }

  async #open(key, sealed, additionalData) {
    const iv = sealed.subarray(0, 12);
    return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv, additionalData }, key, sealed.subarray(12)));
  }

  async #hmac(key, content) {
    return new Uint8Array(await crypto.subtle.sign('HMAC', key, content));
  }

  async fileId(path) {
    return toBase64url(await this.#hmac(this.pathId, text.encode(path)));
  }

  async #keyOfChunk(id) {
    return crypto.subtle.importKey('raw', await this.#hmac(this.chunkKey, id), 'AES-GCM', false, ['encrypt', 'decrypt']);
  }

  /**
   * Throws if the version is damaged or does not belong to this file. `extra` has the fields of newer clients, which have
   * to be kept when the file is changed.
   */
  async openVersion({ fileId, rev, meta }) {
    const content = await this.#open(this.metadata, fromBase64url(meta), metaContext(fileId, rev));
    const { path, size, modified, chunks, device, deleted, ...extra } = JSON.parse(new TextDecoder().decode(content));
    if (typeof path !== 'string' || !Number.isSafeInteger(size) || !Number.isFinite(modified) || !Array.isArray(chunks)) {
      throw new Error('Incomplete metadata');
    }
    if ((await this.fileId(path)) !== fileId || isBadPath(path)) throw new Error('Metadata of another file');
    return { fileId, rev, path, size, modified, chunks, device, deleted: deleted === true, extra };
  }

  /** The metadata of a new version, for `openVersion`. */
  async sealVersion(fileId, rev, { extra, path, size, modified, chunks, device }) {
    const json = JSON.stringify({ ...extra, path, size, modified, chunks, device });
    return toBase64url(await seal(this.metadata, text.encode(json), metaContext(fileId, rev)));
  }

  async openChunk(chunkId, sealed) {
    const id = fromBase64url(chunkId);
    const content = await this.#open(await this.#keyOfChunk(id), sealed, id);
    if (toBase64url(await this.#hmac(this.chunkId, content)) !== chunkId) throw new Error('Another chunk');
    return content;
  }

  /** Opens this one chunk, and nothing else. For links. */
  async exportChunkKey(chunkId) {
    return toBase64url(await this.#hmac(this.chunkKey, fromBase64url(chunkId)));
  }

  async sealShareInfo(shareId, info) {
    return toBase64url(await seal(this.shareInfo, text.encode(JSON.stringify(info)), shareContext(shareId)));
  }

  async openShareInfo(shareId, sealed) {
    return JSON.parse(new TextDecoder().decode(await this.#open(this.shareInfo, fromBase64url(sealed), shareContext(shareId))));
  }

  async sealChunk(content) {
    const id = await this.#hmac(this.chunkId, content);
    return { id: toBase64url(id), sealed: await seal(await this.#keyOfChunk(id), content, id) };
  }

  /**
   * Where a shared folder is among the files, and its own keys. Undefined if its owner has not let the vault in yet.
   * Throws if it is damaged.
   */
  async openFolder({ folderId, sealed }) {
    const content = await this.#open(this.folder, fromBase64url(sealed), text.encode(`antasync/v1/folder\0${folderId}`));
    const { key, path } = JSON.parse(new TextDecoder().decode(content));
    if (key === undefined) return undefined;
    const keys = await VaultKeys.derive(fromBase64url(key));
    if (keys.vaultId !== folderId || typeof path !== 'string' || isBadPath(path)) throw new Error('Another folder');
    return { path, keys };
  }

  async sealDeviceName(deviceId, name) {
    return toBase64url(await seal(this.deviceName, text.encode(name), text.encode(`antasync/v1/device-name\0${deviceId}`)));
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
