import { createHash, createPublicKey, verify, type KeyObject } from 'node:crypto';

/** What is kept of a passkey. It only works on the page it was made on. */
export interface Passkey {
  credentialId: string;
  /** SPKI in DER. */
  publicKey: Buffer;
  origin: string;
}

const USER_PRESENT = 1;
const USER_VERIFIED = 4;
const HAS_CREDENTIAL = 64;

const sha256 = (data: string | Buffer): Buffer => createHash('sha256').update(data).digest();

/** Returns the challenge and the origin that the browser vouches for. */
export function readClientData(json: Buffer, type: 'webauthn.create' | 'webauthn.get'): { challenge: string; origin: string } | undefined {
  try {
    const data = JSON.parse(json.toString('utf8')) as Record<string, unknown> | null;
    const { challenge, origin } = data ?? {};
    if (data?.['type'] !== type || data['crossOrigin'] === true) return undefined;
    return typeof challenge === 'string' && typeof origin === 'string' ? { challenge, origin } : undefined;
  } catch {
    return undefined;
  }
}

/** The device must have checked that it is the right person, by fingerprint, face or PIN. */
function isVerified(authenticatorData: Buffer, origin: string): boolean {
  const flags = authenticatorData[32] ?? 0;
  return (
    authenticatorData.length >= 37 &&
    authenticatorData.subarray(0, 32).equals(sha256(new URL(origin).hostname)) &&
    (flags & USER_PRESENT) !== 0 &&
    (flags & USER_VERIFIED) !== 0
  );
}

function readKey(publicKey: Buffer): KeyObject | undefined {
  let key: KeyObject;
  try {
    key = createPublicKey({ key: publicKey, format: 'der', type: 'spki' });
  } catch {
    return undefined;
  }
  const { namedCurve, modulusLength = 0 } = key.asymmetricKeyDetails ?? {};
  const known =
    key.asymmetricKeyType === 'ed25519' ||
    (key.asymmetricKeyType === 'ec' && namedCurve === 'prime256v1') ||
    (key.asymmetricKeyType === 'rsa' && modulusLength >= 2048);
  return known ? key : undefined;
}

/**
 * Checks a new passkey. Who made the authenticator does not matter here, so there is no attestation. The key is taken as
 * the browser reports it, because only someone who is signed in already may add one.
 */
export function isNewPasskey({ credentialId, publicKey, origin }: Passkey, authenticatorData: Buffer): boolean {
  if (!isVerified(authenticatorData, origin) || !(authenticatorData[32]! & HAS_CREDENTIAL)) return false;
  // Behind the flags and counter: 16 bytes for the model, then the length of the id, and the id.
  if (authenticatorData.length < 55) return false;
  const id = authenticatorData.subarray(55, 55 + authenticatorData.readUInt16BE(53));
  return id.toString('base64url') === credentialId && readKey(publicKey) !== undefined;
}

export function isSignedBy(
  { publicKey, origin }: Passkey,
  authenticatorData: Buffer,
  clientData: Buffer,
  signature: Buffer,
): boolean {
  const key = readKey(publicKey);
  if (!key || !isVerified(authenticatorData, origin)) return false;
  const signed = Buffer.concat([authenticatorData, sha256(clientData)]);
  return verify(key.asymmetricKeyType === 'ed25519' ? null : 'sha256', signed, key, signature);
}
