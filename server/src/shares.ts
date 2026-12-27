import type { IncomingMessage, ServerResponse } from 'node:http';
import { bad, BASE64URL, counter, HttpError, ID, idList, readJson, sendJson, text } from './http.ts';
import type { Store } from './store.ts';

const MAX_CONTENT = 32 * 1024 * 1024;
/** Enough for a path of 4096 bytes, with every one of them escaped. */
const MAX_INFO = 40 * 1024;

/** Lets a device, or a user in the browser, manage the links of a vault. `parts` is the path below `shares`. */
export async function handleShares(
  req: IncomingMessage,
  res: ServerResponse,
  store: Store,
  vaultId: string,
  parts: string[],
): Promise<void> {
  const [shareId = ''] = parts;
  if (parts.length === 0 && req.method === 'GET') {
    return sendJson(res, 200, { shares: await store.listShares(vaultId) });
  }
  if (parts.length === 0 && req.method === 'POST') {
    const body = await readJson(req, MAX_CONTENT);
    const expiresAt = body['expiresAt'] === null ? null : counter(body['expiresAt'], 'expiresAt');
    if (expiresAt !== null && expiresAt <= Date.now()) throw bad('expiresAt');
    const result = await store.addShare(vaultId, {
      shareId: text(body, 'shareId', ID),
      info: text(body, 'info', BASE64URL, MAX_INFO),
      content: text(body, 'content', BASE64URL, MAX_CONTENT),
      chunks: idList(body, 'chunks'),
      expiresAt,
    });
    if (result.status === 'no-vault') throw new HttpError(401, 'unauthorized');
    if (result.status === 'exists') throw new HttpError(409, 'share-exists');
    if (result.status === 'missing-chunks') throw new HttpError(422, 'missing-chunks', { missing: result.missing });
    res.writeHead(201).end();
    return;
  }
  if (parts.length === 1 && req.method === 'DELETE') {
    if (!ID.test(shareId)) throw bad('shareId');
    if (!(await store.removeShare(vaultId, shareId))) throw new HttpError(404, 'not-found');
    res.writeHead(204).end();
    return;
  }
  throw new HttpError(404, 'not-found');
}
