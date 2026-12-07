// kozo.js's keepalive rule, run in node against the file itself:
//   node ui/packages/kozo_web/test/kozo_js_test.mjs
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const src = readFileSync(new URL('../web/kozo.js', import.meta.url), 'utf8');
const H = {};
const listeners = {};
const el = () => ({ style: {}, appendChild() {}, addEventListener() {}, remove() {}, click() {} });
const ctx = {
  window: { __mbhost: H, addEventListener: (n, f) => { listeners[n] = f; } },
  document: {
    addEventListener: (n, f) => { listeners[n] = f; },
    createElement: el, head: el(), body: el(), fonts: { addEventListener() {} }, visibilityState: 'visible',
  },
  location: { origin: 'https://kozo.example', search: '', pathname: '/', href: 'https://kozo.example/' },
  history: { replaceState() {} },
  URLSearchParams, TextEncoder, setTimeout, clearTimeout, console, fetch: () => new Promise(() => {}),
};
ctx.window.document = ctx.document;
vm.createContext(ctx);
vm.runInContext(src, ctx);

let failed = 0;
const check = (label, got, want) => {
  if (got === want) console.log(`ok   ${label}`);
  else { console.log(`FAIL ${label}: ${got} (want ${want})`); failed += 1; }
};
const chinese = '字'.repeat(30000); // 30 000 UTF-16 units, 90 000 UTF-8 bytes
check('an ordinary write never carries keepalive', H.kozoKeepalive('PUT', 'short', false), false);
check('a small write as the page goes does', H.kozoKeepalive('PUT', 'short', true), true);
check('a long Chinese body as the page goes does not (UTF-8 bytes over 64 KiB)', H.kozoKeepalive('PUT', chinese, true), false);
check('a GET never does', H.kozoKeepalive('GET', '', true), false);
if (failed) process.exit(1);
console.log('kozo.js: all passed');
