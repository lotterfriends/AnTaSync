import { createHmac, randomBytes } from 'node:crypto';
import { HttpError } from './http.ts';

const ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
const STEP_MS = 30_000;
/** Codes have only 6 digits, so nobody gets to try many of them. */
const MAX_WRONG_CODES = 5;
const WRONG_CODES_MS = 15 * 60 * 1000;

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

/** Checks codes and counts the wrong ones, separately for every `owner`. */
export class OtpChecker {
  readonly #wrong = new Map<string, number[]>();

  /** `use` marks the time step as used, and returns false if it was before. Each code works once. */
  async check(owner: string, secret: string, code: unknown, use: (step: number) => Promise<boolean>): Promise<void> {
    const now = Date.now();
    for (const [other, times] of this.#wrong) if (times.at(-1)! <= now - WRONG_CODES_MS) this.#wrong.delete(other);
    const wrong = (this.#wrong.get(owner) ?? []).filter((time) => time > now - WRONG_CODES_MS);
    if (wrong.length >= MAX_WRONG_CODES) throw new HttpError(429, 'too-many-codes');
    // Counts as wrong until it has turned out to be right, so that trying many at once does not help.
    this.#wrong.set(owner, [...wrong, now]);
    const step = typeof code === 'string' ? matchOtp(secret, code) : undefined;
    if (step === undefined || !(await use(step))) throw new HttpError(401, 'wrong-code');
    this.#wrong.delete(owner);
  }
}

/** A new secret for the authenticator app of `name`, with the rows of a QR code. Nothing is stored yet. */
export async function newOtpSetup(name: string): Promise<{ secret: string; link: string; qr: string[] }> {
  const secret = newOtpSecret();
  const link = `otpauth://totp/AnTaSync:${encodeURIComponent(name)}?secret=${secret}&issuer=AnTaSync`;
  // Loaded when needed, like the database drivers: the rest of the server runs without installed packages.
  const { default: qrcode } = await import('qrcode-generator');
  const code = qrcode(0, 'M');
  code.addData(link);
  code.make();
  const size = code.getModuleCount();
  const qr = Array.from({ length: size }, (_, row) =>
    Array.from({ length: size }, (_, column) => (code.isDark(row, column) ? '1' : '0')).join(''),
  );
  return { secret, link, qr };
}

/** The time step of the first code, which shows that the app has the secret. */
export function checkOtpSetup({ secret, code }: Record<string, unknown>): { secret: string; step: number } {
  if (typeof secret !== 'string' || !OTP_SECRET.test(secret)) throw new HttpError(400, 'bad-request', { detail: 'secret' });
  const step = typeof code === 'string' ? matchOtp(secret, code) : undefined;
  if (step === undefined) throw new HttpError(422, 'wrong-code');
  return { secret, step };
}
