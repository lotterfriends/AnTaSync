// Shows openapi.json as a readable reference, and the address of this server in the examples.
const element = (tag, properties = {}, ...children) => {
  const node = Object.assign(document.createElement(tag), properties);
  node.append(...children);
  return node;
};

for (const node of document.querySelectorAll('.server')) node.textContent = location.origin;

/** Turns `code` in a description into an element. Nothing else is interpreted. */
const prose = (text) => text.split('`').map((part, i) => (i % 2 ? element('code', { textContent: part }) : part));

const ACCESS = { read: 'Any key', write: 'Write key', device: 'Only devices', public: 'Without a key' };

async function show() {
  const res = await fetch('/docs/openapi.json');
  if (!res.ok) throw new Error(String(res.status));
  const spec = await res.json();
  const resolve = (schema) => (schema.$ref ? spec.components.schemas[schema.$ref.split('/').at(-1)] : schema);

  function typeOf(schema) {
    const { type, items, enum: values, const: only } = resolve(schema);
    if (only !== undefined) return JSON.stringify(only);
    if (values) return values.map((value) => `"${value}"`).join(' or ');
    if (type === 'array') return `list of ${resolve(items).type === 'object' ? 'objects' : `${typeOf(items)}s`}`;
    return [type].flat().join(' or ');
  }

  /** The fields of an object, also those of the objects in its lists. */
  function fields(schema, prefix = '') {
    const { properties = {}, required = [] } = resolve(schema);
    return Object.entries(properties).flatMap(([name, value]) => {
      const inner = value.type === 'array' && resolve(value.items).type === 'object' ? fields(value.items, `${prefix}${name}[].`) : [];
      return [{ name: prefix + name, type: typeOf(value), text: value.description ?? '', isOptional: !required.includes(name) }, ...inner];
    });
  }

  const table = (rows) =>
    element('div', { className: 'scroll' }, element('table', {}, element('tbody', {}, ...rows.map(({ name, type, text, isOptional }) =>
      element('tr', {}, element('td', {}, element('code', { textContent: name })), element('td', {}, isOptional ? `${type}, optional` : type), element('td', {}, ...prose(text)))))));

  function content(title, { content: types }) {
    const [[type, { schema }]] = Object.entries(types);
    if (type !== 'application/json') return [element('h4', { textContent: title }), element('p', {}, ...prose(schema.description))];
    const variants = resolve(schema).oneOf ?? [schema];
    return variants.flatMap((variant) => [element('h4', { textContent: variant.title ? `${title}: ${variant.title}` : title }), table(fields(variant))]);
  }

  function describe(method, path, operation) {
    const { operationId, summary, description, parameters = [], requestBody, responses } = operation;
    const access = operation['x-access'];
    const [[status, success], ...errors] = Object.entries(responses);
    return element(
      'details',
      { id: operationId },
      element(
        'summary',
        {},
        element('span', { className: `method ${method}`, textContent: method.toUpperCase() }),
        element('code', { textContent: path }),
        element('span', { className: `access ${access}`, title: ACCESS[access], textContent: access }),
        element('span', { className: 'what', textContent: summary }),
      ),
      ...(description ? [element('p', {}, ...prose(description))] : []),
      ...(parameters.length
        ? [element('h4', { textContent: 'Parameters' }), table(parameters.map(({ name, schema, required }) => ({ name, type: typeOf(schema), text: schema.description, isOptional: !required })))]
        : []),
      ...(requestBody ? content('Body', requestBody) : []),
      ...(success.content ? content(`Answer ${status}`, success) : [element('h4', { textContent: `Answer ${status}` }), element('p', { textContent: 'Without content.' })]),
      ...(errors.length
        ? [element('h4', { textContent: 'Errors' }), element('ul', {}, ...errors.map(([code, error]) => element('li', {}, `${code} `, ...prose(error.description))))]
        : []),
    );
  }

  for (const { name, description } of spec.tags) {
    const id = name.replaceAll(' ', '-');
    document.querySelector('#tags').append(element('a', { href: `#${id}`, textContent: name }));
    document.querySelector('#operations').append(element('h3', { id, textContent: name }), element('p', { textContent: description }));
    for (const [path, methods] of Object.entries(spec.paths)) {
      for (const [method, operation] of Object.entries(methods)) {
        if (operation.tags.includes(name)) document.querySelector('#operations').append(describe(method, path, operation));
      }
    }
  }
}

/** The reference was not there yet when the browser looked for the target of the address. */
function goToTarget() {
  const target = document.getElementById(decodeURIComponent(location.hash.slice(1)));
  if (!target) return;
  if (target.localName === 'details') target.open = true;
  target.scrollIntoView();
}

show().then(
  () => {
    if (location.hash) goToTarget();
    window.addEventListener('hashchange', goToTarget);
  },
  (error) => {
    console.error(error);
    document.querySelector('#problem').hidden = false;
  },
);
