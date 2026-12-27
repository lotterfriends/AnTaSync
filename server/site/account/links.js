// Makes links for downloads, as described in docs/PROTOCOL.md. Their secret never leaves this page.
import { ShareKeys } from '../share/share.js';
import { fromBase64url, toBase64url } from './vault.js';

const linkOf = (secret) => `${location.origin}/share/#${toBase64url(secret)}`;

/**
 * A link to the file or folder at `path`, which consists of `files`. `request` is what the server needs for it.
 * `expiresAt` is null for a link without an end.
 */
export async function makeLink(keys, path, isFolder, files, expiresAt) {
  const secret = crypto.getRandomValues(new Uint8Array(32));
  const share = await ShareKeys.derive(secret);
  const chunkKeys = new Map();
  for (const id of new Set(files.flatMap((file) => file.chunks))) chunkKeys.set(id, await keys.exportChunkKey(id));
  const name = path.split('/').at(-1);
  const content = {
    name,
    ...(isFolder && { folder: true }),
    expires: expiresAt,
    files: files.map((file) => ({
      path: isFolder ? file.path.slice(path.length + 1) : name,
      size: file.size,
      modified: file.modified,
      chunks: file.chunks.map((id) => [id, chunkKeys.get(id)]),
    })),
  };
  const info = { secret: toBase64url(secret), path, ...(isFolder && { folder: true }) };
  const request = {
    shareId: share.shareId,
    info: await keys.sealShareInfo(share.shareId, info),
    content: await share.sealContent(content),
    chunks: [...chunkKeys.keys()],
    expiresAt,
  };
  return { link: linkOf(secret), request };
}

/** What a link leads to, and the link itself. Undefined if the server altered what the vault noted about it. */
export async function openLink(keys, { shareId, info }) {
  const opened = await keys.openShareInfo(shareId, info).catch(() => undefined);
  return opened && { path: opened.path, isFolder: opened.folder === true, link: linkOf(fromBase64url(opened.secret)) };
}
