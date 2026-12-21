// node woff2_tool.js decompress|compress IN OUT  (wawoff2, MIT; NODE_PATH must reach it)
'use strict';
const woff2 = require('wawoff2');
const fs = require('fs');
const [mode, input, output] = process.argv.slice(2);
if (mode !== 'decompress' && mode !== 'compress') { console.error('mode?'); process.exit(2); }
woff2[mode](fs.readFileSync(input)).then(r => fs.writeFileSync(output, Buffer.from(r)), e => { console.error(e); process.exit(1); });
