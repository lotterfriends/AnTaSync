// Writes a ZIP file without compression.

const CRC_TABLE = Uint32Array.from({ length: 256 }, (_, n) => {
  for (let bit = 0; bit < 8; bit++) n = n & 1 ? 0xedb88320 ^ (n >>> 1) : n >>> 1;
  return n;
});

function crc32(bytes, before) {
  let crc = ~before;
  for (let i = 0; i < bytes.length; i++) crc = CRC_TABLE[(crc ^ bytes[i]) & 255] ^ (crc >>> 8);
  return ~crc >>> 0;
}

/** Beyond this, the fields of the format are too small. Programs differ in how well they know the larger ones. */
export const MAX_ZIP_FILES = 65_000;
export const MAX_ZIP_BYTES = 4e9;

const UTF8_NAMES = 0x0800;

/** Little-endian numbers as pairs of a value and its size in bytes. */
function fields(...pairs) {
  const bytes = [];
  for (const [value, size] of pairs) for (let i = 0; i < size; i++) bytes.push(Math.floor(value / 256 ** i) & 255);
  return new Uint8Array(bytes);
}

/** The time in the zone of the user, as the format wants it. It starts in 1980. */
function dosTime(ms) {
  const d = new Date(Math.min(Math.max(ms, new Date(1980, 0, 1).getTime()), new Date(2107, 11, 31).getTime()));
  return [
    [(d.getHours() << 11) | (d.getMinutes() << 5) | (d.getSeconds() >> 1), 2],
    [((d.getFullYear() - 1980) << 9) | ((d.getMonth() + 1) << 5) | d.getDate(), 2],
  ];
}

export class ZipWriter {
  #parts = [];
  #directory = [];
  #offset = 0;
  #count = 0;

  /** `chunks` are the pieces of the content, one after the other. */
  async add(path, modified, chunks) {
    // To some programs on Windows, a backslash separates folders, and could lead out of the folder to unpack to.
    const name = new TextEncoder().encode(path.replaceAll('\\', '_'));
    const content = [];
    let crc = 0;
    let size = 0;
    for await (const chunk of chunks) {
      crc = crc32(chunk, crc);
      size += chunk.length;
      // Browsers can move blobs out of memory, which matters for large files.
      content.push(new Blob([chunk]));
    }
    const common = [[20, 2], [UTF8_NAMES, 2], [0, 2], ...dosTime(modified), [crc, 4], [size, 4], [size, 4], [name.length, 2], [0, 2]];
    const header = fields([0x04034b50, 4], ...common);
    this.#directory.push(fields([0x02014b50, 4], [20, 2], ...common, [0, 2], [0, 2], [0, 2], [0, 4], [this.#offset, 4]), name);
    this.#parts.push(header, name, ...content);
    this.#offset += header.length + name.length + size;
    this.#count++;
  }

  finish() {
    const length = this.#directory.reduce((sum, part) => sum + part.length, 0);
    const end = fields([0x06054b50, 4], [0, 2], [0, 2], [this.#count, 2], [this.#count, 2], [length, 4], [this.#offset, 4], [0, 2]);
    return new Blob([...this.#parts, ...this.#directory, end], { type: 'application/zip' });
  }
}
