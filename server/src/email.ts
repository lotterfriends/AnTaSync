import { domainToASCII } from 'node:url';

export const EMAIL = /^[^\s@<>,;]+@[^\s@<>,;]+$/;
export const MAX_EMAIL = 254;

/** The same text for all spellings of an address: upper and lower case, and `müller.de` or `xn--mller-kva.de`. */
export function normalizeEmail(email: string): string {
  const at = email.lastIndexOf('@');
  const domain = email.slice(at + 1);
  return `${email.slice(0, at).normalize('NFC').toLowerCase()}@${domainToASCII(domain) || domain.toLowerCase()}`;
}
