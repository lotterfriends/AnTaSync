import type { IncomingMessage, RequestListener, ServerResponse } from 'node:http';
import { createAccount } from './account.ts';
import { createAdmin } from './admin.ts';
import { bad, bearer, HttpError, ID, readBody, readJson, sameSecret, sendChunk, sendJson, VAULT_ID } from './http.ts';
import { cleanCode } from './invitation.ts';
import { Mail } from './mail.ts';
import type { Site } from './site.ts';
import { DeviceExistsError, QuotaError, UserLimitError, type ChangePage, type Device, type Store } from './store.ts';

export const PROTOCOL_VERSION = 1;
/** 4 MiB plaintext + 12 byte nonce + 16 byte tag. */
export const MAX_CHUNK_BYTES = 4 * 1024 * 1024 + 28;
const MAX_META_BYTES = 32 * 1024 * 1024;
/** Enough for a path of 4096 bytes, with every one of them escaped. */
const MAX_SHARE_INFO = 40 * 1024;
const MAX_IDS_PER_CHECK = 10_000;
const MAX_WAIT_SECONDS = 50;
const INVITE_TTL_MS = 15 * 60 * 1000;

const DEVICE_ID = VAULT_ID;
const EPOCH = /^[0-9a-f]{0,32}$/;
const BASE64URL = /^[A-Za-z0-9_-]+$/;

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

export interface App {
  handler: RequestListener;
  /** Ends all waiting change requests, so that the server can shut down. */
  releaseWaiters(): void;
}

export interface AppOptions {
  /** Without it, the server delivers no pages. */
  site?: Site | undefined;
  /** With it, the server can be managed in the browser, and new vaults have to be approved there. */
  adminPassword?: string | undefined;
  /** With it, users can sign in with their email address, as soon as a mail server is set up. */
  mail?: Mail | undefined;
}

export function createApp(store: Store, setupToken: string, { site, adminPassword, mail }: AppOptions = {}): App {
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

  const admin = adminPassword === undefined ? undefined : createAdmin(store, adminPassword, notify, mail ?? new Mail(store));
  const account = mail && createAccount(store, mail, notify);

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
      const token = bearer(req);
      const isSetupToken = sameSecret(token, setupToken);
      // Instead of the setup token, someone who was invited has a code of their own.
      const code = isSetupToken ? undefined : cleanCode(token);
      if (!isSetupToken && code === undefined) throw new HttpError(401, 'unauthorized');
      const body = await readJson(req);
      const vaultId = text(body, 'vaultId', VAULT_ID);
      const deviceId = text(body, 'deviceId', DEVICE_ID);
      const encName = text(body, 'encName', BASE64URL);
      const created =
        code === undefined
          ? await store.createVault(vaultId, deviceId, encName, !admin)
          : await store.createInvitedVault(code, vaultId, deviceId, encName);
      if (created === null) throw new HttpError(401, 'unauthorized');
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

    if (parts[1] === 'shared' && req.method === 'GET') return handleShared(req, res, parts);

    if (admin && parts[1] === 'admin') return admin(req, res, parts.slice(2));
    if (account && parts[1] === 'account') return account(req, res, parts.slice(2), url.searchParams);

    // Everything below needs a registered device, and is limited to that device's vault.
    const device = await signIn(req);
    // Leaving is always possible, alone or with the whole vault.
    if (route !== 'DELETE /v1/vault' && route !== `DELETE /v1/devices/${device.deviceId}`) checkApproved(device);
    return handleDevice(req, res, url, parts, route, device);
  }

  /** For whoever has a link. The answer does not tell why a link does not work. */
  async function handleShared(req: IncomingMessage, res: ServerResponse, parts: string[]): Promise<void> {
    const token = bearer(req);
    if (parts.length === 2) {
      const share = await store.openShare(token);
      if (share) return sendJson(res, 200, share);
    }
    if (parts.length === 4 && parts[2] === 'chunks') {
      const chunkId = parts[3]!;
      if (!ID.test(chunkId)) throw bad('chunkId');
      const vaultId = await store.vaultOfSharedChunk(token, chunkId);
      if (vaultId) return sendChunk(res, store, vaultId, chunkId);
    }
    throw new HttpError(404, 'not-found');
  }

  async function signIn(req: IncomingMessage): Promise<Device> {
    const device = await store.authenticate(bearer(req));
    if (!device) throw new HttpError(401, 'unauthorized');
    return device;
  }

  function checkApproved({ approved, vaultId }: Device): void {
    // With the id, the user can tell the operator which vault it is about.
    if (!approved) throw new HttpError(403, 'not-approved', { vaultId });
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

    if (route === 'GET /v1/shares') return sendJson(res, 200, { shares: await store.listShares(vaultId) });

    if (route === 'POST /v1/shares') {
      const body = await readJson(req, MAX_META_BYTES);
      const expiresAt = body['expiresAt'] === null ? null : counter(body['expiresAt'], 'expiresAt');
      if (expiresAt !== null && expiresAt <= Date.now()) throw bad('expiresAt');
      const result = await store.addShare(vaultId, {
        shareId: text(body, 'shareId', ID),
        info: text(body, 'info', BASE64URL, MAX_SHARE_INFO),
        content: text(body, 'content', BASE64URL, MAX_META_BYTES),
        chunks: idList(body, 'chunks'),
        expiresAt,
      });
      if (result.status === 'no-vault') throw new HttpError(401, 'unauthorized');
      if (result.status === 'exists') throw new HttpError(409, 'share-exists');
      if (result.status === 'missing-chunks') throw new HttpError(422, 'missing-chunks', { missing: result.missing });
      res.writeHead(201).end();
      return;
    }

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
          // The device or the whole vault may have been removed or locked while waiting.
          checkApproved(await signIn(req));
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

    if (collection === 'shares' && parts.length === 3 && req.method === 'DELETE') {
      if (!ID.test(id)) throw bad('shareId');
      if (!(await store.removeShare(vaultId, id))) throw new HttpError(404, 'not-found');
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
        return sendChunk(res, store, vaultId, id);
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
        return sendJson(res, 200, {
          versions: await store.history(vaultId, id),
          versioned: await store.isVersioned(vaultId, id),
        });
      }
      if (parts.length === 4 && sub === 'versioned' && req.method === 'PUT') {
        const { versioned } = await readJson(req);
        if (typeof versioned !== 'boolean') throw bad('versioned');
        if (!(await store.setVersioned(vaultId, id, versioned))) throw new HttpError(404, 'unknown-file');
        res.writeHead(204).end();
        return;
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
        } else if (error instanceof UserLimitError) {
          sendJson(res, 507, { error: 'user-limit' });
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
