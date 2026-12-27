import { createHmac, randomBytes } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { setTimeout as sleep } from 'node:timers/promises';
import { EMAIL, MAX_EMAIL, normalizeEmail } from './email.ts';
import {
  bad,
  bearer,
  checkSameOrigin,
  HttpError,
  line,
  readJson,
  sameSecret,
  sendJson,
  SessionCookie,
  VAULT_ID,
  words,
} from './http.ts';
import { cleanCode, newCode } from './invitation.ts';
import { LEGAL_PAGES, type LegalPage, type LegalPages } from './legal.ts';
import type { Log } from './log.ts';
import { Mail, MailOffError, MailPasswordError, MailProblem, type MailServer } from './mail.ts';
import { checkOtpSetup, newOtpSetup, OtpChecker } from './otp.ts';
import type { Passkey } from './passkey.ts';
import { PasskeyRequests } from './passkey-requests.ts';
import { adminKey, seal, unseal } from './seal.ts';
import type { Invitation, Store, StoredPasskey, VaultChanges } from './store.ts';

export const MIN_ADMIN_PASSWORD = 16;
const SESSION_HOURS = 12;
/** The answer to a wrong password takes this long. Together with the length of the password, guessing is hopeless. */
const WRONG_PASSWORD_DELAY = 1000;
const PASSKEY_ID = /^[0-9a-f]{64}$/;
const MAX_NAME = 200;
const MAX_NOTE = 1000;
const MAX_LEGAL_PAGE = 500_000;
/** Enough for a page of that length in JSON, whatever the letters. */
const MAX_LEGAL_BODY = 2 * 1024 * 1024;
const INVITATION_ID = /^[0-9a-f]{32}$/;
const INVITATION_MS = 14 * 24 * 60 * 60 * 1000;
/** Answers the requests below `/v1/admin`. `parts` is the rest of the path. */
export type Admin = (req: IncomingMessage, res: ServerResponse, parts: string[]) => Promise<void>;

function changesFrom(body: Record<string, unknown>): VaultChanges {
  const changes: VaultChanges = {};
  if ('approved' in body) {
    if (typeof body['approved'] !== 'boolean') throw bad('approved');
    changes.approved = body['approved'];
  }
  if ('name' in body) changes.name = line(body, 'name', MAX_NAME);
  if ('email' in body) {
    changes.email = line(body, 'email', MAX_EMAIL);
    if (changes.email && !EMAIL.test(changes.email)) throw bad('email');
  }
  if ('note' in body) changes.note = words(body, 'note', MAX_NOTE);
  if ('quota' in body) changes.quota = quotaFrom(body);
  return changes;
}

function quotaFrom(body: Record<string, unknown>): number | null {
  const quota = body['quota'];
  if (quota !== null && !(Number.isSafeInteger(quota) && (quota as number) >= 0)) throw bad('quota');
  return quota as number | null;
}

/** A number of 1 or more, or null for no limit. */
function limitFrom(body: Record<string, unknown>, field: string): number | null {
  const limit = body[field];
  if (limit !== null && !(Number.isSafeInteger(limit) && (limit as number) > 0)) throw bad(field);
  return limit as number | null;
}

function emailFrom(body: Record<string, unknown>): string {
  const email = line(body, 'email', MAX_EMAIL);
  if (!EMAIL.test(email)) throw bad('email');
  return email;
}

function mailServerFrom(body: Record<string, unknown>): Omit<MailServer, 'password'> & { password: string | undefined } {
  const { port, security, password } = body;
  const host = line(body, 'host', 253).toLowerCase();
  if (!/^[a-z0-9._:-]+$/.test(host)) throw bad('host');
  if (!Number.isInteger(port) || (port as number) < 1 || (port as number) > 65535) throw bad('port');
  if (security !== 'tls' && security !== 'starttls') throw bad('security');
  if (password !== undefined && (typeof password !== 'string' || password.length > 1000)) throw bad('password');
  const from = line(body, 'from', 500);
  // `name@example.org`, or with a name in front: `AnTaSync <name@example.org>`.
  if (!EMAIL.test(/^[^<>]*<([^<>]+)>$/.exec(from)?.[1] ?? from)) throw bad('from');
  return { host, port: port as number, security, user: line(body, 'user', 500), password, from };
}

/** The message with the code. `origin` is the address of the server as the operator sees it. */
function invitationText(origin: string, code: string, { name, expiresAt }: Invitation): string {
  const until = new Date(expiresAt).toLocaleDateString('en-GB', { dateStyle: 'long', timeZone: 'UTC' });
  return (
    `Hello${name && ` ${name}`},\n\n` +
    `you are invited to AnTaSync on ${new URL(origin).host}. It keeps the files of your devices in sync, encrypted so that ` +
    'the server cannot read them.\n\n' +
    `Open this page to install the app and start:\n${origin}/join/#${code}\n\n` +
    `Your code is ${code}\nIt is only for you, works once, and until ${until}.\n\n` +
    'If you do not know what this is about, ignore this message.\n'
  );
}

export interface AdminOptions {
  /** The latest messages of the server. */
  log?: Log | undefined;
  /** The pages of the operator, if the server shows them. */
  legal?: LegalPages | undefined;
}

/** `changed` is called after a vault was locked, unlocked or deleted, so that waiting devices learn about it. */
export function createAdmin(
  store: Store,
  password: string,
  changed: (vaultId: string) => void,
  mail: Mail,
  { log, legal }: AdminOptions = {},
): Admin {
  // Made from the password. Everything survives a restart, and a new password ends all sessions, switches off the one-time
  // codes and voids the passkeys. That locks out an intruder, and is the way back in for an operator who lost the phone.
  const sessionKey = adminKey(password, 'session');
  const otpKey = adminKey(password, 'otp');
  const passkeyKey = adminKey(password, 'passkey');
  const passkeys = new PasskeyRequests();
  const codes = new OtpChecker();
  const cookie = new SessionCookie('antasync-admin', '/v1/admin');
  const sign = (key: Buffer, text: string): string => createHmac('sha256', key).update(text).digest('base64url');

  // --- Sessions -----------------------------------------------------------------------------

  /** Part of every session. A new one ends all sessions. */
  const generation = async (): Promise<string> => (await store.setting('admin-sessions')) ?? '';

  async function signedIn(req: IncomingMessage): Promise<boolean> {
    const [expires = '', signature = ''] = cookie.read(req).split('.');
    if (!(Number(expires) > Date.now())) return false;
    return sameSecret(signature, sign(sessionKey, `${expires}.${await generation()}`));
  }

  async function startSession(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const expires = String(Date.now() + SESSION_HOURS * 60 * 60 * 1000);
    cookie.write(req, res, `${expires}.${sign(sessionKey, `${expires}.${await generation()}`)}`, SESSION_HOURS * 60 * 60);
    done(res);
  }

  /** After a change to the ways to sign in, only the session that made it goes on. */
  async function changeAccess(req: IncomingMessage, res: ServerResponse, settings = {}): Promise<void> {
    await store.changeSettings({ ...settings, 'admin-sessions': randomBytes(16).toString('hex') });
    await startSession(req, res);
  }

  const done = (res: ServerResponse): void => void res.writeHead(204).end();

  // --- One-time codes -----------------------------------------------------------------------

  /** The secret that is shared with the authenticator app, or undefined if codes are off. */
  async function otpSecret(): Promise<string | undefined> {
    const parts = await Promise.all(['admin-otp-1', 'admin-otp-2'].map((name) => store.setting(name)));
    return unseal(otpKey, parts.join(''));
  }

  const stepValue = (step: number): string => String(step).padStart(12, '0');

  async function checkCode(secret: string, code: unknown): Promise<void> {
    if (code === undefined) throw new HttpError(401, 'code-required');
    await codes.check('admin', secret, code, (step) => store.advanceSetting('admin-otp-used', stepValue(step)));
  }

  // --- Passkeys -----------------------------------------------------------------------------

  const macFor = ({ credentialId, publicKey, origin }: Passkey): string =>
    sign(passkeyKey, `${credentialId}.${publicKey.toString('base64url')}.${origin}`);

  /** Those that were added under the current password. The others do not count. */
  const validPasskeys = async (): Promise<StoredPasskey[]> =>
    (await store.listPasskeys()).filter((passkey) => sameSecret(passkey.mac, macFor(passkey)));

  async function signInWithPasskey(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const passkey = passkeys.check(await readJson(req), await validPasskeys());
    if (!passkey || !(await store.markPasskeyUsed(passkey.id))) throw new HttpError(401, 'wrong-passkey');
    await startSession(req, res);
  }

  async function addPasskey(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const body = await readJson(req);
    const name = line(body, 'name', MAX_NAME);
    const passkey = passkeys.readNew(body, req.headers.origin);
    const valid = new Set((await validPasskeys()).map(({ id }) => id));
    for (const { id } of await store.listPasskeys()) if (!valid.has(id)) await store.removePasskey(id);
    if (!(await store.addPasskey(passkey, name, macFor(passkey)))) throw new HttpError(409, 'passkey-exists');
    done(res);
  }

  // --- Email and invitations ----------------------------------------------------------------

  /** Runs something that talks to the mail server. The operator needs its words to find out what is wrong. */
  async function withMail(work: () => Promise<void>): Promise<void> {
    try {
      await work();
    } catch (error) {
      if (error instanceof MailOffError) throw new HttpError(409, 'mail-off');
      if (error instanceof MailPasswordError) throw bad('password');
      const { message } = error as Error;
      const problem = error instanceof MailProblem ? { text: error.text, values: error.values } : undefined;
      throw new HttpError(502, 'mail-failed', { detail: message, problem });
    }
  }

  function sendInvitation(req: IncomingMessage, invitation: Invitation, code: string): Promise<void> {
    // Only the browser knows the address of the server, because there can be a proxy in front.
    const origin = req.headers.origin ?? '';
    if (!/^https?:\/\//.test(origin)) throw bad('origin');
    const text = invitationText(origin, code, invitation);
    return withMail(() => mail.send(invitation.email, 'Your invitation to AnTaSync', text));
  }

  async function invite(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const body = await readJson(req);
    const now = Date.now();
    const invitation: Invitation = {
      id: randomBytes(16).toString('hex'),
      email: emailFrom(body),
      name: line(body, 'name', MAX_NAME),
      quota: quotaFrom(body),
      createdAt: now,
      expiresAt: now + INVITATION_MS,
    };
    const email = normalizeEmail(invitation.email);
    if ((await store.listInvitations()).some((other) => normalizeEmail(other.email) === email)) {
      throw new HttpError(409, 'already-invited');
    }
    if (!(await store.hasPlace())) throw new HttpError(409, 'user-limit');
    const code = newCode();
    await store.addInvitation(invitation, cleanCode(code)!);
    try {
      await sendInvitation(req, invitation, code);
    } catch (error) {
      await store.removeInvitation(invitation.id);
      throw error;
    }
    done(res);
  }

  async function inviteAgain(req: IncomingMessage, res: ServerResponse, id: string): Promise<void> {
    const known = (await store.listInvitations()).find((invitation) => invitation.id === id);
    if (!known) throw new HttpError(404, 'not-found');
    // An invitation that has expired has given its place back.
    if (known.expiresAt <= Date.now() && !(await store.hasPlace())) throw new HttpError(409, 'user-limit');
    const code = newCode();
    const expiresAt = Date.now() + INVITATION_MS;
    // The code of the first message works until this one is on its way.
    await sendInvitation(req, { ...known, expiresAt }, code);
    if (!(await store.renewInvitation(id, cleanCode(code)!, expiresAt))) throw new HttpError(404, 'not-found');
    done(res);
  }

  // --- Requests -----------------------------------------------------------------------------

  return async (req, res, parts) => {
    const route = `${req.method} /${parts.join('/')}`;
    checkSameOrigin(req);

    if (route === 'GET /session') {
      return sendJson(res, 200, { signedIn: await signedIn(req), passkeys: (await validPasskeys()).length > 0 });
    }
    if (route === 'POST /session') {
      const given = bearer(req);
      const { code } = await readJson(req);
      if (!sameSecret(given, password)) {
        await sleep(WRONG_PASSWORD_DELAY);
        throw new HttpError(401, 'unauthorized');
      }
      const secret = await otpSecret();
      if (secret !== undefined) await checkCode(secret, code);
      return startSession(req, res);
    }
    if (route === 'DELETE /session') {
      cookie.write(req, res, '', 0);
      return done(res);
    }
    if (route === 'GET /challenge') return sendJson(res, 200, { challenge: passkeys.newChallenge() });
    if (route === 'POST /session/passkey') return signInWithPasskey(req, res);

    if (!(await signedIn(req))) throw new HttpError(401, 'unauthorized');

    if (route === 'GET /security') {
      const known = (await validPasskeys()).map(({ publicKey, mac, ...rest }) => rest);
      return sendJson(res, 200, { otp: (await otpSecret()) !== undefined, passkeys: known });
    }
    if (route === 'POST /otp') {
      return sendJson(res, 200, await newOtpSetup('admin'));
    }
    if (route === 'PUT /otp') {
      const { secret, step } = checkOtpSetup(await readJson(req));
      const sealed = seal(otpKey, secret);
      const settings = { 'admin-otp-1': sealed.slice(0, 64), 'admin-otp-2': sealed.slice(64), 'admin-otp-used': stepValue(step) };
      return changeAccess(req, res, settings);
    }
    if (route === 'DELETE /otp') {
      return changeAccess(req, res, { 'admin-otp-1': undefined, 'admin-otp-2': undefined, 'admin-otp-used': undefined });
    }
    if (route === 'POST /passkeys') return addPasskey(req, res);

    if (route === 'GET /vaults') {
      const [vaults, invitations, limits, ready] = await Promise.all([
        store.describeVaults(),
        store.listInvitations(),
        store.serverLimits(),
        mail.ready(),
      ]);
      const { defaultQuota } = store;
      return sendJson(res, 200, { vaults, invitations, limits, defaultQuota, mail: ready, legal: legal !== undefined });
    }
    if (route === 'PUT /limits') {
      const body = await readJson(req);
      await store.setServerLimits({ users: limitFrom(body, 'users'), storage: limitFrom(body, 'storage') });
      return done(res);
    }
    if (route === 'GET /mail') return sendJson(res, 200, await mail.state());
    if (route === 'PUT /mail') {
      const server = mailServerFrom(await readJson(req));
      await withMail(() => mail.change(server));
      return done(res);
    }
    if (route === 'DELETE /mail') {
      await mail.reset();
      return done(res);
    }
    if (route === 'POST /mail/test') {
      const email = emailFrom(await readJson(req));
      await withMail(() =>
        mail.send(email, 'Test from AnTaSync', 'Your AnTaSync server can send email. Users can sign in on its page.\n'),
      );
      return done(res);
    }
    if (route === 'GET /log') {
      if (!log) throw new HttpError(404, 'not-found');
      return sendJson(res, 200, { isKept: log.isKept, entries: await log.read() });
    }
    if (legal && route === 'GET /legal') {
      const read = (name: LegalPage): string => legal.read(name)?.toString('utf8') ?? '';
      return sendJson(res, 200, { imprint: read('imprint'), privacy: read('privacy') });
    }
    if (route === 'POST /invitations') return invite(req, res);

    const [collection, id = ''] = parts;
    if (legal && collection === 'legal' && parts.length === 2 && req.method === 'PUT') {
      if (!Object.hasOwn(LEGAL_PAGES, id)) throw new HttpError(404, 'not-found');
      const { html } = await readJson(req, MAX_LEGAL_BODY);
      if (typeof html !== 'string') throw bad('html');
      if (html.length > MAX_LEGAL_PAGE) throw new HttpError(413, 'too-large');
      legal.write(id as LegalPage, html);
      return done(res);
    }
    if (collection === 'passkeys' && parts.length === 2 && req.method === 'DELETE') {
      if (!PASSKEY_ID.test(id)) throw bad('id');
      if (!(await store.removePasskey(id))) throw new HttpError(404, 'not-found');
      return changeAccess(req, res);
    }
    if (collection === 'invitations' && parts.length === 2) {
      if (!INVITATION_ID.test(id)) throw bad('id');
      if (req.method === 'POST') return inviteAgain(req, res, id);
      if (req.method === 'DELETE') {
        if (!(await store.removeInvitation(id))) throw new HttpError(404, 'not-found');
        return done(res);
      }
    }
    if (collection === 'vaults' && parts.length === 3 && parts[2] === 'login' && req.method === 'DELETE') {
      if (!VAULT_ID.test(id)) throw bad('vaultId');
      await store.resetLogin(id);
      return done(res);
    }
    if (collection === 'vaults' && parts.length === 2) {
      if (!VAULT_ID.test(id)) throw bad('vaultId');
      if (req.method === 'PATCH') {
        const changes = changesFrom(await readJson(req));
        if (!(await store.updateVault(id, changes))) throw new HttpError(404, 'not-found');
        if (changes.approved !== undefined) changed(id);
        return done(res);
      }
      if (req.method === 'DELETE') {
        if (!(await store.deleteVault(id))) throw new HttpError(404, 'not-found');
        changed(id);
        return done(res);
      }
    }
    throw new HttpError(404, 'not-found');
  };
}
