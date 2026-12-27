// The languages of the pages for users and for the operator. The English text is also the key for the other languages.
import { german } from './de.js';

const LANGUAGES = {
  // With the date and time as in the rest of Europe.
  en: { name: 'English', locale: 'en-GB', texts: {} },
  de: { name: 'Deutsch', locale: 'de', texts: german },
};
const SETTING = 'antasync-language';

/** What was chosen on the page, or else the first language of the browser that is there, or else English. */
function choose() {
  let chosen;
  try {
    chosen = localStorage.getItem(SETTING);
  } catch {
    // Some browsers can be set to refuse this.
  }
  const inAddress = new URLSearchParams(globalThis.location?.search).get('language');
  const wanted = [chosen, inAddress, ...navigator.languages].map((tag) => tag?.split('-')[0].toLowerCase());
  return wanted.find((tag) => Object.hasOwn(LANGUAGES, tag)) ?? 'en';
}

export const language = choose();
const { texts } = LANGUAGES[language];
export const { locale } = LANGUAGES[language];

/** `text` in the language of the page, with `values` in place of the names in { }. */
export function t(text, values = {}) {
  const found = Object.hasOwn(texts, text) ? texts[text] : text;
  return found.replace(/\{(\w+)\}/g, (whole, name) => (Object.hasOwn(values, name) ? values[name] : whole));
}

const ATTRIBUTES = ['title', 'aria-label', 'placeholder'];

function translate(root) {
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
  while (walker.nextNode()) {
    const node = walker.currentNode;
    if (node.nodeType === Node.TEXT_NODE) {
      const text = node.nodeValue.trim();
      if (text) node.nodeValue = node.nodeValue.replace(text, () => t(text));
      continue;
    }
    for (const name of ATTRIBUTES) if (node.hasAttribute(name)) node.setAttribute(name, t(node.getAttribute(name)));
    if (node.localName === 'template') translate(node.content);
  }
}

/**
 * Translates what is in the HTML, and lets the user choose the language in every `select.language`. The page is then loaded
 * anew, if `mayReload` agrees.
 */
export function translatePage(mayReload = async () => true) {
  document.documentElement.lang = language;
  translate(document);
  for (const select of document.querySelectorAll('select.language')) {
    select.replaceChildren(...Object.entries(LANGUAGES).map(([value, { name }]) => new Option(name, value, value === language, value === language)));
    select.addEventListener('change', async () => {
      const { value } = select;
      // Until the page is loaded anew, it stays as it is.
      select.value = language;
      if (!(await mayReload())) return;
      try {
        localStorage.setItem(SETTING, value);
      } catch {
        location.search = `?language=${value}`;
        return;
      }
      location.reload();
    });
  }
}
