// Bundles the server into a single executable file that needs nothing but Node.js 26:
//
//   dist/antasync-server.cjs  →  node dist/antasync-server.cjs
import { chmod } from 'node:fs/promises';
import { build } from 'esbuild';

const outfile = 'dist/antasync-server.cjs';

await build({
  entryPoints: ['src/main.ts'],
  outfile,
  bundle: true,
  platform: 'node',
  target: 'node26',
  format: 'cjs',
  minify: true,
  legalComments: 'eof',
  // Optional parts of the PostgreSQL driver that are not used.
  external: ['pg-native', 'cloudflare:sockets'],
  banner: { js: '#!/usr/bin/env node' },
  logLevel: 'info',
});
await chmod(outfile, 0o755);
