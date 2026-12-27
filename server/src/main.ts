import { randomBytes } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer as createHttpServer } from 'node:http';
import { createServer as createHttpsServer } from 'node:https';
import { join, resolve } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { MIN_ADMIN_PASSWORD } from './admin.ts';
import { createApp } from './app.ts';
import { LegalPages } from './legal.ts';
import { keepLog, type Log } from './log.ts';
import { Mail, parseMailUrl, type MailServer } from './mail.ts';
import { loadSite } from './site.ts';
import { Store } from './store.ts';

const HOUR = 60 * 60 * 1000;
const RECOVERY_INVITE_TTL = HOUR;
const GB = 1e9;

function fail(message: string): never {
  console.error(message);
  process.exit(1);
}

function startLog(): Log {
  const file = env['ANTASYNC_LOG_FILE'] ? resolve(env['ANTASYNC_LOG_FILE']) : undefined;
  try {
    return keepLog(file);
  } catch (error) {
    fail(`Could not write the log file ${file}: ${(error as Error).message}`);
  }
}

function numberFromEnv(name: string, fallback: number): number {
  const value = Number(process.env[name] || fallback);
  return Number.isFinite(value) && value >= 0 ? value : fail(`${name} must be a number of 0 or more.`);
}

const env = process.env;
const [command = 'serve', argument, limit] = process.argv.slice(2);
// The other commands answer whoever runs them, partly with secrets.
const log = command === 'serve' ? startLog() : undefined;
const dataDir = resolve(env['ANTASYNC_DATA'] ?? 'data');
mkdirSync(dataDir, { recursive: true, mode: 0o700 });

/** The setup token allows creating vaults. It comes from the environment, or is generated once and kept in a file. */
function loadSetupToken(): string {
  const fromEnv = env['ANTASYNC_SETUP_TOKEN'];
  if (fromEnv) return fromEnv.length >= 24 ? fromEnv : fail('ANTASYNC_SETUP_TOKEN must have at least 24 characters.');
  const file = join(dataDir, 'setup-token');
  try {
    writeFileSync(file, randomBytes(24).toString('base64url') + '\n', { flag: 'wx', mode: 0o600 });
    console.log(`Created a setup token in ${file}`);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== 'EEXIST') throw error;
  }
  return readFileSync(file, 'utf8').trim();
}

async function printInvite(store: Store, requested: string | undefined): Promise<void> {
  const vaults = await store.listVaults();
  const vaultId = requested ?? (vaults.length === 1 ? vaults[0] : undefined);
  if (!vaultId || !vaults.includes(vaultId)) fail(`Name one of these vaults: ${vaults.join(', ') || '(none)'}`);
  const created = await store.createInvite(vaultId, RECOVERY_INVITE_TTL);
  console.log(`Invite for vault ${vaultId}, valid once within the next hour:\n${created!.invite}`);
}

/** Shows what the vaults take up, or gives one a limit of its own. A running server follows at once. */
async function changeQuota(store: Store, vaultId: string | undefined, limit: string | undefined): Promise<void> {
  if (vaultId) {
    const gigabytes = limit === 'default' ? null : Number(limit || NaN);
    if (gigabytes !== null && !(gigabytes >= 0 && gigabytes <= 1e6)) {
      fail('Add the limit in GB, 0 for no limit, or "default".');
    }
    const bytes = gigabytes === null ? null : Math.round(gigabytes * GB);
    if (!(await store.setQuota(vaultId, bytes))) fail(`There is no vault ${vaultId}.`);
  }
  for (const id of vaultId ? [vaultId] : await store.listVaults()) {
    const { used, limit } = await store.usage(id);
    console.log(`${id}  ${(used / GB).toFixed(3)} GB of ${limit === null ? 'unlimited' : `${limit / GB} GB`}`);
  }
}

/** After an update or a change of the default, some may already be over the limit. */
async function warnAboutFullVaults(store: Store): Promise<void> {
  for (const id of await store.listVaults()) {
    const { used, limit } = await store.usage(id);
    if (limit === null || used <= limit) continue;
    console.warn(
      `Vault ${id} takes up ${(used / GB).toFixed(1)} GB of ${limit / GB} GB and gets no new content. ` +
        `To raise its limit: antasync-server quota ${id} <GB>`,
    );
  }
}

/** Syncing works without email, so a mistake here does not keep the server from starting. */
function mailServerFromEnv(): MailServer | undefined {
  const url = env['ANTASYNC_SMTP_URL'];
  const from = env['ANTASYNC_MAIL_FROM'];
  if (!url && !from) return undefined;
  if (!url || !from) {
    console.error('Email from the environment is off: set both ANTASYNC_SMTP_URL and ANTASYNC_MAIL_FROM, or neither.');
    return undefined;
  }
  try {
    return parseMailUrl(url, from);
  } catch (error) {
    // Without the address itself, because it contains the password.
    console.error(`Email from the environment is off, ANTASYNC_SMTP_URL cannot be used: ${(error as Error).message}.`);
    return undefined;
  }
}

/** Without a slash at the end. */
function publicUrlFromEnv(): string | undefined {
  const text = env['ANTASYNC_URL'];
  if (!text) return undefined;
  const url = URL.parse(text);
  if (!url || !/^https?:$/.test(url.protocol) || url.username || url.password || url.search || url.hash) {
    fail('ANTASYNC_URL must be the address of this server, such as https://sync.example.org.');
  }
  return url.href.replace(/\/+$/, '');
}

async function serve(store: Store): Promise<void> {
  const port = numberFromEnv('ANTASYNC_PORT', 8484);
  const host = env['ANTASYNC_HOST'] ?? '127.0.0.1';
  const retention = numberFromEnv('ANTASYNC_RETENTION_DAYS', 30) * 24 * HOUR;
  const cert = env['ANTASYNC_TLS_CERT'];
  const key = env['ANTASYNC_TLS_KEY'];
  if (Boolean(cert) !== Boolean(key)) fail('Set both ANTASYNC_TLS_CERT and ANTASYNC_TLS_KEY, or neither.');

  const homepage = env['ANTASYNC_HOMEPAGE'] || 'on';
  if (homepage !== 'on' && homepage !== 'off') fail('ANTASYNC_HOMEPAGE must be "on" or "off".');

  const adminPassword = env['ANTASYNC_ADMIN_PASSWORD'] || undefined;
  if (adminPassword && !new RegExp(`^[!-~]{${MIN_ADMIN_PASSWORD},200}$`).test(adminPassword)) {
    fail(
      `ANTASYNC_ADMIN_PASSWORD must have at least ${MIN_ADMIN_PASSWORD} characters: letters without accents, digits and ` +
        'punctuation, no spaces.',
    );
  }

  const mailServer = mailServerFromEnv();
  const mail = adminPassword || mailServer ? new Mail(store, mailServer) : undefined;

  const show = { homepage: homepage === 'on', admin: adminPassword !== undefined, account: mail !== undefined };
  const legal = new LegalPages(join(dataDir, 'legal'));
  const app = createApp(store, loadSetupToken(), {
    site: loadSite(legal, show),
    adminPassword,
    mail,
    publicUrl: publicUrlFromEnv(),
    log,
    legal: show.homepage ? legal : undefined,
  });
  const server =
    cert && key
      ? createHttpsServer({ cert: readFileSync(cert), key: readFileSync(key), minVersion: 'TLSv1.2' }, app.handler)
      : createHttpServer(app.handler);

  store.clearTemp();
  void warnAboutFullVaults(store).catch((error: unknown) => console.error('Could not check the storage limits:', error));
  const clean = async (): Promise<void> => {
    try {
      const removed = await store.cleanup(retention, 24 * HOUR);
      if (removed.versions || removed.chunks) console.log(`Cleanup: ${removed.versions} versions, ${removed.chunks} chunks`);
    } catch (error) {
      console.error('Cleanup failed:', error);
    }
  };
  void clean();
  const timer = setInterval(() => void clean(), HOUR);

  server.listen(port, host, () => {
    console.log(`AnTaSync server listening on ${cert ? 'https' : 'http'}://${host}:${port}, data in ${dataDir}`);
    if (!cert) console.log('Serving plain HTTP: put a reverse proxy with TLS in front of it.');
  });

  const stop = (): void => {
    clearInterval(timer);
    server.close(() => void store.close().finally(() => process.exit(0)));
    app.releaseWaiters();
    server.closeIdleConnections();
    setTimeout(() => process.exit(0), 5000).unref();
  };
  process.once('SIGINT', stop);
  process.once('SIGTERM', stop);
}

/** Opens the store, and gives a database that is starting at the same time half a minute to get ready. */
async function openStore(): Promise<Store> {
  const defaultQuota = Math.round(numberFromEnv('ANTASYNC_QUOTA_GB', 1) * GB);
  for (let left = 15; ; left--) {
    try {
      return await Store.open(dataDir, env['ANTASYNC_DATABASE_URL'], defaultQuota);
    } catch (error) {
      const { code, message } = error as NodeJS.ErrnoException;
      // 57P03: PostgreSQL is starting up.
      const starting = code === 'ECONNREFUSED' || code === 'ENOTFOUND' || code === 'EAI_AGAIN' || code === '57P03';
      if (left === 0 || !starting) fail(`Could not use the database: ${message || code}`);
      if (left === 15) console.log('Waiting for the database ...');
      await sleep(2000);
    }
  }
}

async function main(): Promise<void> {
  if (command === 'serve') {
    await serve(await openStore());
  } else if (command === 'invite') {
    const store = await openStore();
    await printInvite(store, argument);
    await store.close();
  } else if (command === 'delete-vault') {
    if (!argument) fail('Name the vault to delete. This cannot be undone.');
    const store = await openStore();
    const deleted = await store.deleteVault(argument);
    await store.close();
    if (!deleted) fail(`There is no vault ${argument}.`);
    console.log(`Deleted vault ${argument} with everything in it.`);
  } else if (command === 'quota') {
    const store = await openStore();
    await changeQuota(store, argument, limit);
    await store.close();
  } else if (command === 'setup-token') {
    console.log(loadSetupToken());
  } else {
    fail('Usage: antasync-server [serve | setup-token | invite [vaultId] | delete-vault vaultId | quota [vaultId GB|default]]');
  }
}

void main();
