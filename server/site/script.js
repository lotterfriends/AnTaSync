// The example at the top: encrypts the text the way AnTaSync does (AES-256-GCM with a random nonce in front),
// shows the result as the server's view, and decrypts it again for the phone.
async function startDemo() {
  const scene = document.getElementById('demo');
  const note = document.getElementById('note');
  const cipher = document.getElementById('cipher');
  const copy = document.getElementById('copy');

  // Browsers only offer encryption on secure pages. Without it, the example stays a picture.
  if (!globalThis.crypto?.subtle) {
    note.readOnly = true;
    document.querySelector('.hint').remove();
    document.getElementById('demo-note').textContent = 'An example of what each side can read.';
    return;
  }

  const key = await crypto.subtle.generateKey({ name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
  let latest = 0;
  let timer;

  async function update() {
    const run = ++latest;
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const data = await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, key, new TextEncoder().encode(note.value));
    if (run !== latest) return;
    cipher.textContent = btoa(String.fromCharCode(...iv, ...new Uint8Array(data)));
    scene.classList.add('syncing');
    clearTimeout(timer);
    timer = setTimeout(async () => {
      const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, key, data);
      if (run !== latest) return;
      copy.textContent = new TextDecoder().decode(plain);
      scene.classList.remove('syncing');
    }, 500);
  }

  note.addEventListener('input', update);
  update();
}

function addCopyButtons() {
  if (!navigator.clipboard) return;
  for (const block of document.querySelectorAll('.code')) {
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = 'Copy';
    button.addEventListener('click', async () => {
      try {
        await navigator.clipboard.writeText(block.querySelector('code').textContent);
        button.textContent = 'Copied';
      } catch {
        button.textContent = 'Copy failed';
      }
      setTimeout(() => (button.textContent = 'Copy'), 2000);
    });
    block.prepend(button);
  }
}

addCopyButtons();
startDemo();
