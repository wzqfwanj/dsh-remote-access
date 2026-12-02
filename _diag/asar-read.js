// Minimal ASAR reader + targeted grep over the installed DSH checkout.
// Usage:
//   node asar-read.js "<path inside asar>"                 -> print file
//   node asar-read.js "<dir inside asar>" "<needle>"       -> grep with context
const fs = require('fs');

const ASAR = 'C:/Users/26876/AppData/Local/Programs/DeepSeek Harness/resources/app.asar';
const fd = fs.openSync(ASAR, 'r');
const head = Buffer.alloc(16);
fs.readSync(fd, head, 0, 16, 0);
const headerSize = head.readUInt32LE(4);
const jsonLen = head.readUInt32LE(12);
const hb = Buffer.alloc(jsonLen);
fs.readSync(fd, hb, 0, jsonLen, 16);
const header = JSON.parse(hb.toString('utf8'));
const base = 8 + headerSize;

function nodeAt(p) {
  let node = header;
  for (const seg of p.split('/').filter(Boolean)) {
    if (!node.files || !node.files[seg]) return null;
    node = node.files[seg];
  }
  return node;
}

function readFile(p) {
  const n = nodeAt(p);
  if (!n || n.offset === undefined) return null;
  const off = base + parseInt(n.offset, 10);
  const buf = Buffer.alloc(n.size);
  fs.readSync(fd, buf, 0, n.size, off);
  return buf.toString('utf8');
}

function walk(dir, out = []) {
  const n = nodeAt(dir);
  if (!n || !n.files) return out;
  for (const name of Object.keys(n.files)) {
    const p = dir + '/' + name;
    if (n.files[name].files) walk(p, out);
    else out.push(p);
  }
  return out;
}

const target = process.argv[2];
const needle = process.argv[3];

if (!needle) {
  const text = readFile(target);
  if (text === null) {
    console.error('not found:', target);
    process.exit(2);
  }
  process.stdout.write(text);
  process.exit(0);
}

const files = walk(target).filter((p) => /\.(js|cjs|mjs|json|yml|yaml)$/u.test(p));
let hits = 0;
const around = Number(process.env.AROUND || 0);
for (const f of files) {
  let text;
  try {
    text = readFile(f);
  } catch {
    continue;
  }
  if (!text || !text.includes(needle)) continue;
  if (around > 0) {
    let from = 0;
    for (;;) {
      const idx = text.indexOf(needle, from);
      if (idx < 0) break;
      hits += 1;
      console.log('\n### ' + f.replace('dsh/node_modules/@deepseek-ai/', '') + ' @' + idx);
      console.log(text.slice(Math.max(0, idx - around), idx + around).replace(/\n/g, ' '));
      from = idx + needle.length;
      if (hits >= Number(process.env.LIMIT || 20)) process.exit(0);
    }
    continue;
  }
  const lines = text.split('\n');
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i].includes(needle)) continue;
    hits += 1;
    console.log('\n### ' + f.replace('dsh/node_modules/@deepseek-ai/', '') + ':' + (i + 1));
    for (let j = Math.max(0, i - 3); j <= Math.min(lines.length - 1, i + 8); j += 1) {
      console.log(String(j + 1).padStart(5) + ': ' + lines[j].slice(0, 260));
    }
    if (hits >= Number(process.env.LIMIT || 20)) process.exit(0);
  }
}
console.log('hits:', hits);
