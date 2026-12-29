import { createHash, timingSafeEqual } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { pipeline } from 'node:stream/promises';
import type { Store } from './store.ts';

const MAX_SMALL_BODY = 64 * 1024;
/** 4 MiB plaintext + 12 byte nonce + 16 byte tag. */
export const MAX_CHUNK_BYTES = 4 * 1024 * 1024 + 28;
const MAX_META_BYTES = 32 * 1024 * 1024;

/** Ids of files and chunks. */
export const ID = /^[A-Za-z0-9_-]{43}$/;
export const VAULT_ID = /^[0-9a-f]{32}$/;
export const BASE64URL = /^[A-Za-z0-9_-]+$/;

export class HttpError extends Error {
  readonly status: number;
  readonly code: string;
  readonly extra: object;
  constructor(status: number, code: string, extra: object = {}) {
    super(code);
    this.status = status;
    this.code = code;
    this.extra = extra;
  }
}

export const bad = (what: string): HttpError => new HttpError(400, 'bad-request', { detail: what });

export function text(body: Record<string, unknown>, key: string, pattern: RegExp, maxLength = 1024): string {
  const value = body[key];
  if (typeof value !== 'string' || value.length > maxLength || !pattern.test(value)) throw bad(key);
  return value;
}

/** Everything that is not text, except for line breaks. */
const CONTROL = /[\u0000-\u0009\u000b-\u001f\u007f]/;

/** What someone typed. */
export function words(body: Record<string, unknown>, key: string, maxLength: number): string {
  const value = body[key];
  if (typeof value !== 'string') throw bad(key);
  const text = value.replaceAll('\r\n', '\n').trim();
  if (text.length > maxLength || CONTROL.test(text)) throw bad(key);
  return text;
}

export function line(body: Record<string, unknown>, key: string, maxLength: number): string {
  const text = words(body, key, maxLength);
  if (text.includes('\n')) throw bad(key);
  return text;
}

export const binary = (body: Record<string, unknown>, key: string): Buffer =>
  Buffer.from(text(body, key, BASE64URL, 8192), 'base64url');

export function idList(body: Record<string, unknown>, key: string): string[] {
  const value = body[key];
  if (!Array.isArray(value) || !value.every((id): id is string => typeof id === 'string' && ID.test(id))) throw bad(key);
  return value;
}

export function counter(value: unknown, name: string): number {
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 0) throw bad(name);
  return value;
}

const MAX_WAIT_SECONDS = 50;

/** How long a client wants to wait for news. */
export const waitSeconds = (query: URLSearchParams): number =>
  Math.min(counter(Number(query.get('wait') ?? 0), 'wait'), MAX_WAIT_SECONDS);

/**
 * Watches for commits in some vaults. `changed` ends with the next one, after `seconds`, when the client leaves, or by calling
 * `stop`.
 */
export type Watch = (vaultIds: string[], seconds: number, res: ServerResponse) => { changed: Promise<void>; stop(): void };

export async function readBody(req: IncomingMessage, limit: number): Promise<Buffer> {
  if (Number(req.headers['content-length'] ?? 0) > limit) throw new HttpError(413, 'too-large');
  const parts: Buffer[] = [];
  let size = 0;
  for await (const part of req as AsyncIterable<Buffer>) {
    size += part.length;
    if (size > limit) throw new HttpError(413, 'too-large');
    parts.push(part);
  }
  return Buffer.concat(parts, size);
}

export async function readJson(req: IncomingMessage, limit = MAX_SMALL_BODY): Promise<Record<string, unknown>> {
  const body = await readBody(req, limit);
  let value: unknown;
  try {
    value = JSON.parse(body.toString('utf8'));
  } catch {
    throw bad('invalid JSON');
  }
  if (typeof value !== 'object' || value === null || Array.isArray(value)) throw bad('expected a JSON object');
  return value as Record<string, unknown>;
}

export function sendJson(res: ServerResponse, status: number, body: object): void {
  const data = Buffer.from(JSON.stringify(body));
  res.writeHead(status, { 'content-type': 'application/json', 'content-length': data.length, 'cache-control': 'no-store', 'x-content-type-options': 'nosniff' });
  res.end(data);
}

export function bearer(req: IncomingMessage): string {
  const match = /^Bearer ([^\s]{1,512})$/.exec(req.headers.authorization ?? '');
  if (!match) throw new HttpError(401, 'unauthorized');
  return match[1]!;
}

export function sameSecret(a: string, b: string): boolean {
  const hash = (s: string): Buffer => createHash('sha256').update(s).digest();
  return timingSafeEqual(hash(a), hash(b));
}

export async function sendChunk(res: ServerResponse, store: Store, vaultId: string, chunkId: string): Promise<void> {
  if (!ID.test(chunkId)) throw bad('chunkId');
  const chunk = await store.openChunk(vaultId, chunkId);
  if (!chunk) throw new HttpError(404, 'not-found');
  res.writeHead(200, { 'content-type': 'application/octet-stream', 'content-length': chunk.size, 'x-content-type-options': 'nosniff' });
  await pipeline(chunk.file.createReadStream(), res);
}

export async function receiveChunk(
  req: IncomingMessage,
  res: ServerResponse,
  store: Store,
  vaultId: string,
  chunkId: string,
): Promise<void> {
  if (!ID.test(chunkId)) throw bad('chunkId');
  const data = await readBody(req, MAX_CHUNK_BYTES);
  if (data.length <= 28) throw bad('chunk');
  await store.putChunk(vaultId, chunkId, data);
  res.writeHead(204).end();
}

/** Stores a new version of a file. Afterwards, the caller has to tell the devices of the vault. */
export async function receiveVersion(
  req: IncomingMessage,
  res: ServerResponse,
  store: Store,
  vaultId: string,
  fileId: string,
): Promise<void> {
  if (!ID.test(fileId)) throw bad('fileId');
  const body = await readJson(req, MAX_META_BYTES);
  const result = await store.commit(
    vaultId,
    fileId,
    counter(body['baseRev'], 'baseRev'),
    text(body, 'meta', BASE64URL, MAX_META_BYTES),
    idList(body, 'chunks'),
  );
  if (result.status === 'no-vault') throw new HttpError(401, 'unauthorized');
  if (result.status === 'conflict') throw new HttpError(409, 'conflict', { rev: result.rev });
  if (result.status === 'missing-chunks') throw new HttpError(422, 'missing-chunks', { missing: result.missing });
  sendJson(res, 200, { rev: result.rev, seq: result.seq });
}

/** A cookie for the requests that a page of the server itself makes below `path`. */
export class SessionCookie {
  readonly #name: string;
  readonly #path: string;
  constructor(name: string, path: string) {
    this.#name = name;
    this.#path = path;
  }

  read(req: IncomingMessage): string {
    const cookies = (req.headers.cookie ?? '').split(';').map((part) => part.trim().split('='));
    return cookies.find(([name]) => name === this.#name)?.[1] ?? '';
  }

  /** Without `seconds`, the browser forgets the cookie when it is closed. */
  write(req: IncomingMessage, res: ServerResponse, value: string, seconds?: number): void {
    // Behind a proxy, only the browser knows whether the connection is encrypted.
    const secure = req.headers.origin?.startsWith('https:') ? '; Secure' : '';
    const limits = `Path=${this.#path}${seconds === undefined ? '' : `; Max-Age=${seconds}`}; HttpOnly; SameSite=Strict${secure}`;
    res.setHeader('set-cookie', `${this.#name}=${value}; ${limits}`);
  }
}

/** Refuses requests that another page makes. `SameSite` still lets other subdomains through. */
export function checkSameOrigin(req: IncomingMessage): void {
  const from = req.headers['sec-fetch-site'];
  if (from !== undefined && from !== 'same-origin' && from !== 'none') throw new HttpError(403, 'cross-site');
}
