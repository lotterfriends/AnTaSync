import { createHmac, randomBytes, randomInt } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { EMAIL, MAX_EMAIL } from './admin.ts';
import { bad, checkSameOrigin, HttpError, readJson, sameSecret, sendChunk, sendJson, SessionCookie, VAULT_ID } from './http.ts';
import type { Store, VaultInfo } from './store.ts';

const MINUTE = 60 * 1000;
const HOUR = 60 * MINUTE;
const SESSION_MS = 24 * HOUR;
const CODE = /^[0-9]{8}$/;
const CODE_LIMITS = { maxTries: 5, validMs: 15 * MINUTE };
const SEND_LIMITS = { pauseMs: MINUTE, count: 5, perMs: HOUR };
/** For all addresses together, so that nobody uses the server to send lots of mail. */
const MAX_MAILS_PER_HOUR = 100;

export type SendMail = (to: string, subject: string, text: string) => Promise<void>;

/** Answers the requests below `/v1/account`. `parts` is the rest of the path. */
export type Account = (req: IncomingMessage, res: ServerResponse, parts: string[], query: URLSearchParams) => Promise<void>;

/**
 * Lets users see their own vault in the browser. They sign in with the email address that the operator noted down for
 * them, and a code sent to it. Files stay encrypted: only the browser of the user can open them, with the recovery key.
 */
export function createAccount(store: Store, sendMail: SendMail, changed: (vaultId: string) => void): Account {
  const cookie = new SessionCookie('antasync-account', '/v1/account');
  let sent: number[] = [];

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
    const email = value.trim().toLowerCase();
    if (email.length > MAX_EMAIL || !EMAIL.test(email)) throw bad('email');
    return email;
  }

  async function sendCode(email: string): Promise<void> {
    if ((await store.vaultsOf(email)).length === 0) return;
    const now = Date.now();
    sent = sent.filter((time) => time > now - HOUR);
    if (sent.length >= MAX_MAILS_PER_HOUR) return console.error('Too many sign-in codes within an hour, sending no more.');
    const code = String(randomInt(1e8)).padStart(8, '0');
    if (!(await store.saveEmailCode(email, code, SEND_LIMITS))) return;
    sent.push(now);
    await sendMail(
      email,
      'Your AnTaSync code',
      `Your code to sign in to AnTaSync is ${code.slice(0, 4)} ${code.slice(4)}\n\n` +
        'It is valid for 15 minutes and works once. By entering it you also confirm this email address.\n\n' +
        'If you did not ask for it, ignore this message, and do not give the code to anyone.\n',
    );
  }

  /** Everything but the operator's own settings. */
  const describe = async (vault: VaultInfo): Promise<object> => {
    const { vaultId, approved, name, address, createdAt } = vault;
    const [usage, devices] = await Promise.all([store.usage(vaultId), store.listDevices(vaultId)]);
    return { vaultId, approved, name, address, createdAt, usage, devices };
  };

  return async (req, res, parts, query) => {
    checkSameOrigin(req);
    const route = `${req.method} /${parts.join('/')}`;
    const done = (): void => void res.writeHead(204).end();

    if (route === 'GET /session') return sendJson(res, 200, { email: (await signedIn(req)) ?? null });
    if (route === 'POST /code') {
      const email = emailFrom(await readJson(req));
      // The answer is the same for every address and does not wait, so that nobody learns who uses this server.
      sendCode(email).catch((error: unknown) => console.error('Could not send a sign-in code:', (error as Error).message));
      return done();
    }
    if (route === 'POST /session') {
      const body = await readJson(req);
      const email = emailFrom(body);
      const code = body['code'];
      if (typeof code !== 'string' || !CODE.test(code) || !(await store.redeemEmailCode(email, code, CODE_LIMITS))) {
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
      await store.deleteVault(vaultId);
      changed(vaultId);
      return done();
    }
    if (part === 'devices' && parts.length === 4 && req.method === 'DELETE') {
      if (!(await store.removeDevice(vaultId, id))) throw new HttpError(404, 'not-found');
      changed(vaultId);
      return done();
    }
    if (!vault.approved) throw new HttpError(403, 'not-approved', { vaultId });
    if (part === 'changes' && parts.length === 3 && req.method === 'GET') {
      const since = Number(query.get('since') ?? 0);
      if (!Number.isSafeInteger(since) || since < 0) throw bad('since');
      return sendJson(res, 200, (await store.changes(vaultId, since))!);
    }
    if (part === 'chunks' && parts.length === 4 && req.method === 'GET') return sendChunk(res, store, vaultId, id);
    throw new HttpError(404, 'not-found');
  };
}
