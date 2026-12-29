import type { IncomingMessage, RequestListener, ServerResponse } from 'node:http';
import { createAccount } from './account.ts';
import { createAdmin, type AdminOptions } from './admin.ts';
import {
  bad,
  BASE64URL,
  bearer,
  counter,
  HttpError,
  ID,
  idList,
  readJson,
  receiveChunk,
  receiveVersion,
  sameSecret,
  sendChunk,
  sendJson,
  text,
  VAULT_ID,
  waitSeconds,
  type Watch,
} from './http.ts';
import { createFolders, followers, isFileRequest } from './folders.ts';
import { cleanCode } from './invitation.ts';
import { createKey, createKeyGuard } from './keys.ts';
import { Mail } from './mail.ts';
import { createPairings } from './pairings.ts';
import { handleShares } from './shares.ts';
import type { Site } from './site.ts';
import { DeviceExistsError, QuotaError, UserLimitError, type ChangePage, type Device, type Store } from './store.ts';

export { MAX_CHUNK_BYTES } from './http.ts';
export const PROTOCOL_VERSION = 1;
const MAX_IDS_PER_CHECK = 10_000;
const INVITE_TTL_MS = 15 * 60 * 1000;

const DEVICE_ID = VAULT_ID;
const EPOCH = /^[0-9a-f]{0,32}$/;

export interface App {
  handler: RequestListener;
  /** Ends all waiting change requests, so that the server can shut down. */
  releaseWaiters(): void;
}

export interface AppOptions extends AdminOptions {
  /** Without it, the server delivers no pages. */
  site?: Site | undefined;
  /** With it, the server can be managed in the browser, and new vaults have to be approved there. */
  adminPassword?: string | undefined;
  /** With it, users can sign in with their email address, as soon as a mail server is set up. */
  mail?: Mail | undefined;
  /** The address of this server for links in emails, without a slash at the end. By default the one that clients use. */
  publicUrl?: string | undefined;
  /** For each key of a program. */
  requestsPerMinute?: number | undefined;
}

export function createApp(store: Store, setupToken: string, { site, adminPassword, mail, publicUrl, log, legal, requestsPerMinute }: AppOptions = {}): App {
  const waiters = new Map<string, Set<() => void>>();

  const notify = (vaultId: string): void => {
    for (const wake of [...(waiters.get(vaultId) ?? [])]) wake();
  };

  const watchVaults: Watch = (vaultIds, seconds, res) => {
    const { promise, resolve } = Promise.withResolvers<void>();
    const stop = (): void => {
      clearTimeout(timer);
      res.off('close', stop);
      for (const id of vaultIds) {
        const set = waiters.get(id);
        if (set?.delete(stop) && set.size === 0) waiters.delete(id);
      }
      resolve();
    };
    const timer = setTimeout(stop, seconds * 1000);
    res.on('close', stop);
    for (const id of vaultIds) waiters.set(id, (waiters.get(id) ?? new Set()).add(stop));
    return { changed: promise, stop };
  };

  const admin = adminPassword === undefined ? undefined : createAdmin(store, adminPassword, notify, mail ?? new Mail(store), { log, legal });
  const folders = createFolders(store, mail, publicUrl, notify);
  const pairings = createPairings(watchVaults, notify, async (vaultId, deviceId) =>
    (await store.listDevices(vaultId)).some((device) => device.deviceId === deviceId),
  );
  const guard = createKeyGuard(requestsPerMinute);
  const account = mail && createAccount(store, mail, notify, watchVaults);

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
    if (parts[1] === 'pair') return pairings.forNewDevice(req, res, parts.slice(2), url.searchParams);

    if (admin && parts[1] === 'admin') return admin(req, res, parts.slice(2));
    if (account && parts[1] === 'account') return account(req, res, parts.slice(2), url.searchParams);

    // Everything below needs a registered device, and is limited to that device's vault.
    const device = await signIn(req);
    await guard(req, res, parts.slice(1), device);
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
    { vaultId, deviceId, access, expiresAt }: Device,
  ): Promise<void> {
    if (parts[1] === 'folders' || parts[1] === 'folder-invites') {
      const [, , folderId = '', ...rest] = parts;
      if (!isFileRequest(rest[0])) return folders(req, res, parts.slice(1), vaultId);
      if (!VAULT_ID.test(folderId)) throw bad('folderId');
      const check = async (): Promise<void> => {
        if (!(await store.folderRole(vaultId, folderId))) throw new HttpError(403, 'no-access');
      };
      await check();
      return handleFiles(req, res, url, rest, folderId, check);
    }
    if (isFileRequest(parts[1])) return handleFiles(req, res, url, parts.slice(1), vaultId, async () => {});

    if (route === 'DELETE /v1/vault') {
      // Naming the vault keeps a stray request from erasing everything.
      if (text(await readJson(req), 'vaultId', VAULT_ID) !== vaultId) throw bad('vaultId');
      const others = await followers(store, vaultId);
      await store.deleteVault(vaultId);
      for (const id of [vaultId, ...others]) notify(id);
      res.writeHead(204).end();
      return;
    }

    if (route === 'POST /v1/invites') {
      const invite = await store.createInvite(vaultId, INVITE_TTL_MS, deviceId);
      if (!invite) throw new HttpError(401, 'unauthorized');
      return sendJson(res, 201, invite);
    }

    if (parts[1] === 'pairings') {
      return pairings.forDevice(req, res, parts.slice(2), { vaultId, deviceId }, url.searchParams, async () => checkApproved(await signIn(req)));
    }

    // With the id of the vault, a program can check that it was given the right recovery key.
    if (route === 'GET /v1/key') return sendJson(res, 200, { vaultId, deviceId, access, expiresAt });
    if (route === 'POST /v1/keys') return createKey(req, res, store, vaultId, deviceId);

    if (route === 'GET /v1/usage') return sendJson(res, 200, await store.usage(vaultId));

    if (route === 'DELETE /v1/history') {
      await store.deleteOldVersions(vaultId);
      res.writeHead(204).end();
      return;
    }

    if (route === 'GET /v1/devices') return sendJson(res, 200, { devices: await store.listDevices(vaultId) });

    if (parts[1] === 'shares') return handleShares(req, res, store, vaultId, parts.slice(2));

    const [, collection, id = ''] = parts;

    if (collection === 'devices' && parts.length === 3 && req.method === 'DELETE') {
      if (!DEVICE_ID.test(id)) throw bad('deviceId');
      if (!(await store.removeDevice(vaultId, id))) throw new HttpError(404, 'not-found');
      res.writeHead(204).end();
      return;
    }

    throw new HttpError(404, 'not-found');
  }

  /** What there is for the files of a vault and of a shared folder alike. `check` throws if access has ended. */
  async function handleFiles(
    req: IncomingMessage,
    res: ServerResponse,
    url: URL,
    parts: string[],
    vaultId: string,
    check: () => Promise<void>,
  ): Promise<void> {
    const route = `${req.method} ${parts.join('/')}`;
    if (route === 'GET changes') {
      const since = counter(Number(url.searchParams.get('since') ?? 0), 'since');
      const wait = waitSeconds(url.searchParams);
      const epoch = url.searchParams.get('epoch') ?? undefined;
      if (epoch !== undefined && !EPOCH.test(epoch)) throw bad('epoch');
      // Which shared folders the client knows of. It wants to hear about others.
      const folders = url.searchParams.get('folders') ?? undefined;
      const changes = async (): Promise<ChangePage & { folders?: string }> => {
        const page = await store.changes(vaultId, since, epoch);
        if (!page) throw new HttpError(409, 'rolled-back');
        return folders === undefined ? page : { ...page, folders: await store.foldersTag(vaultId) };
      };
      // Watching starts before looking, so that no commit slips through in between.
      const watch = watchVaults([vaultId], wait, res);
      try {
        let page = await changes();
        // A cursor ahead of the server (restored from a backup) must be reported at once, not waited for.
        if (page.changes.length === 0 && page.head === since && page.folders === folders && wait > 0) {
          await watch.changed;
          if (res.destroyed) return;
          // The device or the whole vault may have been removed or locked while waiting.
          checkApproved(await signIn(req));
          await check();
          page = await changes();
        }
        return sendJson(res, 200, page);
      } finally {
        watch.stop();
      }
    }

    if (route === 'POST chunks/missing') {
      const ids = idList(await readJson(req, MAX_IDS_PER_CHECK * 50), 'ids');
      if (ids.length > MAX_IDS_PER_CHECK) throw bad('ids');
      const missing = await store.missingChunks(vaultId, ids);
      return sendJson(res, 200, { missing, free: await store.free(vaultId) });
    }

    const [collection, id = '', sub] = parts;

    if (collection === 'chunks' && parts.length === 2) {
      if (!ID.test(id)) throw bad('chunkId');
      if (req.method === 'PUT') {
        return receiveChunk(req, res, store, vaultId, id);
      }
      if (req.method === 'GET') {
        return sendChunk(res, store, vaultId, id);
      }
    }

    if (collection === 'files') {
      if (!ID.test(id)) throw bad('fileId');
      if (parts.length === 2 && req.method === 'PUT') {
        await receiveVersion(req, res, store, vaultId, id);
        notify(vaultId);
        return;
      }
      if (parts.length === 2 && req.method === 'GET') {
        const current = await store.current(vaultId, id);
        if (!current) throw new HttpError(404, 'not-found');
        return sendJson(res, 200, current);
      }
      if (parts.length === 3 && sub === 'history' && req.method === 'GET') {
        const before = url.searchParams.get('before');
        return sendJson(res, 200, {
          versions: await store.history(vaultId, id, before === null ? undefined : counter(Number(before), 'before')),
          versioned: await store.isVersioned(vaultId, id),
        });
      }
      if (parts.length === 3 && sub === 'history' && req.method === 'DELETE') {
        if (!(await store.forgetHistory(vaultId, id))) throw new HttpError(404, 'unknown-file');
        res.writeHead(204).end();
        return;
      }
      if (parts.length === 3 && sub === 'versioned' && req.method === 'PUT') {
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
