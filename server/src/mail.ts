import type { SendMail } from './account.ts';

/** Sends through the mail server at `url`: `smtps://user:password@host`, or `smtp://` for STARTTLS on port 587. */
export async function openMail(url: string, from: string): Promise<SendMail> {
  const { protocol, hostname } = new URL(url);
  if (protocol !== 'smtp:' && protocol !== 'smtps:') throw new Error(`Unknown kind of mail server: ${protocol}//`);
  const { createTransport } = await import('nodemailer');
  const local = hostname === 'localhost' || hostname === '127.0.0.1' || hostname === '[::1]';
  // Without TLS, anyone on the way could read the code. On this computer there is no way, and the certificate of the mail
  // server is hardly ever made for this name.
  const security = protocol === 'smtp:' ? { requireTLS: !local, ignoreTLS: local } : {};
  const transport = createTransport({ url, ...security, connectionTimeout: 15_000, greetingTimeout: 15_000, socketTimeout: 30_000 });
  return async (to, subject, text) => {
    await transport.sendMail({ from, to, subject, text, headers: { 'Auto-Submitted': 'auto-generated' } });
  };
}
