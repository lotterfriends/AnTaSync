import assert from 'node:assert/strict';
import { test } from 'node:test';
import { Mail, parseMailUrl } from '../src/mail.ts';
import type { Store } from '../src/store.ts';
import { startMailSink } from './smtp.ts';

test('the address of the mail server is taken apart', () => {
  const from = 'AnTaSync <mail@example.org>';
  const user = 'mail@example.org';
  assert.deepEqual(parseMailUrl('smtps://mail%40example.org:a%23b%2Fc@Mail.example.org', from), {
    host: 'mail.example.org', port: 465, security: 'tls', user, password: 'a#b/c', from,
  });
  assert.deepEqual(parseMailUrl('smtp://localhost:2525', from), {
    host: 'localhost', port: 2525, security: 'starttls', user: '', password: '', from,
  });
  assert.equal(parseMailUrl('smtp://[::1]', from).host, '::1');
  assert.equal(parseMailUrl('smtp://mail.example.org', from).port, 587);
  for (const wrong of ['mail.example.org', 'smtpb://mail.example.org', 'smtps://mail%40example.org:a#b@mail.example.org', 'smtps://a:5%@mail.example.org']) {
    assert.throws(() => parseMailUrl(wrong, from), (error: Error) => !/a#b|5%@/.test(error.message));
  }
});

test('the log names what the mail server answered, without the address', async (t) => {
  const sink = await startMailSink();
  t.after(() => sink.stop());
  const log = t.mock.method(console, 'log', () => {});
  const store = { longSetting: async () => undefined } as unknown as Store;
  const mail = new Mail(store, parseMailUrl(`smtp://localhost:${sink.port}`, 'mail@example.org'));
  await mail.send('ada@example.org', 'Hello', 'Hello\n');
  assert.equal(sink.messages[0]?.to, 'ada@example.org');
  assert.deepEqual(log.mock.calls.map((call) => call.arguments), [
    ['The mail server took a message: 250 ok <(address)> queued as 4711'],
  ]);
});
