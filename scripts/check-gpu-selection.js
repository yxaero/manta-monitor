#!/usr/bin/env node
'use strict';
// GPU selection conformance — holds the JavaScript copies of the mantaGpu
// rule to protocol/gpu-selection-vectors.json.
//
//   node scripts/check-gpu-selection.js [gpu-selection-vectors.json]
//
// The path defaults to protocol/gpu-selection-vectors.json; CI runs it with
// none.
//
// Two copies live here: the Electron sim's resolver (src/sensors/mock.js) and
// the panel's click preview (resolvePick in ui/panel.js, which holds a click
// until the host agrees). The Windows, macOS and Linux hosts check the same
// file in their own languages; see the file's "about".
//
// Nothing checked is not a pass. A golden file that is missing, unreadable or
// not JSON, or has no "cases" array or an empty one, is a FAILED line and
// exit 1 - never "passed: 0/0" and never a bare stack trace. So is a case
// without a gpus array or an expect object, and a file in which no case lists
// a GPU (resolvePick would never run). Same rule as Windows --check-protocol.

const fs = require('fs');
const path = require('path');
const { resolveGpu } = require('../src/sensors/mock.js');

const root = path.join(__dirname, '..');
const casesPath = path.resolve(process.argv[2] || path.join(root, 'protocol', 'gpu-selection-vectors.json'));

function fail(why) {
  console.log(`gpu selection FAILED: ${why}`);
  process.exit(1);
}

// The non-empty array under `key` in a golden JSON file, or fail() with why.
function loadGolden(file, key) {
  if (!fs.existsSync(file)) fail(`${file} not found`);
  let text, doc;
  try {
    text = fs.readFileSync(file, 'utf8');
  } catch (e) {
    fail(`${file} cannot be read (${e.code || e.message})`);
  }
  try {
    doc = JSON.parse(text.replace(/^﻿/, ''));
  } catch (e) {
    fail(`${file} is not valid JSON (${e.message})`);
  }
  const items = doc && typeof doc === 'object' && !Array.isArray(doc) ? doc[key] : undefined;
  if (items === undefined || items === null) fail(`${file} has no "${key}" array`);
  if (!Array.isArray(items)) fail(`${file}: "${key}" is not an array`);
  if (!items.length) fail(`${file}: "${key}" array is empty`);
  return items;
}

const cases = loadGolden(casesPath, 'cases');

// resolvePick is browser code with no imports; lift its source out of the
// panel rather than keep a second copy that could drift from the shipped one.
const panelSrc = fs.readFileSync(path.join(root, 'ui', 'panel.js'), 'utf8');
const m = panelSrc.match(/^function resolvePick\([\s\S]*?^}/m);
if (!m) fail('resolvePick not found in ui/panel.js');
let resolvePick;
try {
  resolvePick = new Function(`${m[0]}; return resolvePick;`)();
} catch (e) {
  fail(`resolvePick in ui/panel.js does not compile (${e.message})`);
}

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const isObject = x => x !== null && typeof x === 'object' && !Array.isArray(x);
let failed = 0, picked = 0;
cases.forEach((c, i) => {
  const label = isObject(c) && typeof c.name === 'string' && c.name ? c.name : `case #${i}`;
  let got, mockOk, pick, pickOk = true;
  try {
    if (!isObject(c)) throw new Error('entry is not an object');
    // the id a string, the name a string or null (a GPU whose driver has none)
    const pair = g => Array.isArray(g) && g.length === 2 && typeof g[0] === 'string'
      && (g[1] === null || typeof g[1] === 'string');
    if (!Array.isArray(c.gpus) || !c.gpus.every(pair)) {
      throw new Error('"gpus" missing or not a list of [id, name] pairs (id a string, name a string or null)');
    }
    if (!isObject(c.expect)) throw new Error('"expect" missing or not an object');

    const gpus = c.gpus.map(([id, name]) => ({ id, name }));
    got = resolveGpu(gpus, c.choice);
    mockOk = same(got, c.expect);

    // resolvePick answers -1 for auto, null for "falls back, missing", else the
    // index. It only runs with GPUs listed (the picker needs two).
    if (gpus.length) {
      picked++;
      pick = resolvePick(c.choice, gpus);
      const want = c.expect.auto ? -1 : c.expect.missing ? null : c.expect.index;
      pickOk = pick === want;
    }
  } catch (e) {
    // A malformed case, or a resolver that throws, is this case's FAIL line.
    failed++;
    console.log(`  FAIL ${label}`);
    console.log(`       ${e.message}`);
    return;
  }

  if (mockOk && pickOk) {
    console.log(`  ok   ${label}`);
    return;
  }
  failed++;
  console.log(`  FAIL ${label}`);
  if (c.why) console.log(`       ${c.why}`);
  if (!mockOk) console.log(`       mock.js   expect ${JSON.stringify(c.expect)}\n                 got    ${JSON.stringify(got)}`);
  if (!pickOk) console.log(`       panel.js  resolvePick gave ${JSON.stringify(pick)}`);
});

if (!failed && !picked) fail(`no case in ${casesPath} lists a GPU, so the panel's resolvePick was never checked`);

console.log(failed
  ? `\ngpu selection FAILED: ${failed} of ${cases.length}`
  : `\ngpu selection passed: ${cases.length}/${cases.length}`);
process.exit(failed ? 1 : 0);
