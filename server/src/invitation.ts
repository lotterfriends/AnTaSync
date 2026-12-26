import { randomBytes } from 'node:crypto';

/** Without 0, 1, 8 and 9, which look like letters. 32 of them, so each stands for 5 bits. */
const LETTERS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

/** A code for one person, with 100 random bits: `ABCDE-FGHIJ-KLMNO-PQRST`. */
export function newCode(): string {
  const letters = Array.from(randomBytes(20), (byte) => LETTERS[byte % 32]).join('');
  return letters.match(/.{5}/g)!.join('-');
}

/** The code the way it is stored, however it was typed. Undefined if it cannot be one. */
export function cleanCode(text: string): string | undefined {
  const code = text.replaceAll('-', '').toUpperCase();
  return /^[A-Z2-7]{20}$/.test(code) ? code : undefined;
}
