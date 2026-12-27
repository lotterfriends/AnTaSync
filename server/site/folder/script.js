const $ = (selector) => document.querySelector(selector);

// The secret is behind the #, so that it does not get to the server when the link is opened.
function show() {
  const match = /^#(m\.)?[\w-]{43}$/.exec(location.hash);
  const valid = match !== null;
  const byEmail = match?.[1] !== undefined;
  $('#invitation').hidden = !valid;
  $('#incomplete').hidden = valid;
  if (!valid) return;
  $('#number').hidden = !byEmail;
  $('#secret').hidden = byEmail;

  // Only on Android can a link be handed over to the app.
  const android = /Android/i.test(navigator.userAgent);
  $('#android').hidden = $('#open').hidden = !android;
  if (!android) $('#by-hand').textContent = 'Copy the link, and choose “Shared folders” under “Sync” in the app.';
  const link = `${location.origin}/folder/${location.hash}`;
  $('#open a').href = `antasync:${link}`;
  $('#server').textContent = location.origin;
  $('#link code').textContent = link;
}

$('#copy').addEventListener('click', async ({ target }) => {
  try {
    await navigator.clipboard.writeText($('#link code').textContent);
    target.textContent = 'Copied';
  } catch {
    $('#link').hidden = false;
    getSelection().selectAllChildren($('#link code'));
  }
});

addEventListener('hashchange', show);
show();
