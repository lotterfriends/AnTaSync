import { appendFileSync, mkdirSync, renameSync, statSync } from 'node:fs';
import { open } from 'node:fs/promises';
import { dirname } from 'node:path';
import { format } from 'node:util';

const MAX_ENTRIES = 500;
const MAX_TEXT = 10_000;
const MAX_READ = 512 * 1024;
const LEVELS = { log: 'info', warn: 'warn', error: 'error' } as const;

type Level = 'info' | 'warn' | 'error';

export interface LogEntry {
  /** ISO 8601. */
  time: string;
  /** Unknown for lines of a file that an older server wrote. */
  level: Level | null;
  text: string;
}

export interface Log {
  /** Whether the messages outlast a restart. */
  isKept: boolean;
  /** The latest messages, the oldest of them first. */
  read(): Promise<LogEntry[]>;
}

/**
 * Remembers what goes to the console, for the admin page. With `file`, also writes it there, for web hosts that do not show
 * the console. A file that has grown beyond `maxBytes` is put aside as `<file>.1` first.
 */
export function keepLog(file?: string, maxBytes = 5 * 1024 * 1024): Log {
  const recent: LogEntry[] = [];
  if (file) {
    mkdirSync(dirname(file), { recursive: true });
    // Fails now rather than at the first message, if the file cannot be written.
    appendFileSync(file, '', { mode: 0o600 });
  }
  const originalError = console.error.bind(console);

  function add(level: Level, text: string): void {
    const time = new Date().toISOString();
    if (!file) {
      recent.push({ time, level, text: text.slice(0, MAX_TEXT) });
      if (recent.length > MAX_ENTRIES) recent.shift();
      return;
    }
    try {
      if (statSync(file, { throwIfNoEntry: false })?.size! > maxBytes) renameSync(file, `${file}.1`);
      appendFileSync(file, `${time} ${level.toUpperCase()} ${text}\n`, { mode: 0o600 });
    } catch (error) {
      originalError('Could not write the log file:', error);
    }
  }

  for (const method of ['log', 'warn', 'error'] as const) {
    const original = console[method].bind(console);
    console[method] = (...args: unknown[]): void => {
      original(...args);
      const text = format(...args);
      add(levelOf(text) ?? LEVELS[method], text);
    };
  }
  // Node.js itself reports what makes the server crash, but not through `console`.
  process.on('uncaughtExceptionMonitor', (error) => add('error', format('The server crashed:', error)));

  return {
    isKept: file !== undefined,
    // From the file each time, because a web host may run the server in more than one process.
    read: async () => (file ? readLogFile(file) : [...recent]),
  };
}

/** Node.js reports all of its warnings as errors, among them at every start that SQLite is new. */
function levelOf(text: string): Level | undefined {
  const warning = /^\(node:\d+\) (?:\[\w+\] )?(\w+)/.exec(text);
  return warning ? (warning[1] === 'ExperimentalWarning' ? 'info' : 'warn') : undefined;
}

async function readLogFile(file: string): Promise<LogEntry[]> {
  const current = await readEnd(file, MAX_READ);
  const older = await readEnd(`${file}.1`, MAX_READ - current.length);
  const entries: LogEntry[] = [];
  for (const line of Buffer.concat([older, current]).toString('utf8').trimEnd().split('\n')) {
    const match = /^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z) (?:(INFO|WARN|ERROR) )?(.*)$/.exec(line);
    if (match) {
      const level = (match[2]?.toLowerCase() ?? null) as LogEntry['level'];
      entries.push({ time: match[1]!, level, text: match[3]! });
    } else if (entries.length > 0) {
      // Such as the lines below an error, which tell where it happened.
      entries.at(-1)!.text += `\n${line}`;
    }
  }
  return entries.slice(-MAX_ENTRIES).map((entry) => ({ ...entry, text: entry.text.slice(0, MAX_TEXT) }));
}

/** The last bytes of a file, or none if it does not exist. */
async function readEnd(file: string, maxBytes: number): Promise<Buffer> {
  let handle;
  try {
    handle = await open(file);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') return Buffer.alloc(0);
    throw error;
  }
  try {
    const { size } = await handle.stat();
    const length = Math.min(size, maxBytes);
    const { buffer, bytesRead } = await handle.read(Buffer.alloc(length), 0, length, size - length);
    return buffer.subarray(0, bytesRead);
  } finally {
    await handle.close();
  }
}
