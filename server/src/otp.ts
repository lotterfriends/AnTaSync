import { createHmac, randomBytes } from 'node:crypto';

const ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
const STEP_MS = 30_000;

/** 160 bits in Base32, as authenticator apps expect them. */
export const OTP_SECRET = /^[A-Z2-7]{32}$/;

export function newOtpSecret(): string {
  // 256 is a multiple of 32, so all letters are equally likely.
  return Array.from(randomBytes(32), (byte) => ALPHABET[byte % 32]).join('');
}

function decode(secret: string): Buffer {
  const bits = Array.from(secret, (letter) => ALPHABET.indexOf(letter).toString(2).padStart(5, '0')).join('');
  return Buffer.from(bits.match(/.{8}/g)!.map((byte) => parseInt(byte, 2)));
}

/** The code of a time step, as in RFC 6238 with SHA-1 and 6 digits. */
export function otpCode(secret: string, step: number): string {
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(step));
  const mac = createHmac('sha1', decode(secret)).update(counter).digest();
  const offset = mac[19]! & 15;
  return String((mac.readUInt32BE(offset) & 0x7fffffff) % 1_000_000).padStart(6, '0');
}

export const otpStep = (time = Date.now()): number => Math.floor(time / STEP_MS);

/** The time step that `code` belongs to, or undefined if it is wrong. The clocks may differ by half a minute. */
export function matchOtp(secret: string, code: string): number | undefined {
  const now = otpStep();
  return [now, now - 1, now + 1].find((step) => otpCode(secret, step) === code);
}
