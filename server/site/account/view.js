// How the page writes and orders things: the same way as the apps, see app/lib/messages.dart and app/lib/files_view.dart.

export function formatSize(bytes) {
  const units = ['bytes', 'KB', 'MB', 'GB', 'TB'];
  let unit = 0;
  for (; bytes >= 1000 && unit < units.length - 1; unit++) bytes /= 1000;
  return `${bytes.toLocaleString('en', { maximumFractionDigits: unit && bytes < 100 ? 1 : 0 })} ${units[unit]}`;
}

export function formatTime(time, now = new Date()) {
  const date = new Date(time);
  const two = (number) => String(number).padStart(2, '0');
  const clock = `${two(date.getHours())}:${two(date.getMinutes())}`;
  if (date.toDateString() === now.toDateString()) return `today, ${clock}`;
  return `${date.getFullYear()}-${two(date.getMonth() + 1)}-${two(date.getDate())}, ${clock}`;
}

const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;
const UNITS = [[365 * DAY, 'year'], [30 * DAY, 'month'], [7 * DAY, 'week'], [DAY, 'day'], [60 * MINUTE, 'hour'], [MINUTE, 'minute']];

/** How long ago something was, as roughly as people say it. */
export function formatAge(time, now = Date.now()) {
  for (const [length, unit] of UNITS) {
    const count = Math.floor((now - time) / length);
    if (count > 0) return `${count} ${unit}${count === 1 ? '' : 's'} ago`;
  }
  return 'just now';
}

export const ORDERS = { name: 'Name', changed: 'Last change', size: 'Size' };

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
  return [find(browsers) ?? 'Browser', find(systems)].filter(Boolean).join(' on ');
}
