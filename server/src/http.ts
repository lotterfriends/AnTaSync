import { createHash, timingSafeEqual } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';

const MAX_SMALL_BODY = 64 * 1024;

export const VAULT_ID = /^[0-9a-f]{32}$/;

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
  res.writeHead(status, { 'content-type': 'application/json', 'content-length': data.length, 'cache-control': 'no-store' });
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
