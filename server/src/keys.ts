import type { IncomingMessage, ServerResponse } from 'node:http';
import { isFileRequest } from './folders.ts';
import { bad, BASE64URL, counter, HttpError, MAX_CHUNK_BYTES, readJson, sendJson, text, VAULT_ID } from './http.ts';
import type { ApiAccess, Device, Store } from './store.ts';

/** Enough for a program that syncs many small files, but not for one that runs wild. */
export const MAX_REQUESTS_PER_MINUTE = 3000;
const MINUTE = 60 * 1000;

const READ = ['GET key', 'GET usage', 'GET folders', 'GET changes', 'GET files/:', 'GET files/:/history', 'GET chunks/:'];
/** What a key can do, by the path below the vault or a shared folder. Everything else is refused, also what is added later. */
const ALLOWED: Record<ApiAccess, Set<string>> = {
  read: new Set(READ),
  write: new Set([...READ, 'POST chunks/missing', 'PUT chunks/:', 'PUT files/:']),
};

/** `parts` is the path below `/v1`. */
function isAllowed(access: ApiAccess, method: string, parts: string[], deviceId: string): boolean {
  // A program that is done with its key can throw it away.
  if (method === 'DELETE' && parts.join('/') === `devices/${deviceId}`) return true;
  const isInFolder = parts[0] === 'folders' && isFileRequest(parts[2]);
  const [collection, id, ...rest] = isInFolder ? parts.slice(2) : parts;
  const route = id === undefined ? collection : [collection, id === 'missing' ? id : ':', ...rest].join('/');
  return ALLOWED[access].has(`${method} ${route}`);
}

/** A client that is still sending a chunk would otherwise only see the connection break, and not the answer. */
async function skipBody(req: IncomingMessage): Promise<void> {
  let size = 0;
  try {
    for await (const part of req as AsyncIterable<Buffer>) {
      size += part.length;
      if (size > MAX_CHUNK_BYTES) return;
    }
  } catch {
    // The client is gone.
  }
}

/** Refuses what the key of an API client is not for. Devices of the user can do everything. */
export function createKeyGuard(limit = MAX_REQUESTS_PER_MINUTE): (req: IncomingMessage, res: ServerResponse, parts: string[], device: Device) => Promise<void> {
  let start = 0;
  const counts = new Map<string, number>();
  return async (req, res, parts, { deviceId, access }) => {
    if (access === null) return;
    const now = Date.now();
    if (now - start >= MINUTE || now < start) {
      start = now;
      counts.clear();
    }
    const count = (counts.get(deviceId) ?? 0) + 1;
    counts.set(deviceId, count);
    if (count > limit) {
      await skipBody(req);
      res.setHeader('retry-after', Math.ceil((start + MINUTE - now) / 1000));
      throw new HttpError(429, 'too-many-requests');
    }
    if (!isAllowed(access, req.method ?? '', parts, deviceId)) throw new HttpError(403, 'not-allowed');
  };
}

/** Creates a key for a program. `creatorId` is the device or browser that asks for it. */
export async function createKey(req: IncomingMessage, res: ServerResponse, store: Store, vaultId: string, creatorId: string): Promise<void> {
  const body = await readJson(req);
  const access = body['access'];
  if (access !== 'read' && access !== 'write') throw bad('access');
  const expiresAt = body['expiresAt'] === null ? null : counter(body['expiresAt'], 'expiresAt');
  if (expiresAt !== null && expiresAt <= Date.now()) throw bad('expiresAt');
  const key = await store.createKey(vaultId, creatorId, {
    deviceId: text(body, 'deviceId', VAULT_ID),
    encName: text(body, 'encName', BASE64URL),
    access,
    expiresAt,
  });
  if (key === 'no-device') throw new HttpError(401, 'unauthorized');
  if (key === 'too-many') throw new HttpError(409, 'too-many');
  sendJson(res, 201, key);
}
