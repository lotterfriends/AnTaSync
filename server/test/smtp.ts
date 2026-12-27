import { createServer, type AddressInfo } from 'node:net';

export interface MailSink {
  port: number;
  /** User and password of the last login. */
  login: string[];
  messages: { to: string; text: string }[];
  /** With it, the server refuses every login and message. */
  refusal: string | undefined;
  stop(): void;
}

/** A mail server that keeps everything. */
export async function startMailSink(): Promise<MailSink> {
  const server = createServer((socket) => {
    let rest = '';
    let to = '';
    let text: string[] | undefined;
    const answer = (line: string): void => void socket.write(`${line}\r\n`);
    const accept = (line: string): void => answer(sink.refusal ? `535 ${sink.refusal}` : line);
    answer('220 test');
    socket.setEncoding('utf8');
    socket.on('error', () => {});
    socket.on('data', (data: string) => {
      const lines = (rest + data).split('\r\n');
      rest = lines.pop()!;
      for (const line of lines) {
        if (text) {
          if (line !== '.') {
            text.push(line);
            continue;
          }
          sink.messages.push({ to, text: decode(text.join('\n')) });
          text = undefined;
          answer(`250 ok <${to}> queued as 4711`);
        } else if (line.startsWith('EHLO')) answer('250-test\r\n250 AUTH PLAIN');
        else if (line.startsWith('AUTH PLAIN ')) {
          sink.login = Buffer.from(line.slice(11), 'base64').toString().split('\0').slice(1);
          accept('235 ok');
        } else if (line.startsWith('MAIL FROM')) accept('250 ok');
        else if (line.startsWith('RCPT TO:<')) {
          to = line.slice(9, line.indexOf('>'));
          answer('250 ok');
        } else if (line === 'DATA') {
          text = [];
          answer('354 go');
        } else if (line === 'QUIT') socket.end('221 bye\r\n');
        else answer('250 ok');
      }
    });
  });
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  const sink: MailSink = { port, login: [], messages: [], refusal: undefined, stop: () => server.close() };
  return sink;
}

/** Undoes quoted-printable. */
function decode(text: string): string {
  if (!/^Content-Transfer-Encoding: quoted-printable$/im.test(text)) return text;
  const bytes = text.replace(/=\n/g, '').replace(/=([0-9A-F]{2})/g, (_, hex: string) => String.fromCharCode(parseInt(hex, 16)));
  return Buffer.from(bytes, 'latin1').toString('utf8');
}
