#!/usr/bin/env node
'use strict';
// SYSMON protocol conformance — holds the shipping encoder to the golden
// vectors in protocol/test-vectors.json.
//
//   node scripts/check-protocol.js [test-vectors.json]
//
// The path defaults to protocol/test-vectors.json; CI runs it with none.
//
// The Deck plugin has a second encoder in Python, checked against the SAME
// vectors by deck/manta-link/test_protocol.py. That shared file is what keeps
// the two implementations from drifting; a shared prose document does not.
//
// Run both in CI.
//
// Nothing checked is not a pass. A golden file that is missing, unreadable or
// not JSON, or has no "vectors" array or an empty one, is a FAILED line and
// exit 1 - never "passed: 0/0" and never a bare stack trace. A vector without
// a snapshot object or an expect string is that vector's own FAIL line, and
// the rest are still checked. Same rule as Windows --check-protocol, macOS and
// Linux --conformance and the Deck runner (protocol/sysmon-v1.md section 6).

const fs = require('fs');
const path = require('path');
const { encodeSysmon } = require('../src/manta-link.js');

const vectorsPath = path.resolve(process.argv[2] || path.join(__dirname, '..', 'protocol', 'test-vectors.json'));

function fail(why) {
  console.error(`protocol conformance FAILED: ${why}`);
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

const vectors = loadGolden(vectorsPath, 'vectors');

const hex = b => Array.from(b).map(x => x.toString(16).padStart(2, '0')).join(' ');
const isObject = x => x !== null && typeof x === 'object' && !Array.isArray(x);

let failed = 0;
vectors.forEach((v, i) => {
  const label = isObject(v) && typeof v.name === 'string' && v.name ? v.name : `vector #${i}`;

  // A malformed entry is that vector's FAIL line, not a crash of the run.
  let buf;
  try {
    if (!isObject(v)) throw new Error('entry is not an object');
    if (!isObject(v.snapshot)) throw new Error('"snapshot" missing or not an object');
    if (typeof v.expect !== 'string' || !v.expect.trim()) throw new Error('"expect" missing or not a string');
    buf = encodeSysmon(v.snapshot);
  } catch (e) {
    failed++;
    console.log(`  FAIL ${label}`);
    console.log(`       ${e.message}`);
    return;
  }

  const got = hex(buf.slice(0, 10));
  const tail = Array.from(buf.slice(10));

  const headOk = got === v.expect;
  const tailOk = tail.every(x => x === 0);
  const lenOk = buf.length === 64;

  if (headOk && tailOk && lenOk) {
    console.log(`  ok   ${label}`);
    return;
  }
  failed++;
  console.log(`  FAIL ${label}`);
  if (v.why) console.log(`       ${v.why}`);
  if (!headOk) {
    console.log(`       expect  ${v.expect}`);
    console.log(`       got     ${got}`);
    const e = v.expect.trim().split(/\s+/), g = got.split(' ');
    if (e.length !== 10) console.log(`       expect lists ${e.length} bytes; it must be the first 10 of the frame`);
    for (let j = 0; j < 10; j++) {
      if (e[j] !== g[j]) console.log(`       byte[${j}]: expect ${e[j] === undefined ? '(none)' : e[j]}, got ${g[j]}`);
    }
  }
  if (!lenOk) console.log(`       length: expect 64, got ${buf.length}`);
  if (!tailOk) {
    const j = tail.findIndex(x => x !== 0);
    console.log(`       reserved byte[${10 + j}] is ${tail[j]}, must be 0`);
  }
});

console.log();
if (failed) {
  console.error(`protocol conformance FAILED: ${failed}/${vectors.length}`);
  process.exit(1);
}
console.log(`protocol conformance passed: ${vectors.length}/${vectors.length}`);
