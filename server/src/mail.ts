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

/** The settings need a password: the known one is for another server, port or user. */
export class MailPasswordError extends Error {
  constructor() {
    super('The password is missing.');
  }
}

/** Something is wrong with the mail server or its settings. The admin page can translate `text`, which has names in { } for the `values`. */
export class MailProblem extends Error {
  readonly text: string;
  readonly values: Record<string, string | number>;
  constructor(text: string, values: Record<string, string | number>, cause: unknown) {
    super(text.replace(/\{(\w+)\}/g, (_, name: string) => String(values[name])), { cause });
    this.text = text;
    this.values = values;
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

async function createTransport({ host, port, security, user, password }: MailServer) {
  // Loaded when needed, like the database drivers: the rest of the server runs without installed packages.
  const nodemailer = await import('nodemailer');
  const local = LOCAL.has(host);
  // Without TLS, anyone on the way could read the messages. On this computer there is no way, and the certificate of the
  // mail server is hardly ever made for this name.
  const encryption = security === 'tls' ? { secure: true } : { secure: false, requireTLS: !local, ignoreTLS: local };
  return nodemailer.createTransport({
    host,
    port,
    ...encryption,
    ...(user && { auth: { user, pass: password } }),
    connectionTimeout: 15_000,
    greetingTimeout: 15_000,
    socketTimeout: 30_000,
  });
}

async function withTransport<T>(
  server: MailServer,
  work: (transport: Awaited<ReturnType<typeof createTransport>>) => Promise<T>,
): Promise<T> {
  const transport = await createTransport(server);
  try {
    return await work(transport);
  } catch (error) {
    throw explain(error as Error, server);
  } finally {
    transport.close();
  }
}

/** Says what is wrong in words that help to correct the settings. What the mail server itself says stays in it. */
function explain(error: Error & { code?: string; response?: string }, { host, port, security }: MailServer): MailProblem {
  const { code, message, response } = error;
  const problem = (text: string): MailProblem => new MailProblem(text, { host, port, answer: response || message }, error);
  if (code === 'EAUTH') return problem('The mail server refuses this user or password. It says: {answer}');
  if (code === 'EDNS' || /ENOTFOUND/.test(message)) return problem('There is no server with the name {host}.');
  if (/ECONNREFUSED/.test(message)) return problem('{host} accepts no connections on port {port}.');
  // One side waits for TLS and the other one for plain text.
  if (/wrong version number|packet length too long/.test(message)) {
    return problem('Port {port} of {host} does not work with TLS. Choose STARTTLS for it, or TLS with port 465.');
  }
  if (message === 'Greeting never received' && security === 'starttls') {
    return problem('Port {port} of {host} does not work with STARTTLS. Choose TLS for it, or STARTTLS with port 587.');
  }
  if (code === 'ETIMEDOUT') return problem('{host} does not answer on port {port}.');
  return new MailProblem('The mail server did not accept it: {answer}', { answer: message }, error);
}

/** Sends messages with the settings from the admin page, or else with those from the environment. */
export class Mail implements Mailer {
  readonly #store: Store;
  readonly #environment: MailServer | undefined;

  constructor(store: Store, environment?: MailServer) {
    this.#store = store;
    this.#environment = environment;
  }

  /** From the page. */
  async #saved(): Promise<MailServer | undefined> {
    const text = await this.#store.longSetting(SETTINGS);
    return text === undefined ? undefined : (JSON.parse(text) as MailServer);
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
    if (!current) return { source: null };
    const { password, ...rest } = current;
    return { source: saved ? 'page' : 'environment', ...rest };
  }

  /** Signs in to the mail server first, and only keeps settings that work. Without a password, the known one stays. */
  async change(server: Omit<MailServer, 'password'> & { password: string | undefined }): Promise<void> {
    const known = await this.#current();
    // Only for the same server: otherwise a stranger at the open page could send the password to a server of theirs.
    const same = known?.host === server.host && known.port === server.port && known.user === server.user;
    const password = server.password ?? (same ? known.password : '');
    if (server.user && !password) throw new MailPasswordError();
    const settings = { ...server, password };
    await withTransport(settings, (transport) => transport.verify());
    await this.#store.changeLongSetting(SETTINGS, JSON.stringify(settings));
  }

  /** Forgets the settings from the page. */
  async reset(): Promise<void> {
    await this.#store.changeLongSetting(SETTINGS, undefined);
  }

  async send(to: string, subject: string, text: string): Promise<void> {
    const server = await this.#current();
    if (!server) throw new MailOffError();
    const { response } = await withTransport(server, (transport) =>
      transport.sendMail({ from: server.from, to, subject, text, headers: { 'Auto-Submitted': 'auto-generated' } }),
    );
    // Taken is not delivered. The answer mostly names an id, with which the operator of the mail server finds the message.
    console.log(`The mail server took a message: ${response.replaceAll(to, '(address)')}`);
  }
}
