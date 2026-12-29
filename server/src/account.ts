import { createHash, createHmac, randomBytes, randomInt } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { EMAIL, MAX_EMAIL, normalizeEmail } from './email.ts';
import {
  bad,
  BASE64URL,
  checkSameOrigin,
  HttpError,
  ID,
  line,
  readJson,
  receiveChunk,
  receiveVersion,
  sameSecret,
  sendChunk,
  sendJson,
  SessionCookie,
  text,
  VAULT_ID,
  waitSeconds,
  type Watch,
} from './http.ts';
import { followers } from './folders.ts';
import { createKey } from './keys.ts';
import type { Mailer } from './mail.ts';
import { checkOtpSetup, newOtpSetup, OtpChecker } from './otp.ts';
import { PasskeyRequests } from './passkey-requests.ts';
import { handleShares } from './shares.ts';
import type { Browser, Login, Store, VaultInfo } from './store.ts';

const MINUTE = 60 * 1000;
const HOUR = 60 * MINUTE;
/** How long a browser stays signed in: after the last visit if it is remembered, and otherwise after signing in, or until it is closed. */
const REMEMBERED_MS = 90 * 24 * HOUR;
const SESSION_MS = 24 * HOUR;
/** How long the second step may take. */
const TICKET_MS = 15 * MINUTE;
const KEY_HASH = /^[0-9a-f]{64}$/;
const PASSKEY_ID = KEY_HASH;
const MAX_PASSKEY_NAME = 200;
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

/** The vault that a request is about, once it is clear who sends it. */
interface User {
  vault: VaultInfo;
  /** Normalized. */
  email: string;
  login: Login | undefined;
}

/** Somebody who is signed in. */
interface Visitor extends User {
  browser: Browser;
}

/** Answers the requests below `/v1/account`. `parts` is the rest of the path. */
export type Account = (req: IncomingMessage, res: ServerResponse, parts: string[], query: URLSearchParams) => Promise<void>;

/**
 * Lets users see their own vault in the browser. They sign in with the email address that the operator noted down for them
 * and their recovery key, and in a second step with a code sent by email, a code from an authenticator app, or a passkey.
 * The recovery key itself stays in the browser, which sends a login key that is derived from it. So files stay encrypted.
 */
export function createAccount(store: Store, mailer: Mailer, changed: (vaultId: string) => void, watch: Watch): Account {
  const cookie = new SessionCookie('antasync-account', '/v1/account');
  const passkeys = new PasskeyRequests();
  const codes = new OtpChecker();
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

  /** Undefined if the vault is gone, or belongs to nobody that the operator knows. */
  async function findUser(vaultId: string): Promise<User | undefined> {
    const [vault] = await store.describeVaults([vaultId]);
    return vault?.email ? { vault, email: normalizeEmail(vault.email), login: await store.findLogin(vaultId) } : undefined;
  }

  async function signedIn(req: IncomingMessage): Promise<Visitor | undefined> {
    const token = cookie.read(req);
    const browser = token ? await store.findBrowser(token, REMEMBERED_MS) : undefined;
    const user = browser && (await findUser(browser.vaultId));
    return user && { ...user, browser };
  }

  /**
   * What a browser needs to go on where it was. Every visit renews the time that it is remembered. Not a GET request, because
   * those do not tell whether the connection is encrypted, which the cookie has to know.
   */
  async function visit(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const visitor = await signedIn(req);
    if (!visitor) return sendJson(res, 200, { email: null });
    const { email, browser } = visitor;
    if (browser.unlockKey !== null) cookie.write(req, res, cookie.read(req), REMEMBERED_MS / 1000);
    const { id: browserId, vaultId, unlockKey, encName } = browser;
    sendJson(res, 200, { email, vaultId, browserId, unlockKey, isNamed: encName !== '' });
  }

  // --- Signing in ---------------------------------------------------------------------------

  /** The first step. The answer has a ticket for the second one, and tells which ways there are. */
  async function checkKey(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const body = await readJson(req);
    const email = line(body, 'email', MAX_EMAIL);
    if (!EMAIL.test(email)) throw bad('email');
    const user = await findUser(text(body, 'vaultId', VAULT_ID));
    const keyHash = createHash('sha256').update(text(body, 'loginKey', ID)).digest('hex');
    // The answer does not tell what is wrong, so nobody learns who uses this server.
    if (!user || user.email !== normalizeEmail(email) || (user.login?.keyHash && !sameSecret(user.login.keyHash, keyHash))) {
      throw new HttpError(401, 'wrong-login');
    }
    const expires = String(Date.now() + TICKET_MS);
    const ticket = [user.vault.vaultId, keyHash, expires, await signTicket(user, keyHash, expires)].join('.');
    const { otpSecret, passkeys: known = [] } = user.login ?? {};
    sendJson(res, 200, {
      ticket,
      email: await mailer.ready(),
      otp: otpSecret !== undefined,
      passkeys: known.map(({ credentialId }) => credentialId),
    });
  }

  /** Whoever has a ticket has shown the login key. */
  async function readTicket(body: Record<string, unknown>): Promise<{ user: User; keyHash: string }> {
    const ticket = body['ticket'];
    if (typeof ticket !== 'string') throw bad('ticket');
    const [vaultId = '', keyHash = '', expires = '', signature = ''] = ticket.split('.');
    const user = VAULT_ID.test(vaultId) && KEY_HASH.test(keyHash) && Number(expires) > Date.now() && (await findUser(vaultId));
    if (!user || !sameSecret(signature, await signTicket(user, keyHash, expires))) throw new HttpError(401, 'login-expired');
    return { user, keyHash };
  }

  function countRequest(client: string): void {
    const now = Date.now();
    requests = requests.filter(({ time }) => time > now - HOUR);
    if (requests.filter((request) => request.client === client).length >= MAX_CODES_PER_CLIENT) {
      throw new HttpError(429, 'too-many-requests');
    }
    requests.push({ client, time: now });
  }

  const signTicket = ({ vault, email, login }: User, keyHash: string, expires: string): Promise<string> =>
    sign(['ticket', vault.vaultId, email, login?.round ?? 0, keyHash, expires].join('\n'));

  async function sendCode(request: string, email: string): Promise<void> {
    const now = Date.now();
    mails = mails.filter((time) => time > now - HOUR);
    const code = String(randomInt(1e8)).padStart(8, '0');
    if (mails.length >= MAX_MAILS_PER_HOUR || !(await store.saveEmailCode(request, email, code, MAX_CODES_PER_ADDRESS))) {
      console.warn('Too many sign-in codes within an hour, one was not sent.');
      throw new HttpError(429, 'too-many-requests');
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
      mails.splice(mails.indexOf(now), 1);
      await store.forgetEmailCode(request);
      console.error('Could not send a sign-in code:', (error as Error).message);
      throw new HttpError(502, 'mail-failed');
    }
    console.log('Sent a sign-in code.');
  }

  /** The second step, with one of the ways that `checkKey` told. */
  async function checkSecondFactor(body: Record<string, unknown>, { vault: { vaultId }, email, login }: User): Promise<void> {
    if ('otp' in body) {
      const secret = login?.otpSecret;
      if (secret === undefined) throw new HttpError(401, 'wrong-code');
      return codes.check(vaultId, secret, body['otp'], (step) => store.useOtp(vaultId, secret, step));
    }
    if ('credentialId' in body) {
      const passkey = passkeys.check(body, login?.passkeys ?? []);
      if (!passkey || !(await store.markUserPasskeyUsed(vaultId, passkey.id))) throw new HttpError(401, 'wrong-passkey');
      return;
    }
    const { code } = body;
    const request = text(body, 'request', REQUEST);
    if (typeof code !== 'string' || !CODE.test(code) || !(await store.redeemEmailCode(request, email, code, CODE_LIMITS))) {
      throw new HttpError(401, 'wrong-code');
    }
  }

  /** Everything but the operator's own settings. */
  const describe = async ({ vault, login }: User): Promise<object> => {
    const { vaultId, approved, name, createdAt } = vault;
    const [usage, devices, shares] = await Promise.all([
      store.usage(vaultId),
      store.listDevices(vaultId),
      store.listShares(vaultId),
    ]);
    const known = (login?.passkeys ?? []).map(({ publicKey, ...rest }) => rest);
    const security = { otp: login?.otpSecret !== undefined, passkeys: known };
    return { vaultId, approved, name, createdAt, usage, devices, shares, security };
  };

  return async (req, res, parts, query) => {
    checkSameOrigin(req);
    const route = `${req.method} /${parts.join('/')}`;
    const done = (): void => void res.writeHead(204).end();

    if (route === 'POST /visit') return visit(req, res);
    if (route === 'GET /challenge') return sendJson(res, 200, { challenge: passkeys.newChallenge() });
    if (route === 'POST /login') return checkKey(req, res);
    if (route === 'POST /code') {
      const { user } = await readTicket(await readJson(req));
      if (!(await mailer.ready())) throw new HttpError(503, 'mail-off');
      countRequest(clientOf(req));
      const request = randomBytes(16).toString('base64url');
      await sendCode(request, user.email);
      // Only the browser that asked can use the code, so nobody else can use up its tries.
      return sendJson(res, 200, { request });
    }
    if (route === 'POST /session') {
      const body = await readJson(req);
      const { user, keyHash } = await readTicket(body);
      await checkSecondFactor(body, user);
      const { vaultId } = user.vault;
      const isRemembered = body['remember'] === true;
      const token = await store.signIn(vaultId, {
        keyHash,
        email: user.email,
        round: user.login?.round ?? 0,
        isRemembered,
        ttlMs: isRemembered ? REMEMBERED_MS : SESSION_MS,
        before: cookie.read(req),
      });
      if (!token) throw new HttpError(401, 'login-expired');
      cookie.write(req, res, token, isRemembered ? REMEMBERED_MS / 1000 : undefined);
      return done();
    }
    if (route === 'DELETE /session') {
      const visitor = await signedIn(req);
      if (visitor) await store.removeDevice(visitor.vault.vaultId, visitor.browser.id, true);
      cookie.write(req, res, '', 0);
      return done();
    }

    const user = await signedIn(req);
    if (!user) throw new HttpError(401, 'unauthorized');
    const { vault } = user;
    const [collection, vaultId = '', part, id = ''] = parts;
    if (collection !== 'vaults' || vaultId !== vault.vaultId) throw new HttpError(404, 'not-found');

    if (parts.length === 2 && req.method === 'GET') return sendJson(res, 200, await describe(user));
    if (parts.length === 2 && req.method === 'DELETE') {
      const others = await followers(store, vaultId);
      await store.deleteVault(vaultId);
      for (const other of [vaultId, ...others]) changed(other);
      return done();
    }
    if (part === 'devices' && parts.length === 4 && req.method === 'DELETE') {
      if (!(await store.removeDevice(vaultId, id, id === user.browser.id))) throw new HttpError(404, 'not-found');
      changed(vaultId);
      return done();
    }
    // A browser gives itself a name, because the server must not know it.
    if (part === 'devices' && parts.length === 4 && req.method === 'PUT' && id === user.browser.id) {
      await store.nameBrowser(id, text(await readJson(req), 'encName', BASE64URL));
      return done();
    }
    if (part === 'otp' || part === 'passkeys') return handleSecurity(req, res, parts.slice(2), user);
    if (!vault.approved) throw new HttpError(403, 'not-approved', { vaultId });
    if (part === 'keys' && parts.length === 3 && req.method === 'POST') return createKey(req, res, store, vaultId, user.browser.id);
    if (part === 'shares') return handleShares(req, res, store, vaultId, parts.slice(3));
    if (part === 'state' && parts.length === 3 && req.method === 'GET') return waitForNews(req, res, query, vaultId);
    if (part !== 'folders') return handleFiles(req, res, parts.slice(2), query, vaultId);
    if (parts.length === 3 && req.method === 'GET') {
      const active = (await store.listFolders(vaultId)).filter((folder) => folder.active);
      return sendJson(res, 200, { folders: active.map(({ folderId, sealed }) => ({ folderId, sealed })) });
    }
    if (!(await store.folderRole(vaultId, id))) throw new HttpError(404, 'not-found');
    return handleFiles(req, res, parts.slice(4), query, id);
  };

  /**
   * Answers once the files are not as in the `state` that the browser knows, in the vault or in a shared folder, or else after
   * `wait` seconds. It is one request for all of them, because a browser only has a few connections.
   */
  async function waitForNews(req: IncomingMessage, res: ServerResponse, query: URLSearchParams, vaultId: string): Promise<void> {
    const wait = waitSeconds(query);
    const folders = (await store.listFolders(vaultId)).filter(({ active }) => active);
    // Watching starts before looking, so that no commit slips through in between.
    const news = watch([vaultId, ...folders.map(({ folderId }) => folderId)], wait, res);
    try {
      let state = await store.filesTag(vaultId);
      if (state === query.get('state') && wait > 0) {
        await news.changed;
        if (res.destroyed) return;
        // The browser may have been signed out, or the vault removed or locked, while waiting.
        const user = await signedIn(req);
        if (user?.vault.vaultId !== vaultId) throw new HttpError(401, 'unauthorized');
        if (!user.vault.approved) throw new HttpError(403, 'not-approved', { vaultId });
        state = await store.filesTag(vaultId);
      }
      sendJson(res, 200, { state });
    } finally {
      news.stop();
    }
  }

  /** The second factors of a user. */
  async function handleSecurity(
    req: IncomingMessage,
    res: ServerResponse,
    parts: string[],
    user: User,
  ): Promise<void> {
    const { vaultId } = user.vault;
    const route = `${req.method} /${parts.join('/')}`;
    if (route === 'POST /otp') return sendJson(res, 200, await newOtpSetup(user.email));
    if (route === 'PUT /otp') {
      const { secret, step } = checkOtpSetup(await readJson(req));
      await store.setOtp(vaultId, secret, step);
      return void res.writeHead(204).end();
    }
    if (route === 'DELETE /otp') {
      await store.setOtp(vaultId, null);
      return void res.writeHead(204).end();
    }
    if (route === 'POST /passkeys') {
      const body = await readJson(req);
      const name = line(body, 'name', MAX_PASSKEY_NAME);
      const passkey = passkeys.readNew(body, req.headers.origin);
      if (!(await store.addUserPasskey(vaultId, passkey, name))) throw new HttpError(409, 'passkey-exists');
      return void res.writeHead(204).end();
    }
    const id = parts[1] ?? '';
    if (parts.length === 2 && parts[0] === 'passkeys' && req.method === 'DELETE') {
      if (!PASSKEY_ID.test(id)) throw bad('id');
      if (!(await store.removeUserPasskey(vaultId, id))) throw new HttpError(404, 'not-found');
      return void res.writeHead(204).end();
    }
    throw new HttpError(404, 'not-found');
  }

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
