/** Some systems write `ü` as two characters, others as one. */
const searchable = (text) => text.normalize('NFC').toLowerCase();

/**
 * Files and folders whose path has all words of `query`, at least one of them in the name, as in
 * packages/antasync_core/lib/src/file_manager.dart. Undefined if there is nothing to search for.
 */
export function search(files, query) {
  const words = searchable(query).split(/[\s/]+/).filter(Boolean);
  if (!words.length) return undefined;
  const matches = (path) => {
    const whole = searchable(path);
    const name = whole.slice(whole.lastIndexOf('/') + 1);
    return words.every((word) => whole.includes(word)) && words.some((word) => name.includes(word));
  };
  /** Number of files by path, as folders only exist through their files. */
  const folders = new Map();
  for (const { path } of files) {
    for (let end = path.lastIndexOf('/'); end > 0; end = path.lastIndexOf('/', end - 1)) {
      const folder = path.slice(0, end);
      folders.set(folder, (folders.get(folder) ?? 0) + 1);
    }
  }
  const byPath = new Intl.Collator(undefined, { numeric: true }).compare;
  return {
    folders: [...folders].filter(([path]) => matches(path)).sort(([a], [b]) => byPath(a, b)),
    files: files.filter((file) => matches(file.path)).sort((a, b) => byPath(a.path, b.path)),
  };
}
