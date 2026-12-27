import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';

const site = join(import.meta.dirname, '../site');
const read = (path: string): string => readFileSync(join(site, path), 'utf8');

// Before the page's own modules, which choose the language when they are loaded.
Object.defineProperty(globalThis, 'navigator', { value: { languages: ['fr-FR', 'de-AT', 'en'] } });
const files = { language: '../site/ui/language.js', format: '../site/ui/format.js', german: '../site/ui/de.js' };
const { language, t } = await import(files.language);
const { formatAge, formatDay, formatSize, formatTime } = await import(files.format);
const { german } = (await import(files.german)) as { german: Record<string, string> };

/** The texts that the pages can show, as they are in the source. */
function shownTexts(): Set<string> {
  const texts = new Set<string>();
  for (const page of ['account', 'admin']) {
    // Without scripts, there is no translation either.
    const html = read(`${page}/index.html`).replace(/<noscript>.*?<\/noscript>/gs, '');
    for (const [, text] of html.matchAll(/ (?:title|aria-label|placeholder)="([^"]+)"/g)) texts.add(text!);
    for (const [, text] of html.matchAll(/>([^<]+)</g)) texts.add(text!.trim());
  }
  const scripts = ['account/script.js', 'account/view.js', 'admin/script.js', 'ui/page.js', 'ui/format.js'].map(read);
  for (const [, parts] of scripts.join('\n').matchAll(/\bt\(\s*((?:'[^'\n]*'\s*\+?\s*)+)/g)) {
    texts.add([...parts!.matchAll(/'([^']*)'/g)].map(([, part]) => part).join(''));
  }
  // What is wrong with the mail server, which the page for the operator translates.
  const mail = readFileSync(join(import.meta.dirname, '../src/mail.ts'), 'utf8');
  for (const [, text] of mail.matchAll(/(?:problem|new MailProblem)\('([^']+)'/g)) texts.add(text!);
  const isName = (text: string) => !/[a-z]/i.test(text) || /^(AnTaSync|TLS|STARTTLS)$|mail[.@]example\.org/.test(text);
  return new Set([...texts].map((text) => text.replaceAll('&lt;', '<').replaceAll('&gt;', '>')).filter((text) => !isName(text)));
}

test('everything that the pages show is there in German, and nothing else', () => {
  const texts = shownTexts();
  assert.ok(texts.size > 250);
  assert.deepEqual([...texts].filter((text) => !Object.hasOwn(german, text)), []);
  assert.deepEqual(Object.keys(german).filter((text) => !texts.has(text)), []);
});

test('translations have the same names to fill in', () => {
  const namesIn = (text: string) => [...text.matchAll(/\{\w+\}/g)].map(([name]) => name).sort();
  for (const [text, translated] of Object.entries(german)) assert.deepEqual(namesIn(translated), namesIn(text), text);
});

test('the first language of the browser that is there is used', () => {
  assert.equal(language, 'de');
  assert.equal(t('{count} devices', { count: 3 }), '3 Geräte');
  // A name in braces that comes from a user is not filled in once more.
  assert.equal(t('{name} (this browser)', { name: '{name} $&' }), '{name} $& (dieser Browser)');
  assert.equal(t('Not a text of the pages'), 'Not a text of the pages');
});

test('sizes and times are written the German way', () => {
  assert.deepEqual([0, 4_200_000].map(formatSize), ['0 Byte', '4,2 MB']);
  const now = new Date(2026, 11, 27, 6, 30);
  assert.equal(formatTime(new Date(2026, 11, 27, 6, 5), now), 'heute, 06:05');
  assert.equal(formatTime(new Date(2026, 11, 6, 6, 5), now), '06.12.2026, 06:05');
  assert.equal(formatDay(new Date(2026, 11, 26, 6, 5), now), 'Samstag, 26. Dezember 2026');
  assert.equal(formatAge(now.getTime() - 20 * 24 * 60 * 60_000, now.getTime()), 'vor 2 Wochen');
});
