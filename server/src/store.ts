import { createHash, randomBytes } from 'node:crypto';
import { mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { mkdir, open, rename, rm, unlink, type FileHandle } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { openDatabase, type Database, type Queries, type Row } from './database.ts';
import { normalizeEmail } from './email.ts';
import type { Passkey } from './passkey.ts';
import { createSchema } from './schema.ts';

/** Highest number of changes in one page, and the metadata bytes after which a page ends. */
const PAGE_ROWS = 500;
const PAGE_BYTES = 4 * 1024 * 1024;
const HOUR = 60 * 60 * 1000;
/** Ids handled by one statement. */
const BATCH = 500;

export interface Device {
  vaultId: string;
  deviceId: string;
  /** Whether the operator of the server lets the vault in. */
  approved: boolean;
  /** What the key of a program is good for. Null for a device of the user, which can do everything. */
  access: ApiAccess | null;
  expiresAt: number | null;
}

/** `read` only gets files, `write` also uploads new versions of them. */
export type ApiAccess = 'read' | 'write';

export interface NewKey {
  deviceId: string;
  encName: string;
  access: ApiAccess;
  /** Null for a key without an end. */
  expiresAt: number | null;
}

/** What the operator of the server knows about a vault, and the person it belongs to. Times and sizes as elsewhere. */
export interface VaultInfo {
  vaultId: string;
  approved: boolean;
  name: string;
  email: string;
  /** When the user signed in with the address for the first time. */
  emailConfirmed: number | null;
  /** Only for the operator. In the database the column is called `address`, which it was for at first. */
  note: string;
  createdAt: number;
  devices: number;
  lastSeen: number | null;
  used: number;
  /** As in `Store.setQuota`. */
  quota: number | null;
}

export interface DeviceInfo {
  deviceId: string;
  encName: string;
  createdAt: number;
  lastSeen: number;
  /** Not a device with the app, but a browser on the page for users. */
  browser: boolean;
  /** Not a device, but the key of a program. */
  access: ApiAccess | null;
  /** When such a key ends. */
  expiresAt: number | null;
}

export type VaultChanges = Partial<Pick<VaultInfo, 'approved' | 'name' | 'email' | 'note' | 'quota'>>;

/** Somebody who may create a vault with the code they got by email. */
export interface Invitation {
  id: string;
  email: string;
  name: string;
  /** As in `Store.setQuota`, for the new vault. */
  quota: number | null;
  createdAt: number;
  expiresAt: number;
}

export interface UserPasskey extends Passkey {
  id: string;
  name: string;
  createdAt: number;
  lastUsed: number | null;
}

/** A passkey of the operator. */
export interface StoredPasskey extends UserPasskey {
  /** Shows that it was added under the current password. See `createAdmin`. */
  mac: string;
}

/** How a user signs in. */
export interface Login {
  /** Undefined if the next sign-in decides about it. */
  keyHash: string | undefined;
  /** How often the operator has reset the sign-in. */
  round: number;
  otpSecret: string | undefined;
  passkeys: UserPasskey[];
}

/** What `Store.signIn` needs to know. */
export interface SignIn {
  keyHash: string;
  /** Normalized. */
  email: string;
  round: number;
  isRemembered: boolean;
  ttlMs: number;
  before: string;
}

/** A browser in which a user is signed in. */
export interface Browser {
  id: string;
  vaultId: string;
  /** Null if it is not remembered. */
  unlockKey: string | null;
  /** Empty until the browser has the recovery key. */
  encName: string;
}

export interface Change {
  fileId: string;
  rev: number;
  seq: number;
  meta: string;
}

export interface ChangePage {
  changes: Change[];
  cursor: number;
  more: boolean;
  head: number;
  epoch: string;
}

/** A link for downloads, as the devices of the vault see it. */
export interface Share {
  shareId: string;
  /** What the link is for, encrypted for the vault. */
  info: string;
  createdAt: number;
  /** Null for a link without an end. */
  expiresAt: number | null;
}

export interface NewShare {
  shareId: string;
  info: string;
  /** The list of files, encrypted for whoever has the link. */
  content: string;
  chunks: string[];
  expiresAt: number | null;
}

export type ShareResult = { status: 'ok' | 'exists' | 'no-vault' } | { status: 'missing-chunks'; missing: string[] };

export type Registration = { deviceId: string; token: string };

export type CommitResult =
  | { status: 'ok'; rev: number; seq: number }
  | { status: 'conflict'; rev: number }
  | { status: 'no-vault' }
  | { status: 'missing-chunks'; missing: string[] };

/** A shared folder, as one of the vaults that take part in it sees it. */
export interface FolderInfo {
  folderId: string;
  memberId: string;
  owner: boolean;
  /** False as long as the owner has not let the vault in. */
  active: boolean;
  /** Where the folder is and its key, encrypted for the devices of this vault. */
  sealed: string;
  /** The key from the owner for someone who was invited by email, and the public key it is encrypted for. Or empty. */
  grant: string;
  publicKey: string;
  /** For the owner: how many wait to be let in. */
  waiting: number;
}

/** What a vault says about itself when it gets into a folder. */
export interface Membership {
  /** Chosen by the client, which binds the name to it. */
  memberId: string;
  sealed: string;
  /** For the others in the folder. Empty for someone who does not have the key yet. */
  encName: string;
}

export interface FolderMember {
  memberId: string;
  owner: boolean;
  active: boolean;
  encName: string;
  publicKey: string;
  email: string;
  createdAt: number;
}

export interface FolderInvite {
  id: string;
  /** Empty for a link. */
  email: string;
  createdAt: number;
  expiresAt: number;
}

export type JoinResult =
  | { status: 'ok'; folderId: string; ownerId: string }
  | { status: 'invalid' }
  | { status: 'member' }
  | { status: 'too-many' };

/** So that nobody fills the database with them. */
const MAX_FOLDERS = 200;
const MAX_KEYS = 50;
const MAX_MEMBERS = 200;
const MAX_FOLDER_INVITES = 100;

/** The chosen device id is taken. */
export class DeviceExistsError extends Error {}

/** The vault or the whole server has no room for what should be stored. */
export class QuotaError extends Error {}

/** The server takes no more users. */
export class UserLimitError extends Error {}

/** What the operator allows for the whole server. Null for no limit. */
export interface ServerLimits {
  /** Vaults, also those that wait for approval. */
  users: number | null;
  /** Bytes that all vaults together may take up. */
  storage: number | null;
}

/** In bytes. `old` is the part of `used` that `deleteOldVersions` removes, `limit` is null without a limit. */
export interface Usage {
  used: number;
  old: number;
  limit: number | null;
}

/** Roughly what a version and its reference to a chunk take up in the database, besides the metadata. */
const VERSION_BYTES = 200;
const REFERENCE_BYTES = 150;

/**
 * Commits get through in a full vault or on a full server, because deleting and renaming have to, and the content they refer to is already
 * stored and counted. They only end when the versions alone take up a tenth of the limit, or this much in a small vault.
 */
const MIN_VERSION_ROOM = 16e6;

/** How long the operator still sees an invitation that has expired. */
const KEEP_INVITATIONS_MS = 30 * 24 * HOUR;

/** Chunks that no version refers to can belong to a running upload for this long, even if the user wants to make room. */
const UPLOAD_GRACE_MS = 60 * 60 * 1000;

/** What a vault takes up, in bytes: its chunks and links, and its versions in the database. */
interface Size {
  chunks: number;
  versions: number;
}

const SERVER_LIMITS = 'limits';

const newToken = (): string => randomBytes(32).toString('base64url');
const placeholders = (count: number, one = '?'): string => Array(count).fill(one).join(', ');

function* batches<T>(items: T[]): Generator<T[]> {
  for (let i = 0; i < items.length; i += BATCH) yield items.slice(i, i + BATCH);
}

const NO_DIR_SYNC = new Set(['EINVAL', 'ENOTSUP', 'EOPNOTSUPP', 'ENOSYS', 'EPERM', 'EACCES', 'EBADF', 'EISDIR']);

/** For `created_by`. */
const browserKey = (browserId: string): string => `browser:${browserId}`;

const keyFrom = (row: Row): Pick<Device, 'access' | 'expiresAt'> => ({
  access: row['api_access'] === null ? null : (String(row['api_access']) as ApiAccess),
  expiresAt: row['expires_at'] === null ? null : Number(row['expires_at']),
});

/** Makes sure that the entries of a folder survive a power failure, as far as the system and the disk allow it. */
async function syncDir(path: string): Promise<void> {
  // Windows cannot do this for folders.
  if (process.platform === 'win32') return;
  try {
    const dir = await open(path);
    try {
      await dir.sync();
    } finally {
      await dir.close();
    }
  } catch (error) {
    // Nor can some network drives, each with an error of its own.
    if (!NO_DIR_SYNC.has((error as NodeJS.ErrnoException).code ?? '')) throw error;
  }
}

/** Selects the chunks that no version and no link refers to and that were not touched after a point in time. */
const UNUSED = `touched_at <= ? AND NOT EXISTS (
  SELECT 1 FROM version_chunks v WHERE v.vault_id = chunks.vault_id AND v.chunk_id = chunks.id
) AND NOT EXISTS (
  SELECT 1 FROM share_chunks s WHERE s.vault_id = chunks.vault_id AND s.chunk_id = chunks.id
)`;

const readPasskey = (row: Row): UserPasskey => ({
  id: String(row['id']),
  credentialId: String(row['credential_id']),
  publicKey: Buffer.from(String(row['public_key']), 'base64url'),
  origin: String(row['origin']),
  name: String(row['name'] ?? ''),
  createdAt: Number(row['created_at']),
  lastUsed: row['last_used'] === null ? null : Number(row['last_used']),
});

const digest = (token: string): Buffer => createHash('sha256').update(token).digest();

const shareIdOf = (token: string): string => digest(token).toString('base64url');

/** Takes the id of a link and the time. */
const OPEN_SHARE = `FROM shares s JOIN vaults v ON v.id = s.vault_id
  WHERE s.id = ? AND (s.expires_at IS NULL OR s.expires_at > ?) AND v.approved = 1`;

/**
 * All persistent state. The database holds only ciphertext and random-looking identifiers;
 * chunk files hold only ciphertext. Tokens are stored as SHA-256 digests.
 */
export class Store {
  readonly #db: Database;
  readonly #chunkDir: string;
  readonly #tmpDir: string;
  /** The last operation on each chunk that changes both its row and its file. */
  readonly #chunkLocks = new Map<string, Promise<unknown>>();
  /** Stands for this run of the server. A restored backup never knows the epochs that came after it. */
  readonly #epoch = randomBytes(16).toString('hex');
  /** The bytes that each vault takes up, as far as needed since the last cleanup. */
  readonly #used = new Map<string, Promise<Size>>();
  /** What is being written right now. Kept apart, so that counting anew does not lose it. */
  readonly #writing = new Map<string, Size>();
  /** For vaults without a limit of their own. In bytes, 0 for no limit. */
  readonly defaultQuota: number;

  private constructor(db: Database, dataDir: string, defaultQuota: number) {
    this.#db = db;
    this.defaultQuota = defaultQuota;
    this.#chunkDir = join(dataDir, 'chunks');
    this.#tmpDir = join(dataDir, 'tmp');
    mkdirSync(this.#chunkDir, { recursive: true, mode: 0o700 });
    mkdirSync(this.#tmpDir, { recursive: true, mode: 0o700 });
  }

  /** Chunks are always files in `dataDir`. The database is there as well, unless `databaseUrl` names another. */
  static async open(dataDir: string, databaseUrl?: string, defaultQuota = 0): Promise<Store> {
    const db = await openDatabase(databaseUrl, dataDir);
    try {
      await createSchema(db);
      const store = new Store(db, dataDir, defaultQuota);
      await store.#checkPair(join(dataDir, 'instance'));
      return store;
    } catch (error) {
      await db.close();
      throw error;
    }
  }

  /**
   * Makes sure that database and data folder belong together. With another database, all chunks would be unknown,
   * and with another folder, they would all be missing.
   */
  async #checkPair(file: string): Promise<void> {
    let inFolder: string | undefined;
    try {
      inFolder = readFileSync(file, 'utf8').trim();
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
    }
    const [row] = await this.#db.all("SELECT value FROM info WHERE name = 'instance'");
    const inDatabase = row && String(row['value']);
    if (inFolder && inFolder === inDatabase) return;

    const hasVaults = (await this.listVaults()).length > 0;
    const hasChunks = readdirSync(this.#chunkDir).length > 0;
    // One side without the mark is fine if it is still empty, or if neither has one yet (up to version 0.1).
    const fits = inDatabase ? !inFolder && !hasVaults && !hasChunks : hasVaults ? !inFolder : !hasChunks;
    if (!fits) {
      throw new Error(
        'It does not belong to this data folder. Set ANTASYNC_DATA and ANTASYNC_DATABASE_URL as they were before. ' +
          'To start anew with another database, use an empty data folder. Nothing was changed.',
      );
    }
    const instance = inDatabase ?? inFolder ?? randomBytes(16).toString('hex');
    if (!inFolder) writeFileSync(file, instance + '\n', { mode: 0o600, flush: true });
    if (!inDatabase) await this.#db.run("INSERT INTO info (name, value) VALUES ('instance', ?)", instance);
  }

  close(): Promise<void> {
    return this.#db.close();
  }

  /** Removes leftovers of uploads that were cut off. Only safe before the server accepts requests. */
  clearTemp(): void {
    // Some web hosts start the new server while the old one still finishes its uploads.
    const old = Date.now() - 60 * 60 * 1000;
    for (const name of readdirSync(this.#tmpDir)) {
      const path = join(this.#tmpDir, name);
      if ((statSync(path, { throwIfNoEntry: false })?.mtimeMs ?? old) < old) rmSync(path, { force: true });
    }
  }

  // --- Vaults and devices -------------------------------------------------------------------

  /** Without `approved`, the devices of the vault have to wait until the operator lets them in. */
  createVault(
    vaultId: string,
    deviceId: string,
    encName: string,
    approved = true,
  ): Promise<Registration | undefined> {
    return this.#db.transaction(async (tx) => {
      const { users } = await this.#serverLimits(tx, this.#forUpdate);
      if (!(await this.#insertVault(tx, vaultId, approved))) return undefined;
      // The places of those who are invited stay free for them.
      if (users !== null && (await this.#places(tx)) > users) throw new UserLimitError();
      return this.#addDevice(tx, vaultId, deviceId, encName);
    });
  }

  /** False if the vault exists already. */
  async #insertVault(tx: Queries, vaultId: string, approved: boolean): Promise<boolean> {
    const created = await tx.run(
      this.#db.kind === 'mysql'
        ? 'INSERT IGNORE INTO vaults (id, created_at, approved) VALUES (?, ?, ?)'
        : 'INSERT INTO vaults (id, created_at, approved) VALUES (?, ?, ?) ON CONFLICT DO NOTHING',
      vaultId,
      Date.now(),
      Number(approved),
    );
    // The same key again after a deletion: its new chunks must not be taken for leftovers.
    if (created > 0) await tx.run('DELETE FROM deleted_vaults WHERE id = ?', vaultId);
    return created > 0;
  }

  /**
   * Creates a vault with the code of an invitation, which it uses up. The vault is approved, and belongs to the address
   * the code was sent to. Undefined if the vault exists, null if the code is unknown, used or expired.
   */
  createInvitedVault(
    code: string,
    vaultId: string,
    deviceId: string,
    encName: string,
  ): Promise<Registration | undefined | null> {
    return this.#db.transaction(async (tx) => {
      const [invitation] = await tx.all(
        `SELECT id, email, name, quota FROM invitations WHERE code_hash = ? AND expires_at > ?${this.#forUpdate}`,
        digest(code).toString('hex'),
        Date.now(),
      );
      if (!invitation) return null;
      const { users } = await this.#serverLimits(tx, this.#forUpdate);
      const created = await this.#insertVault(tx, vaultId, true);
      if (!created) return undefined;
      if (users !== null && (await this.#countVaults(tx)) > users) throw new UserLimitError();
      await tx.run('DELETE FROM invitations WHERE id = ?', String(invitation['id']));
      await tx.run(
        'UPDATE vaults SET name = ?, email = ?, email_confirmed = ? WHERE id = ?',
        String(invitation['name']),
        String(invitation['email']),
        Date.now(),
        vaultId,
      );
      await this.#setQuota(tx, vaultId, invitation['quota'] === null ? null : Number(invitation['quota']));
      return this.#addDevice(tx, vaultId, deviceId, encName);
    });
  }

  async addInvitation({ id, email, name, quota, createdAt, expiresAt }: Invitation, code: string): Promise<void> {
    // NULL is written out, because a parameter that is null has no type in PostgreSQL.
    await this.#db.run(
      `INSERT INTO invitations (id, code_hash, email, name, created_at, expires_at, quota)
       VALUES (?, ?, ?, ?, ?, ?, ${quota === null ? 'NULL' : '?'})`,
      ...[id, digest(code).toString('hex'), email, name, createdAt, expiresAt],
      ...(quota === null ? [] : [quota]),
    );
  }

  /** Another code takes the place of the old one. False if there is no such invitation any more. */
  async renewInvitation(id: string, code: string, expiresAt: number): Promise<boolean> {
    const codeHash = digest(code).toString('hex');
    return (await this.#db.run('UPDATE invitations SET code_hash = ?, expires_at = ? WHERE id = ?', codeHash, expiresAt, id)) > 0;
  }

  async removeInvitation(id: string): Promise<boolean> {
    return (await this.#db.run('DELETE FROM invitations WHERE id = ?', id)) > 0;
  }

  async listInvitations(): Promise<Invitation[]> {
    const columns = 'id, email, name, quota, created_at, expires_at';
    return (await this.#db.all(`SELECT ${columns} FROM invitations ORDER BY created_at, id`)).map((row) => ({
      id: String(row['id']),
      email: String(row['email']),
      name: String(row['name']),
      quota: row['quota'] === null ? null : Number(row['quota']),
      createdAt: Number(row['created_at']),
      expiresAt: Number(row['expires_at']),
    }));
  }

  /** Those of users, without shared folders. */
  async listVaults(): Promise<string[]> {
    return (await this.#db.all('SELECT id FROM vaults WHERE owner_id IS NULL ORDER BY created_at')).map((r) => String(r['id']));
  }

  /** All vaults, or only those with these ids. */
  async describeVaults(ids?: string[]): Promise<VaultInfo[]> {
    const rows = await this.#db.all(
      `SELECT v.id, v.approved, v.name, v.email, v.email_confirmed, v.address, v.quota, v.created_at,
         (SELECT COUNT(*) FROM devices d WHERE d.vault_id = v.id AND d.api_access IS NULL) AS devices,
         (SELECT MAX(d.last_seen) FROM devices d WHERE d.vault_id = v.id) AS last_seen
       FROM vaults v WHERE v.owner_id IS NULL ${ids ? `AND v.id IN (${placeholders(ids.length)})` : ''} ORDER BY v.created_at, v.id`,
      ...(ids ?? []),
    );
    const vaults: VaultInfo[] = [];
    for (const row of rows) {
      const vaultId = String(row['id']);
      vaults.push({
        vaultId,
        approved: Number(row['approved']) === 1,
        name: String(row['name'] ?? ''),
        email: String(row['email'] ?? ''),
        emailConfirmed: row['email_confirmed'] === null ? null : Number(row['email_confirmed']),
        note: String(row['address'] ?? ''),
        createdAt: Number(row['created_at']),
        devices: Number(row['devices']),
        lastSeen: row['last_seen'] === null ? null : Number(row['last_seen']),
        used: await this.#total(vaultId),
        quota: row['quota'] === null ? null : Number(row['quota']),
      });
    }
    return vaults;
  }

  /** Changes what is given and leaves the rest. Applies at once. False if there is no such vault. */
  updateVault(vaultId: string, { approved, name, email, note, quota }: VaultChanges): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const [vault] = await tx.all(`SELECT email FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      if (!vault) return false;
      if (approved !== undefined) await tx.run('UPDATE vaults SET approved = ? WHERE id = ?', Number(approved), vaultId);
      if (name !== undefined) await tx.run('UPDATE vaults SET name = ? WHERE id = ?', name, vaultId);
      if (email !== undefined && email !== String(vault['email'] ?? '')) {
        await tx.run('UPDATE vaults SET email = ?, email_confirmed = NULL WHERE id = ?', email, vaultId);
        await tx.run('DELETE FROM browsers WHERE vault_id = ?', vaultId);
        await this.#removeBrowserKeys(tx, vaultId);
      }
      if (note !== undefined) await tx.run('UPDATE vaults SET address = ? WHERE id = ?', note, vaultId);
      if (quota !== undefined) await this.#setQuota(tx, vaultId, quota);
      return true;
    });
  }

  /**
   * Erases a vault: devices, invites, files with all versions, and the chunks. The folders that it shares go with it.
   * Returns false if there is none.
   * Should the server stop halfway, the next cleanup removes the chunk files that are left.
   */
  async deleteVault(vaultId: string): Promise<boolean> {
    const deleted = await this.#db.transaction(async (tx) => {
      // Nothing new can refer to the vault while its row is held.
      const [vault] = await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      if (!vault) return [];
      const folders = await tx.all(`SELECT id FROM vaults WHERE owner_id = ?${this.#forUpdate}`, vaultId);
      const ids = [...folders.map((row) => String(row['id'])), vaultId];
      for (const id of ids) {
        for (const table of ['browsers', 'user_passkeys', 'logins', 'share_chunks', 'shares', 'version_chunks', 'versions', 'files', 'chunks', 'epochs', 'invites', 'devices', 'folder_members']) {
          await tx.run(`DELETE FROM ${table} WHERE vault_id = ?`, id);
        }
        for (const table of ['folder_members', 'folder_invites']) await tx.run(`DELETE FROM ${table} WHERE folder_id = ?`, id);
        await tx.run('DELETE FROM vaults WHERE id = ?', id);
        await tx.run('INSERT INTO deleted_vaults (id) VALUES (?)', id);
      }
      return ids;
    });
    for (const id of deleted) {
      this.#used.delete(id);
      await this.#removeChunkDir(id);
    }
    return deleted.length > 0;
  }

  #removeChunkDir(vaultId: string): Promise<void> {
    // An upload may add a file at the same moment. It removes that again itself, so another try helps.
    return rm(join(this.#chunkDir, vaultId), { recursive: true, force: true, maxRetries: 5 });
  }

  /** Added to a query inside a transaction to hold the row. SQLite runs one transaction at a time anyway. */
  get #forUpdate(): string {
    return this.#db.kind === 'sqlite' ? '' : ' FOR UPDATE';
  }

  async #addDevice(tx: Queries, vaultId: string, deviceId: string, encName: string, key?: NewKey & { createdBy: string }): Promise<Registration> {
    if ((await tx.all('SELECT 1 FROM devices WHERE id = ?', deviceId)).length > 0) throw new DeviceExistsError();
    // Tools that look for secrets in the wrong place recognize a key by its beginning.
    const token = key ? `antasync_${newToken()}` : newToken();
    const now = Date.now();
    await tx.run(
      `INSERT INTO devices (id, vault_id, token_hash, enc_name, created_at, last_seen, api_access, expires_at, created_by)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      deviceId,
      vaultId,
      digest(token),
      encName,
      now,
      now,
      key?.access ?? null,
      key?.expiresAt ?? null,
      key?.createdBy ?? null,
    );
    return { deviceId, token };
  }

  /** `creatorId` is the device or browser of the user that asks for the key. */
  createKey(vaultId: string, creatorId: string, key: NewKey): Promise<Registration | 'no-device' | 'too-many'> {
    return this.#db.transaction(async (tx) => {
      // Holding the rows makes the removal of the vault or the device wait, and keeps the number of keys right.
      await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      const exists = async (table: string): Promise<boolean> =>
        (await tx.all(`SELECT id FROM ${table} WHERE vault_id = ? AND id = ?${this.#forUpdate}`, vaultId, creatorId)).length > 0;
      const isDevice = await exists('devices');
      if (!isDevice && !(await exists('browsers'))) return 'no-device';
      const [row] = await tx.all(
        'SELECT COUNT(*) AS n FROM devices WHERE vault_id = ? AND api_access IS NOT NULL AND (expires_at IS NULL OR expires_at > ?)',
        vaultId,
        Date.now(),
      );
      if (Number(row!['n']) >= MAX_KEYS) return 'too-many';
      return this.#addDevice(tx, vaultId, key.deviceId, key.encName, { ...key, createdBy: isDevice ? creatorId : browserKey(creatorId) });
    });
  }

  async authenticate(token: string): Promise<Device | undefined> {
    const [row] = await this.#db.all(
      `SELECT d.id, d.vault_id, d.created_at, d.last_seen, d.api_access, d.expires_at, v.approved FROM devices d JOIN vaults v ON v.id = d.vault_id
       WHERE d.token_hash = ?`,
      digest(token),
    );
    const now = Date.now();
    if (!row || (row['expires_at'] !== null && Number(row['expires_at']) <= now)) return undefined;
    const deviceId = String(row['id']);
    // The first time counts at once, because the page for users tells whether a key was ever used.
    if (now - Number(row['last_seen']) > 60_000 || Number(row['last_seen']) === Number(row['created_at'])) {
      await this.#db.run('UPDATE devices SET last_seen = ? WHERE id = ?', now, deviceId);
    }
    return { deviceId, vaultId: String(row['vault_id']), approved: Number(row['approved']) === 1, ...keyFrom(row) };
  }

  /** Browsers in which the user is signed in and the keys of programs count as devices as well. */
  async listDevices(vaultId: string): Promise<DeviceInfo[]> {
    const now = Date.now();
    const devices = await this.#db.all(
      `SELECT id, enc_name, created_at, last_seen, api_access, expires_at FROM devices
       WHERE vault_id = ? AND (expires_at IS NULL OR expires_at > ?) ORDER BY created_at`,
      vaultId,
      now,
    );
    const browsers = await this.#db.all(
      'SELECT id, enc_name, created_at, last_seen FROM browsers WHERE vault_id = ? AND expires_at > ? ORDER BY created_at',
      vaultId,
      now,
    );
    const convert = (rows: Row[], browser: boolean): DeviceInfo[] =>
      rows.map((r) => ({
        deviceId: String(r['id']),
        encName: String(r['enc_name']),
        createdAt: Number(r['created_at']),
        lastSeen: Number(r['last_seen']),
        browser,
        ...(browser ? { access: null, expiresAt: null } : keyFrom(r)),
      }));
    return [...convert(devices, false), ...convert(browsers, true)];
  }

  /** Keys that were created on the page for users. */
  async #removeBrowserKeys(tx: Queries, vaultId: string): Promise<void> {
    await tx.run("DELETE FROM devices WHERE vault_id = ? AND created_by LIKE 'browser:%'", vaultId);
  }

  /**
   * Removes a device, a browser or a key. Open invites and the keys that the device or browser created go with it, because it
   * could go on with one of them. Only when the user signs out in a browser, which is `isSigningOut`, their programs keep the keys.
   */
  removeDevice(vaultId: string, deviceId: string, isSigningOut = false): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const removeKeys = (createdBy: string): Promise<number> =>
        tx.run('DELETE FROM devices WHERE vault_id = ? AND created_by = ?', vaultId, createdBy);
      if ((await tx.run('DELETE FROM browsers WHERE vault_id = ? AND id = ?', vaultId, deviceId)) > 0) {
        // A browser cannot invite.
        if (!isSigningOut) await removeKeys(browserKey(deviceId));
        return true;
      }
      // A key cannot invite either.
      if ((await tx.run('DELETE FROM devices WHERE vault_id = ? AND id = ? AND api_access IS NOT NULL', vaultId, deviceId)) > 0) return true;
      if ((await tx.run('DELETE FROM devices WHERE vault_id = ? AND id = ?', vaultId, deviceId)) === 0) return false;
      await removeKeys(deviceId);
      await tx.run('DELETE FROM invites WHERE vault_id = ?', vaultId);
      return true;
    });
  }

  /** Without `deviceId`, the operator of the server invites. Returns undefined if the device was just removed. */
  createInvite(
    vaultId: string,
    ttlMs: number,
    deviceId?: string,
  ): Promise<{ invite: string; expiresAt: number } | undefined> {
    return this.#db.transaction(async (tx) => {
      // Holding the row of the device makes its removal wait, and then take this invite along.
      if (deviceId && (await tx.all(`SELECT id FROM devices WHERE id = ?${this.#forUpdate}`, deviceId)).length === 0) {
        return undefined;
      }
      const invite = newToken();
      const expiresAt = Date.now() + ttlMs;
      await tx.run(
        'INSERT INTO invites (token_hash, vault_id, expires_at) VALUES (?, ?, ?)',
        digest(invite),
        vaultId,
        expiresAt,
      );
      return { invite, expiresAt };
    });
  }

  /** Uses up the invite and registers a device. Returns undefined for an unknown, used or expired invite. */
  redeemInvite(
    invite: string,
    vaultId: string,
    deviceId: string,
    encName: string,
  ): Promise<Registration | undefined> {
    return this.#db.transaction(async (tx) => {
      const used = await tx.run(
        'DELETE FROM invites WHERE token_hash = ? AND vault_id = ? AND expires_at > ?',
        digest(invite),
        vaultId,
        Date.now(),
      );
      return used === 0 ? undefined : this.#addDevice(tx, vaultId, deviceId, encName);
    });
  }

  // --- The operator -------------------------------------------------------------------------

  /** A value of at most 64 ASCII characters. */
  async setting(name: string): Promise<string | undefined> {
    const [row] = await this.#db.all('SELECT value FROM info WHERE name = ?', name);
    return row && String(row['value']);
  }

  /** Changes several values as a whole. Those that are undefined are removed. */
  changeSettings(values: Record<string, string | undefined>): Promise<void> {
    return this.#db.transaction(async (tx) => {
      for (const [name, value] of Object.entries(values)) {
        await tx.run('DELETE FROM info WHERE name = ?', name);
        if (value !== undefined) await tx.run('INSERT INTO info (name, value) VALUES (?, ?)', name, value);
      }
    });
  }

  /** Something longer that the operator entered on the admin page. */
  async longSetting(name: string): Promise<string | undefined> {
    const [row] = await this.#db.all('SELECT value FROM settings WHERE name = ?', name);
    return row && String(row['value']);
  }

  /** Undefined removes it. */
  changeLongSetting(name: string, value: string | undefined): Promise<void> {
    return this.#db.transaction(async (tx) => {
      if (value === undefined) {
        await tx.run('DELETE FROM settings WHERE name = ?', name);
        return;
      }
      // Changed in place: whoever waits for the row in PostgreSQL would not find one that was inserted anew.
      const known = await tx.all(`SELECT name FROM settings WHERE name = ?${this.#forUpdate}`, name);
      const sql = known.length > 0 ? 'UPDATE settings SET value = ? WHERE name = ?' : 'INSERT INTO settings (value, name) VALUES (?, ?)';
      await tx.run(sql, value, name);
    });
  }

  /** Replaces a value by one that comes later in the alphabet. False if it is not later, so it works only once. */
  async advanceSetting(name: string, value: string): Promise<boolean> {
    return (await this.#db.run('UPDATE info SET value = ? WHERE name = ? AND value < ?', value, name, value)) > 0;
  }

  async listPasskeys(): Promise<StoredPasskey[]> {
    const rows = await this.#db.all('SELECT * FROM passkeys ORDER BY created_at, id');
    return rows.map((row) => ({ ...readPasskey(row), mac: String(row['mac']) }));
  }

  /** Returns false if the passkey is there already. */
  addPasskey({ credentialId, publicKey, origin }: Passkey, name: string, mac: string): Promise<boolean> {
    const id = digest(credentialId).toString('hex');
    return this.#db.transaction(async (tx) => {
      if ((await tx.all('SELECT 1 FROM passkeys WHERE id = ?', id)).length > 0) return false;
      await tx.run(
        'INSERT INTO passkeys (id, credential_id, public_key, origin, mac, name, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
        id,
        credentialId,
        publicKey.toString('base64url'),
        origin,
        mac,
        name,
        Date.now(),
      );
      return true;
    });
  }

  /** False if it was removed in the meantime. */
  async markPasskeyUsed(id: string): Promise<boolean> {
    return (await this.#db.run('UPDATE passkeys SET last_used = ? WHERE id = ?', Date.now(), id)) > 0;
  }

  async removePasskey(id: string): Promise<boolean> {
    return (await this.#db.run('DELETE FROM passkeys WHERE id = ?', id)) > 0;
  }

  // --- Users who sign in by email -------------------------------------------------------------

  /** The vaults that the operator noted down this address for. `email` has to be normalized. */
  async vaultsOf(email: string): Promise<VaultInfo[]> {
    // Not compared in SQL: for some databases, `ö` and `o` are the same letter.
    const rows = await this.#db.all("SELECT id, email FROM vaults WHERE email IS NOT NULL AND email <> ''");
    const ids = rows.filter((row) => normalizeEmail(String(row['email'])) === email).map((row) => String(row['id']));
    return ids.length === 0 ? [] : this.describeVaults(ids);
  }

  /** Remembers a code for the browser that made the `request`. False if the address got `maxPerHour` codes already. */
  saveEmailCode(request: string, email: string, code: string, maxPerHour: number): Promise<boolean> {
    const emailHash = digest(email).toString('hex');
    const now = Date.now();
    return this.#db.transaction(async (tx) => {
      const sent = await tx.all('SELECT id FROM email_codes WHERE email_hash = ? AND sent_at > ?', emailHash, now - HOUR);
      if (sent.length >= maxPerHour) return false;
      await tx.run(
        'INSERT INTO email_codes (id, email_hash, code_hash, tries, sent_at) VALUES (?, ?, ?, 0, ?)',
        digest(request).toString('hex'),
        emailHash,
        digest(`${request}\n${code}`).toString('hex'),
        now,
      );
      return true;
    });
  }

  /** For a code that could not be sent. */
  async forgetEmailCode(request: string): Promise<void> {
    await this.#db.run('DELETE FROM email_codes WHERE id = ?', digest(request).toString('hex'));
  }

  /** Uses up the code and confirms the address. False if the code is wrong, too old, or was tried too often. */
  async redeemEmailCode(
    request: string,
    email: string,
    code: string,
    limits: { maxTries: number; validMs: number },
  ): Promise<boolean> {
    const id = digest(request).toString('hex');
    const emailHash = digest(email).toString('hex');
    const now = Date.now();
    // Counted before looking, so that trying many at once does not help.
    const counted = await this.#db.run(
      'UPDATE email_codes SET tries = tries + 1 WHERE id = ? AND email_hash = ? AND tries < ? AND sent_at > ?',
      id,
      emailHash,
      limits.maxTries,
      now - limits.validMs,
    );
    if (counted === 0) return false;
    // The row stays, because it also counts how many codes were sent.
    const used = await this.#db.run(
      "UPDATE email_codes SET code_hash = '' WHERE id = ? AND code_hash = ?",
      id,
      digest(`${request}\n${code}`).toString('hex'),
    );
    if (used === 0) return false;
    for (const { vaultId, emailConfirmed } of await this.vaultsOf(email)) {
      if (emailConfirmed === null) await this.#db.run('UPDATE vaults SET email_confirmed = ? WHERE id = ?', now, vaultId);
    }
    return true;
  }

  // --- How users sign in ----------------------------------------------------------------------

  /** Undefined if nobody has signed in to this vault yet. */
  async findLogin(vaultId: string): Promise<Login | undefined> {
    const [row] = await this.#db.all('SELECT * FROM logins WHERE vault_id = ?', vaultId);
    if (!row) return undefined;
    const passkeys = await this.#db.all('SELECT * FROM user_passkeys WHERE vault_id = ? ORDER BY created_at, id', vaultId);
    return {
      keyHash: row['key_hash'] === null ? undefined : String(row['key_hash']),
      round: Number(row['round']),
      otpSecret: row['otp_secret'] === null ? undefined : String(row['otp_secret']),
      passkeys: passkeys.map(readPasskey),
    };
  }

  /**
   * Called once somebody has shown both the login key and the second factor. The first time, the key is noted down, and
   * from then on no other one is accepted. Returns the token for the cookie, or undefined if the key is another one, or if
   * the address or the `round` has changed since the first step. `before` is the cookie that the new one replaces.
   */
  signIn(vaultId: string, { keyHash, email, round, isRemembered, ttlMs, before }: SignIn): Promise<string | undefined> {
    return this.#db.transaction(async (tx) => {
      const [vault] = await tx.all(`SELECT email FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      if (!vault || normalizeEmail(String(vault['email'] ?? '')) !== email) return undefined;
      const [login] = await tx.all('SELECT key_hash, round FROM logins WHERE vault_id = ?', vaultId);
      if (Number(login?.['round'] ?? 0) !== round) return undefined;
      if (!login) await tx.run('INSERT INTO logins (vault_id, key_hash) VALUES (?, ?)', vaultId, keyHash);
      else if (login['key_hash'] === null) await tx.run('UPDATE logins SET key_hash = ? WHERE vault_id = ?', keyHash, vaultId);
      else if (String(login['key_hash']) !== keyHash) return undefined;

      const browserId = randomBytes(16).toString('hex');
      if (before) {
        const [old] = await tx.all('SELECT id FROM browsers WHERE token_hash = ?', digest(before));
        await tx.run('DELETE FROM browsers WHERE token_hash = ?', digest(before));
        // Still the same browser, so its keys go when it is signed out from elsewhere.
        if (old) await tx.run('UPDATE devices SET created_by = ? WHERE vault_id = ? AND created_by = ?', browserKey(browserId), vaultId, browserKey(String(old['id'])));
      }
      const token = newToken();
      const now = Date.now();
      await tx.run(
        `INSERT INTO browsers (id, vault_id, token_hash, unlock_key, enc_name, created_at, last_seen, expires_at)
         VALUES (?, ?, ?, ?, '', ?, ?, ?)`,
        browserId,
        vaultId,
        digest(token),
        isRemembered ? newToken() : null,
        now,
        now,
        now + ttlMs,
      );
      return token;
    });
  }

  /**
   * Forgets how a user signs in, with all browsers. The next sign-in counts as the first one again, but one that has begun
   * before does not go through any more, and neither do codes that were already sent. False if there is no such vault.
   */
  resetLogin(vaultId: string): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const [vault] = await tx.all(`SELECT email FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      if (!vault) return false;
      for (const table of ['browsers', 'user_passkeys']) await tx.run(`DELETE FROM ${table} WHERE vault_id = ?`, vaultId);
      await this.#removeBrowserKeys(tx, vaultId);
      const changed = await tx.run(
        'UPDATE logins SET key_hash = NULL, otp_secret = NULL, otp_used = 0, round = round + 1 WHERE vault_id = ?',
        vaultId,
      );
      if (changed === 0) await tx.run('INSERT INTO logins (vault_id, round) VALUES (?, 1)', vaultId);
      // The rows stay, because they also count how many codes were sent.
      const emailHash = digest(normalizeEmail(String(vault['email'] ?? ''))).toString('hex');
      await tx.run("UPDATE email_codes SET code_hash = '' WHERE email_hash = ?", emailHash);
      return true;
    });
  }

  /** One that is remembered stays signed in for another `ttlMs`. */
  async findBrowser(token: string, ttlMs: number): Promise<Browser | undefined> {
    const now = Date.now();
    const [row] = await this.#db.all('SELECT * FROM browsers WHERE token_hash = ? AND expires_at > ?', digest(token), now);
    if (!row) return undefined;
    const id = String(row['id']);
    const unlockKey = row['unlock_key'] === null ? null : String(row['unlock_key']);
    if (now - Number(row['last_seen']) > 60_000) {
      const expiresAt = unlockKey === null ? Number(row['expires_at']) : now + ttlMs;
      await this.#db.run('UPDATE browsers SET last_seen = ?, expires_at = ? WHERE id = ?', now, expiresAt, id);
    }
    return { id, vaultId: String(row['vault_id']), unlockKey, encName: String(row['enc_name']) };
  }

  async nameBrowser(id: string, encName: string): Promise<void> {
    await this.#db.run('UPDATE browsers SET enc_name = ? WHERE id = ?', encName, id);
  }

  /** `step` is the time step of the code that was used for the setup. */
  async setOtp(vaultId: string, secret: string | null, step = 0): Promise<void> {
    await this.#db.run('UPDATE logins SET otp_secret = ?, otp_used = ? WHERE vault_id = ?', secret, step, vaultId);
  }

  /** False if a code of this time step, or of a later one, was used before. */
  async useOtp(vaultId: string, secret: string, step: number): Promise<boolean> {
    const sql = 'UPDATE logins SET otp_used = ? WHERE vault_id = ? AND otp_secret = ? AND otp_used < ?';
    return (await this.#db.run(sql, step, vaultId, secret, step)) > 0;
  }

  /** Returns false if the passkey is there already. */
  addUserPasskey(vaultId: string, { credentialId, publicKey, origin }: Passkey, name: string): Promise<boolean> {
    const id = digest(`${vaultId}\n${credentialId}`).toString('hex');
    return this.#db.transaction(async (tx) => {
      await tx.all(`SELECT vault_id FROM logins WHERE vault_id = ?${this.#forUpdate}`, vaultId);
      if ((await tx.all('SELECT 1 FROM user_passkeys WHERE id = ?', id)).length > 0) return false;
      await tx.run(
        'INSERT INTO user_passkeys (id, vault_id, credential_id, public_key, origin, name, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
        id,
        vaultId,
        credentialId,
        publicKey.toString('base64url'),
        origin,
        name,
        Date.now(),
      );
      return true;
    });
  }

  /** False if it was removed in the meantime. */
  async markUserPasskeyUsed(vaultId: string, id: string): Promise<boolean> {
    return (await this.#db.run('UPDATE user_passkeys SET last_used = ? WHERE vault_id = ? AND id = ?', Date.now(), vaultId, id)) > 0;
  }

  async removeUserPasskey(vaultId: string, id: string): Promise<boolean> {
    return (await this.#db.run('DELETE FROM user_passkeys WHERE vault_id = ? AND id = ?', vaultId, id)) > 0;
  }

  // --- Shared folders -------------------------------------------------------------------------

  /** Sharing takes a vault of its own for the folder, because its key must not open anything else. */
  createFolder(ownerId: string, folderId: string, me: Membership): Promise<'ok' | 'exists' | 'too-many'> {
    return this.#db.transaction(async (tx) => {
      await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, ownerId);
      if ((await this.#countFolders(tx, ownerId)) >= MAX_FOLDERS) return 'too-many';
      if ((await this.#isMemberId(tx, me.memberId)) || !(await this.#insertVault(tx, folderId, true))) return 'exists';
      await tx.run('UPDATE vaults SET owner_id = ? WHERE id = ?', ownerId, folderId);
      await this.#addMember(tx, folderId, ownerId, me, { active: true, publicKey: '', email: '' });
      return 'ok';
    });
  }

  async #countFolders(tx: Queries, vaultId: string): Promise<number> {
    const [row] = await tx.all('SELECT COUNT(*) AS n FROM folder_members WHERE vault_id = ?', vaultId);
    return Number(row!['n']);
  }

  async #isMemberId(tx: Queries, memberId: string): Promise<boolean> {
    return (await tx.all('SELECT 1 FROM folder_members WHERE member_id = ?', memberId)).length > 0;
  }

  async #addMember(
    tx: Queries,
    folderId: string,
    vaultId: string,
    { memberId, sealed, encName }: Membership,
    { active, publicKey, email }: { active: boolean; publicKey: string; email: string },
  ): Promise<void> {
    await tx.run(
      `INSERT INTO folder_members
         (folder_id, vault_id, member_id, active, sealed, enc_name, public_key, grant_box, email, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, '', ?, ?)`,
      ...[folderId, vaultId, memberId, Number(active), sealed, encName, publicKey, email, Date.now()],
    );
  }

  /** All folders that the vault takes part in, its own included. */
  async listFolders(vaultId: string): Promise<FolderInfo[]> {
    const rows = await this.#db.all(
      `SELECT m.folder_id, m.member_id, m.active, m.sealed, m.grant_box, m.public_key, f.owner_id,
         (SELECT COUNT(*) FROM folder_members w WHERE w.folder_id = m.folder_id AND w.active = 0) AS waiting
       FROM folder_members m JOIN vaults f ON f.id = m.folder_id WHERE m.vault_id = ? ORDER BY m.created_at, m.folder_id`,
      vaultId,
    );
    return rows.map((row) => {
      const owner = String(row['owner_id']) === vaultId;
      return {
        folderId: String(row['folder_id']),
        memberId: String(row['member_id']),
        owner,
        active: Number(row['active']) === 1,
        sealed: String(row['sealed']),
        grant: String(row['grant_box']),
        publicKey: String(row['public_key']),
        waiting: owner ? Number(row['waiting']) : 0,
      };
    });
  }

  /** Changes with everything that `listFolders` returns, so that clients notice when they have to look again. */
  async foldersTag(vaultId: string): Promise<string> {
    return digest(JSON.stringify(await this.listFolders(vaultId))).toString('hex');
  }

  /** Changes with every commit in the vault or in a shared folder that it can read, and with everything about these folders. */
  async filesTag(vaultId: string): Promise<string> {
    const heads = await this.#db.all(
      `SELECT v.id, v.seq FROM vaults v WHERE v.id = ? OR v.id IN (
         SELECT m.folder_id FROM folder_members m JOIN vaults f ON f.id = m.folder_id JOIN vaults o ON o.id = f.owner_id
         WHERE m.vault_id = ? AND m.active = 1 AND o.approved = 1) ORDER BY v.id`,
      vaultId,
      vaultId,
    );
    return digest(JSON.stringify([await this.foldersTag(vaultId), heads.map((row) => [row['id'], Number(row['seq'])])])).toString('hex');
  }

  /** The role of a vault in a folder. Undefined if it may not see what is in there. */
  async folderRole(vaultId: string, folderId: string): Promise<'owner' | 'member' | undefined> {
    const [row] = await this.#db.all(
      `SELECT f.owner_id FROM folder_members m JOIN vaults f ON f.id = m.folder_id JOIN vaults o ON o.id = f.owner_id
       WHERE m.folder_id = ? AND m.vault_id = ? AND m.active = 1 AND o.approved = 1`,
      folderId,
      vaultId,
    );
    if (!row) return undefined;
    return String(row['owner_id']) === vaultId ? 'owner' : 'member';
  }

  /** The vaults whose devices follow a folder. */
  async folderVaults(folderId: string): Promise<string[]> {
    const rows = await this.#db.all('SELECT vault_id FROM folder_members WHERE folder_id = ?', folderId);
    return rows.map((row) => String(row['vault_id']));
  }

  async folderMembers(folderId: string): Promise<FolderMember[]> {
    const rows = await this.#db.all(
      `SELECT m.*, f.owner_id FROM folder_members m JOIN vaults f ON f.id = m.folder_id
       WHERE m.folder_id = ? ORDER BY m.created_at, m.member_id`,
      folderId,
    );
    return rows.map((row) => ({
      memberId: String(row['member_id']),
      owner: row['owner_id'] === row['vault_id'],
      active: Number(row['active']) === 1,
      encName: String(row['enc_name']),
      publicKey: String(row['public_key']),
      email: String(row['email']),
      createdAt: Number(row['created_at']),
    }));
  }

  /** What a vault keeps about a folder. False if another device was faster, so that `before` is not there any more. */
  async updateMembership(vaultId: string, folderId: string, before: string, sealed: string, encName: string): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const mine = 'folder_id = ? AND vault_id = ? AND active = 1';
      const [row] = await tx.all(`SELECT sealed FROM folder_members WHERE ${mine}${this.#forUpdate}`, folderId, vaultId);
      if (!row || String(row['sealed']) !== before) return false;
      const sql = `UPDATE folder_members SET sealed = ?, enc_name = ?, grant_box = '', public_key = '' WHERE ${mine}`;
      await tx.run(sql, sealed, encName, folderId, vaultId);
      return true;
    });
  }

  /** Lets someone in who waits, with the key encrypted for exactly this public key. */
  async admitMember(folderId: string, memberId: string, publicKey: string, grant: string): Promise<boolean> {
    return this.#db.transaction(async (tx) => {
      const waiting = 'folder_id = ? AND member_id = ? AND active = 0';
      const [row] = await tx.all(`SELECT public_key FROM folder_members WHERE ${waiting}${this.#forUpdate}`, folderId, memberId);
      if (!row || String(row['public_key']) !== publicKey) return false;
      await tx.run(`UPDATE folder_members SET active = 1, grant_box = ? WHERE ${waiting}`, grant, folderId, memberId);
      return true;
    });
  }

  /** Everyone but the owner can go. Returns the vault that did, or undefined if there is no such member. */
  removeMember(folderId: string, member: { memberId: string } | { vaultId: string }): Promise<string | undefined> {
    return this.#db.transaction(async (tx) => {
      const [folder] = await tx.all(`SELECT owner_id FROM vaults WHERE id = ?${this.#forUpdate}`, folderId);
      const byId = 'memberId' in member;
      const [row] = await tx.all(
        `SELECT vault_id FROM folder_members WHERE folder_id = ? AND ${byId ? 'member_id' : 'vault_id'} = ?`,
        folderId,
        byId ? member.memberId : member.vaultId,
      );
      const vaultId = row && String(row['vault_id']);
      if (!folder || !vaultId || vaultId === folder['owner_id']) return undefined;
      await tx.run('DELETE FROM folder_members WHERE folder_id = ? AND vault_id = ?', folderId, vaultId);
      // Someone who is thrown out could come back with a link. Emails are for others.
      if (byId) await tx.run("DELETE FROM folder_invites WHERE folder_id = ? AND box <> ''", folderId);
      return vaultId;
    });
  }

  /** `box` has the key of the folder, encrypted with the secret in a link. Without it, `email` got the token. */
  addFolderInvite(folderId: string, token: string, box: string, email: string, ttlMs: number): Promise<FolderInvite | undefined> {
    return this.#db.transaction(async (tx) => {
      await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, folderId);
      const now = Date.now();
      await tx.run('DELETE FROM folder_invites WHERE folder_id = ? AND expires_at <= ?', folderId, now);
      const [count] = await tx.all('SELECT COUNT(*) AS n FROM folder_invites WHERE folder_id = ?', folderId);
      if (Number(count!['n']) >= MAX_FOLDER_INVITES) return undefined;
      const invite = { id: randomBytes(16).toString('hex'), email, createdAt: now, expiresAt: now + ttlMs };
      await tx.run(
        'INSERT INTO folder_invites (id, folder_id, token_hash, box, email, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
        ...[invite.id, folderId, digest(token).toString('hex'), box, email, now, invite.expiresAt],
      );
      return invite;
    });
  }

  async folderInvites(folderId: string): Promise<FolderInvite[]> {
    const rows = await this.#db.all(
      'SELECT id, email, created_at, expires_at FROM folder_invites WHERE folder_id = ? AND expires_at > ? ORDER BY created_at, id',
      folderId,
      Date.now(),
    );
    return rows.map((row) => ({
      id: String(row['id']),
      email: String(row['email']),
      createdAt: Number(row['created_at']),
      expiresAt: Number(row['expires_at']),
    }));
  }

  async removeFolderInvite(folderId: string, id: string): Promise<boolean> {
    return (await this.#db.run('DELETE FROM folder_invites WHERE folder_id = ? AND id = ?', folderId, id)) > 0;
  }

  /** What an invitation is for. Undefined if it is unknown or has expired, or the operator has locked its owner. */
  async openFolderInvite(token: string): Promise<{ folderId: string; box: string } | undefined> {
    const [row] = await this.#db.all(
      `SELECT i.folder_id, i.box FROM folder_invites i JOIN vaults f ON f.id = i.folder_id JOIN vaults o ON o.id = f.owner_id
       WHERE i.token_hash = ? AND i.expires_at > ? AND o.approved = 1`,
      digest(token).toString('hex'),
      Date.now(),
    );
    return row && { folderId: String(row['folder_id']), box: String(row['box']) };
  }

  /** A link lets everyone in who has it. An email works once, and its reader has to wait for the owner. */
  joinFolder(token: string, vaultId: string, me: Membership, publicKey: string): Promise<JoinResult> {
    return this.#db.transaction(async (tx): Promise<JoinResult> => {
      const tokenHash = digest(token).toString('hex');
      const [found] = await tx.all('SELECT folder_id FROM folder_invites WHERE token_hash = ?', tokenHash);
      if (!found) return { status: 'invalid' };
      const folderId = String(found['folder_id']);
      const [folder] = await tx.all(`SELECT owner_id FROM vaults WHERE id = ?${this.#forUpdate}`, folderId);
      // Again, now that nobody can withdraw it any more.
      const [invite] = await tx.all('SELECT * FROM folder_invites WHERE token_hash = ? AND expires_at > ?', tokenHash, Date.now());
      if (!folder || !invite) return { status: 'invalid' };
      const byEmail = invite['box'] === '';
      if (byEmail !== (publicKey !== '') || (await this.#isMemberId(tx, me.memberId))) return { status: 'invalid' };
      const members = await tx.all('SELECT vault_id FROM folder_members WHERE folder_id = ?', folderId);
      if (members.some((row) => row['vault_id'] === vaultId)) return { status: 'member' };
      if (members.length >= MAX_MEMBERS || (await this.#countFolders(tx, vaultId)) >= MAX_FOLDERS) return { status: 'too-many' };
      await this.#addMember(tx, folderId, vaultId, me, { active: !byEmail, publicKey, email: String(invite['email']) });
      if (byEmail) await tx.run('DELETE FROM folder_invites WHERE id = ?', String(invite['id']));
      return { status: 'ok', folderId, ownerId: String(folder['owner_id']) };
    });
  }

  // --- Limits of the server -----------------------------------------------------------------

  serverLimits(): Promise<ServerLimits> {
    return this.#serverLimits(this.#db);
  }

  /** With `lock`, new vaults take turns, so that two at once do not share the last place. */
  async #serverLimits(db: Queries, lock = ''): Promise<ServerLimits> {
    const [row] = await db.all(`SELECT value FROM settings WHERE name = ?${lock}`, SERVER_LIMITS);
    return row ? (JSON.parse(String(row['value'])) as ServerLimits) : { users: null, storage: null };
  }

  /** Applies at once to what is new. Users and files that are already there stay. */
  setServerLimits(limits: ServerLimits): Promise<void> {
    return this.changeLongSetting(SERVER_LIMITS, JSON.stringify(limits));
  }

  async #countVaults(db: Queries): Promise<number> {
    const [row] = await db.all('SELECT COUNT(*) AS n FROM vaults WHERE owner_id IS NULL');
    return Number(row!['n']);
  }

  /** The vaults, and the invitations that can still become one. */
  async #places(db: Queries): Promise<number> {
    const [row] = await db.all('SELECT COUNT(*) AS n FROM invitations WHERE expires_at > ?', Date.now());
    return (await this.#countVaults(db)) + Number(row!['n']);
  }

  /** Whether one more person can be invited. */
  async hasPlace(): Promise<boolean> {
    const { users } = await this.serverLimits();
    return users === null || (await this.#places(this.#db)) < users;
  }

  /**
   * The storage limit of the server, or undefined if there is none. `room` tells how many bytes still fit. It does not
   * wait, so that nothing can be added between asking it and using the room. What other vaults delete at this moment may
   * still count.
   */
  async #serverRoom(): Promise<{ limit: number; room(vaultId: string, used: Size): number } | undefined> {
    const { storage } = await this.serverLimits();
    if (storage === null) return undefined;
    const vaults = (await this.#db.all('SELECT id FROM vaults')).map((row) => String(row['id']));
    const sizes = new Map(await Promise.all(vaults.map(async (id) => [id, await this.#usedBy(id)] as const)));
    const room = (vaultId: string, used: Size): number => {
      sizes.set(vaultId, used);
      let left = storage;
      for (const [id, size] of sizes) left -= this.#withWriting(id, size);
      return left;
    };
    return { limit: storage, room };
  }

  // --- Storage limit of a vault -------------------------------------------------------------

  /** Limits a vault to `bytes`, 0 for no limit, null for the default. Applies at once. False if there is no such vault. */
  setQuota(vaultId: string, bytes: number | null): Promise<boolean> {
    return this.#setQuota(this.#db, vaultId, bytes);
  }

  async #setQuota(db: Queries, vaultId: string, bytes: number | null): Promise<boolean> {
    // Written out, because a parameter that is null has no type in PostgreSQL.
    const changed =
      bytes === null
        ? await db.run('UPDATE vaults SET quota = NULL WHERE id = ?', vaultId)
        : await db.run('UPDATE vaults SET quota = ? WHERE id = ?', bytes, vaultId);
    return changed > 0;
  }

  /**
   * What counts towards the same limit: the vault of a user and the folders it shares. `vaultId` can be any of them. `total`
   * does not wait, so that nothing can be added between asking it and using the room.
   */
  async #account(vaultId: string): Promise<{ ids: string[]; limit: number | null; total(kind?: keyof Size): number }> {
    const [vault] = await this.#db.all('SELECT owner_id FROM vaults WHERE id = ?', vaultId);
    const owner = String(vault?.['owner_id'] ?? vaultId);
    const rows = await this.#db.all('SELECT id, quota FROM vaults WHERE id = ? OR owner_id = ?', owner, owner);
    const quota = rows.find((row) => row['id'] === owner)?.['quota'];
    const ids = [...new Set([vaultId, ...rows.map((row) => String(row['id']))])];
    const sizes = await Promise.all(ids.map((id) => this.#usedBy(id)));
    const total = (kind?: keyof Size): number =>
      ids.reduce((sum, id, i) => sum + (kind ? sizes[i]![kind] + (this.#writing.get(id)?.[kind] ?? 0) : this.#withWriting(id, sizes[i]!)), 0);
    return { ids, limit: Number(quota ?? this.defaultQuota) || null, total };
  }

  /** Everything stored for a vault, also older versions and chunks of unfinished uploads. */
  async #usedBy(vaultId: string): Promise<Size> {
    for (;;) {
      const counting = this.#count(vaultId);
      const size = await counting;
      // Otherwise something was deleted meanwhile, and what is written is not added to this one any more.
      if (this.#used.get(vaultId) === counting) return size;
    }
  }

  #count(vaultId: string): Promise<Size> {
    const known = this.#used.get(vaultId);
    if (known) return known;
    const counted = (async () => {
      const [chunks] = await this.#db.all('SELECT SUM(size) AS bytes FROM chunks WHERE vault_id = ?', vaultId);
      const stored = Number(chunks?.['bytes'] ?? 0) + (await this.#shareBytes(vaultId));
      return { chunks: stored, versions: await this.#versionBytes(vaultId, '') };
    })();
    this.#used.set(vaultId, counted);
    counted.catch(() => this.#used.delete(vaultId));
    return counted;
  }

  async #shareBytes(vaultId: string): Promise<number> {
    const [shares] = await this.#db.all(
      'SELECT COUNT(*) AS n, SUM(LENGTH(info) + LENGTH(content)) AS bytes FROM shares WHERE vault_id = ?',
      vaultId,
    );
    const [references] = await this.#db.all('SELECT COUNT(*) AS n FROM share_chunks WHERE vault_id = ?', vaultId);
    return (
      Number(shares?.['bytes'] ?? 0) +
      Number(shares?.['n'] ?? 0) * VERSION_BYTES +
      Number(references?.['n'] ?? 0) * REFERENCE_BYTES
    );
  }

  /** `condition` is SQL about the version `v`. */
  async #versionBytes(vaultId: string, condition: string): Promise<number> {
    const [versions] = await this.#db.all(
      `SELECT COUNT(*) AS n, SUM(LENGTH(v.meta)) AS bytes FROM versions v WHERE v.vault_id = ? ${condition}`,
      vaultId,
    );
    const [references] = await this.#db.all(
      `SELECT COUNT(*) AS n FROM version_chunks c
       JOIN versions v ON v.vault_id = c.vault_id AND v.file_id = c.file_id AND v.rev = c.rev
       WHERE v.vault_id = ? ${condition}`,
      vaultId,
    );
    return (
      Number(versions?.['bytes'] ?? 0) +
      Number(versions?.['n'] ?? 0) * VERSION_BYTES +
      Number(references?.['n'] ?? 0) * REFERENCE_BYTES
    );
  }

  /** Does `work`, which adds `bytes` to the vault, or throws a `QuotaError`. `work` tells whether it did add them. */
  async #within<T>(vaultId: string, kind: keyof Size, bytes: number, work: () => Promise<[T, boolean]>): Promise<T> {
    const server = await this.#serverRoom();
    const used = await this.#usedBy(vaultId);
    const { limit, total } = await this.#account(vaultId);
    // Nothing may wait between looking and adding.
    const writing = this.#writing.get(vaultId) ?? { chunks: 0, versions: 0 };
    const check = (limit: number, room: number): void => {
      const allowed = kind === 'versions' && total('versions') + bytes <= Math.max(limit / 10, MIN_VERSION_ROOM);
      if (bytes > room && !allowed) throw new QuotaError();
    };
    if (bytes > 0) {
      if (limit !== null) check(limit, limit - total());
      if (server) check(server.limit, server.room(vaultId, used));
    }
    writing[kind] += bytes;
    this.#writing.set(vaultId, writing);
    let added = false;
    try {
      const [result, done] = await work();
      added = done;
      return result;
    } finally {
      // If it is being counted anew, this may be in it twice until the next cleanup, but never not at all. A failed count
      // starts over with the next upload. Nothing may wait between adding it here and taking it off there.
      const size = added && this.#used.has(vaultId) ? await this.#usedBy(vaultId).catch(() => undefined) : undefined;
      if (size) size[kind] += bytes;
      writing[kind] -= bytes;
      if (writing.chunks === 0 && writing.versions === 0) this.#writing.delete(vaultId);
    }
  }

  /** Together with the folders that the vault shares. */
  async #total(vaultId: string): Promise<number> {
    return (await this.#account(vaultId)).total();
  }

  #withWriting(vaultId: string, used: Size): number {
    const writing = this.#writing.get(vaultId);
    return used.chunks + used.versions + (writing?.chunks ?? 0) + (writing?.versions ?? 0);
  }

  /** The bytes that still fit into the vault and on the server, or null without a limit. */
  async free(vaultId: string): Promise<number | null> {
    const { limit, total } = await this.#account(vaultId);
    const server = await this.#serverRoom();
    if (limit === null && !server) return null;
    const used = await this.#usedBy(vaultId);
    const inVault = limit === null ? Infinity : limit - total();
    return Math.max(0, Math.min(inVault, server?.room(vaultId, used) ?? Infinity));
  }

  /** Of a user, including the folders they share. */
  async usage(vaultId: string): Promise<Usage> {
    const { ids, limit, total } = await this.#account(vaultId);
    let old = 0;
    for (const id of ids) old += await this.#oldBytes(id);
    return { used: total(), old, limit };
  }

  async #oldBytes(vaultId: string): Promise<number> {
    const [chunks] = await this.#db.all(
      `SELECT SUM(size) AS bytes FROM chunks WHERE vault_id = ?
       AND (touched_at <= ?
         OR EXISTS (SELECT 1 FROM version_chunks c WHERE c.vault_id = chunks.vault_id AND c.chunk_id = chunks.id))
       AND NOT EXISTS (
         SELECT 1 FROM version_chunks c
         JOIN versions v ON v.vault_id = c.vault_id AND v.file_id = c.file_id AND v.rev = c.rev
         WHERE c.vault_id = chunks.vault_id AND c.chunk_id = chunks.id AND v.superseded_at IS NULL
       )
       AND NOT EXISTS (
         SELECT 1 FROM share_chunks s WHERE s.vault_id = chunks.vault_id AND s.chunk_id = chunks.id
       )`,
      vaultId,
      Date.now() - UPLOAD_GRACE_MS,
    );
    const versions = await this.#versionBytes(vaultId, 'AND v.superseded_at IS NOT NULL');
    return Number(chunks?.['bytes'] ?? 0) + versions;
  }

  /**
   * Drops all versions but the current ones before their time, with the chunks that only they needed, and what uploads
   * left behind that were never finished. Also in the folders that the vault shares.
   */
  async deleteOldVersions(vaultId: string, uploadGraceMs = UPLOAD_GRACE_MS): Promise<void> {
    for (const { id } of await this.#db.all('SELECT id FROM vaults WHERE id = ? OR owner_id = ?', vaultId, vaultId)) {
      await this.#deleteOldVersions(String(id), uploadGraceMs);
    }
  }

  async #deleteOldVersions(vaultId: string, uploadGraceMs: number): Promise<void> {
    const now = Date.now();
    const chunkIds = await this.#db.transaction(async (tx) => {
      // No commit may supersede another version in between.
      await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      const rows = await tx.all(
        `SELECT DISTINCT c.chunk_id FROM version_chunks c
         JOIN versions v ON v.vault_id = c.vault_id AND v.file_id = c.file_id AND v.rev = c.rev
         WHERE v.vault_id = ? AND v.superseded_at IS NOT NULL`,
        vaultId,
      );
      await tx.run('DELETE FROM versions WHERE vault_id = ? AND superseded_at IS NOT NULL', vaultId);
      return rows.map((row) => String(row['chunk_id']));
    });
    // Without a grace period. If a device wants to use one of them right now, its commit is told what is missing.
    for (const chunkId of chunkIds) await this.#removeUnused(vaultId, chunkId, now);
    const before = now - uploadGraceMs;
    for (const row of await this.#db.all(`SELECT id FROM chunks WHERE vault_id = ? AND ${UNUSED}`, vaultId, before)) {
      await this.#removeUnused(vaultId, String(row['id']), before);
    }
    this.#used.delete(vaultId);
  }

  // --- File versions ------------------------------------------------------------------------

  /** The run of the server that made the commit `seq`, or '' if there is none on record. */
  async #epochAt(vaultId: string, seq: number): Promise<string> {
    const [row] = await this.#db.all(
      'SELECT id FROM epochs WHERE vault_id = ? AND first_seq <= ? ORDER BY first_seq DESC LIMIT 1',
      vaultId,
      seq,
    );
    return String(row?.['id'] ?? '');
  }

  /**
   * What was committed after `since`. Returns undefined if `epoch` does not fit to `since`: the client got its cursor
   * from a history that is gone, because an older backup was restored, even if `seq` has caught up since then.
   */
  async changes(vaultId: string, since: number, epoch?: string): Promise<ChangePage | undefined> {
    if (epoch !== undefined && epoch !== (await this.#epochAt(vaultId, since))) return undefined;
    const page = await this.#changes(vaultId, since);
    return { ...page, epoch: await this.#epochAt(vaultId, page.cursor) };
  }

  async #changes(vaultId: string, since: number): Promise<Omit<ChangePage, 'epoch'>> {
    const [vault] = await this.#db.all('SELECT seq FROM vaults WHERE id = ?', vaultId);
    const head = Number(vault?.['seq'] ?? 0);
    const joined = `FROM files f
      JOIN versions v ON v.vault_id = f.vault_id AND v.file_id = f.file_id AND v.rev = f.rev
      WHERE f.vault_id = ? AND f.seq > ?`;

    // First only the sizes, to find out where the page ends.
    const sizes = await this.#db.all(
      `SELECT f.seq, LENGTH(v.meta) AS size ${joined} ORDER BY f.seq LIMIT ${PAGE_ROWS + 1}`,
      vaultId,
      since,
    );
    let count = 0;
    for (let bytes = 0; count < sizes.length && count < PAGE_ROWS && bytes < PAGE_BYTES; count++) {
      bytes += Number(sizes[count]!['size']);
    }
    if (count === 0) return { changes: [], cursor: Math.max(head, since), more: false, head };
    const last = Number(sizes[count - 1]!['seq']);
    const more = count < sizes.length;

    // A file committed again in the meantime is not in here any more, but comes with a later page.
    const rows = await this.#db.all(
      `SELECT f.file_id, f.rev, f.seq, v.meta ${joined} AND f.seq <= ? ORDER BY f.seq`,
      vaultId,
      since,
      last,
    );
    const changes = rows.map((row) => ({
      fileId: String(row['file_id']),
      rev: Number(row['rev']),
      seq: Number(row['seq']),
      meta: String(row['meta']),
    }));
    // Without another page, everything up to the head is included, and maybe a commit made since.
    return { changes, cursor: more ? last : Math.max(head, last), more, head: Math.max(head, last) };
  }

  /** Stores a new version if the caller built on the current one (compare and swap on `baseRev`). */
  async commit(
    vaultId: string,
    fileId: string,
    baseRev: number,
    meta: string,
    chunkIds: string[],
  ): Promise<CommitResult> {
    const bytes = VERSION_BYTES + meta.length + new Set(chunkIds).size * REFERENCE_BYTES;
    // From before the commit: whoever refers to one of the chunks afterwards marks it later than that.
    const before = Date.now() - 1;
    let unused: string[] | undefined;
    const result = await this.#within(vaultId, 'versions', bytes, async () => {
      const committed = await this.#db.transaction(async (tx) => {
        const done = await this.#commit(tx, vaultId, fileId, baseRev, meta, chunkIds);
        unused = done.status === 'ok' && !(await this.#isVersioned(tx, vaultId, fileId))
          ? await this.#dropOlder(tx, vaultId, fileId, done.rev)
          : undefined;
        return done;
      });
      return [committed, committed.status === 'ok'];
    });
    await this.#removeDropped(vaultId, unused, before);
    return result;
  }

  /**
   * Decides whether older versions of a file are kept. If not, those there are go at once, and with every commit the one
   * before. This stays when the file is deleted and created again. Returns false if the vault does not have the file.
   */
  async setVersioned(vaultId: string, fileId: string, versioned: boolean): Promise<boolean> {
    const before = Date.now() - 1;
    let unused: string[] | undefined;
    const found = await this.#db.transaction(async (tx) => {
      // No commit may come in between.
      await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      const [file] = await tx.all('SELECT rev FROM files WHERE vault_id = ? AND file_id = ?', vaultId, fileId);
      if (!file) return false;
      const sql = 'UPDATE files SET versioned = ? WHERE vault_id = ? AND file_id = ?';
      await tx.run(sql, versioned ? 1 : 0, vaultId, fileId);
      unused = versioned ? undefined : await this.#dropOlder(tx, vaultId, fileId, Number(file['rev']));
      return true;
    });
    await this.#removeDropped(vaultId, unused, before);
    return found;
  }

  /** Deletes all versions of a file but the current one, also its last content if it was deleted. False if there is none. */
  async forgetHistory(vaultId: string, fileId: string): Promise<boolean> {
    const before = Date.now() - 1;
    const unused = await this.#db.transaction(async (tx) => {
      await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      const [file] = await tx.all('SELECT rev FROM files WHERE vault_id = ? AND file_id = ?', vaultId, fileId);
      if (!file) return undefined;
      const older = [vaultId, fileId, Number(file['rev'])];
      const condition = 'vault_id = ? AND file_id = ? AND rev < ?';
      const chunks = await tx.all(`SELECT DISTINCT chunk_id FROM version_chunks WHERE ${condition}`, ...older);
      await tx.run(`DELETE FROM versions WHERE ${condition}`, ...older);
      return chunks.map((chunk) => String(chunk['chunk_id']));
    });
    await this.#removeDropped(vaultId, unused, before);
    return unused !== undefined;
  }

  /** Whether older versions of the file are kept. */
  isVersioned(vaultId: string, fileId: string): Promise<boolean> {
    return this.#isVersioned(this.#db, vaultId, fileId);
  }

  async #isVersioned(db: Queries, vaultId: string, fileId: string): Promise<boolean> {
    const [file] = await db.all('SELECT versioned FROM files WHERE vault_id = ? AND file_id = ?', vaultId, fileId);
    return Number(file?.['versioned'] ?? 1) !== 0;
  }

  /**
   * Drops the versions before `rev`, the current one, and returns the chunks they referred to, or undefined if there was
   * nothing to drop. When the file was deleted or emptied, its last content stays for the retention time, so that an
   * accident can be undone.
   */
  async #dropOlder(tx: Queries, vaultId: string, fileId: string, rev: number): Promise<string[] | undefined> {
    const file = [vaultId, fileId];
    const [last] = await tx.all('SELECT MAX(rev) AS rev FROM version_chunks WHERE vault_id = ? AND file_id = ?', ...file);
    const older = 'vault_id = ? AND file_id = ? AND rev < ? AND rev <> ?';
    const values = [...file, rev, Number(last?.['rev'] ?? 0)];
    const chunks = await tx.all(`SELECT DISTINCT chunk_id FROM version_chunks WHERE ${older}`, ...values);
    if ((await tx.run(`DELETE FROM versions WHERE ${older}`, ...values)) === 0) return undefined;
    return chunks.map((chunk) => String(chunk['chunk_id']));
  }

  /** Removes those chunks of dropped versions that nothing needs any more, and were not marked after `before`. */
  async #removeDropped(vaultId: string, chunkIds: string[] | undefined, before: number): Promise<void> {
    if (!chunkIds) return;
    try {
      for (const chunkId of chunkIds) await this.#removeUnused(vaultId, chunkId, before);
    } catch (error) {
      // What was asked for is done. The cleanup takes care of what is left.
      console.error('Could not remove the chunks of older versions:', error);
    }
    this.#used.delete(vaultId);
  }

  async #commit(
    tx: Queries,
    vaultId: string,
    fileId: string,
    baseRev: number,
    meta: string,
    chunkIds: string[],
  ): Promise<CommitResult> {
    // Holding the row of the vault makes commits take turns, so that `seq` becomes visible in order.
    const [vault] = await tx.all(`SELECT seq FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
    if (!vault) return { status: 'no-vault' };
    const [file] = await tx.all('SELECT rev FROM files WHERE vault_id = ? AND file_id = ?', vaultId, fileId);
    const current = Number(file?.['rev'] ?? 0);
    if (current !== baseRev) return { status: 'conflict', rev: current };

    const unique = [...new Set(chunkIds)];
    const missing = await this.#missingChunks(tx, vaultId, unique);
    if (missing.length > 0) return { status: 'missing-chunks', missing };

    const now = Date.now();
    const rev = baseRev + 1;
    const seq = Number(vault['seq']) + 1;
    await tx.run('UPDATE vaults SET seq = ? WHERE id = ?', seq, vaultId);
    if ((await tx.all('SELECT 1 FROM epochs WHERE vault_id = ? AND id = ?', vaultId, this.#epoch)).length === 0) {
      await tx.run('INSERT INTO epochs (vault_id, id, first_seq) VALUES (?, ?, ?)', vaultId, this.#epoch, seq);
    }
    await tx.run(
      'UPDATE versions SET superseded_at = ? WHERE vault_id = ? AND file_id = ? AND rev = ?',
      now,
      vaultId,
      fileId,
      baseRev,
    );
    await tx.run(
      'INSERT INTO versions (vault_id, file_id, rev, meta, created_at) VALUES (?, ?, ?, ?, ?)',
      vaultId,
      fileId,
      rev,
      meta,
      now,
    );
    await tx.run(
      file
        ? 'UPDATE files SET rev = ?, seq = ? WHERE vault_id = ? AND file_id = ?'
        : 'INSERT INTO files (rev, seq, vault_id, file_id) VALUES (?, ?, ?, ?)',
      rev,
      seq,
      vaultId,
      fileId,
    );
    for (const batch of batches(unique)) {
      await tx.run(
        `INSERT INTO version_chunks (vault_id, file_id, rev, chunk_id) VALUES ${placeholders(batch.length, '(?, ?, ?, ?)')}`,
        ...batch.flatMap((id) => [vaultId, fileId, rev, id]),
      );
    }
    return { status: 'ok', rev, seq };
  }

  /** The current version of a single file, for clients that do not follow the whole vault. */
  async current(vaultId: string, fileId: string): Promise<Change | undefined> {
    const [row] = await this.#db.all(
      `SELECT f.rev, f.seq, v.meta FROM files f
       JOIN versions v ON v.vault_id = f.vault_id AND v.file_id = f.file_id AND v.rev = f.rev
       WHERE f.vault_id = ? AND f.file_id = ?`,
      vaultId,
      fileId,
    );
    return row && { fileId, rev: Number(row['rev']), seq: Number(row['seq']), meta: String(row['meta']) };
  }

  /** The newest versions, or the newest of those before the revision `before`. */
  async history(vaultId: string, fileId: string, before = Number.MAX_SAFE_INTEGER): Promise<{ rev: number; meta: string; createdAt: number }[]> {
    const rows = await this.#db.all(
      'SELECT rev, meta, created_at FROM versions WHERE vault_id = ? AND file_id = ? AND rev < ? ORDER BY rev DESC LIMIT 100',
      vaultId,
      fileId,
      before,
    );
    return rows.map((r) => ({ rev: Number(r['rev']), meta: String(r['meta']), createdAt: Number(r['created_at']) }));
  }

  // --- Links for downloads ------------------------------------------------------------------

  /**
   * Lets whoever has the token that `shareId` is the hash of load these chunks, until `expiresAt`. They stay for as long
   * as the link does, also if the files change or are deleted.
   */
  addShare(vaultId: string, { shareId, info, content, chunks, expiresAt }: NewShare): Promise<ShareResult> {
    const unique = [...new Set(chunks)];
    const bytes = VERSION_BYTES + info.length + content.length + unique.length * REFERENCE_BYTES;
    return this.#within(vaultId, 'chunks', bytes, async () => {
      const result = await this.#db.transaction(async (tx): Promise<ShareResult> => {
        // Nothing may delete the vault meanwhile.
        const vault = await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
        if (vault.length === 0) return { status: 'no-vault' };
        if ((await tx.all('SELECT 1 FROM shares WHERE id = ?', shareId)).length > 0) return { status: 'exists' };
        const missing = await this.#missingChunks(tx, vaultId, unique);
        if (missing.length > 0) return { status: 'missing-chunks', missing };
        // NULL is written out, because a parameter that is null has no type in PostgreSQL.
        await tx.run(
          `INSERT INTO shares (id, vault_id, info, content, created_at, expires_at)
           VALUES (?, ?, ?, ?, ?, ${expiresAt === null ? 'NULL' : '?'})`,
          ...[shareId, vaultId, info, content, Date.now()],
          ...(expiresAt === null ? [] : [expiresAt]),
        );
        for (const batch of batches(unique)) {
          await tx.run(
            `INSERT INTO share_chunks (vault_id, chunk_id, share_id) VALUES ${placeholders(batch.length, '(?, ?, ?)')}`,
            ...batch.flatMap((id) => [vaultId, id, shareId]),
          );
        }
        return { status: 'ok' };
      });
      return [result, result.status === 'ok'];
    });
  }

  /** The links that still work, newest first. */
  async listShares(vaultId: string): Promise<Share[]> {
    const rows = await this.#db.all(
      `SELECT id, info, created_at, expires_at FROM shares
       WHERE vault_id = ? AND (expires_at IS NULL OR expires_at > ?) ORDER BY created_at DESC, id`,
      vaultId,
      Date.now(),
    );
    return rows.map((row) => ({
      shareId: String(row['id']),
      info: String(row['info']),
      createdAt: Number(row['created_at']),
      expiresAt: row['expires_at'] === null ? null : Number(row['expires_at']),
    }));
  }

  /** The link stops working at once. What only it still needed is deleted. False if there is no such link. */
  async removeShare(vaultId: string, shareId: string): Promise<boolean> {
    const before = Date.now() - 1;
    const chunks = await this.#db.transaction(async (tx) => {
      // Waits for commits that may need the same chunks.
      await tx.all(`SELECT id FROM vaults WHERE id = ?${this.#forUpdate}`, vaultId);
      const rows = await tx.all('SELECT chunk_id FROM share_chunks WHERE vault_id = ? AND share_id = ?', vaultId, shareId);
      const removed = await tx.run('DELETE FROM shares WHERE vault_id = ? AND id = ?', vaultId, shareId);
      return removed > 0 ? rows.map((row) => String(row['chunk_id'])) : undefined;
    });
    await this.#removeDropped(vaultId, chunks, before);
    return chunks !== undefined;
  }

  /** What a link leads to. Undefined if it is unknown, expired or revoked, or if the operator locked the vault. */
  async openShare(token: string): Promise<{ content: string } | undefined> {
    const [row] = await this.#db.all(`SELECT s.content ${OPEN_SHARE}`, shareIdOf(token), Date.now());
    return row && { content: String(row['content']) };
  }

  /** The vault to load a chunk from, if the link leads to it. */
  async vaultOfSharedChunk(token: string, chunkId: string): Promise<string | undefined> {
    const [row] = await this.#db.all(
      `SELECT s.vault_id ${OPEN_SHARE}
       AND EXISTS (SELECT 1 FROM share_chunks c WHERE c.vault_id = s.vault_id AND c.chunk_id = ? AND c.share_id = s.id)`,
      shareIdOf(token),
      Date.now(),
      chunkId,
    );
    return row && String(row['vault_id']);
  }

  // --- Chunks -------------------------------------------------------------------------------

  #chunkPath(vaultId: string, chunkId: string): string {
    return join(this.#chunkDir, vaultId, chunkId.slice(0, 2), chunkId);
  }

  /** Keeps an upload and the cleanup of the same chunk from mixing up the row and the file. */
  async #lockChunk<T>(vaultId: string, chunkId: string, work: () => Promise<T>): Promise<T> {
    const key = `${vaultId}/${chunkId}`;
    const result = (this.#chunkLocks.get(key) ?? Promise.resolve()).then(work);
    const settled = result.catch(() => {});
    this.#chunkLocks.set(key, settled);
    try {
      return await result;
    } finally {
      if (this.#chunkLocks.get(key) === settled) this.#chunkLocks.delete(key);
    }
  }

  /** Lists the ids the vault does not hold. Marks the others as in use, so that cleanup leaves them alone. */
  missingChunks(vaultId: string, chunkIds: string[]): Promise<string[]> {
    return this.#db.transaction((tx) => this.#missingChunks(tx, vaultId, chunkIds));
  }

  async #missingChunks(tx: Queries, vaultId: string, chunkIds: string[]): Promise<string[]> {
    const present = new Set<string>();
    // Always the same order, so that two requests do not lock each other out.
    for (const batch of batches([...new Set(chunkIds)].sort())) {
      const where = `WHERE vault_id = ? AND id IN (${placeholders(batch.length)})`;
      // Marked first: what is still there afterwards stays.
      await tx.run(`UPDATE chunks SET touched_at = ? ${where}`, Date.now(), vaultId, ...batch);
      for (const row of await tx.all(`SELECT id FROM chunks ${where}`, vaultId, ...batch)) present.add(String(row['id']));
    }
    return chunkIds.filter((id) => !present.has(id));
  }

  async putChunk(vaultId: string, chunkId: string, data: Buffer): Promise<void> {
    const tmp = join(this.#tmpDir, randomBytes(16).toString('hex'));
    const target = this.#chunkPath(vaultId, chunkId);
    try {
      const file = await open(tmp, 'wx', 0o600);
      try {
        await file.writeFile(data);
        await file.sync();
      } finally {
        await file.close();
      }
      const dir = dirname(target);
      await mkdir(dir, { recursive: true, mode: 0o700 });
      await this.#lockChunk(vaultId, chunkId, async () => {
        const [stored] = await this.#db.all('SELECT size FROM chunks WHERE vault_id = ? AND id = ?', vaultId, chunkId);
        const growth = data.length - Number(stored?.['size'] ?? 0);
        await this.#within(vaultId, 'chunks', growth, async () => {
          await this.#placeChunk(vaultId, chunkId, tmp, target, data.length);
          return [undefined, true];
        });
      });
    } catch (error) {
      await unlink(tmp).catch(() => {});
      throw error;
    }
  }

  /** Moves an uploaded file to its place, and notes the chunk. The caller holds its lock. */
  async #placeChunk(vaultId: string, chunkId: string, tmp: string, target: string, size: number): Promise<void> {
    let known: boolean | undefined;
    try {
      await rename(tmp, target);
      // Without this, a power failure could lose the file although its content is on the disk. The folders above may
      // be new as well.
      const dir = dirname(target);
      for (const changed of [dir, dirname(dir), this.#chunkDir]) await syncDir(changed);
      const now = Date.now();
      const updated = await this.#db.run(
        'UPDATE chunks SET size = ?, touched_at = ? WHERE vault_id = ? AND id = ?',
        size,
        now,
        vaultId,
        chunkId,
      );
      known = updated > 0;
      if (known) return;
      await this.#db.run(
        'INSERT INTO chunks (vault_id, id, size, touched_at) VALUES (?, ?, ?, ?)',
        vaultId,
        chunkId,
        size,
        now,
      );
    } catch (error) {
      // For example because the vault was just deleted. No file may stay behind without a row.
      known ??= await this.hasChunk(vaultId, chunkId).catch(() => true);
      if (!known) await unlink(target).catch(() => {});
      throw error;
    }
  }

  /** Opens a chunk for reading, or returns undefined if the vault does not hold it. The caller closes it. */
  async openChunk(vaultId: string, chunkId: string): Promise<{ file: FileHandle; size: number } | undefined> {
    if (!(await this.hasChunk(vaultId, chunkId))) return undefined;
    return this.#lockChunk(vaultId, chunkId, async () => {
      try {
        const file = await open(this.#chunkPath(vaultId, chunkId));
        return { file, size: (await file.stat()).size };
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
        // Lost, for example on a damaged disk. Forgetting it lets a device upload it again.
        await this.#db.run('DELETE FROM chunks WHERE vault_id = ? AND id = ?', vaultId, chunkId);
        this.#used.delete(vaultId);
        return undefined;
      }
    });
  }

  async hasChunk(vaultId: string, chunkId: string): Promise<boolean> {
    return (await this.#db.all('SELECT 1 FROM chunks WHERE vault_id = ? AND id = ?', vaultId, chunkId)).length > 0;
  }

  /** Removes a chunk that no version and no link refers to and that was not touched after `before`. False if it has to stay. */
  #removeUnused(vaultId: string, chunkId: string, before: number): Promise<boolean> {
    return this.#lockChunk(vaultId, chunkId, async () => {
      const sql = `DELETE FROM chunks WHERE vault_id = ? AND id = ? AND ${UNUSED}`;
      if ((await this.#db.run(sql, vaultId, chunkId, before)) === 0) return false;
      await unlink(this.#chunkPath(vaultId, chunkId)).catch((error: NodeJS.ErrnoException) => {
        if (error.code !== 'ENOENT') throw error;
      });
      return true;
    });
  }

  // --- Cleanup ------------------------------------------------------------------------------

  /**
   * Drops expired links and versions superseded longer ago than the retention, then chunks that nothing refers to.
   * The grace period protects chunks that were uploaded for a version that is not committed yet.
   */
  async cleanup(retentionMs: number, chunkGraceMs: number): Promise<{ versions: number; chunks: number }> {
    const now = Date.now();
    await this.#db.run('DELETE FROM invites WHERE expires_at <= ?', now);
    await this.#db.run('DELETE FROM folder_invites WHERE expires_at <= ?', now);
    await this.#db.run('DELETE FROM email_codes WHERE sent_at <= ?', now - HOUR);
    await this.#db.run('DELETE FROM browsers WHERE expires_at <= ?', now);
    await this.#db.run('DELETE FROM devices WHERE expires_at <= ?', now);
    await this.#db.run('DELETE FROM invitations WHERE expires_at <= ?', now - KEEP_INVITATIONS_MS);
    await this.#db.run('DELETE FROM shares WHERE expires_at <= ?', now);
    const versions = await this.#db.run('DELETE FROM versions WHERE superseded_at <= ?', now - retentionMs);

    let chunks = 0;
    for (let found = BATCH; found === BATCH; ) {
      const orphans = await this.#db.all(
        `SELECT vault_id, id FROM chunks WHERE ${UNUSED} LIMIT ${BATCH}`,
        now - chunkGraceMs,
      );
      found = orphans.length;
      for (const row of orphans) {
        // Checks again, because a device may have asked for the chunk in the meantime.
        if (await this.#removeUnused(String(row['vault_id']), String(row['id']), now - chunkGraceMs)) chunks++;
      }
    }
    // What is left of deleted vaults, because the server stopped halfway or an upload was still running. Only folders
    // on record are removed: one that is merely unknown may belong to another database.
    for (const row of await this.#db.all('SELECT id FROM deleted_vaults')) {
      await this.#removeChunkDir(String(row['id']));
      await this.#db.run('DELETE FROM deleted_vaults WHERE id = ?', String(row['id']));
    }
    // Counted anew when needed, which also corrects what went wrong in between.
    this.#used.clear();
    return { versions, chunks };
  }
}
