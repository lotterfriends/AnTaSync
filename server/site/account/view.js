// How the page orders things: the same way as the apps, see app/lib/files_view.dart.
import { t } from '../ui/language.js';

export const ORDERS = { name: t('Name'), changed: t('Last change'), size: t('Size') };

/** `entries` come sorted by name, which decides where `order` does not. Folders stay in front. */
export function sortEntries(entries, order, isReversed) {
  const compare = {
    name: () => 0,
    changed: (a, b) => (a.modified ?? 0) - (b.modified ?? 0),
    size: (a, b) => (a.size ?? 0) - (b.size ?? 0),
  }[order];
  const direction = isReversed ? -1 : 1;
  return entries
    .map((entry, position) => ({ entry, position }))
    .sort((a, b) => {
      const aFirst = Number(b.entry.isFolder ?? false) - Number(a.entry.isFolder ?? false);
      return aFirst || direction * (compare(a.entry, b.entry) || a.position - b.position);
    })
    .map(({ entry }) => entry);
}

/** For example “Firefox on Linux”. */
export function browserName(agent = navigator.userAgent) {
  // Many also name those that they want to be taken for, so the order matters.
  const browsers = { Edg: 'Edge', OPR: 'Opera', SamsungBrowser: 'Samsung Internet', Firefox: 'Firefox', FxiOS: 'Firefox', CriOS: 'Chrome', Chrome: 'Chrome', Safari: 'Safari' };
  const systems = { Android: 'Android', iPhone: 'iPhone', iPad: 'iPad', Windows: 'Windows', Macintosh: 'macOS', CrOS: 'ChromeOS', Linux: 'Linux' };
  const find = (names) => Object.entries(names).find(([key]) => agent.includes(key))?.[1];
  const browser = find(browsers) ?? 'Browser';
  const system = find(systems);
  return system ? t('{browser} on {system}', { browser, system }) : browser;
}
