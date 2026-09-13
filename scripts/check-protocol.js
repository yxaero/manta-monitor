#!/usr/bin/env node
'use strict';
// SYSMON protocol conformance — holds the shipping encoder to the golden
// vectors in protocol/test-vectors.json.
//
//   node scripts/check-protocol.js
//
// The Deck plugin has a second encoder in Python, checked against the SAME
// vectors by deck/manta-link/test_protocol.py. That shared file is what keeps
// the two implementations from drifting; a shared prose document does not.
//
// Run both in CI.

const fs = require('fs');
const path = require('path');
const { encodeSysmon } = require('../src/manta-link.js');

const vectorsPath = path.join(__dirname, '..', 'protocol', 'test-vectors.json');
const { vectors } = JSON.parse(fs.readFileSync(vectorsPath, 'utf8'));

const hex = b => Array.from(b).map(x => x.toString(16).padStart(2, '0')).join(' ');

let failed = 0;
for (const v of vectors) {
  const buf = encodeSysmon(v.snapshot);
  const got = hex(buf.slice(0, 10));
  const tail = Array.from(buf.slice(10));

  const headOk = got === v.expect;
  const tailOk = tail.every(x => x === 0);
  const lenOk = buf.length === 64;

  if (headOk && tailOk && lenOk) {
    console.log(`  ok   ${v.name}`);
    continue;
  }
  failed++;
  console.log(`  FAIL ${v.name}`);
  console.log(`       ${v.why}`);
  if (!headOk) {
    console.log(`       expect  ${v.expect}`);
    console.log(`       got     ${got}`);
    const e = v.expect.split(' '), g = got.split(' ');
    for (let i = 0; i < 10; i++) {
      if (e[i] !== g[i]) console.log(`       byte[${i}]: expect ${e[i]}, got ${g[i]}`);
    }
  }
  if (!lenOk) console.log(`       length: expect 64, got ${buf.length}`);
  if (!tailOk) {
    const i = tail.findIndex(x => x !== 0);
    console.log(`       reserved byte[${10 + i}] is ${tail[i]}, must be 0`);
  }
}

console.log();
if (failed) {
  console.error(`protocol conformance FAILED: ${failed}/${vectors.length}`);
  process.exit(1);
}
console.log(`protocol conformance passed: ${vectors.length}/${vectors.length}`);
