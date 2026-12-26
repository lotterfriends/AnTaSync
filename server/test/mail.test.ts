import assert from 'node:assert/strict';
import { createServer, type AddressInfo } from 'node:net';
import { test } from 'node:test';
import { openMail } from '../src/mail.ts';

test('the user and password of the mail server may contain any character', async () => {
  let login = '';
  let message = '';
  const server = createServer((socket) => {
    let inData = false;
    socket.write('220 test\r\n');
    socket.on('data', (data) => {
      for (const line of data.toString().split('\r\n').filter(Boolean)) {
        if (inData) {
          message += `${line}\n`;
          if (line !== '.') continue;
          inData = false;
          socket.write('250 ok\r\n');
        } else if (line.startsWith('EHLO')) socket.write('250-test\r\n250 AUTH PLAIN\r\n');
        else if (line.startsWith('AUTH PLAIN')) {
          login = Buffer.from(line.slice(11), 'base64').toString();
          socket.write('235 ok\r\n');
        } else if (line === 'DATA') {
          inData = true;
          socket.write('354 go\r\n');
        } else socket.write('250 ok\r\n');
      }
    });
    socket.on('error', () => {});
  });
  await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
  const { port } = server.address() as AddressInfo;
  const send = await openMail(`smtp://mail%40example.org:a%23b%2Fc@127.0.0.1:${port}`, 'AnTaSync <mail@example.org>');
  await send('erika@example.org', 'Hello', 'Text');
  server.close();
  assert.equal(login, '\0mail@example.org\0a#b/c');
  assert.match(message, /^From: AnTaSync <mail@example.org>$/m);
});
