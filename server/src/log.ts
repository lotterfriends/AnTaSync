import { appendFileSync, mkdirSync, renameSync, statSync } from 'node:fs';
import { dirname } from 'node:path';
import { format } from 'node:util';

/**
 * Also writes everything that goes to the console into `file`, for web hosts that do not show the console. A file that
 * has grown beyond `maxBytes` is put aside as `<file>.1` first.
 */
export function logToFile(file: string, maxBytes = 5 * 1024 * 1024): void {
  mkdirSync(dirname(file), { recursive: true });
  // Fails now rather than at the first message, if the file cannot be written.
  appendFileSync(file, '', { mode: 0o600 });
  for (const level of ['log', 'warn', 'error'] as const) {
    const original = console[level].bind(console);
    console[level] = (...args: unknown[]): void => {
      original(...args);
      try {
        if (statSync(file, { throwIfNoEntry: false })?.size! > maxBytes) renameSync(file, `${file}.1`);
        appendFileSync(file, `${new Date().toISOString()} ${format(...args)}\n`, { mode: 0o600 });
      } catch (error) {
        original('Could not write the log file:', error);
      }
    };
  }
}
