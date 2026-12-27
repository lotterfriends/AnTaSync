import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';

const site = join(import.meta.dirname, '../site');
// The pages follow the language of the browser. Node.js has the one of the system there.
Object.defineProperty(globalThis, 'navigator', { value: { languages: ['en'] } });
const files = { view: '../site/account/view.js', format: '../site/ui/format.js' };
const { browserName, sortEntries } = await import(files.view);
const { formatAge, formatSize, formatTime } = await import(files.format);

test('the page for users writes sizes and times like the apps', () => {
  assert.deepEqual([0, 999, 31_000, 4_200_000].map(formatSize), ['0 bytes', '999 bytes', '31 KB', '4.2 MB']);
  const now = new Date(2026, 11, 27, 6, 30);
  const before = (days: number, minutes = 0) => now.getTime() - (days * 24 * 60 + minutes) * 60_000;
  assert.equal(formatTime(before(0, 25), now), 'today, 06:05');
  assert.equal(formatTime(before(1), now), '2026-12-26, 06:30');
  const ages = [before(0, -5), before(0, 1), before(0, 130), before(1), before(20), before(59), before(800)];
  assert.deepEqual(
    ages.map((time) => formatAge(time, now.getTime())),
    ['just now', '1 minute ago', '2 hours ago', '1 day ago', '2 weeks ago', '1 month ago', '2 years ago'],
  );
});

test('folders stay in front, and the name decides between equals', () => {
  const entries = [
    { path: 'A', isFolder: true },
    { path: 'B', isFolder: true },
    { path: 'a', size: 2, modified: 1 },
    { path: 'b', size: 1, modified: 3 },
    { path: 'c', size: 2, modified: 2 },
  ];
  const paths = (order: string, isReversed = false) =>
    sortEntries(entries, order, isReversed).map((entry: { path: string }) => entry.path).join('');
  assert.equal(paths('name'), 'ABabc');
  assert.equal(paths('name', true), 'BAcba');
  assert.equal(paths('changed'), 'ABacb');
  assert.equal(paths('size'), 'ABbac');
  assert.equal(paths('size', true), 'BAcab');
});

test('every icon that the pages ask for exists', () => {
  const sources = ['account/index.html', 'account/script.js', 'account/icons.js', 'admin/index.html', 'admin/script.js'];
  const source = sources.map((path) => readFileSync(join(site, path), 'utf8')).join('\n');
  const icons = new Set([...readFileSync(join(site, 'ui/icons.svg'), 'utf8').matchAll(/ id="([^"]+)"/g)].map((match) => match[1]!));
  const used = [
    ...[...source.matchAll(/icons\.svg#([a-z0-9-]+)/g)].map((match) => match[1]!),
    ...[...source.matchAll(/(?:icon|iconButton|tile)\('([a-z0-9-]+)'|name: '([a-z0-9-]+)', label/g)].map((match) => match[1] ?? match[2]!),
    ...[...source.matchAll(/\['([a-z0-9-]+)', '#[0-9a-f]{6}'/g)].map((match) => `${match[1]}-filled`),
  ];
  assert.ok(used.length > 30);
  assert.deepEqual(used.filter((name) => !icons.has(name)), []);
});

test('browsers get a name that people recognize', () => {
  const agents = {
    'Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0': 'Firefox on Linux',
    'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36': 'Chrome on Android',
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36 Edg/140.0.0.0': 'Edge on Windows',
    'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1': 'Safari on iPhone',
    '': 'Browser',
  };
  for (const [agent, name] of Object.entries(agents)) assert.equal(browserName(agent), name);
});
