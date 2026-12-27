import { createHmac, randomBytes, randomInt } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { EMAIL, MAX_EMAIL, normalizeEmail } from './email.ts';
import {
  bad,
  checkSameOrigin,
  HttpError,
  readJson,
  receiveChunk,
  receiveVersion,
  sameSecret,
  sendChunk,
  sendJson,
  SessionCookie,
  VAULT_ID,
} from './http.ts';
import { followers } from './folders.ts';
import type { Mailer } from './mail.ts';
import { handleShares } from './shares.ts';
import type { Store, VaultInfo } from './store.ts';

const MINUTE = 60 * 1000;
const HOUR = 60 * MINUTE;
const SESSION_MS = 24 * HOUR;
const CODE = /^[0-9]{8}$/;
const CODE_LIMITS = { maxTries: 5, validMs: 15 * MINUTE };
const REQUEST = /^[A-Za-z0-9_-]{22}$/;
/** Lower for one client than for one address, so that nobody alone can use up the codes of someone else. */
const MAX_CODES_PER_CLIENT = 5;
const MAX_CODES_PER_ADDRESS = 15;
/** For all addresses together, so that nobody uses the server to send lots of mail. */
const MAX_MAILS_PER_HOUR = 100;

/** This computer and private networks, where a proxy may be, for example in another container. */
const NEARBY = /^(::ffff:)?(127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)|^::1$|^f[cd]/i;

/**
 * Tells apart who asks. Behind a proxy nearby, that is the address the proxy added last. What anyone on the internet
 * sends about themselves is not believed.
 */
export function clientOf(req: IncomingMessage): string {
  const direct = req.socket.remoteAddress;
  const isProxy = direct === undefined || NEARBY.test(direct);
  const forwarded = isProxy ? String(req.headers['x-forwarded-for'] ?? '').split(',').at(-1)!.trim() : '';
  const address = (forwarded || (direct ?? '')).replace(/^::ffff:/, '');
  if (!address.includes(':')) return address;
  // With IPv6, one connection has a whole /64.
  const [head = '', tail] = address.split('::');
  const groups = head.split(':').filter(Boolean);
  const rest = tail === undefined ? 0 : 8 - groups.length;
  return [...groups, ...Array<string>(rest).fill('0')].slice(0, 4).join(':');
}

/** Answers the requests below `/v1/account`. `parts` is the rest of the path. */
export type Account = (req: IncomingMessage, res: ServerResponse, parts: string[], query: URLSearchParams) => Promise<void>;

/**
 * Lets users see their own vault in the browser. They sign in with the email address that the operator noted down for
 * them, and a code sent to it. Files stay encrypted: only the browser of the user can open them, with the recovery key.
 */
export function createAccount(store: Store, mailer: Mailer, changed: (vaultId: string) => void): Account {
  const cookie = new SessionCookie('antasync-account', '/v1/account');
  let mails: number[] = [];
  let requests: { client: string; time: number }[] = [];

  let key: Promise<string> | undefined;
  async function loadKey(): Promise<string> {
    const stored = await store.setting('account-key');
    if (stored) return stored;
    const created = randomBytes(32).toString('base64url');
    await store.changeSettings({ 'account-key': created });
    return created;
  }

  async function sign(text: string): Promise<string> {
    key ??= loadKey();
    key.catch(() => (key = undefined));
    return createHmac('sha256', await key).update(text).digest('base64url');
  }

  async function signedIn(req: IncomingMessage): Promise<string | undefined> {
    const [address = '', expires = '', signature = ''] = cookie.read(req).split('.');
    if (!(Number(expires) > Date.now()) || !sameSecret(signature, await sign(`${address}.${expires}`))) return undefined;
    return Buffer.from(address, 'base64url').toString('utf8');
  }

  function emailFrom(body: Record<string, unknown>): string {
    const value = body['email'];
    if (typeof value !== 'string') throw bad('email');
    const email = value.trim();
    if (email.length > MAX_EMAIL || !EMAIL.test(email)) throw bad('email');
    return normalizeEmail(email);
  }

  function countRequest(client: string): void {
    const now = Date.now();
    requests = requests.filter(({ time }) => time > now - HOUR);
    if (requests.filter((request) => request.client === client).length >= MAX_CODES_PER_CLIENT) {
      throw new HttpError(429, 'too-many-requests');
    }
    requests.push({ client, time: now });
  }

  async function sendCode(request: string, email: string): Promise<void> {
    // The page does not say so. In the log, the operator finds out why nothing arrives.
    if ((await store.vaultsOf(email)).length === 0) return console.log('A sign-in code was asked for an address that no user has.');
    const now = Date.now();
    mails = mails.filter((time) => time > now - HOUR);
    const code = String(randomInt(1e8)).padStart(8, '0');
    if (mails.length >= MAX_MAILS_PER_HOUR || !(await store.saveEmailCode(request, email, code, MAX_CODES_PER_ADDRESS))) {
      return console.warn('Too many sign-in codes within an hour, one was not sent.');
    }
    mails.push(now);
    try {
      await mailer.send(
        email,
        'Your AnTaSync code',
        `Your code to sign in to AnTaSync is ${code.slice(0, 4)} ${code.slice(4)}\n\n` +
          'It is valid for 15 minutes and works once. By entering it you also confirm this email address.\n\n' +
          'If you did not ask for it, ignore this message, and do not give the code to anyone.\n',
      );
    } catch (error) {
      await store.forgetEmailCode(request);
      throw error;
    }
    console.log('Sent a sign-in code.');
  }

  /** Everything but the operator's own settings. */
  const describe = async (vault: VaultInfo): Promise<object> => {
    const { vaultId, approved, name, createdAt } = vault;
    const [usage, devices, shares] = await Promise.all([
      store.usage(vaultId),
      store.listDevices(vaultId),
      store.listShares(vaultId),
    ]);
    return { vaultId, approved, name, createdAt, usage, devices, shares };
  };

  return async (req, res, parts, query) => {
    checkSameOrigin(req);
    const route = `${req.method} /${parts.join('/')}`;
    const done = (): void => void res.writeHead(204).end();

    if (route === 'GET /session') return sendJson(res, 200, { email: (await signedIn(req)) ?? null });
    if (route === 'POST /code') {
      const email = emailFrom(await readJson(req));
      // The answer is the same for every address and does not wait, so that nobody learns who uses this server.
      if (!(await mailer.ready())) throw new HttpError(503, 'mail-off');
      countRequest(clientOf(req));
      const request = randomBytes(16).toString('base64url');
      sendCode(request, email).catch((error: unknown) => console.error('Could not send a sign-in code:', (error as Error).message));
      // Only the browser that asked can use the code, so nobody else can use up its tries.
      return sendJson(res, 200, { request });
    }
    if (route === 'POST /session') {
      const body = await readJson(req);
      const email = emailFrom(body);
      const { code, request } = body;
      if (typeof request !== 'string' || !REQUEST.test(request)) throw bad('request');
      if (
        typeof code !== 'string' ||
        !CODE.test(code) ||
        !(await store.redeemEmailCode(request, email, code, CODE_LIMITS))
      ) {
        throw new HttpError(401, 'wrong-code');
      }
      const session = `${Buffer.from(email).toString('base64url')}.${Date.now() + SESSION_MS}`;
      cookie.write(req, res, `${session}.${await sign(session)}`, SESSION_MS / 1000);
      return done();
    }
    if (route === 'DELETE /session') {
      cookie.write(req, res, '', 0);
      return done();
    }

    const email = await signedIn(req);
    if (!email) throw new HttpError(401, 'unauthorized');
    // Looked up each time, so that another address for the vault, noted down by the operator, applies at once.
    const vaults = await store.vaultsOf(email);
    if (route === 'GET /vaults') return sendJson(res, 200, { vaults: await Promise.all(vaults.map(describe)) });

    const [collection, vaultId = '', part, id = ''] = parts;
    if (collection !== 'vaults' || !VAULT_ID.test(vaultId)) throw new HttpError(404, 'not-found');
    const vault = vaults.find((known) => known.vaultId === vaultId);
    if (!vault) throw new HttpError(404, 'not-found');

    if (parts.length === 2 && req.method === 'DELETE') {
      const others = await followers(store, vaultId);
      await store.deleteVault(vaultId);
      for (const other of [vaultId, ...others]) changed(other);
      return done();
    }
    if (part === 'devices' && parts.length === 4 && req.method === 'DELETE') {
      if (!(await store.removeDevice(vaultId, id))) throw new HttpError(404, 'not-found');
      changed(vaultId);
      return done();
    }
    if (!vault.approved) throw new HttpError(403, 'not-approved', { vaultId });
    if (part === 'shares') return handleShares(req, res, store, vaultId, parts.slice(3));
    if (part !== 'folders') return handleFiles(req, res, parts.slice(2), query, vaultId);
    if (parts.length === 3 && req.method === 'GET') {
      const active = (await store.listFolders(vaultId)).filter((folder) => folder.active);
      return sendJson(res, 200, { folders: active.map(({ folderId, sealed }) => ({ folderId, sealed })) });
    }
    if (!(await store.folderRole(vaultId, id))) throw new HttpError(404, 'not-found');
    return handleFiles(req, res, parts.slice(4), query, id);
  };

  /** For the files of a vault and of a shared folder alike. */
  async function handleFiles(
    req: IncomingMessage,
    res: ServerResponse,
    [part, id = '', ...rest]: string[],
    query: URLSearchParams,
    vaultId: string,
  ): Promise<void> {
    if (rest.length > 0) throw new HttpError(404, 'not-found');
    if (part === 'changes' && !id && req.method === 'GET') {
      const since = Number(query.get('since') ?? 0);
      if (!Number.isSafeInteger(since) || since < 0) throw bad('since');
      return sendJson(res, 200, (await store.changes(vaultId, since))!);
    }
    if (part === 'chunks' && id && req.method === 'GET') return sendChunk(res, store, vaultId, id);
    if (part === 'chunks' && id && req.method === 'PUT') return receiveChunk(req, res, store, vaultId, id);
    if (part === 'files' && id && req.method === 'PUT') {
      await receiveVersion(req, res, store, vaultId, id);
      changed(vaultId);
      return;
    }
    throw new HttpError(404, 'not-found');
  }
}
