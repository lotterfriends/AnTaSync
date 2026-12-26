const $ = (selector) => document.querySelector(selector);

// The code is behind the #, so that it does not get into the logs of the server.
function show() {
  const code = decodeURIComponent(location.hash.slice(1)).toUpperCase();
  const valid = /^([A-Z2-7]{5}-){3}[A-Z2-7]{5}$/.test(code);
  $('#invitation').hidden = !valid;
  $('#incomplete').hidden = valid;
  if (!valid) return;

  // Only on Android can a link be handed over to the app.
  const android = /Android/i.test(navigator.userAgent);
  $('#android').hidden = $('#open').hidden = !android;
  if (!android) $('#by-hand').textContent = 'Choose “New” in the app and enter these two.';
  $('#open a').href = `antasync:${location.origin}/join/#${code}`;
  $('#server').textContent = location.origin;
  $('#code').textContent = code;
}

$('#copy').addEventListener('click', async ({ target }) => {
  try {
    await navigator.clipboard.writeText($('#code').textContent);
    target.textContent = 'Copied';
  } catch {
    getSelection().selectAllChildren($('#code'));
  }
});

addEventListener('hashchange', show);
show();
