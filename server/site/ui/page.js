// What the pages for users and for the operator are built with.
import { t } from './language.js';

export const $ = (selector, root = document) => root.querySelector(selector);

export function element(tag, properties = {}, ...children) {
  const node = Object.assign(document.createElement(tag), properties);
  node.append(...children);
  return node;
}

// --- Icons ---

const NAMESPACE = 'http://www.w3.org/2000/svg';

export function drawing(tag, attributes) {
  const result = document.createElementNS(NAMESPACE, tag);
  for (const [name, value] of Object.entries(attributes)) result.setAttribute(name, value);
  return result;
}

/** One of the drawings in `icons.svg`. */
export const use = (name, attributes) => drawing('use', { href: `/ui/icons.svg#${name}`, ...attributes });

export function icon(name) {
  const result = drawing('svg', { class: 'icon', 'aria-hidden': 'true' });
  result.append(use(name));
  return result;
}

export function iconButton(name, label, action, isDisabled = false) {
  const button = element('button', { type: 'button', className: 'round', title: label, disabled: isDisabled }, icon(name));
  button.setAttribute('aria-label', label);
  button.addEventListener('click', action);
  return button;
}

export const tile = (name, title, details, ...buttons) =>
  element('li', {}, icon(name), element('div', {}, element('p', { textContent: title }), element('p', { className: 'hint', textContent: details })), ...buttons);

export function drawQr(svg, rows) {
  const path = drawing('path', {
    d: rows.flatMap((row, y) => [...row].map((dark, x) => (dark === '1' ? `M${x} ${y}h1v1h-1z` : ''))).join(''),
  });
  svg.setAttribute('viewBox', `-4 -4 ${rows.length + 8} ${rows.length + 8}`);
  svg.setAttribute('shape-rendering', 'crispEdges');
  svg.replaceChildren(path);
}

// --- Running something ---

/** Something that the user should read. */
export class Failure extends Error {
  constructor(message, code) {
    super(message);
    this.code = code;
  }
}

export const messageOf = (problem) => (problem instanceof Failure ? problem.message : t('Something went wrong.'));

/** The areas where something is running. One can be here more than once. */
const busy = [];
export const isBusy = () => busy.length > 0;

/** Also for buttons that were made while something is running. */
export function updateButtons() {
  for (const button of document.querySelectorAll('button')) button.disabled = busy.some((area) => area.contains(button));
}

/** Runs `work` with the buttons of `area` turned off, and shows there what went wrong. */
export async function attempt(area, work) {
  const error = $('.error', area);
  error.textContent = '';
  busy.push(area);
  updateButtons();
  try {
    await work();
  } catch (problem) {
    if (!(problem instanceof Failure)) console.error(problem);
    error.textContent = messageOf(problem);
    error.scrollIntoView({ block: 'nearest' });
  } finally {
    busy.splice(busy.indexOf(area), 1);
    updateButtons();
  }
}

// --- Pages and questions ---

/** `tab` is where the page belongs in the navigation. */
export function showPage(name, tab = name) {
  for (const page of document.querySelectorAll('.page')) page.hidden = page.id !== name;
  for (const button of document.querySelectorAll('#tabs button')) {
    if (button.value === tab) button.setAttribute('aria-current', 'page');
    else button.removeAttribute('aria-current');
  }
  $('.app .error').textContent = '';
  scrollTo(0, 0);
}

const question = $('#question');
let answer = () => {};

/** Whether the user agrees. */
export function agree(title, text, action, isDangerous = true) {
  const yes = $('[name=yes]', question);
  $('h2', question).textContent = title;
  $('p', question).textContent = text;
  yes.textContent = action;
  yes.classList.toggle('danger', isDangerous);
  answer(false);
  question.showModal();
  return new Promise((done) => (answer = done));
}

function close(isYes) {
  answer(isYes);
  question.close();
}

$('[name=yes]', question).addEventListener('click', () => close(true));
$('[name=cancel]', question).addEventListener('click', () => close(false));
// The Escape key. Browsers may report this only after the next question is there.
question.addEventListener('close', () => question.open || answer(false));
