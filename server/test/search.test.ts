import assert from 'node:assert/strict';
import { test } from 'node:test';

test('the search on the page for users finds files and folders everywhere', async () => {
  const file: string = '../site/account/search.js';
  const { search } = await import(file);
  const files = ['Holiday/2026/Beach photo.jpg', 'Holiday/list.txt', 'photos/x', 'Gru\u0308\u00dfe.txt'].map((path) => ({ path }));
  const paths = (query: string) => {
    const found = search(files, query);
    return [...found.folders.map(([path, count]: [string, number]) => `${path}/ ${count}`), ...found.files.map((f: { path: string }) => f.path)];
  };
  assert.deepEqual(paths('photo'), ['photos/ 1', 'Holiday/2026/Beach photo.jpg']);
  assert.deepEqual(paths(' PHOTO  holiday'), ['Holiday/2026/Beach photo.jpg']);
  assert.deepEqual(paths('holiday/list'), ['Holiday/list.txt']);
  assert.deepEqual(paths('holiday'), ['Holiday/ 2'], 'not everything in it');
  assert.deepEqual(paths('GR\u00dc\u00dfE'), ['Gru\u0308\u00dfe.txt']);
  assert.deepEqual(paths('photo train'), []);
  assert.equal(search(files, ' / '), undefined);
});
