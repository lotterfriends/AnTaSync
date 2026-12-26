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

/** Files of the homepage that the admin pages use as well. */
const isShared = (path: string): boolean => path === '/icon.svg' || path.startsWith('/fonts/');

/** The operator's own legal pages come from `legalDir`. The homepage links to those that exist. */
export function loadSite(legalDir: string, show = { homepage: true, admin: false }): Site {
  const contents = new Map<string, Buffer>();
  for (const [path, base64] of Object.entries(readSiteFiles())) {
    const shown = path.startsWith('/admin/') ? show.admin : show.homepage || (show.admin && isShared(path));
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
    const home = contents.get('/index.html')!.toString('utf8');
    contents.set('/index.html', Buffer.from(home.replace('<!-- legal pages -->', links)));
  }

  const files = new Map(
    [...contents].map(([path, body]) => {
      const extension = extname(path);
      const compressible = !COMPRESSED.has(extension);
      const headers = {
        ...SECURITY_HEADERS,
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
    if (path === '/admin' && show.admin && req.method === 'GET') {
      res.writeHead(302, { location: '/admin/' }).end();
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
