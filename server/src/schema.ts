import type { Database } from './database.ts';

const DIALECTS = {
  sqlite: { id: 'TEXT', hash: 'BLOB', int: 'INTEGER', text: 'TEXT', table: 'STRICT', keyed: 'STRICT, WITHOUT ROWID' },
  postgres: { id: 'TEXT', hash: 'BYTEA', int: 'BIGINT', text: 'TEXT', table: '', keyed: '' },
  mysql: {
    // Ids are case-sensitive, and MySQL only indexes text of limited length.
    id: 'VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin',
    hash: 'BINARY(32)',
    int: 'BIGINT',
    text: 'LONGTEXT CHARACTER SET ascii COLLATE ascii_bin',
    table: 'ENGINE = InnoDB',
    keyed: 'ENGINE = InnoDB',
  },
};

export async function createSchema(db: Database): Promise<void> {
  const { id, hash, int, text, table, keyed } = DIALECTS[db.kind];
  await db.run(`CREATE TABLE IF NOT EXISTS vaults (
    id ${id} PRIMARY KEY, seq ${int} NOT NULL DEFAULT 0, created_at ${int} NOT NULL
  ) ${table}`);
  await db.run(`CREATE TABLE IF NOT EXISTS devices (
    id ${id} PRIMARY KEY, vault_id ${id} NOT NULL, token_hash ${hash} NOT NULL UNIQUE, enc_name ${text} NOT NULL,
    created_at ${int} NOT NULL, last_seen ${int} NOT NULL,
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${table}`);
  await db.run(`CREATE TABLE IF NOT EXISTS invites (
    token_hash ${hash} PRIMARY KEY, vault_id ${id} NOT NULL, expires_at ${int} NOT NULL,
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${table}`);
  await db.run(`CREATE TABLE IF NOT EXISTS files (
    vault_id ${id} NOT NULL, file_id ${id} NOT NULL, rev ${int} NOT NULL, seq ${int} NOT NULL,
    PRIMARY KEY (vault_id, file_id), UNIQUE (vault_id, seq),
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${keyed}`);
  await db.run(`CREATE TABLE IF NOT EXISTS versions (
    vault_id ${id} NOT NULL, file_id ${id} NOT NULL, rev ${int} NOT NULL,
    meta ${text} NOT NULL, created_at ${int} NOT NULL, superseded_at ${int},
    PRIMARY KEY (vault_id, file_id, rev)
  ) ${table}`);
  await db.run(`CREATE TABLE IF NOT EXISTS version_chunks (
    vault_id ${id} NOT NULL, file_id ${id} NOT NULL, rev ${int} NOT NULL, chunk_id ${id} NOT NULL,
    PRIMARY KEY (vault_id, chunk_id, file_id, rev),
    FOREIGN KEY (vault_id, file_id, rev) REFERENCES versions (vault_id, file_id, rev) ON DELETE CASCADE
  ) ${keyed}`);
  // MySQL creates this one by itself for the foreign key.
  if (db.kind !== 'mysql') {
    await db.run('CREATE INDEX IF NOT EXISTS version_chunks_version ON version_chunks (vault_id, file_id, rev)');
  }
  await db.run(`CREATE TABLE IF NOT EXISTS chunks (
    vault_id ${id} NOT NULL, id ${id} NOT NULL, size ${int} NOT NULL, touched_at ${int} NOT NULL,
    PRIMARY KEY (vault_id, id),
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${keyed}`);
}
