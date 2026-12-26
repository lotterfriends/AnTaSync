import { randomBytes } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer as createHttpServer } from 'node:http';
import { createServer as createHttpsServer } from 'node:https';
import { join, resolve } from 'node:path';
import { createApp } from './app.ts';
import { Store } from './store.ts';

const HOUR = 60 * 60 * 1000;
const RECOVERY_INVITE_TTL = HOUR;

function fail(message: string): never {
  console.error(message);
  process.exit(1);
}

function numberFromEnv(name: string, fallback: number): number {
  const value = Number(process.env[name] || fallback);
  return Number.isFinite(value) && value >= 0 ? value : fail(`${name} must be a number of 0 or more.`);
}

const env = process.env;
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

function printInvite(store: Store, requested: string | undefined): void {
  const vaults = store.listVaults();
  const vaultId = requested ?? (vaults.length === 1 ? vaults[0] : undefined);
  if (!vaultId || !vaults.includes(vaultId)) fail(`Name one of these vaults: ${vaults.join(', ') || '(none)'}`);
  const { invite } = store.createInvite(vaultId, RECOVERY_INVITE_TTL);
  console.log(`Invite for vault ${vaultId}, valid once within the next hour:\n${invite}`);
}

function serve(store: Store): void {
  const port = numberFromEnv('ANTASYNC_PORT', 8484);
  const host = env['ANTASYNC_HOST'] ?? '127.0.0.1';
  const retention = numberFromEnv('ANTASYNC_RETENTION_DAYS', 30) * 24 * HOUR;
  const cert = env['ANTASYNC_TLS_CERT'];
  const key = env['ANTASYNC_TLS_KEY'];
  if (Boolean(cert) !== Boolean(key)) fail('Set both ANTASYNC_TLS_CERT and ANTASYNC_TLS_KEY, or neither.');

  const app = createApp(store, loadSetupToken());
  const server =
    cert && key
      ? createHttpsServer({ cert: readFileSync(cert), key: readFileSync(key), minVersion: 'TLSv1.2' }, app.handler)
      : createHttpServer(app.handler);

  store.clearTemp();
  const clean = (): void => {
    try {
      const removed = store.cleanup(retention, 24 * HOUR);
      if (removed.versions || removed.chunks) console.log(`Cleanup: ${removed.versions} versions, ${removed.chunks} chunks`);
    } catch (error) {
      console.error('Cleanup failed:', error);
    }
  };
  clean();
  const timer = setInterval(clean, HOUR);

  server.listen(port, host, () => {
    console.log(`AnTaSync server listening on ${cert ? 'https' : 'http'}://${host}:${port}, data in ${dataDir}`);
    if (!cert) console.log('Serving plain HTTP: put a reverse proxy with TLS in front of it.');
  });

  const stop = (): void => {
    clearInterval(timer);
    server.close(() => {
      store.close();
      process.exit(0);
    });
    app.releaseWaiters();
    server.closeIdleConnections();
    setTimeout(() => process.exit(0), 5000).unref();
  };
  process.once('SIGINT', stop);
  process.once('SIGTERM', stop);
}

const [command = 'serve', argument] = process.argv.slice(2);
const store = new Store(dataDir);
if (command === 'serve') serve(store);
else if (command === 'invite') printInvite(store, argument);
else if (command === 'setup-token') console.log(loadSetupToken());
else fail('Usage: antasync-server [serve | setup-token | invite [vaultId]]');
