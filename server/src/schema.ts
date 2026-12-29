import type { Database } from './database.ts';

/** Raise it with every change of the tables, and add the step from the version before to `createSchema`. */
const SCHEMA_VERSION = 11;

const DIALECTS = {
  sqlite: { id: 'TEXT', hash: 'BLOB', int: 'INTEGER', text: 'TEXT', words: 'TEXT', table: 'STRICT', keyed: 'STRICT, WITHOUT ROWID' },
  postgres: { id: 'TEXT', hash: 'BYTEA', int: 'BIGINT', text: 'TEXT', words: 'TEXT', table: '', keyed: '' },
  mysql: {
    // Ids are case-sensitive, and MySQL only indexes text of limited length.
    id: 'VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin',
    hash: 'BINARY(32)',
    int: 'BIGINT',
    text: 'LONGTEXT CHARACTER SET ascii COLLATE ascii_bin',
    // What people type.
    words: 'TEXT CHARACTER SET utf8mb4',
    table: 'ENGINE = InnoDB',
    keyed: 'ENGINE = InnoDB',
  },
};

export async function createSchema(db: Database): Promise<void> {
  const { id, hash, int, text, words, table, keyed } = DIALECTS[db.kind];
  await db.run(`CREATE TABLE IF NOT EXISTS info (name ${id} PRIMARY KEY, value ${id} NOT NULL) ${keyed}`);
  const [stored] = await db.all("SELECT value FROM info WHERE name = 'schema'");
  const before = Number(stored?.['value'] ?? 0);
  if (before > SCHEMA_VERSION) {
    throw new Error('It was already used by a newer version of the server. Please update this one.');
  }
  await db.run(`CREATE TABLE IF NOT EXISTS vaults (
    id ${id} PRIMARY KEY, seq ${int} NOT NULL DEFAULT 0, created_at ${int} NOT NULL
  ) ${table}`);
  // Version 2: how many bytes the vault may take up. NULL stands for the default of the server, 0 for no limit. Whether
  // the column is there is looked up, because a new table does not have it either, and a server may stop halfway.
  if (before < 2 && !(await hasColumn(db, 'vaults', 'quota'))) await db.run(`ALTER TABLE vaults ADD COLUMN quota ${int}`);
  // Version 3: whether the operator lets the vault in, and whom it belongs to. Vaults from before stay in.
  if (before < 3) {
    const columns = { approved: `${int} NOT NULL DEFAULT 1`, name: words, email: words, address: words };
    for (const [column, type] of Object.entries(columns)) {
      if (!(await hasColumn(db, 'vaults', column))) await db.run(`ALTER TABLE vaults ADD COLUMN ${column} ${type}`);
    }
  }
  // Version 4: when the user confirmed the email address by signing in with it.
  if (before < 4 && !(await hasColumn(db, 'vaults', 'email_confirmed'))) {
    await db.run(`ALTER TABLE vaults ADD COLUMN email_confirmed ${int}`);
  }
  // Version 8: a shared folder is a vault of its own without devices. It belongs to the vault that pays for its room.
  if (before < 8 && !(await hasColumn(db, 'vaults', 'owner_id'))) await db.run(`ALTER TABLE vaults ADD COLUMN owner_id ${id}`);
  await db.run(`CREATE TABLE IF NOT EXISTS devices (
    id ${id} PRIMARY KEY, vault_id ${id} NOT NULL, token_hash ${hash} NOT NULL UNIQUE, enc_name ${text} NOT NULL,
    created_at ${int} NOT NULL, last_seen ${int} NOT NULL,
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${table}`);
  // Version 11: a row can also be the key of a program. It is good for `api_access`, and until `expires_at` if that is not NULL.
  // `created_by` is the id of the device that created it, or `browser:` and that of the browser.
  if (before < 11) {
    for (const [column, type] of Object.entries({ api_access: id, expires_at: int, created_by: id })) {
      if (!(await hasColumn(db, 'devices', column))) await db.run(`ALTER TABLE devices ADD COLUMN ${column} ${type}`);
    }
  }
  await db.run(`CREATE TABLE IF NOT EXISTS invites (
    token_hash ${hash} PRIMARY KEY, vault_id ${id} NOT NULL, expires_at ${int} NOT NULL,
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${table}`);
  await db.run(`CREATE TABLE IF NOT EXISTS files (
    vault_id ${id} NOT NULL, file_id ${id} NOT NULL, rev ${int} NOT NULL, seq ${int} NOT NULL,
    PRIMARY KEY (vault_id, file_id), UNIQUE (vault_id, seq),
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${keyed}`);
  // Version 6: whether older versions of the file are kept.
  if (before < 6 && !(await hasColumn(db, 'files', 'versioned'))) {
    await db.run(`ALTER TABLE files ADD COLUMN versioned ${int} NOT NULL DEFAULT 1`);
  }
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
  // Version 9: links for downloads. `id` is the hash of the token that whoever has the link shows. `content` is only
  // readable with the link, `info` only for the vault. `expires_at` is NULL for a link without an end.
  await db.run(`CREATE TABLE IF NOT EXISTS shares (
    id ${id} PRIMARY KEY, vault_id ${id} NOT NULL, info ${text} NOT NULL, content ${text} NOT NULL,
    created_at ${int} NOT NULL, expires_at ${int},
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${table}`);
  await db.run(`CREATE TABLE IF NOT EXISTS share_chunks (
    vault_id ${id} NOT NULL, chunk_id ${id} NOT NULL, share_id ${id} NOT NULL,
    PRIMARY KEY (vault_id, chunk_id, share_id),
    FOREIGN KEY (share_id) REFERENCES shares (id) ON DELETE CASCADE
  ) ${keyed}`);
  if (db.kind !== 'mysql') await db.run('CREATE INDEX IF NOT EXISTS share_chunks_share ON share_chunks (share_id)');
  // Which run of the server made the commits from `first_seq` on. See `Store.changes`.
  await db.run(`CREATE TABLE IF NOT EXISTS epochs (
    vault_id ${id} NOT NULL, id ${id} NOT NULL, first_seq ${int} NOT NULL,
    PRIMARY KEY (vault_id, id), UNIQUE (vault_id, first_seq),
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${keyed}`);
  // Vaults that are gone, but may have left chunk files behind.
  await db.run(`CREATE TABLE IF NOT EXISTS deleted_vaults (id ${id} PRIMARY KEY) ${keyed}`);
  // The passkeys of the operator. `id` is the hash of the id that the browser uses, which can be longer than a key may be.
  await db.run(`CREATE TABLE IF NOT EXISTS passkeys (
    id ${id} PRIMARY KEY, credential_id ${text} NOT NULL, public_key ${text} NOT NULL, origin ${text} NOT NULL,
    mac ${id} NOT NULL, name ${words}, created_at ${int} NOT NULL, last_used ${int}
  ) ${table}`);
  // Version 10: how users sign in on their page. `key_hash` is that of the login key, which belongs to the recovery key.
  // `otp_used` is the time step of the last code. The operator can reset all that, which starts another `round`.
  await db.run(`CREATE TABLE IF NOT EXISTS logins (
    vault_id ${id} PRIMARY KEY, key_hash ${id}, otp_secret ${id}, otp_used ${int} NOT NULL DEFAULT 0,
    round ${int} NOT NULL DEFAULT 0,
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${table}`);
  await db.run(`CREATE TABLE IF NOT EXISTS user_passkeys (
    id ${id} PRIMARY KEY, vault_id ${id} NOT NULL, credential_id ${text} NOT NULL, public_key ${text} NOT NULL,
    origin ${text} NOT NULL, name ${words}, created_at ${int} NOT NULL, last_used ${int},
    FOREIGN KEY (vault_id) REFERENCES logins (vault_id)
  ) ${table}`);
  // Browsers in which a user is signed in. `unlock_key` opens the recovery key that the browser keeps, and is NULL if the
  // browser is not to be remembered. `enc_name` is empty until the browser has the recovery key.
  await db.run(`CREATE TABLE IF NOT EXISTS browsers (
    id ${id} PRIMARY KEY, vault_id ${id} NOT NULL, token_hash ${hash} NOT NULL UNIQUE, unlock_key ${id}, enc_name ${text} NOT NULL,
    created_at ${int} NOT NULL, last_seen ${int} NOT NULL, expires_at ${int} NOT NULL,
    FOREIGN KEY (vault_id) REFERENCES logins (vault_id)
  ) ${table}`);
  // Codes that were sent by email. `id` is the hash of the request, which only the browser that asked knows.
  await db.run(`CREATE TABLE IF NOT EXISTS email_codes (
    id ${id} PRIMARY KEY, email_hash ${id} NOT NULL, code_hash ${id} NOT NULL, tries ${int} NOT NULL, sent_at ${int} NOT NULL
  ) ${table}`);
  // Version 5: people the operator invited, who have not created their vault yet.
  await db.run(`CREATE TABLE IF NOT EXISTS invitations (
    id ${id} PRIMARY KEY, code_hash ${id} NOT NULL UNIQUE, email ${words} NOT NULL, name ${words} NOT NULL, quota ${int},
    created_at ${int} NOT NULL, expires_at ${int} NOT NULL
  ) ${table}`);
  // The vaults that take part in a shared folder, the owner included. `active` is 0 until the owner has let someone in who
  // was invited by email. Texts that do not apply are empty.
  await db.run(`CREATE TABLE IF NOT EXISTS folder_members (
    folder_id ${id} NOT NULL, vault_id ${id} NOT NULL, member_id ${id} NOT NULL UNIQUE, active ${int} NOT NULL,
    sealed ${text} NOT NULL, enc_name ${text} NOT NULL, public_key ${text} NOT NULL, grant_box ${text} NOT NULL,
    email ${words} NOT NULL, created_at ${int} NOT NULL,
    PRIMARY KEY (folder_id, vault_id),
    FOREIGN KEY (folder_id) REFERENCES vaults (id),
    FOREIGN KEY (vault_id) REFERENCES vaults (id)
  ) ${table}`);
  // Links and emails that let others into a shared folder. `box` is empty for an email.
  await db.run(`CREATE TABLE IF NOT EXISTS folder_invites (
    id ${id} PRIMARY KEY, folder_id ${id} NOT NULL, token_hash ${id} NOT NULL UNIQUE, box ${text} NOT NULL,
    email ${words} NOT NULL, created_at ${int} NOT NULL, expires_at ${int} NOT NULL,
    FOREIGN KEY (folder_id) REFERENCES vaults (id)
  ) ${table}`);
  // What the operator entered on the admin page, as JSON. It may be longer than a value in `info`.
  await db.run(`CREATE TABLE IF NOT EXISTS settings (name ${id} PRIMARY KEY, value ${words} NOT NULL) ${table}`);
  if (!stored) await db.run("INSERT INTO info (name, value) VALUES ('schema', ?)", String(SCHEMA_VERSION));
  else if (before < SCHEMA_VERSION) {
    await db.run("UPDATE info SET value = ? WHERE name = 'schema'", String(SCHEMA_VERSION));
  }
}

async function hasColumn(db: Database, table: string, column: string): Promise<boolean> {
  const found =
    db.kind === 'sqlite'
      ? await db.all('SELECT 1 FROM pragma_table_info(?) WHERE name = ?', table, column)
      : await db.all(
          `SELECT 1 FROM information_schema.columns WHERE table_name = ? AND column_name = ?
           AND table_schema = ${db.kind === 'mysql' ? 'DATABASE()' : 'current_schema()'}`,
          table,
          column,
        );
  return found.length > 0;
}
