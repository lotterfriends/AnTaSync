import { adminKey, seal, unseal } from './seal.ts';
import type { Store } from './store.ts';

/** What the operator enters on the admin page. */
export interface MailServer {
  host: string;
  port: number;
  /** TLS from the start, usually on port 465, or STARTTLS, usually on port 587. */
  security: 'tls' | 'starttls';
  /** Empty for a server that wants no login. */
  user: string;
  password: string;
  from: string;
}

/** Where the settings come from, and all of them but the password. */
export interface MailState extends Partial<Omit<MailServer, 'password'>> {
  source: 'page' | 'environment' | null;
  /** The settings from the page cannot be read any more, because the password of the operator is another one. */
  lost: boolean;
}

/** What other parts of the server need to send a message. */
export interface Mailer {
  ready(): Promise<boolean>;
  send(to: string, subject: string, text: string): Promise<void>;
}

/** No mail server is known. */
export class MailOffError extends Error {
  constructor() {
    super('No mail server is set up.');
  }
}

const SETTINGS = 'mail';
const LOCAL = new Set(['localhost', '127.0.0.1', '::1']);

/** `smtps://user:password@host`, or `smtp://` for STARTTLS on port 587. Throws an error that does not show the password. */
export function parseMailUrl(url: string, from: string): MailServer {
  const parsed = URL.parse(url);
  if (!parsed) throw new Error('it is not a valid address. Special characters in user and password have to be percent-encoded');
  const { protocol, hostname, port, username, password } = parsed;
  if (protocol !== 'smtp:' && protocol !== 'smtps:') throw new Error(`${protocol}// is no kind of mail server, use smtps://`);
  if (!hostname) throw new Error('the name of the mail server is missing');
  const security = protocol === 'smtps:' ? 'tls' : 'starttls';
  try {
    return {
      host: hostname.replace(/^\[|\]$/g, '').toLowerCase(),
      port: Number(port) || (security === 'tls' ? 465 : 587),
      security,
      user: decodeURIComponent(username),
      password: decodeURIComponent(password),
      from,
    };
  } catch {
    throw new Error('a % in user or password has to be written as %25');
  }
}

async function connect({ host, port, security, user, password }: MailServer) {
  // Loaded when needed, like the database drivers: the rest of the server runs without installed packages.
  const { createTransport } = await import('nodemailer');
  const local = LOCAL.has(host);
  // Without TLS, anyone on the way could read the messages. On this computer there is no way, and the certificate of the
  // mail server is hardly ever made for this name.
  const encryption = security === 'tls' ? { secure: true } : { secure: false, requireTLS: !local, ignoreTLS: local };
  return createTransport({
    host,
    port,
    ...encryption,
    ...(user && { auth: { user, pass: password } }),
    connectionTimeout: 15_000,
    greetingTimeout: 15_000,
    socketTimeout: 30_000,
  });
}

/** Sends messages with the settings from the admin page, or else with those from the environment. */
export class Mail implements Mailer {
  readonly #store: Store;
  readonly #key: Buffer | undefined;
  readonly #environment: MailServer | undefined;

  constructor(store: Store, adminPassword: string | undefined, environment?: MailServer) {
    this.#store = store;
    this.#key = adminPassword === undefined ? undefined : adminKey(adminPassword, 'mail');
    this.#environment = environment;
  }

  /** From the page. Undefined if there are none, null if they cannot be read. */
  async #saved(): Promise<MailServer | null | undefined> {
    const sealed = this.#key && (await this.#store.sealed(SETTINGS));
    if (!this.#key || sealed === undefined) return undefined;
    const text = unseal(this.#key, sealed);
    return text === undefined ? null : (JSON.parse(text) as MailServer);
  }

  async #current(): Promise<MailServer | undefined> {
    return (await this.#saved()) ?? this.#environment;
  }

  async ready(): Promise<boolean> {
    return (await this.#current()) !== undefined;
  }

  async state(): Promise<MailState> {
    const saved = await this.#saved();
    const current = saved ?? this.#environment;
    const lost = saved === null;
    if (!current) return { source: null, lost };
    const { password, ...rest } = current;
    return { source: saved ? 'page' : 'environment', lost, ...rest };
  }

  /** Signs in to the mail server first, and only keeps settings that work. Without a password, the known one stays. */
  async change(server: Omit<MailServer, 'password'> & { password: string | undefined }): Promise<void> {
    if (!this.#key) throw new Error('This needs the password of the operator.');
    const known = await this.#current();
    // Only for the same server: otherwise a stranger at the open page could send the password to a server of theirs.
    const same = known?.host === server.host && known.port === server.port && known.user === server.user;
    const password = server.password ?? (same ? known.password : '');
    const settings = { ...server, password };
    const transport = await connect(settings);
    try {
      await transport.verify();
    } finally {
      transport.close();
    }
    await this.#store.changeSealed(SETTINGS, seal(this.#key, JSON.stringify(settings)));
  }

  /** Forgets the settings from the page. */
  async reset(): Promise<void> {
    await this.#store.changeSealed(SETTINGS, undefined);
  }

  async send(to: string, subject: string, text: string): Promise<void> {
    const server = await this.#current();
    if (!server) throw new MailOffError();
    const transport = await connect(server);
    try {
      await transport.sendMail({ from: server.from, to, subject, text, headers: { 'Auto-Submitted': 'auto-generated' } });
    } finally {
      transport.close();
    }
  }
}
