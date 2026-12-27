import { randomBytes } from 'node:crypto';
import { mkdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

/** Pages that differ from server to server, because they name its operator. Name → text of the link to it. */
export const LEGAL_PAGES = { imprint: 'Legal notice', privacy: 'Privacy' } as const;
export type LegalPage = keyof typeof LEGAL_PAGES;
export const LEGAL_PAGE_NAMES = Object.keys(LEGAL_PAGES) as LegalPage[];

/** The operator's own pages, as `<name>.html` in a folder. They are changed on the admin page, or right there. */
export class LegalPages {
  readonly #dir: string;
  constructor(dir: string) {
    this.#dir = dir;
  }

  #file(name: LegalPage): string {
    return join(this.#dir, `${name}.html`);
  }

  /** Another value means that a page has changed, or can be read again. */
  version(): string {
    return LEGAL_PAGE_NAMES.map((name) => {
      try {
        const stats = statSync(this.#file(name), { throwIfNoEntry: false });
        return stats ? `${stats.ino}.${stats.size}.${stats.mtimeMs}.${stats.ctimeMs}` : '';
      } catch (error) {
        return (error as NodeJS.ErrnoException).code;
      }
    }).join();
  }

  read(name: LegalPage): Buffer | undefined {
    try {
      return readFileSync(this.#file(name));
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') return undefined;
      throw error;
    }
  }

  /** Without any text, there is no such page. */
  write(name: LegalPage, html: string): void {
    const file = this.#file(name);
    if (!html.trim()) return rmSync(file, { force: true });
    mkdirSync(this.#dir, { recursive: true });
    // In one step, so that nobody gets half a page, and a full disk does not cost the old one.
    const temp = `${file}.${randomBytes(6).toString('hex')}.tmp`;
    try {
      writeFileSync(temp, html);
      renameSync(temp, file);
    } catch (error) {
      rmSync(temp, { force: true });
      throw error;
    }
  }
}
