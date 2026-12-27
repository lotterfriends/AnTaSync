import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';

export type Value = string | number | Buffer | null;
export type Row = Record<string, unknown>;

/** Runs SQL with `?` as placeholder, in the part of the language that all three databases share. */
export interface Queries {
  all(sql: string, ...values: Value[]): Promise<Row[]>;
  /** Returns the number of rows that were changed, or matched in case of an update. */
  run(sql: string, ...values: Value[]): Promise<number>;
}

export interface Database extends Queries {
  readonly kind: 'sqlite' | 'postgres' | 'mysql';
  /** Runs `work` as a whole or not at all. May run it again after a deadlock. */
  transaction<T>(work: (tx: Queries) => Promise<T>): Promise<T>;
  close(): Promise<void>;
}

/** Opens the database at `url` (`postgres://` or `mysql://`), or the SQLite file in the data folder. */
export async function openDatabase(url: string | undefined, dataDir: string): Promise<Database> {
  if (!url) return openSqlite(join(dataDir, 'antasync.db'));
  const { protocol } = new URL(url);
  if (protocol === 'postgres:' || protocol === 'postgresql:') return openPostgres(url);
  if (protocol === 'mysql:' || protocol === 'mariadb:') return openMysql(url.replace(/^mariadb:/, 'mysql:'));
  throw new Error(`Unknown kind of database: ${protocol}//`);
}

async function withRetry<T>(isDeadlock: (error: unknown) => boolean, attempt: () => Promise<T>): Promise<T> {
  for (let left = 4; ; left--) {
    try {
      return await attempt();
    } catch (error) {
      if (left === 0 || !isDeadlock(error)) throw error;
    }
  }
}

const codeOf = (error: unknown): unknown => (error as { code?: unknown }).code;

// --- SQLite -----------------------------------------------------------------------------------

function openSqlite(path: string): Database {
  const db = new DatabaseSync(path);
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = FULL;
    PRAGMA foreign_keys = ON;
    PRAGMA secure_delete = ON;
    PRAGMA busy_timeout = 5000;
  `);
  const direct: Queries = {
    all: async (sql, ...values) => db.prepare(sql).all(...values),
    run: async (sql, ...values) => Number(db.prepare(sql).run(...values).changes),
  };
  // There is only one connection. Taking turns keeps other queries out of a running transaction.
  let last: Promise<unknown> = Promise.resolve();
  const inTurn = <T>(work: () => Promise<T>): Promise<T> => {
    const result = last.then(work);
    last = result.catch(() => {});
    return result;
  };
  return {
    kind: 'sqlite',
    all: (sql, ...values) => inTurn(() => direct.all(sql, ...values)),
    run: (sql, ...values) => inTurn(() => direct.run(sql, ...values)),
    transaction: (work) =>
      inTurn(async () => {
        db.exec('BEGIN IMMEDIATE');
        try {
          const result = await work(direct);
          db.exec('COMMIT');
          return result;
        } catch (error) {
          db.exec('ROLLBACK');
          throw error;
        }
      }),
    close: () => inTurn(async () => db.close()),
  };
}

// --- PostgreSQL -------------------------------------------------------------------------------

async function openPostgres(url: string): Promise<Database> {
  const { default: pg } = await import('pg');
  const pool = new pg.Pool({ connectionString: url, connectionTimeoutMillis: 10_000 });
  // A connection that breaks while idle is replaced by the pool. Without a listener it would end the process.
  pool.on('error', (error) => console.error('Database connection lost:', error.message));
  pool.on('connect', (client) => client.on('error', () => {}));

  const numbered = (sql: string): string => {
    let n = 0;
    return sql.replaceAll('?', () => `$${++n}`);
  };
  const queries = (source: Pick<InstanceType<typeof pg.Pool>, 'query'>): Queries => ({
    all: async (sql, ...values) => (await source.query<Row>(numbered(sql), values)).rows,
    run: async (sql, ...values) => (await source.query(numbered(sql), values)).rowCount ?? 0,
  });
  const isDeadlock = (error: unknown): boolean => codeOf(error) === '40P01' || codeOf(error) === '40001';
  return {
    kind: 'postgres',
    ...queries(pool),
    transaction: (work) =>
      withRetry(isDeadlock, async () => {
        const client = await pool.connect();
        let broken = false;
        try {
          await client.query('BEGIN ISOLATION LEVEL READ COMMITTED');
          const result = await work(queries(client));
          await client.query('COMMIT');
          return result;
        } catch (error) {
          await client.query('ROLLBACK').catch(() => (broken = true));
          throw error;
        } finally {
          client.release(broken);
        }
      }),
    close: () => pool.end(),
  };
}

// --- MySQL and MariaDB ------------------------------------------------------------------------

const LOOPBACK = new Set(['localhost', '127.0.0.1', '[::1]']);

async function openMysql(url: string): Promise<Database> {
  const { createPool } = await import('mysql2/promise');
  // FOUND_ROWS: an update counts the rows it matched, even if nothing in them changed.
  const pool = createPool({
    uri: url,
    flags: ['FOUND_ROWS'],
    connectTimeout: 10_000,
    // MySQL 8 sends the key that protects the password when logging in without TLS. An attacker on the network could
    // replace it, so for other hosts it takes TLS or this option in the URL.
    ...(LOOPBACK.has(new URL(url).hostname) && { allowPublicKeyRetrieval: true }),
  });

  const queries = (source: Pick<typeof pool, 'query'>): Queries => ({
    all: async (sql, ...values) => (await source.query(sql, values))[0] as Row[],
    run: async (sql, ...values) => ((await source.query(sql, values))[0] as { affectedRows: number }).affectedRows,
  });
  return {
    kind: 'mysql',
    ...queries(pool),
    transaction: (work) =>
      withRetry(
        (error) => codeOf(error) === 'ER_LOCK_DEADLOCK',
        async () => {
          const connection = await pool.getConnection();
          let broken = false;
          try {
            await connection.query('SET TRANSACTION ISOLATION LEVEL READ COMMITTED');
            await connection.beginTransaction();
            const result = await work(queries(connection));
            await connection.commit();
            return result;
          } catch (error) {
            await connection.rollback().catch(() => (broken = true));
            throw error;
          } finally {
            if (broken) connection.destroy();
            else connection.release();
          }
        },
      ),
    close: () => pool.end(),
  };
}
