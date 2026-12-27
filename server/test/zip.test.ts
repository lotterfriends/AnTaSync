import assert from 'node:assert/strict';
import { test } from 'node:test';
import { crc32 } from 'node:zlib';

test('the browser writes a valid ZIP file', async () => {
  const file: string = '../site/share/zip.js';
  const { ZipWriter } = await import(file);
  const zip = new ZipWriter();
  const time = new Date(2026, 11, 27, 13, 14, 16).getTime();
  await zip.add('Photos/Grüße.txt', time, [Buffer.from('Hello '), Buffer.from('world')]);
  await zip.add('Photos/..\\up', 0, []);
  const bytes = Buffer.from(await zip.finish().arrayBuffer());

  const end = bytes.length - 22;
  assert.equal(bytes.readUInt32LE(end), 0x06054b50);
  assert.equal(bytes.readUInt16LE(end + 10), 2);
  let entry = bytes.readUInt32LE(end + 16);
  assert.equal(entry + bytes.readUInt32LE(end + 12), end);
  const found = [];
  for (let i = 0; i < 2; i++) {
    assert.equal(bytes.readUInt32LE(entry), 0x02014b50);
    const nameLength = bytes.readUInt16LE(entry + 28);
    const local = bytes.readUInt32LE(entry + 42);
    assert.equal(bytes.readUInt32LE(local), 0x04034b50);
    // Version, flags, method, time, checksum, sizes and length of the name are the same in both places.
    assert.deepEqual(bytes.subarray(local + 4, local + 30), bytes.subarray(entry + 6, entry + 32));
    const start = local + 30 + nameLength;
    const content = bytes.subarray(start, start + bytes.readUInt32LE(entry + 24));
    assert.equal(bytes.readUInt32LE(entry + 16), crc32(content));
    found.push([bytes.subarray(entry + 46, entry + 46 + nameLength).toString(), content.toString()]);
    if (i === 0) {
      assert.equal(bytes.readUInt16LE(entry + 12), (13 << 11) | (14 << 5) | 8);
      assert.equal(bytes.readUInt16LE(entry + 14), (46 << 9) | (12 << 5) | 27);
    }
    entry += 46 + nameLength;
  }
  assert.deepEqual(found, [['Photos/Grüße.txt', 'Hello world'], ['Photos/.._up', '']]);
});
