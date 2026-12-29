import { createHash } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { extname } from 'node:path';
import { gzipSync } from 'node:zlib';
import { LEGAL_PAGE_NAMES, LEGAL_PAGES, type LegalPages } from './legal.ts';
import { readSiteFiles } from './site-files.ts';

const TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.json': 'application/json',
  // Shown instead of downloaded, like the other text.
  '.py': 'text/plain; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.txt': 'text/plain; charset=utf-8',
  '.png': 'image/png',
  '.webp': 'image/webp',
  '.woff2': 'font/woff2',
};
const COMPRESSED = new Set(['.png', '.webp', '.woff2']);

const SECURITY_HEADERS = {
  'content-security-policy':
    "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; font-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  'referrer-policy': 'no-referrer',
  'x-content-type-options': 'nosniff',
};

/** Pictures that the browser has decrypted itself have an address with `blob:`. */
const ACCOUNT_POLICY = SECURITY_HEADERS['content-security-policy'].replace("img-src 'self'", "img-src 'self' blob:");

/**
 * The operator's own pages only need styles. Without scripts, someone who got into the admin page cannot use them to get at
 * the recovery keys that users enter at /account.
 */
const LEGAL_POLICY = SECURITY_HEADERS['content-security-policy']
  .replace("script-src 'self'", "script-src 'none'")
  .replace("connect-src 'self'", "connect-src 'none'");

/** Answers the request if `path` belongs to the homepage. Returns false if it does not. */
export type Site = (req: IncomingMessage, res: ServerResponse, path: string) => boolean;

/** The page behind links for downloads, and what the pages other than the homepage share. Links always have to work. */
const isAlwaysShown = (path: string): boolean =>
  path.startsWith('/share/') ||
  path.startsWith('/ui/') ||
  path === '/account/vault.js' ||
  path === '/icon.svg' ||
  path === '/manage.css' ||
  path.startsWith('/fonts/');

interface SiteFile {
  body: Buffer;
  gzip: Buffer | undefined;
  headers: Record<string, string> & { etag: string };
}

function prepare(path: string, body: Buffer, policy: string = SECURITY_HEADERS['content-security-policy']): SiteFile {
  const extension = extname(path);
  const compressible = !COMPRESSED.has(extension);
  const headers = {
    ...SECURITY_HEADERS,
    'content-security-policy': policy,
    'content-type': TYPES[extension] ?? 'application/octet-stream',
    // Pages and styles have to match, so they are checked on every visit. Fonts and images hardly ever change.
    'cache-control': compressible ? 'no-cache' : 'public, max-age=86400',
    etag: `W/"${createHash('sha256').update(body).digest('base64url').slice(0, 22)}"`,
    ...(compressible && { vary: 'accept-encoding' }),
  };
  return { body, gzip: compressible ? gzipSync(body) : undefined, headers };
}

const addressOf = (path: string): string => path.replace(/\/index\.html$/, '/');
/** Pages with links to the legal pages. */
const LINKING_PAGES = ['/index.html', '/share/index.html'];
const LEGAL_PATHS = new Set([...LINKING_PAGES.map(addressOf), ...LEGAL_PAGE_NAMES.map((name) => `/${name}.html`)]);

/** The homepage and the page for downloads link to those of the operator's `legal` pages that exist. */
export function loadSite(legal: LegalPages, show = { homepage: true, admin: false, account: false }): Site {
  const contents = new Map<string, Buffer>();
  for (const [path, base64] of Object.entries(readSiteFiles())) {
    // People who were invited come to /join/, and those a folder was shared with to /folder/.
    const shown =
      isAlwaysShown(path) ||
      (path.startsWith('/admin/') || path.startsWith('/join/')
        ? show.admin
        : path.startsWith('/account/')
          ? show.account
          : path.startsWith('/docs/')
            ? show.homepage || show.account
            : show.homepage || (path.startsWith('/folder/') && (show.admin || show.account)));
    if (shown) contents.set(path, Buffer.from(base64, 'base64'));
  }

  const files = new Map(
    [...contents].map(([path, body]) => [
      addressOf(path),
      prepare(path, body, path === '/account/index.html' ? ACCOUNT_POLICY : undefined),
    ]),
  );

  let legalVersion: string | undefined;
  let legalProblem: string | undefined;
  /** Follows changes to the legal pages, also those by another process of the server or in the folder itself. */
  function updateLegalPages(): void {
    const version = legal.version();
    if (version === legalVersion) return;
    let problem: string | undefined;
    let links = '';
    for (const name of LEGAL_PAGE_NAMES) {
      const path = `/${name}.html`;
      try {
        const page = legal.read(name);
        if (page) files.set(path, prepare(path, page, LEGAL_POLICY));
        else files.delete(path);
      } catch (error) {
        // What was read before stays.
        problem = (error as Error).message;
      }
      if (files.has(path)) links += `<a href="${path}">${LEGAL_PAGES[name]}</a>`;
    }
    const account = show.account ? '<a href="/account/">Sign in</a>' : '';
    for (const path of LINKING_PAGES) {
      const page = contents.get(path)!.toString('utf8');
      const linked = page.replace('<!-- legal pages -->', links).replace('<!-- account -->', account);
      files.set(addressOf(path), prepare(path, Buffer.from(linked)));
    }
    // After a problem, the next visit tries again, but does not report the same once more.
    if (problem && problem !== legalProblem) console.error('Could not read a legal page:', problem);
    legalProblem = problem;
    legalVersion = problem ? undefined : version;
  }
  if (show.homepage) updateLegalPages();

  return (req, res, path) => {
    if (show.homepage && LEGAL_PATHS.has(path)) updateLegalPages();
    if (!path.endsWith('/') && files.has(`${path}/`) && req.method === 'GET') {
      res.writeHead(302, { location: `${path}/` }).end();
      return true;
    }
    const file = files.get(path);
    if (!file || (req.method !== 'GET' && req.method !== 'HEAD')) return false;
    if (req.headers['if-none-match']?.includes(file.headers.etag)) {
      res.writeHead(304, file.headers).end();
      return true;
    }
    const gzip = /\bgzip\b/.test(String(req.headers['accept-encoding'] ?? '')) ? file.gzip : undefined;
    const body = gzip ?? file.body;
    res.writeHead(200, { ...file.headers, 'content-length': body.length, ...(gzip && { 'content-encoding': 'gzip' }) });
    res.end(req.method === 'HEAD' ? undefined : body);
    return true;
  };
}
