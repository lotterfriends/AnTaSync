import { createHash, randomBytes } from 'node:crypto';
import { mkdirSync, readdirSync, rmSync, unlinkSync } from 'node:fs';
import { open, rename, unlink, type FileHandle } from 'node:fs/promises';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';

/** Highest number of changes in one page, and the metadata bytes after which a page ends. */
const PAGE_ROWS = 500;
const PAGE_BYTES = 4 * 1024 * 1024;

export interface Device {
  vaultId: string;
  deviceId: string;
}

export interface Change {
  fileId: string;
  rev: number;
  seq: number;
  meta: string;
}

export type CommitResult =
  | { status: 'ok'; rev: number; seq: number }
  | { status: 'conflict'; rev: number }
  | { status: 'missing-chunks'; missing: string[] };

const newToken = (): string => randomBytes(32).toString('base64url');
const digest = (token: string): Buffer => createHash('sha256').update(token).digest();

/**
 * All persistent state. The database holds only ciphertext and random-looking identifiers;
 * chunk files hold only ciphertext. Tokens are stored as SHA-256 digests.
 */
export class Store {
  readonly #db: DatabaseSync;
  readonly #chunkDir: string;
  readonly #tmpDir: string;

  constructor(dataDir: string) {
    this.#chunkDir = join(dataDir, 'chunks');
    this.#tmpDir = join(dataDir, 'tmp');
    mkdirSync(this.#chunkDir, { recursive: true, mode: 0o700 });
    mkdirSync(this.#tmpDir, { recursive: true, mode: 0o700 });

    this.#db = new DatabaseSync(join(dataDir, 'antasync.db'));
    this.#db.exec(`
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = FULL;
      PRAGMA foreign_keys = ON;
      PRAGMA busy_timeout = 5000;
      CREATE TABLE IF NOT EXISTS vaults (
        id TEXT PRIMARY KEY, seq INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS devices (
        id TEXT PRIMARY KEY, vault_id TEXT NOT NULL REFERENCES vaults(id),
        token_hash BLOB NOT NULL UNIQUE, enc_name TEXT NOT NULL,
        created_at INTEGER NOT NULL, last_seen INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS invites (
        token_hash BLOB PRIMARY KEY, vault_id TEXT NOT NULL REFERENCES vaults(id),
        expires_at INTEGER NOT NULL
      ) STRICT;
      CREATE TABLE IF NOT EXISTS files (
        vault_id TEXT NOT NULL REFERENCES vaults(id), file_id TEXT NOT NULL,
        rev INTEGER NOT NULL, seq INTEGER NOT NULL,
        PRIMARY KEY (vault_id, file_id)
      ) STRICT, WITHOUT ROWID;
      CREATE UNIQUE INDEX IF NOT EXISTS files_seq ON files (vault_id, seq);
      CREATE TABLE IF NOT EXISTS versions (
        vault_id TEXT NOT NULL, file_id TEXT NOT NULL, rev INTEGER NOT NULL,
        meta TEXT NOT NULL, created_at INTEGER NOT NULL, superseded_at INTEGER,
        PRIMARY KEY (vault_id, file_id, rev)
      ) STRICT;
      CREATE TABLE IF NOT EXISTS version_chunks (
        vault_id TEXT NOT NULL, file_id TEXT NOT NULL, rev INTEGER NOT NULL, chunk_id TEXT NOT NULL,
        PRIMARY KEY (vault_id, chunk_id, file_id, rev),
        FOREIGN KEY (vault_id, file_id, rev) REFERENCES versions ON DELETE CASCADE
      ) STRICT, WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS version_chunks_version ON version_chunks (vault_id, file_id, rev);
      CREATE TABLE IF NOT EXISTS chunks (
        vault_id TEXT NOT NULL REFERENCES vaults(id), id TEXT NOT NULL,
        size INTEGER NOT NULL, touched_at INTEGER NOT NULL,
        PRIMARY KEY (vault_id, id)
      ) STRICT, WITHOUT ROWID;
    `);
  }

  close(): void {
    this.#db.close();
  }

  /** Removes leftovers of uploads that were cut off. Only safe before the server accepts requests. */
  clearTemp(): void {
    for (const name of readdirSync(this.#tmpDir)) rmSync(join(this.#tmpDir, name), { force: true });
  }

  #transaction<T>(fn: () => T): T {
    this.#db.exec('BEGIN IMMEDIATE');
    try {
      const result = fn();
      this.#db.exec('COMMIT');
      return result;
    } catch (error) {
      this.#db.exec('ROLLBACK');
      throw error;
    }
  }

  // --- Vaults and devices -------------------------------------------------------------------

  createVault(vaultId: string, encName: string): { deviceId: string; token: string } | undefined {
    return this.#transaction(() => {
      const created = this.#db
        .prepare('INSERT INTO vaults (id, created_at) VALUES (?, ?) ON CONFLICT DO NOTHING')
        .run(vaultId, Date.now());
      return created.changes === 0 ? undefined : this.#addDevice(vaultId, encName);
    });
  }

  listVaults(): string[] {
    return this.#db.prepare('SELECT id FROM vaults ORDER BY created_at').all().map((r) => String(r['id']));
  }

  #addDevice(vaultId: string, encName: string): { deviceId: string; token: string } {
    const token = newToken();
    const deviceId = randomBytes(16).toString('hex');
    const now = Date.now();
    this.#db
      .prepare('INSERT INTO devices (id, vault_id, token_hash, enc_name, created_at, last_seen) VALUES (?, ?, ?, ?, ?, ?)')
      .run(deviceId, vaultId, digest(token), encName, now, now);
    return { deviceId, token };
  }

  authenticate(token: string): Device | undefined {
    const row = this.#db.prepare('SELECT id, vault_id, last_seen FROM devices WHERE token_hash = ?').get(digest(token));
    if (!row) return undefined;
    const deviceId = String(row['id']);
    const now = Date.now();
    if (now - Number(row['last_seen']) > 60_000) {
      this.#db.prepare('UPDATE devices SET last_seen = ? WHERE id = ?').run(now, deviceId);
    }
    return { deviceId, vaultId: String(row['vault_id']) };
  }

  listDevices(vaultId: string): { deviceId: string; encName: string; createdAt: number; lastSeen: number }[] {
    return this.#db
      .prepare('SELECT id, enc_name, created_at, last_seen FROM devices WHERE vault_id = ? ORDER BY created_at')
      .all(vaultId)
      .map((r) => ({
        deviceId: String(r['id']),
        encName: String(r['enc_name']),
        createdAt: Number(r['created_at']),
        lastSeen: Number(r['last_seen']),
      }));
  }

  removeDevice(vaultId: string, deviceId: string): boolean {
    return this.#db.prepare('DELETE FROM devices WHERE vault_id = ? AND id = ?').run(vaultId, deviceId).changes > 0;
  }

  createInvite(vaultId: string, ttlMs: number): { invite: string; expiresAt: number } {
    const invite = newToken();
    const expiresAt = Date.now() + ttlMs;
    this.#db
      .prepare('INSERT INTO invites (token_hash, vault_id, expires_at) VALUES (?, ?, ?)')
      .run(digest(invite), vaultId, expiresAt);
    return { invite, expiresAt };
  }

  /** Uses up the invite and registers a device. Returns undefined for an unknown, used or expired invite. */
  redeemInvite(invite: string, vaultId: string, encName: string): { deviceId: string; token: string } | undefined {
    return this.#transaction(() => {
      const used = this.#db
        .prepare('DELETE FROM invites WHERE token_hash = ? AND vault_id = ? AND expires_at > ?')
        .run(digest(invite), vaultId, Date.now());
      return used.changes === 0 ? undefined : this.#addDevice(vaultId, encName);
    });
  }

  // --- File versions ------------------------------------------------------------------------

  changes(vaultId: string, since: number): { changes: Change[]; cursor: number; more: boolean; head: number } {
    const head = Number(this.#db.prepare('SELECT seq FROM vaults WHERE id = ?').get(vaultId)?.['seq'] ?? 0);
    const changes: Change[] = [];
    let bytes = 0;
    let more = false;
    const rows = this.#db
      .prepare(
        `SELECT f.file_id, f.rev, f.seq, v.meta FROM files f
         JOIN versions v ON v.vault_id = f.vault_id AND v.file_id = f.file_id AND v.rev = f.rev
         WHERE f.vault_id = ? AND f.seq > ? ORDER BY f.seq`,
      )
      .iterate(vaultId, since);
    for (const row of rows) {
      if (changes.length >= PAGE_ROWS || bytes >= PAGE_BYTES) {
        more = true;
        break;
      }
      const meta = String(row['meta']);
      bytes += meta.length;
      changes.push({ fileId: String(row['file_id']), rev: Number(row['rev']), seq: Number(row['seq']), meta });
    }
    return { changes, cursor: more ? changes[changes.length - 1]!.seq : Math.max(head, since), more, head };
  }

  /** Stores a new version if the caller built on the current one (compare and swap on `baseRev`). */
  commit(vaultId: string, fileId: string, baseRev: number, meta: string, chunkIds: string[]): CommitResult {
    return this.#transaction((): CommitResult => {
      const current = Number(
        this.#db.prepare('SELECT rev FROM files WHERE vault_id = ? AND file_id = ?').get(vaultId, fileId)?.['rev'] ?? 0,
      );
      if (current !== baseRev) return { status: 'conflict', rev: current };

      const unique = [...new Set(chunkIds)];
      const missing = this.missingChunks(vaultId, unique);
      if (missing.length > 0) return { status: 'missing-chunks', missing };

      const now = Date.now();
      const rev = baseRev + 1;
      const seq = Number(this.#db.prepare('UPDATE vaults SET seq = seq + 1 WHERE id = ? RETURNING seq').get(vaultId)!['seq']);
      this.#db
        .prepare('UPDATE versions SET superseded_at = ? WHERE vault_id = ? AND file_id = ? AND rev = ?')
        .run(now, vaultId, fileId, baseRev);
      this.#db
        .prepare('INSERT INTO versions (vault_id, file_id, rev, meta, created_at) VALUES (?, ?, ?, ?, ?)')
        .run(vaultId, fileId, rev, meta, now);
      this.#db
        .prepare(
          `INSERT INTO files (vault_id, file_id, rev, seq) VALUES (?, ?, ?, ?)
           ON CONFLICT (vault_id, file_id) DO UPDATE SET rev = excluded.rev, seq = excluded.seq`,
        )
        .run(vaultId, fileId, rev, seq);
      const addChunk = this.#db.prepare('INSERT INTO version_chunks (vault_id, file_id, rev, chunk_id) VALUES (?, ?, ?, ?)');
      for (const id of unique) addChunk.run(vaultId, fileId, rev, id);
      return { status: 'ok', rev, seq };
    });
  }

  /** The current version of a single file, for clients that do not follow the whole vault. */
  current(vaultId: string, fileId: string): Change | undefined {
    const row = this.#db
      .prepare(
        `SELECT f.rev, f.seq, v.meta FROM files f
         JOIN versions v ON v.vault_id = f.vault_id AND v.file_id = f.file_id AND v.rev = f.rev
         WHERE f.vault_id = ? AND f.file_id = ?`,
      )
      .get(vaultId, fileId);
    return row && { fileId, rev: Number(row['rev']), seq: Number(row['seq']), meta: String(row['meta']) };
  }

  history(vaultId: string, fileId: string): { rev: number; meta: string; createdAt: number }[] {
    return this.#db
      .prepare('SELECT rev, meta, created_at FROM versions WHERE vault_id = ? AND file_id = ? ORDER BY rev DESC LIMIT 100')
      .all(vaultId, fileId)
      .map((r) => ({ rev: Number(r['rev']), meta: String(r['meta']), createdAt: Number(r['created_at']) }));
  }

  // --- Chunks -------------------------------------------------------------------------------

  #chunkPath(vaultId: string, chunkId: string): string {
    return join(this.#chunkDir, vaultId, chunkId.slice(0, 2), chunkId);
  }

  /** Lists the ids the vault does not hold. Marks the others as in use, so that cleanup leaves them alone. */
  missingChunks(vaultId: string, chunkIds: string[]): string[] {
    const touch = this.#db.prepare('UPDATE chunks SET touched_at = ? WHERE vault_id = ? AND id = ?');
    const now = Date.now();
    return chunkIds.filter((id) => touch.run(now, vaultId, id).changes === 0);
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
      mkdirSync(join(target, '..'), { recursive: true, mode: 0o700 });
      await rename(tmp, target);
    } catch (error) {
      await unlink(tmp).catch(() => {});
      throw error;
    }
    this.#db
      .prepare(
        `INSERT INTO chunks (vault_id, id, size, touched_at) VALUES (?, ?, ?, ?)
         ON CONFLICT (vault_id, id) DO UPDATE SET size = excluded.size, touched_at = excluded.touched_at`,
      )
      .run(vaultId, chunkId, data.length, Date.now());
  }

  /** Opens a chunk for reading, or returns undefined if the vault does not hold it. The caller closes it. */
  async openChunk(vaultId: string, chunkId: string): Promise<{ file: FileHandle; size: number } | undefined> {
    if (!this.hasChunk(vaultId, chunkId)) return undefined;
    try {
      const file = await open(this.#chunkPath(vaultId, chunkId));
      return { file, size: (await file.stat()).size };
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
      // Lost, for example on a damaged disk. Forgetting it lets a device upload it again.
      this.#db.prepare('DELETE FROM chunks WHERE vault_id = ? AND id = ?').run(vaultId, chunkId);
      return undefined;
    }
  }

  hasChunk(vaultId: string, chunkId: string): boolean {
    return this.#db.prepare('SELECT 1 FROM chunks WHERE vault_id = ? AND id = ?').get(vaultId, chunkId) !== undefined;
  }

  // --- Cleanup ------------------------------------------------------------------------------

  /**
   * Drops versions superseded longer ago than the retention, then chunks no version refers to.
   * The grace period protects chunks that were uploaded for a version that is not committed yet.
   */
  cleanup(retentionMs: number, chunkGraceMs: number): { versions: number; chunks: number } {
    const now = Date.now();
    this.#db.prepare('DELETE FROM invites WHERE expires_at <= ?').run(now);
    const versions = Number(this.#db.prepare('DELETE FROM versions WHERE superseded_at <= ?').run(now - retentionMs).changes);
    const orphans = this.#db
      .prepare(
        `DELETE FROM chunks WHERE touched_at <= ? AND NOT EXISTS (
           SELECT 1 FROM version_chunks v WHERE v.vault_id = chunks.vault_id AND v.chunk_id = chunks.id
         ) RETURNING vault_id, id`,
      )
      .all(now - chunkGraceMs);
    // Synchronous on purpose: no upload of the same chunk can slip in between row and file.
    for (const row of orphans) {
      try {
        unlinkSync(this.#chunkPath(String(row['vault_id']), String(row['id'])));
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
      }
    }
    return { versions, chunks: orphans.length };
  }
}
