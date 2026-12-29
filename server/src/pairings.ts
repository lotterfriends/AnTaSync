import { randomInt } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { bad, BASE64URL, HttpError, readJson, sendJson, text, VAULT_ID, waitSeconds, type Watch } from './http.ts';
import type { Device } from './store.ts';

const TTL_MS = 10 * 60 * 1000;
/** What is left after each message for the other side, at least. */
const STEP_TTL_MS = 5 * 60 * 1000;
/** Pairings of a vault in which a device has replied. */
const MAX_REPLIED = 10;
const SLOTS = 1000;

const SLOT = /^[0-9]{3}$/;
/** An uncompressed point on P-256. */
const POINT = /^[A-Za-z0-9_-]{87}$/;
const MAX_BOX = 4096;

interface Pairing {
  id: string;
  vaultId: string;
  /** The device that shows the code. */
  deviceId: string;
  /** The first digits of the code, by which the new device finds the other one. The rest of the code never gets here. */
  slot: string;
  share: string;
  expiresAt: number;
  reply?: { share: string; box: string };
  answer?: string;
}

export interface Pairings {
  /** For devices of a vault. `parts` is the path below `pairings`. `check` throws if access has ended. */
  forDevice(
    req: IncomingMessage,
    res: ServerResponse,
    parts: string[],
    device: Pick<Device, 'vaultId' | 'deviceId'>,
    query: URLSearchParams,
    check: () => Promise<void>,
  ): Promise<void>;
  /** For the new device, which cannot sign in yet. `parts` is the path below `pair`. */
  forNewDevice(req: IncomingMessage, res: ServerResponse, parts: string[], query: URLSearchParams): Promise<void>;
}

/**
 * Passes messages between two devices, so that a short code is enough to pair them. The messages do not help the server to find
 * out the code. For everyone else, one reply is all that a pairing takes, so nobody can try codes one after the other.
 *
 * Nothing of it is stored. After a restart, the user needs a new code. `hasDevice` tells whether a device still has access.
 */
export function createPairings(
  watch: Watch,
  notify: (key: string) => void,
  hasDevice: (vaultId: string, deviceId: string) => Promise<boolean>,
  now: () => number = Date.now,
): Pairings {
  const pairings = new Map<string, Pairing>();
  const slots = new Map<string, Pairing>();

  const remove = (pairing: Pairing): void => {
    pairings.delete(pairing.id);
    if (slots.get(pairing.slot) === pairing) slots.delete(pairing.slot);
    notify(watchKey(pairing.id));
  };
  const watchKey = (id: string): string => `pairing ${id}`;

  function find(id: string, vaultId?: string): Pairing {
    if (!VAULT_ID.test(id)) throw bad('pairingId');
    const pairing = pairings.get(id);
    if (!pairing || pairing.expiresAt <= now() || (vaultId !== undefined && pairing.vaultId !== vaultId)) throw new HttpError(404, 'not-found');
    return pairing;
  }

  /** The code of a device that was locked out leads nowhere. */
  async function checkDevice(pairing: Pairing): Promise<void> {
    if (await hasDevice(pairing.vaultId, pairing.deviceId)) return;
    remove(pairing);
    throw new HttpError(404, 'not-found');
  }

  const extend = (pairing: Pairing): void => {
    pairing.expiresAt = Math.max(pairing.expiresAt, now() + STEP_TTL_MS);
  };

  /** Waits until `look` finds something. It throws as soon as the pairing is over. */
  async function waitFor<T>(res: ServerResponse, id: string, query: URLSearchParams, look: () => T | undefined): Promise<T | undefined> {
    const seconds = waitSeconds(query);
    const watching = watch([watchKey(id)], seconds, res);
    try {
      const found = look();
      if (found !== undefined || seconds === 0) return found;
      await watching.changed;
      return res.destroyed ? undefined : look();
    } finally {
      watching.stop();
    }
  }

  function create(id: string, vaultId: string, deviceId: string, share: string): Pairing {
    if ((pairings.get(id)?.vaultId ?? vaultId) !== vaultId) throw bad('pairingId');
    let replied = 0;
    for (const pairing of [...pairings.values()]) {
      const isOwn = pairing.vaultId === vaultId;
      // A new code replaces the one before, so a vault never takes more than one slot. A device that has replied to the
      // other one still gets its answer.
      if (pairing.expiresAt <= now() || (isOwn && !pairing.reply)) remove(pairing);
      else if (isOwn) replied++;
    }
    if (replied >= MAX_REPLIED) throw new HttpError(409, 'too-many');
    const free = Array.from({ length: SLOTS }, (_, i) => String(i).padStart(3, '0')).filter((slot) => !slots.has(slot));
    if (free.length === 0) throw new HttpError(409, 'too-many');
    const pairing = { id, vaultId, deviceId, slot: free[randomInt(free.length)]!, share, expiresAt: now() + TTL_MS };
    pairings.set(id, pairing);
    slots.set(pairing.slot, pairing);
    return pairing;
  }

  return {
    async forDevice(req, res, parts, { vaultId, deviceId }, query, check) {
      const [id = ''] = parts;
      const route = [req.method, ...parts.slice(1)].join(' ');
      if (parts.length === 0 && req.method === 'POST') {
        const body = await readJson(req);
        const { slot, expiresAt } = create(text(body, 'pairingId', VAULT_ID), vaultId, deviceId, text(body, 'share', POINT));
        return sendJson(res, 201, { slot, expiresAt });
      }
      if (route === 'GET reply') {
        const reply = await waitFor(res, id, query, () => find(id, vaultId).reply);
        if (res.destroyed) return;
        // The device may have been removed while it was waiting.
        await check();
        return sendJson(res, 200, { reply: reply ?? null });
      }
      if (route === 'PUT answer') {
        const box = text(await readJson(req), 'box', BASE64URL, MAX_BOX);
        const pairing = find(id, vaultId);
        if (!pairing.reply) throw new HttpError(409, 'conflict');
        pairing.answer = box;
        extend(pairing);
        notify(watchKey(id));
        res.writeHead(204).end();
        return;
      }
      if (parts.length === 1 && req.method === 'DELETE') {
        remove(find(id, vaultId));
        res.writeHead(204).end();
        return;
      }
      throw new HttpError(404, 'not-found');
    },

    async forNewDevice(req, res, parts, query) {
      const [id = '', what] = parts;
      if (parts.length === 1 && req.method === 'GET') {
        if (!SLOT.test(id)) throw bad('slot');
        const pairing = slots.get(id);
        if (!pairing || pairing.expiresAt <= now()) throw new HttpError(404, 'not-found');
        await checkDevice(pairing);
        return sendJson(res, 200, { pairingId: pairing.id, share: pairing.share });
      }
      if (parts.length === 2 && what === 'reply' && req.method === 'PUT') {
        const body = await readJson(req);
        const reply = { share: text(body, 'share', POINT), box: text(body, 'box', BASE64URL, MAX_BOX) };
        const pairing = find(id);
        await checkDevice(pairing);
        if (pairing.reply) {
          // The answer to the first attempt may have got lost.
          if (pairing.reply.share !== reply.share || pairing.reply.box !== reply.box) throw new HttpError(409, 'conflict');
        } else {
          pairing.reply = reply;
          extend(pairing);
          slots.delete(pairing.slot);
          notify(watchKey(id));
        }
        res.writeHead(204).end();
        return;
      }
      if (parts.length === 1 && req.method === 'DELETE') {
        // Only the device that has replied knows its share, besides the one that shows the code.
        const share = text(await readJson(req), 'share', POINT);
        const pairing = find(id);
        if (pairing.reply?.share !== share) throw new HttpError(404, 'not-found');
        remove(pairing);
        res.writeHead(204).end();
        return;
      }
      if (parts.length === 2 && what === 'answer' && req.method === 'GET') {
        const box = await waitFor(res, id, query, () => find(id).answer);
        if (!res.destroyed) sendJson(res, 200, { box: box ?? null });
        return;
      }
      throw new HttpError(404, 'not-found');
    },
  };
}
