import assert from 'node:assert/strict';
import { test } from 'node:test';
import { parseMailUrl } from '../src/mail.ts';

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
