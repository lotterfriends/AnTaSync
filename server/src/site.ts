import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { extname, join } from 'node:path';
import { gzipSync } from 'node:zlib';
import { readSiteFiles } from './site-files.ts';

const TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.txt': 'text/plain; charset=utf-8',
  '.png': 'image/png',
  '.webp': 'image/webp',
  '.woff2': 'font/woff2',
};
const COMPRESSED = new Set(['.png', '.webp', '.woff2']);

/** Pages that differ from server to server, because they name its operator. Path → text of the link to it. */
const LEGAL_PAGES = { '/imprint.html': 'Legal notice', '/privacy.html': 'Privacy' };

const SECURITY_HEADERS = {
  'content-security-policy':
    "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; font-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  'referrer-policy': 'no-referrer',
  'x-content-type-options': 'nosniff',
};

/** Pictures that the browser has decrypted itself have an address with `blob:`. */
const ACCOUNT_POLICY = SECURITY_HEADERS['content-security-policy'].replace("img-src 'self'", "img-src 'self' blob:");

/** Answers the request if `path` belongs to the homepage. Returns false if it does not. */
export type Site = (req: IncomingMessage, res: ServerResponse, path: string) => boolean;

function readIfExists(file: string): Buffer | undefined {
  try {
    return readFileSync(file);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') return undefined;
    throw error;
  }
}

/** The page behind links for downloads, and what all the pages other than the homepage need. Links always have to work. */
const isAlwaysShown = (path: string): boolean =>
  path.startsWith('/share/') ||
  path === '/account/vault.js' ||
  path === '/icon.svg' ||
  path === '/manage.css' ||
  path.startsWith('/fonts/');

/** The operator's own legal pages come from `legalDir`. The homepage and the page for downloads link to those that exist. */
export function loadSite(legalDir: string, show = { homepage: true, admin: false, account: false }): Site {
  const contents = new Map<string, Buffer>();
  for (const [path, base64] of Object.entries(readSiteFiles())) {
    // People who were invited come to /join/, and those a folder was shared with to /folder/.
    const shown =
      isAlwaysShown(path) ||
      (path.startsWith('/admin/') || path.startsWith('/join/')
        ? show.admin
        : path.startsWith('/account/')
          ? show.account
          : show.homepage || (path.startsWith('/folder/') && (show.admin || show.account)));
    if (shown) contents.set(path, Buffer.from(base64, 'base64'));
  }
  if (show.homepage) {
    let links = '';
    for (const [path, label] of Object.entries(LEGAL_PAGES)) {
      const page = readIfExists(join(legalDir, path));
      if (!page) continue;
      contents.set(path, page);
      links += `<a href="${path}">${label}</a>`;
    }
    for (const path of ['/index.html', '/share/index.html']) {
      const page = contents.get(path)!.toString('utf8');
      contents.set(path, Buffer.from(page.replace('<!-- legal pages -->', links).replace('<!-- account -->', show.account ? '<a href="/account/">Sign in</a>' : '')));
    }
  }

  const files = new Map(
    [...contents].map(([path, body]) => {
      const extension = extname(path);
      const compressible = !COMPRESSED.has(extension);
      const headers = {
        ...SECURITY_HEADERS,
        ...(path === '/account/index.html' && { 'content-security-policy': ACCOUNT_POLICY }),
        'content-type': TYPES[extension] ?? 'application/octet-stream',
        // Pages and styles have to match, so they are checked on every visit. Fonts and images hardly ever change.
        'cache-control': compressible ? 'no-cache' : 'public, max-age=86400',
        etag: `W/"${createHash('sha256').update(body).digest('base64url').slice(0, 22)}"`,
        ...(compressible && { vary: 'accept-encoding' }),
      };
      return [path.replace(/\/index\.html$/, '/'), { body, gzip: compressible ? gzipSync(body) : undefined, headers }];
    }),
  );

  return (req, res, path) => {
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
