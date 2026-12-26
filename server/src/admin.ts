import { createHash, createHmac } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { setTimeout as sleep } from 'node:timers/promises';
import { bad, bearer, HttpError, readJson, sameSecret, sendJson, VAULT_ID } from './http.ts';
import type { Store, VaultChanges } from './store.ts';

export const MIN_ADMIN_PASSWORD = 16;
const SESSION_HOURS = 12;
const COOKIE = 'antasync-admin';
/** The answer to a wrong password takes this long. Together with the length of the password, guessing is hopeless. */
const WRONG_PASSWORD_DELAY = 1000;
const MAX_NAME = 200;
const MAX_ADDRESS = 1000;
/** Everything that is not text, except for line breaks. */
const CONTROL = /[\u0000-\u0009\u000b-\u001f\u007f]/;

/** Answers the requests below `/v1/admin`. `parts` is the rest of the path. */
export type Admin = (req: IncomingMessage, res: ServerResponse, parts: string[]) => Promise<void>;

function words(body: Record<string, unknown>, key: string, maxLength: number): string {
  const value = body[key];
  if (typeof value !== 'string') throw bad(key);
  const text = value.replaceAll('\r\n', '\n').trim();
  if (text.length > maxLength || CONTROL.test(text)) throw bad(key);
  return text;
}

function changesFrom(body: Record<string, unknown>): VaultChanges {
  const changes: VaultChanges = {};
  if ('approved' in body) {
    if (typeof body['approved'] !== 'boolean') throw bad('approved');
    changes.approved = body['approved'];
  }
  if ('name' in body) {
    changes.name = words(body, 'name', MAX_NAME);
    if (changes.name.includes('\n')) throw bad('name');
  }
  if ('address' in body) changes.address = words(body, 'address', MAX_ADDRESS);
  if ('quota' in body) {
    const quota = body['quota'];
    if (quota !== null && !(Number.isSafeInteger(quota) && (quota as number) >= 0)) throw bad('quota');
    changes.quota = quota as number | null;
  }
  return changes;
}

/** `changed` is called after a vault was locked, unlocked or deleted, so that waiting devices learn about it. */
export function createAdmin(store: Store, password: string, changed: (vaultId: string) => void): Admin {
  // The session is signed with a key made from the password: it survives a restart, and a new password ends it.
  const key = createHash('sha256').update(`antasync admin session\n${password}`).digest();
  const sign = (expires: string): string => createHmac('sha256', key).update(expires).digest('base64url');

  const signedIn = (req: IncomingMessage): boolean => {
    const cookies = (req.headers.cookie ?? '').split(';').map((part) => part.trim().split('='));
    return cookies.some(([name, value = '']) => {
      const [expires = '', signature = ''] = value.split('.');
      return name === COOKIE && sameSecret(signature, sign(expires)) && Number(expires) > Date.now();
    });
  };

  const setSession = (req: IncomingMessage, res: ServerResponse, value: string, seconds: number): void => {
    // Behind a proxy, only the browser knows whether the connection is encrypted.
    const secure = req.headers.origin?.startsWith('https:') ? '; Secure' : '';
    res.setHeader('set-cookie', `${COOKIE}=${value}; Path=/v1/admin; Max-Age=${seconds}; HttpOnly; SameSite=Strict${secure}`);
  };

  return async (req, res, parts) => {
    const route = `${req.method} /${parts.join('/')}`;
    // `SameSite` still lets other subdomains through.
    const from = req.headers['sec-fetch-site'];
    if (from !== undefined && from !== 'same-origin' && from !== 'none') throw new HttpError(403, 'cross-site');

    if (route === 'POST /session') {
      if (!sameSecret(bearer(req), password)) {
        await sleep(WRONG_PASSWORD_DELAY);
        throw new HttpError(401, 'unauthorized');
      }
      const expires = String(Date.now() + SESSION_HOURS * 60 * 60 * 1000);
      setSession(req, res, `${expires}.${sign(expires)}`, SESSION_HOURS * 60 * 60);
      res.writeHead(204).end();
      return;
    }
    if (route === 'DELETE /session') {
      setSession(req, res, '', 0);
      res.writeHead(204).end();
      return;
    }

    if (!signedIn(req)) throw new HttpError(401, 'unauthorized');

    if (route === 'GET /vaults') {
      return sendJson(res, 200, { vaults: await store.describeVaults(), defaultQuota: store.defaultQuota });
    }

    const [collection, vaultId = ''] = parts;
    if (collection === 'vaults' && parts.length === 2) {
      if (!VAULT_ID.test(vaultId)) throw bad('vaultId');
      if (req.method === 'PATCH') {
        const changes = changesFrom(await readJson(req));
        if (!(await store.updateVault(vaultId, changes))) throw new HttpError(404, 'not-found');
        if (changes.approved !== undefined) changed(vaultId);
        res.writeHead(204).end();
        return;
      }
      if (req.method === 'DELETE') {
        if (!(await store.deleteVault(vaultId))) throw new HttpError(404, 'not-found');
        changed(vaultId);
        res.writeHead(204).end();
        return;
      }
    }
    throw new HttpError(404, 'not-found');
  };
}
