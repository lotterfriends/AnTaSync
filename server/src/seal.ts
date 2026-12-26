import { createCipheriv, createDecipheriv, createHash, randomBytes } from 'node:crypto';

/** A key made from the password of the operator, a different one for each purpose. */
export const adminKey = (password: string, purpose: string): Buffer =>
  createHash('sha256').update(`antasync admin ${purpose}\n${password}`).digest();

/** Encrypts something for the database that a copy of the database must not reveal. */
export function seal(key: Buffer, text: string): string {
  const nonce = randomBytes(12);
  const cipher = createCipheriv('aes-256-gcm', key, nonce);
  return Buffer.concat([nonce, cipher.update(text, 'utf8'), cipher.final(), cipher.getAuthTag()]).toString('base64url');
}

/** Undefined if it was sealed with another key, so from before the password was changed. */
export function unseal(key: Buffer, sealed: string): string | undefined {
  const data = Buffer.from(sealed, 'base64url');
  if (data.length < 28) return undefined;
  try {
    const decipher = createDecipheriv('aes-256-gcm', key, data.subarray(0, 12), { authTagLength: 16 });
    decipher.setAuthTag(data.subarray(-16));
    return Buffer.concat([decipher.update(data.subarray(12, -16)), decipher.final()]).toString('utf8');
  } catch {
    return undefined;
  }
}
