import { createHmac, randomBytes } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { setTimeout as sleep } from 'node:timers/promises';
import { EMAIL, MAX_EMAIL, normalizeEmail } from './email.ts';
import { bad, bearer, checkSameOrigin, HttpError, readJson, sameSecret, sendJson, SessionCookie, VAULT_ID } from './http.ts';
import { cleanCode, newCode } from './invitation.ts';
import { Mail, MailOffError, MailPasswordError, type MailServer } from './mail.ts';
import { matchOtp, newOtpSecret, OTP_SECRET } from './otp.ts';
import { isNewPasskey, isSignedBy, readClientData, type Passkey } from './passkey.ts';
import { adminKey, seal, unseal } from './seal.ts';
import type { Invitation, Store, StoredPasskey, VaultChanges } from './store.ts';

export const MIN_ADMIN_PASSWORD = 16;
const SESSION_HOURS = 12;
/** The answer to a wrong password takes this long. Together with the length of the password, guessing is hopeless. */
const WRONG_PASSWORD_DELAY = 1000;
const CHALLENGE_MS = 5 * 60 * 1000;
/** Codes have only 6 digits, so nobody gets to try many of them. */
const MAX_WRONG_CODES = 5;
const WRONG_CODES_MS = 15 * 60 * 1000;
const PASSKEY_ID = /^[0-9a-f]{64}$/;
const BINARY = /^[A-Za-z0-9_-]{1,8192}$/;
const MAX_NAME = 200;
const MAX_NOTE = 1000;
const INVITATION_ID = /^[0-9a-f]{32}$/;
const INVITATION_MS = 14 * 24 * 60 * 60 * 1000;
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

function line(body: Record<string, unknown>, key: string, maxLength: number): string {
  const text = words(body, key, maxLength);
  if (text.includes('\n')) throw bad(key);
  return text;
}

function binary(body: Record<string, unknown>, key: string): Buffer {
  const value = body[key];
  if (typeof value !== 'string' || !BINARY.test(value)) throw bad(key);
  return Buffer.from(value, 'base64url');
}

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

/** `changed` is called after a vault was locked, unlocked or deleted, so that waiting devices learn about it. */
export function createAdmin(
  store: Store,
  password: string,
  changed: (vaultId: string) => void,
  mail: Mail,
): Admin {
  // Made from the password. Everything survives a restart, and a new password ends all sessions, switches off the one-time
  // codes and voids the passkeys. That locks out an intruder, and is the way back in for an operator who lost the phone.
  const sessionKey = adminKey(password, 'session');
  const otpKey = adminKey(password, 'otp');
  const passkeyKey = adminKey(password, 'passkey');
  const challengeKey = randomBytes(32);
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

  let wrongCodes: number[] = [];

  /** The secret that is shared with the authenticator app, or undefined if codes are off. */
  async function otpSecret(): Promise<string | undefined> {
    const parts = await Promise.all(['admin-otp-1', 'admin-otp-2'].map((name) => store.setting(name)));
    return unseal(otpKey, parts.join(''));
  }

  const stepValue = (step: number): string => String(step).padStart(12, '0');

  async function checkCode(secret: string, code: unknown): Promise<void> {
    if (code === undefined) throw new HttpError(401, 'code-required');
    const now = Date.now();
    wrongCodes = wrongCodes.filter((time) => time > now - WRONG_CODES_MS);
    if (wrongCodes.length >= MAX_WRONG_CODES) throw new HttpError(429, 'too-many-codes');
    // Counts as wrong until it has turned out to be right, so that trying many at once does not help.
    wrongCodes.push(now);
    const step = typeof code === 'string' ? matchOtp(secret, code) : undefined;
    // Each code works once.
    if (step === undefined || !(await store.advanceSetting('admin-otp-used', stepValue(step)))) {
      throw new HttpError(401, 'wrong-code');
    }
    wrongCodes = [];
  }

  // --- Passkeys -----------------------------------------------------------------------------

  /** Challenges that were used, until they expire. All others are recognized by their signature. */
  const usedChallenges = new Map<string, number>();

  function newChallenge(): string {
    const text = `${Date.now() + CHALLENGE_MS}.${randomBytes(16).toString('base64url')}`;
    return Buffer.from(`${text}.${sign(challengeKey, text)}`).toString('base64url');
  }

  function useChallenge(challenge: string): boolean {
    const now = Date.now();
    for (const [used, until] of usedChallenges) if (until <= now) usedChallenges.delete(used);
    const [expires = '', random = '', signature = ''] = Buffer.from(challenge, 'base64url').toString('utf8').split('.');
    const text = `${expires}.${random}`;
    if (!sameSecret(signature, sign(challengeKey, text)) || !(Number(expires) > now) || usedChallenges.has(text)) return false;
    usedChallenges.set(text, Number(expires));
    return true;
  }

  const macFor = ({ credentialId, publicKey, origin }: Passkey): string =>
    sign(passkeyKey, `${credentialId}.${publicKey.toString('base64url')}.${origin}`);

  /** Those that were added under the current password. The others do not count. */
  const validPasskeys = async (): Promise<StoredPasskey[]> =>
    (await store.listPasskeys()).filter((passkey) => sameSecret(passkey.mac, macFor(passkey)));

  async function signInWithPasskey(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const body = await readJson(req);
    const credentialId = binary(body, 'credentialId').toString('base64url');
    const clientData = binary(body, 'clientData');
    const client = readClientData(clientData, 'webauthn.get');
    const passkey = (await validPasskeys()).find((known) => known.credentialId === credentialId);
    const valid =
      client !== undefined &&
      passkey !== undefined &&
      client.origin === passkey.origin &&
      isSignedBy(passkey, binary(body, 'authenticatorData'), clientData, binary(body, 'signature')) &&
      useChallenge(client.challenge) &&
      (await store.markPasskeyUsed(passkey.id));
    if (!valid) throw new HttpError(401, 'wrong-passkey');
    await startSession(req, res);
  }

  async function addPasskey(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const body = await readJson(req);
    const client = readClientData(binary(body, 'clientData'), 'webauthn.create');
    if (!client || !/^https?:\/\//.test(client.origin) || client.origin !== req.headers.origin) throw bad('clientData');
    const passkey: Passkey = {
      credentialId: binary(body, 'credentialId').toString('base64url'),
      publicKey: binary(body, 'publicKey'),
      origin: client.origin,
    };
    const name = line(body, 'name', MAX_NAME);
    if (!isNewPasskey(passkey, binary(body, 'authenticatorData')) || !useChallenge(client.challenge)) throw bad('passkey');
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
      throw new HttpError(502, 'mail-failed', { detail: (error as Error).message });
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
    if (route === 'GET /challenge') return sendJson(res, 200, { challenge: newChallenge() });
    if (route === 'POST /session/passkey') return signInWithPasskey(req, res);

    if (!(await signedIn(req))) throw new HttpError(401, 'unauthorized');

    if (route === 'GET /security') {
      const passkeys = (await validPasskeys()).map(({ publicKey, mac, ...rest }) => rest);
      return sendJson(res, 200, { otp: (await otpSecret()) !== undefined, passkeys });
    }
    if (route === 'POST /otp') {
      // Nothing is stored until a code shows that the app has the secret.
      const secret = newOtpSecret();
      const link = `otpauth://totp/AnTaSync:admin?secret=${secret}&issuer=AnTaSync`;
      // Loaded when needed, like the database drivers: the rest of the server runs without installed packages.
      const { default: qrcode } = await import('qrcode-generator');
      const qr = qrcode(0, 'M');
      qr.addData(link);
      qr.make();
      const size = qr.getModuleCount();
      const rows = Array.from({ length: size }, (_, row) =>
        Array.from({ length: size }, (_, column) => (qr.isDark(row, column) ? '1' : '0')).join(''),
      );
      return sendJson(res, 200, { secret, link, qr: rows });
    }
    if (route === 'PUT /otp') {
      const { secret, code } = await readJson(req);
      if (typeof secret !== 'string' || !OTP_SECRET.test(secret)) throw bad('secret');
      const step = typeof code === 'string' ? matchOtp(secret, code) : undefined;
      if (step === undefined) throw new HttpError(422, 'wrong-code');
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
      return sendJson(res, 200, { vaults, invitations, limits, defaultQuota: store.defaultQuota, mail: ready });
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
    if (route === 'POST /invitations') return invite(req, res);

    const [collection, id = ''] = parts;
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
