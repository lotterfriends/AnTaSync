import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, beforeEach, test } from 'node:test';
import { keepLog } from '../src/log.ts';

const { log, warn, error } = console;
let dir: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'antasync-log-'));
  // The messages of these tests do not have to show up.
  console.log = console.warn = console.error = () => {};
});
afterEach(() => {
  Object.assign(console, { log, warn, error });
  process.removeAllListeners('uncaughtExceptionMonitor');
  rmSync(dir, { recursive: true });
});

test('without a file, the latest messages are remembered', async () => {
  const kept = keepLog();
  assert.deepEqual(await kept.read(), []);
  console.log('Hello %s', 'world');
  console.error('Failed:', new Error('oops'));
  const [first, second] = await kept.read();
  assert.deepEqual([first!.level, first!.text], ['info', 'Hello world']);
  assert.equal(second!.level, 'error');
  assert.match(second!.text, /^Failed: Error: oops\n +at /);
  console.error('(node:12) ExperimentalWarning: SQLite is an experimental feature');
  console.error('(node:12) [DEP0001] DeprecationWarning: old');
  assert.deepEqual((await kept.read()).slice(2).map(({ level }) => level), ['info', 'warn']);
  for (let i = 0; i < 600; i++) console.warn(`${i}`);
  const entries = await kept.read();
  assert.deepEqual([entries.length, entries[0]!.text, entries.at(-1)!.text, kept.isKept], [500, '100', '599', false]);
});

test('with a file, messages outlast a restart and the change to a new file', async () => {
  const file = join(dir, 'logs', 'server.log');
  keepLog(file);
  console.warn('Two\nlines');
  const kept = keepLog(file, 10);
  assert.deepEqual((await kept.read()).map(({ level, text }) => [level, text]), [['warn', 'Two\nlines']]);

  // An older server did not write the level. This is also what the time in front of a message looks like.
  writeFileSync(file, '2026-12-26T10:00:00.000Z Old message\n');
  Object.assign(console, { log: () => {} });
  const again = keepLog(file, 10);
  console.log('New');
  assert.equal(readFileSync(`${file}.1`, 'utf8'), '2026-12-26T10:00:00.000Z Old message\n');
  const entries = await again.read();
  assert.deepEqual(entries.map(({ level, text }) => [level, text]), [[null, 'Old message'], ['info', 'New']]);
  assert.equal(entries[0]!.time, '2026-12-26T10:00:00.000Z');
});

test('only the end of a long file is read', async () => {
  const file = join(dir, 'server.log');
  writeFileSync(file, `2026-12-26T10:00:00.000Z INFO ${'ä'.repeat(400_000)}\n2026-12-26T10:00:01.000Z ERROR Last\n`);
  assert.deepEqual((await keepLog(file).read()).map(({ text }) => text), ['Last']);
});
