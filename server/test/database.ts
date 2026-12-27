import { randomBytes } from 'node:crypto';

export interface TestDatabase {
  /** For `Store.open`. Undefined stands for SQLite. */
  url: string | undefined;
  drop(): Promise<void>;
}

/**
 * A new database on the server of `TEST_DATABASE_URL`. A database belongs to one data folder, and test files run at the same
 * time, so only one of them can use the database that is named there.
 */
export async function createTestDatabase(): Promise<TestDatabase> {
  const server = process.env['TEST_DATABASE_URL'];
  if (!server) return { url: undefined, drop: async () => {} };
  const name = `antasync_${randomBytes(6).toString('hex')}`;
  await run(server, `CREATE DATABASE ${name}`);
  const url = new URL(server);
  url.pathname = `/${name}`;
  return { url: url.href, drop: () => run(server, `DROP DATABASE ${name}`) };
}

async function run(url: string, sql: string): Promise<void> {
  if (url.startsWith('postgres')) {
    const { default: pg } = await import('pg');
    const client = new pg.Client({ connectionString: url });
    await client.connect();
    await client.query(sql);
    await client.end();
  } else {
    const { createConnection } = await import('mysql2/promise');
    const connection = await createConnection({ uri: url.replace(/^mariadb:/, 'mysql:'), allowPublicKeyRetrieval: true });
    await connection.query(sql);
    await connection.end();
  }
}
