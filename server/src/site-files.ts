import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

/**
 * Reads the homepage from the folder `site`, as path → content in base64.
 * In the bundled server, build.mjs replaces this module with one that contains the files.
 */
export function readSiteFiles(): Record<string, string> {
  const dir = join(import.meta.dirname, '..', 'site');
  const files: Record<string, string> = {};
  for (const entry of readdirSync(dir, { recursive: true, withFileTypes: true })) {
    if (!entry.isFile()) continue;
    const file = join(entry.parentPath, entry.name);
    files[file.slice(dir.length).replaceAll('\\', '/')] = readFileSync(file, 'base64');
  }
  return files;
}
