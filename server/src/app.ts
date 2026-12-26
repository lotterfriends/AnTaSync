import { createHash, timingSafeEqual } from 'node:crypto';
import type { IncomingMessage, RequestListener, ServerResponse } from 'node:http';
import { pipeline } from 'node:stream/promises';
import type { Site } from './site.ts';
import { DeviceExistsError, QuotaError, type ChangePage, type Device, type Store } from './store.ts';

export const PROTOCOL_VERSION = 1;
/** 4 MiB plaintext + 12 byte nonce + 16 byte tag. */
export const MAX_CHUNK_BYTES = 4 * 1024 * 1024 + 28;
const MAX_META_BYTES = 32 * 1024 * 1024;
const MAX_SMALL_BODY = 64 * 1024;
const MAX_IDS_PER_CHECK = 10_000;
const MAX_WAIT_SECONDS = 50;
const INVITE_TTL_MS = 15 * 60 * 1000;

const ID = /^[A-Za-z0-9_-]{43}$/;
const VAULT_ID = /^[0-9a-f]{32}$/;
const DEVICE_ID = VAULT_ID;
const EPOCH = /^[0-9a-f]{0,32}$/;
const BASE64URL = /^[A-Za-z0-9_-]+$/;

class HttpError extends Error {
  readonly status: number;
  readonly code: string;
  readonly extra: object;
  constructor(status: number, code: string, extra: object = {}) {
    super(code);
    this.status = status;
    this.code = code;
    this.extra = extra;
  }
}

const bad = (what: string): HttpError => new HttpError(400, 'bad-request', { detail: what });

async function readBody(req: IncomingMessage, limit: number): Promise<Buffer> {
  if (Number(req.headers['content-length'] ?? 0) > limit) throw new HttpError(413, 'too-large');
  const parts: Buffer[] = [];
  let size = 0;
  for await (const part of req as AsyncIterable<Buffer>) {
    size += part.length;
    if (size > limit) throw new HttpError(413, 'too-large');
    parts.push(part);
  }
  return Buffer.concat(parts, size);
}

async function readJson(req: IncomingMessage, limit = MAX_SMALL_BODY): Promise<Record<string, unknown>> {
  const body = await readBody(req, limit);
  let value: unknown;
  try {
    value = JSON.parse(body.toString('utf8'));
  } catch {
    throw bad('invalid JSON');
  }
  if (typeof value !== 'object' || value === null || Array.isArray(value)) throw bad('expected a JSON object');
  return value as Record<string, unknown>;
}

function text(body: Record<string, unknown>, key: string, pattern: RegExp, maxLength = 1024): string {
  const value = body[key];
  if (typeof value !== 'string' || value.length > maxLength || !pattern.test(value)) throw bad(key);
  return value;
}

function idList(body: Record<string, unknown>, key: string): string[] {
  const value = body[key];
  if (!Array.isArray(value) || !value.every((id): id is string => typeof id === 'string' && ID.test(id))) throw bad(key);
  return value;
}

function counter(value: unknown, name: string): number {
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 0) throw bad(name);
  return value;
}

function sendJson(res: ServerResponse, status: number, body: object): void {
  const data = Buffer.from(JSON.stringify(body));
  res.writeHead(status, { 'content-type': 'application/json', 'content-length': data.length, 'cache-control': 'no-store' });
  res.end(data);
}

function bearer(req: IncomingMessage): string {
  const match = /^Bearer ([^\s]{1,512})$/.exec(req.headers.authorization ?? '');
  if (!match) throw new HttpError(401, 'unauthorized');
  return match[1]!;
}

function sameSecret(a: string, b: string): boolean {
  const hash = (s: string): Buffer => createHash('sha256').update(s).digest();
  return timingSafeEqual(hash(a), hash(b));
}

export interface App {
  handler: RequestListener;
  /** Ends all waiting change requests, so that the server can shut down. */
  releaseWaiters(): void;
}

/** Without `site`, the server only offers the sync protocol. */
export function createApp(store: Store, setupToken: string, site?: Site): App {
  const waiters = new Map<string, Set<() => void>>();

  const notify = (vaultId: string): void => {
    for (const wake of [...(waiters.get(vaultId) ?? [])]) wake();
  };

  /** `changed` ends with the next commit, after `seconds`, when the client leaves, or by calling `stop`. */
  function watchVault(vaultId: string, seconds: number, res: ServerResponse): { changed: Promise<void>; stop(): void } {
    const { promise, resolve } = Promise.withResolvers<void>();
    const set = waiters.get(vaultId) ?? new Set();
    waiters.set(vaultId, set);
    const stop = (): void => {
      clearTimeout(timer);
      res.off('close', stop);
      set.delete(stop);
      if (set.size === 0 && waiters.get(vaultId) === set) waiters.delete(vaultId);
      resolve();
    };
    const timer = setTimeout(stop, seconds * 1000);
    res.on('close', stop);
    set.add(stop);
    return { changed: promise, stop };
  }

  async function handle(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const target = req.url ?? '/';
    // Not resolved against a base: that would take the `x` of `//x` for a host, and fail for `//`.
    const url = URL.parse(target.startsWith('/') ? `http://localhost${target}` : target);
    if (!url) throw bad('url');
    const parts = url.pathname.split('/').slice(1);
    const route = `${req.method} ${url.pathname}`;
    if (parts[0] !== 'v1') {
      if (site?.(req, res, url.pathname)) return;
      throw new HttpError(404, 'not-found');
    }

    if (route === 'GET /v1/health') return sendJson(res, 200, { name: 'antasync', protocol: PROTOCOL_VERSION });

    if (route === 'POST /v1/vaults') {
      if (!sameSecret(bearer(req), setupToken)) throw new HttpError(401, 'unauthorized');
      const body = await readJson(req);
      const created = await store.createVault(
        text(body, 'vaultId', VAULT_ID),
        text(body, 'deviceId', DEVICE_ID),
        text(body, 'encName', BASE64URL),
      );
      if (!created) throw new HttpError(409, 'vault-exists');
      return sendJson(res, 201, created);
    }

    if (route === 'POST /v1/join') {
      const body = await readJson(req);
      const joined = await store.redeemInvite(
        text(body, 'invite', BASE64URL),
        text(body, 'vaultId', VAULT_ID),
        text(body, 'deviceId', DEVICE_ID),
        text(body, 'encName', BASE64URL),
      );
      if (!joined) throw new HttpError(403, 'invalid-invite');
      return sendJson(res, 201, joined);
    }

    // Everything below needs a registered device, and is limited to that device's vault.
    const device = await store.authenticate(bearer(req));
    if (!device) throw new HttpError(401, 'unauthorized');
    return handleDevice(req, res, url, parts, route, device);
  }

  async function handleDevice(
    req: IncomingMessage,
    res: ServerResponse,
    url: URL,
    parts: string[],
    route: string,
    { vaultId, deviceId }: Device,
  ): Promise<void> {
    if (route === 'DELETE /v1/vault') {
      // Naming the vault keeps a stray request from erasing everything.
      if (text(await readJson(req), 'vaultId', VAULT_ID) !== vaultId) throw bad('vaultId');
      await store.deleteVault(vaultId);
      notify(vaultId);
      res.writeHead(204).end();
      return;
    }

    if (route === 'POST /v1/invites') {
      const invite = await store.createInvite(vaultId, INVITE_TTL_MS, deviceId);
      if (!invite) throw new HttpError(401, 'unauthorized');
      return sendJson(res, 201, invite);
    }

    if (route === 'GET /v1/usage') return sendJson(res, 200, await store.usage(vaultId));

    if (route === 'DELETE /v1/history') {
      await store.deleteOldVersions(vaultId);
      res.writeHead(204).end();
      return;
    }

    if (route === 'GET /v1/devices') return sendJson(res, 200, { devices: await store.listDevices(vaultId) });

    if (route === 'GET /v1/changes') {
      const since = counter(Number(url.searchParams.get('since') ?? 0), 'since');
      const wait = Math.min(counter(Number(url.searchParams.get('wait') ?? 0), 'wait'), MAX_WAIT_SECONDS);
      const epoch = url.searchParams.get('epoch') ?? undefined;
      if (epoch !== undefined && !EPOCH.test(epoch)) throw bad('epoch');
      const changes = async (): Promise<ChangePage> => {
        const page = await store.changes(vaultId, since, epoch);
        if (!page) throw new HttpError(409, 'rolled-back');
        return page;
      };
      // Watching starts before looking, so that no commit slips through in between.
      const watch = watchVault(vaultId, wait, res);
      try {
        let page = await changes();
        // A cursor ahead of the server (restored from a backup) must be reported at once, not waited for.
        if (page.changes.length === 0 && page.head === since && wait > 0) {
          await watch.changed;
          if (res.destroyed) return;
          // The device or the whole vault may have been removed while waiting.
          if (!(await store.authenticate(bearer(req)))) throw new HttpError(401, 'unauthorized');
          page = await changes();
        }
        return sendJson(res, 200, page);
      } finally {
        watch.stop();
      }
    }

    if (route === 'POST /v1/chunks/missing') {
      const ids = idList(await readJson(req, MAX_IDS_PER_CHECK * 50), 'ids');
      if (ids.length > MAX_IDS_PER_CHECK) throw bad('ids');
      const missing = await store.missingChunks(vaultId, ids);
      return sendJson(res, 200, { missing, free: await store.free(vaultId) });
    }

    const [, collection, id = '', sub] = parts;

    if (collection === 'devices' && parts.length === 3 && req.method === 'DELETE') {
      if (!DEVICE_ID.test(id)) throw bad('deviceId');
      if (!(await store.removeDevice(vaultId, id))) throw new HttpError(404, 'not-found');
      res.writeHead(204).end();
      return;
    }

    if (collection === 'chunks' && parts.length === 3) {
      if (!ID.test(id)) throw bad('chunkId');
      if (req.method === 'PUT') {
        const data = await readBody(req, MAX_CHUNK_BYTES);
        if (data.length <= 28) throw bad('chunk');
        await store.putChunk(vaultId, id, data);
        res.writeHead(204).end();
        return;
      }
      if (req.method === 'GET') {
        const chunk = await store.openChunk(vaultId, id);
        if (!chunk) throw new HttpError(404, 'not-found');
        res.writeHead(200, { 'content-type': 'application/octet-stream', 'content-length': chunk.size });
        await pipeline(chunk.file.createReadStream(), res);
        return;
      }
    }

    if (collection === 'files') {
      if (!ID.test(id)) throw bad('fileId');
      if (parts.length === 3 && req.method === 'PUT') {
        const body = await readJson(req, MAX_META_BYTES);
        const result = await store.commit(
          vaultId,
          id,
          counter(body['baseRev'], 'baseRev'),
          text(body, 'meta', BASE64URL, MAX_META_BYTES),
          idList(body, 'chunks'),
        );
        if (result.status === 'no-vault') throw new HttpError(401, 'unauthorized');
        if (result.status === 'conflict') throw new HttpError(409, 'conflict', { rev: result.rev });
        if (result.status === 'missing-chunks') throw new HttpError(422, 'missing-chunks', { missing: result.missing });
        notify(vaultId);
        return sendJson(res, 200, { rev: result.rev, seq: result.seq });
      }
      if (parts.length === 3 && req.method === 'GET') {
        const current = await store.current(vaultId, id);
        if (!current) throw new HttpError(404, 'not-found');
        return sendJson(res, 200, current);
      }
      if (parts.length === 4 && sub === 'history' && req.method === 'GET') {
        return sendJson(res, 200, { versions: await store.history(vaultId, id) });
      }
    }

    throw new HttpError(404, 'not-found');
  }

  return {
    handler: (req, res) => {
      handle(req, res).catch((error: unknown) => {
        if (res.headersSent || res.destroyed) {
          res.destroy();
          return;
        }
        // The rest of a rejected request body is not worth reading.
        res.setHeader('connection', 'close');
        if (error instanceof HttpError) {
          sendJson(res, error.status, { error: error.code, ...error.extra });
        } else if (error instanceof DeviceExistsError) {
          sendJson(res, 409, { error: 'device-exists' });
        } else if (error instanceof QuotaError) {
          sendJson(res, 507, { error: 'quota-exceeded' });
        } else if ((error as NodeJS.ErrnoException).code === 'ENOSPC') {
          sendJson(res, 507, { error: 'storage-full' });
        } else {
          console.error('Request failed:', error);
          sendJson(res, 500, { error: 'internal' });
        }
      });
    },
    releaseWaiters: () => {
      for (const vaultId of [...waiters.keys()]) notify(vaultId);
    },
  };
}
