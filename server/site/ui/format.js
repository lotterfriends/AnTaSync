// How the pages write sizes and times. In English, this is the same as in the apps, see app/lib/messages.dart.
import { language, locale, t } from './language.js';

export function formatSize(bytes) {
  const units = [t('bytes'), 'KB', 'MB', 'GB', 'TB'];
  let unit = 0;
  for (; bytes >= 1000 && unit < units.length - 1; unit++) bytes /= 1000;
  return `${bytes.toLocaleString(locale, { maximumFractionDigits: unit && bytes < 100 ? 1 : 0 })} ${units[unit]}`;
}

const two = (number) => String(number).padStart(2, '0');

export function formatTime(time, now = new Date()) {
  const date = new Date(time);
  const clock = `${two(date.getHours())}:${two(date.getMinutes())}`;
  if (date.toDateString() === now.toDateString()) return t('today, {clock}', { clock });
  const parts = [date.getFullYear(), two(date.getMonth() + 1), two(date.getDate())];
  return `${language === 'de' ? parts.reverse().join('.') : parts.join('-')}, ${clock}`;
}

/** With seconds, to tell apart what happened at almost the same time. */
export function formatClock(time) {
  const date = new Date(time);
  return [date.getHours(), date.getMinutes(), date.getSeconds()].map(two).join(':');
}

export function formatDay(time, now = new Date()) {
  const date = new Date(time);
  if (date.toDateString() === now.toDateString()) return t('Today');
  return date.toLocaleDateString(locale, { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
}

const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;
const UNITS = [[365 * DAY, 'year'], [30 * DAY, 'month'], [7 * DAY, 'week'], [DAY, 'day'], [60 * MINUTE, 'hour'], [MINUTE, 'minute']];

/** How long ago something was, as roughly as people say it. */
export function formatAge(time, now = Date.now()) {
  for (const [length, unit] of UNITS) {
    const count = Math.floor((now - time) / length);
    if (count > 0) return new Intl.RelativeTimeFormat(locale).format(-count, unit);
  }
  return t('just now');
}
