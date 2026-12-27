import { randomBytes } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { EMAIL, MAX_EMAIL, normalizeEmail } from './email.ts';
import { BASE64URL, bad, HttpError, ID, readJson, sendJson, text, VAULT_ID } from './http.ts';
import type { Mailer } from './mail.ts';
import type { Membership, Store } from './store.ts';

const HOUR = 60 * 60 * 1000;
const DAY = 24 * HOUR;
const EMAIL_INVITE_MS = 14 * DAY;
const MAX_LINK_DAYS = 365;
/** Keeps a user from sending lots of mail with this server, alone or together with others. */
const MAX_MAILS_PER_VAULT = 20;
const MAX_MAILS_PER_HOUR = 100;
const MAX_BOX = 16 * 1024;
/** An uncompressed point of P-256: 65 bytes, the first of them 4. */
const PUBLIC_KEY = /^B[A-P][A-Za-z0-9_-]{85}$/;

/** Whether a request below `/v1/folders/:id/` is about its files. These are answered like those for the files of a vault. */
export const isFileRequest = (part: string | undefined): boolean => part === 'changes' || part === 'chunks' || part === 'files';

/** Whose devices have to look again when the vault is deleted: the folders it shares, those in them, and the owners of others. */
export async function followers(store: Store, vaultId: string): Promise<string[]> {
  const folders = (await store.listFolders(vaultId)).map(({ folderId }) => folderId);
  return [...folders, ...(await Promise.all(folders.map((id) => store.folderVaults(id)))).flat()];
}

const membershipFrom = (body: Record<string, unknown>, named = true): Membership => ({
  memberId: text(body, 'memberId', VAULT_ID),
  sealed: text(body, 'sealed', BASE64URL, MAX_BOX),
  encName: named ? text(body, 'encName', BASE64URL) : '',
});

/** Answers the requests below `/v1/folders` and `/v1/folder-invites`. `parts` is the path from there on. */
export type Folders = (req: IncomingMessage, res: ServerResponse, parts: string[], vaultId: string) => Promise<void>;

/** Lets several users edit the same folder. Keys pass through here only encrypted. See docs/PROTOCOL.md. */
export function createFolders(
  store: Store,
  mailer: Mailer | undefined,
  publicUrl: string | undefined,
  changed: (vaultId: string) => void,
): Folders {
  let mails: { vaultId: string; time: number }[] = [];

  const changedFor = (...vaultIds: string[]): void => {
    for (const id of new Set(vaultIds)) changed(id);
  };

  function countMail(vaultId: string): void {
    const now = Date.now();
    mails = mails.filter(({ time }) => time > now - HOUR);
    if (mails.length >= MAX_MAILS_PER_HOUR || mails.filter((mail) => mail.vaultId === vaultId).length >= MAX_MAILS_PER_VAULT) {
      throw new HttpError(429, 'too-many-requests');
    }
    mails.push({ vaultId, time: now });
  }

  /**
   * The address of this server for the link in an email: what its operator has set, or else what the client uses, if the
   * request came in under that name. Nobody shall be able to send other addresses with this server.
   */
  function serverFrom(req: IncomingMessage, body: Record<string, unknown>): string {
    if (publicUrl) return publicUrl;
    const url = typeof body['server'] === 'string' ? URL.parse(body['server']) : null;
    if (!url || !/^https?:$/.test(url.protocol) || url.username || url.password || url.search || url.hash) throw bad('server');
    if (url.host !== req.headers.host?.toLowerCase()) throw new HttpError(503, 'unknown-address');
    return url.href.replace(/\/+$/, '');
  }

  async function inviteByEmail(req: IncomingMessage, res: ServerResponse, vaultId: string, folderId: string, body: Record<string, unknown>): Promise<void> {
    const address = typeof body['email'] === 'string' ? body['email'].trim() : '';
    if (address.length > MAX_EMAIL || !EMAIL.test(address)) throw bad('email');
    const email = normalizeEmail(address);
    const server = serverFrom(req, body);
    if (!mailer || !(await mailer.ready())) throw new HttpError(503, 'mail-off');
    countMail(vaultId);
    const token = randomBytes(32).toString('base64url');
    const invite = await store.addFolderInvite(folderId, token, '', email, EMAIL_INVITE_MS);
    if (!invite) throw new HttpError(409, 'too-many');
    const [owner] = await store.describeVaults([vaultId]);
    const known = [owner?.name, owner?.email && `<${owner.email}>`].filter(Boolean).join(' ').replace(/\s+/g, ' ');
    try {
      await mailer.send(
        email,
        'A folder was shared with you',
        `${known || 'Someone'} wants to share a folder with you in AnTaSync on ${new URL(server).host}. You can both change the files in it.\n\n` +
          `Open this page to accept:\n${server}/folder/#m.${token}\n\n` +
          `The link works once and until ${new Date(invite.expiresAt).toISOString().slice(0, 10)}. After you have accepted, the ` +
          'other side has to let you in.\n\nIf you do not know what this is about, ignore this message.\n',
      );
    } catch (error) {
      await store.removeFolderInvite(folderId, invite.id);
      console.error('Could not send the invitation to a shared folder:', (error as Error).message);
      throw new HttpError(502, 'mail-failed');
    }
    sendJson(res, 201, invite);
  }

  return async (req, res, parts, vaultId) => {
    const [collection, folderId = '', part, id = ''] = parts;
    const route = `${req.method} ${[part, id && ':id'].filter(Boolean).join('/')}`;
    const done = (): void => void res.writeHead(204).end();

    if (collection === 'folder-invites') {
      const body = await readJson(req);
      const token = text(body, 'token', ID);
      if (parts.length > 1) throw new HttpError(404, 'not-found');
      if (req.method === 'POST') {
        const found = await store.openFolderInvite(token);
        if (!found) throw new HttpError(404, 'invalid-invite');
        return sendJson(res, 200, found);
      }
      if (req.method !== 'PUT') throw new HttpError(404, 'not-found');
      const publicKey = body['publicKey'] === undefined ? '' : text(body, 'publicKey', PUBLIC_KEY);
      const joined = await store.joinFolder(token, vaultId, membershipFrom(body, publicKey === ''), publicKey);
      if (joined.status === 'invalid') throw new HttpError(404, 'invalid-invite');
      if (joined.status === 'member') throw new HttpError(409, 'already-member');
      if (joined.status === 'too-many') throw new HttpError(409, 'too-many');
      changedFor(vaultId, joined.ownerId);
      return sendJson(res, 201, { folderId: joined.folderId });
    }

    if (parts.length === 1) {
      if (req.method === 'GET') {
        return sendJson(res, 200, { folders: await store.listFolders(vaultId), tag: await store.foldersTag(vaultId) });
      }
      if (req.method !== 'POST') throw new HttpError(404, 'not-found');
      const body = await readJson(req);
      const created = text(body, 'folderId', VAULT_ID);
      const result = await store.createFolder(vaultId, created, membershipFrom(body));
      if (result === 'exists') throw new HttpError(409, 'folder-exists');
      if (result === 'too-many') throw new HttpError(409, 'too-many');
      changed(vaultId);
      return sendJson(res, 201, { folderId: created });
    }

    if (!VAULT_ID.test(folderId) || parts.length > 4) throw new HttpError(404, 'not-found');
    const role = await store.folderRole(vaultId, folderId);

    if (parts.length === 2 && req.method === 'DELETE') {
      if (role === 'owner') {
        const members = await store.folderVaults(folderId);
        await store.deleteVault(folderId);
        changedFor(folderId, ...members);
        return done();
      }
      // Also for someone who still waits.
      const owners = await store.folderVaults(folderId);
      if (!(await store.removeMember(folderId, { vaultId }))) throw new HttpError(404, 'not-found');
      changedFor(folderId, ...owners);
      return done();
    }
    if (!role) throw new HttpError(403, 'no-access');

    if (parts.length === 2 && req.method === 'PUT') {
      const body = await readJson(req);
      const updated = await store.updateMembership(
        vaultId,
        folderId,
        text(body, 'before', BASE64URL, MAX_BOX),
        text(body, 'sealed', BASE64URL, MAX_BOX),
        text(body, 'encName', BASE64URL),
      );
      if (!updated) throw new HttpError(409, 'conflict');
      changed(vaultId);
      return done();
    }
    if (route === 'GET members') {
      const members = await store.folderMembers(folderId);
      if (role === 'owner') return sendJson(res, 200, { members, invites: await store.folderInvites(folderId) });
      const others = members.filter(({ active }) => active).map(({ email, publicKey, ...rest }) => ({ ...rest, email: '', publicKey: '' }));
      return sendJson(res, 200, { members: others, invites: [] });
    }

    // Everything below decides who gets in, which is up to the owner.
    if (role !== 'owner') throw new HttpError(403, 'not-owner');
    if (id && !VAULT_ID.test(id)) throw bad('id');
    if (route === 'PUT members/:id') {
      const body = await readJson(req);
      const publicKey = text(body, 'publicKey', PUBLIC_KEY);
      if (!(await store.admitMember(folderId, id, publicKey, text(body, 'grant', BASE64URL, MAX_BOX)))) {
        throw new HttpError(404, 'not-found');
      }
      changedFor(...(await store.folderVaults(folderId)));
      return done();
    }
    if (route === 'DELETE members/:id') {
      const removed = await store.removeMember(folderId, { memberId: id });
      if (!removed) throw new HttpError(404, 'not-found');
      changedFor(folderId, removed, vaultId);
      return done();
    }
    if (route === 'POST invites') {
      const body = await readJson(req);
      if (body['email'] !== undefined) return inviteByEmail(req, res, vaultId, folderId, body);
      const { days } = body;
      if (typeof days !== 'number' || !Number.isInteger(days) || days < 1 || days > MAX_LINK_DAYS) throw bad('days');
      const invite = await store.addFolderInvite(folderId, text(body, 'token', ID), text(body, 'box', BASE64URL, MAX_BOX), '', days * DAY);
      if (!invite) throw new HttpError(409, 'too-many');
      return sendJson(res, 201, invite);
    }
    if (route === 'DELETE invites/:id') {
      if (!(await store.removeFolderInvite(folderId, id))) throw new HttpError(404, 'not-found');
      return done();
    }
    throw new HttpError(404, 'not-found');
  };
}
