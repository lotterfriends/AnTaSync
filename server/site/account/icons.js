// The icons of the app. `icons.svg` has the drawings.
const NAMESPACE = 'http://www.w3.org/2000/svg';

function node(tag, attributes) {
  const result = document.createElementNS(NAMESPACE, tag);
  for (const [name, value] of Object.entries(attributes)) result.setAttribute(name, value);
  return result;
}

const use = (name, attributes) => node('use', { href: `/account/icons.svg#${name}`, ...attributes });

export function icon(name) {
  const result = node('svg', { class: 'icon', 'aria-hidden': 'true' });
  result.append(use(name));
  return result;
}

/** As in app/lib/file_icons.dart. */
const KINDS = [
  ['image', '#8e5bd0', 'png jpg jpeg gif webp bmp svg heic avif tif tiff'],
  ['movie', '#c2477f', 'mp4 mkv mov webm avi'],
  ['music-note', '#d0662b', 'mp3 flac ogg opus m4a wav'],
  ['inventory-2', '#8a6d3b', 'zip gz xz 7z rar tar'],
  ['article', '#2f6fc4', 'doc docx odt rtf'],
  ['table-chart', '#2e8b57', 'xls xlsx ods csv tsv'],
  ['co-present', '#d0662b', 'ppt pptx odp'],
  ['notes', '#5b6b73', 'txt text log'],
  ['edit-note', '#5b6b73', 'md markdown'],
  ['code', '#5b6b73', 'json xml yaml yml toml ini conf html css js sh'],
  ['picture-as-pdf', '#c8443c', 'pdf'],
  ['key', '#00696e', 'kdbx'],
];
const KIND_OF = new Map(KINDS.flatMap(([name, color, types]) => types.split(' ').map((type) => [type, [name, color]])));

function entryIcon(shape, sign, color, top) {
  const result = node('svg', { class: 'entry-icon', viewBox: '0 0 48 48', 'aria-hidden': 'true' });
  result.append(use(shape));
  if (sign) result.append(use(`${sign}-filled`, { x: 13.9, y: top, width: 20.2, height: 20.2, fill: color }));
  return result;
}

export const folderIcon = (isShared) => entryIcon('folder-entry', isShared && 'group', 'var(--on-accent)', 18.7);

/** A sheet with a sign for the kind of file. */
export function fileIcon(type) {
  const [sign, color] = KIND_OF.get(type) ?? ['insert-drive-file', '#5b6b73'];
  return entryIcon('file-entry', sign, color, 16.3);
}
