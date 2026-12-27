// Shows Markdown. The page builds every element itself and never takes HTML from the file, so that a file cannot do
// anything with the rights of this page.
import { lexer } from './marked.js';

const LINK = /^(https?|mailto):/i;
const INLINE = { strong: 'strong', em: 'em', del: 'del', paragraph: 'p', blockquote: 'blockquote' };

/** The content of a title is only text for the browser, even while it is parsed. */
const decoder = document.createElement('title');

function decodeEntities(text) {
  if (!text.includes('&')) return text;
  decoder.innerHTML = text.replaceAll('<', '&lt;');
  return decoder.textContent;
}

function element(tag, children = [], properties = {}) {
  const node = Object.assign(document.createElement(tag), properties);
  node.append(...children);
  return node;
}

const showAll = (tokens = []) => tokens.flatMap(show);

function showLink({ href, tokens }) {
  const address = decodeEntities(href);
  if (!LINK.test(address)) return showAll(tokens);
  return [element('a', showAll(tokens), { href: address, target: '_blank', rel: 'noopener noreferrer' })];
}

function showTable({ header, rows }) {
  const row = (cells, tag) =>
    element('tr', cells.map(({ tokens, align }) => element(tag, showAll(tokens), align ? { className: align } : {})));
  const table = element('table', [
    element('thead', [row(header, 'th')]),
    element('tbody', rows.map((cells) => row(cells, 'td'))),
  ]);
  return element('div', [table], { className: 'scroll' });
}

function showList({ ordered, start, items }) {
  const entries = items.map(({ task, tokens }) => element('li', showAll(tokens), task ? { className: 'task' } : {}));
  return ordered ? element('ol', entries, { start }) : element('ul', entries);
}

function show(token) {
  const { type, text, tokens } = token;
  if (type in INLINE) return [element(INLINE[type], showAll(tokens))];
  switch (type) {
    case 'space':
    case 'def':
      return [];
    case 'heading':
      return [element(`h${token.depth}`, showAll(tokens))];
    case 'code':
      return [element('pre', [element('code', [text])])];
    case 'codespan':
      return [element('code', [text])];
    case 'list':
      return [showList(token)];
    case 'checkbox':
      return [element('input', [], { type: 'checkbox', checked: token.checked, disabled: true }), ' '];
    case 'table':
      return [showTable(token)];
    case 'link':
      return showLink(token);
    case 'image':
      // Loading it would tell its server who reads the file, so the page does not allow that.
      return [element('span', [`[${decodeEntities(text) || 'Picture'}]`], { className: 'picture' })];
    case 'br':
    case 'hr':
      return [element(type)];
    case 'html':
      return text.trimStart().startsWith('<!--') ? [] : [text];
    case 'escape':
      return [text];
    default:
      return tokens ? showAll(tokens) : [decodeEntities(text ?? '')];
  }
}

/** The nodes that show `source`. */
export const renderMarkdown = (source) => showAll(lexer(source));
