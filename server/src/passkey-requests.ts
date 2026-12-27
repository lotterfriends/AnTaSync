import { createHmac, randomBytes } from 'node:crypto';
import { bad, binary, sameSecret } from './http.ts';
import { isNewPasskey, isSignedBy, readClientData, type Passkey } from './passkey.ts';

const CHALLENGE_MS = 5 * 60 * 1000;

/** Reads what a page sends about passkeys. Every answer has to belong to a challenge from here, and counts once. */
export class PasskeyRequests {
  readonly #key = randomBytes(32);
  /** Challenges that were used, until they expire. All others are recognized by their signature. */
  readonly #used = new Map<string, number>();

  newChallenge(): string {
    const text = `${Date.now() + CHALLENGE_MS}.${randomBytes(16).toString('base64url')}`;
    return Buffer.from(`${text}.${this.#sign(text)}`).toString('base64url');
  }

  /** Throws if the passkey was not made on the page that sends the request. */
  readNew(body: Record<string, unknown>, origin: string | undefined): Passkey {
    const client = readClientData(binary(body, 'clientData'), 'webauthn.create');
    if (!client || !/^https?:\/\//.test(client.origin) || client.origin !== origin) throw bad('clientData');
    const passkey: Passkey = {
      credentialId: binary(body, 'credentialId').toString('base64url'),
      publicKey: binary(body, 'publicKey'),
      origin: client.origin,
    };
    if (!isNewPasskey(passkey, binary(body, 'authenticatorData')) || !this.#use(client.challenge)) throw bad('passkey');
    return passkey;
  }

  /** The one of `passkeys` that the answer was made with, or undefined if there is something wrong with it. */
  check<T extends Passkey>(body: Record<string, unknown>, passkeys: T[]): T | undefined {
    const credentialId = binary(body, 'credentialId').toString('base64url');
    const clientData = binary(body, 'clientData');
    const client = readClientData(clientData, 'webauthn.get');
    const passkey = passkeys.find((known) => known.credentialId === credentialId);
    const valid =
      client !== undefined &&
      passkey !== undefined &&
      client.origin === passkey.origin &&
      isSignedBy(passkey, binary(body, 'authenticatorData'), clientData, binary(body, 'signature')) &&
      this.#use(client.challenge);
    return valid ? passkey : undefined;
  }

  #sign(text: string): string {
    return createHmac('sha256', this.#key).update(text).digest('base64url');
  }

  #use(challenge: string): boolean {
    const now = Date.now();
    for (const [used, until] of this.#used) if (until <= now) this.#used.delete(used);
    const [expires = '', random = '', signature = ''] = Buffer.from(challenge, 'base64url').toString('utf8').split('.');
    const text = `${expires}.${random}`;
    if (!sameSecret(signature, this.#sign(text)) || !(Number(expires) > now) || this.#used.has(text)) return false;
    this.#used.set(text, Number(expires));
    return true;
  }
}
