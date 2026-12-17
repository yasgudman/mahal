#!/usr/bin/env node
// Fill lua/bridge-client.lua with the real token and the VPS's Tailscale IP.
// Refuses to emit a script that still has placeholders.
import fs from 'node:fs';
import { execFileSync } from 'node:child_process';

const ROOT = '/root/roblox-mcp-bridge';
const SRC = `${ROOT}/lua/bridge-client.lua`;
const OUT = `${ROOT}/lua/bridge-client.ready.lua`;

function tailscaleV4() {
  try {
    const ip = execFileSync('tailscale', ['ip', '-4'], { encoding: 'utf8', timeout: 8000 }).trim().split('\n')[0];
    return /^100\./.test(ip) ? ip : null;
  } catch { return null; }
}

const ip = process.argv[2] || process.env.BRIDGE_PUBLIC_HOST || tailscaleV4();
const token = (process.env.BRIDGE_TOKEN || fs.readFileSync(`${ROOT}/.token`, 'utf8')).trim();
const port = process.env.BRIDGE_PORT || '8787';

if (!ip) {
  console.error('No Tailscale IPv4 yet. Run `tailscale up`, log in, then re-run. Nothing written.');
  process.exit(2);
}
if (token.length < 16) {
  console.error('Token looks wrong (too short). Nothing written.');
  process.exit(3);
}

let lua = fs.readFileSync(SRC, 'utf8');
const before = lua;
lua = lua
  .replace(/^local BRIDGE_HOST = ".*?"/m, `local BRIDGE_HOST = "${ip}"`)
  .replace(/^local BRIDGE_PORT = \d+/m, `local BRIDGE_PORT = ${port}`)
  .replace(/^local BRIDGE_TOKEN = ".*?"/m, `local BRIDGE_TOKEN = "${token}"`);

if (lua === before) {
  console.error('No placeholder lines matched — check lua/bridge-client.lua. Nothing written.');
  process.exit(4);
}

fs.writeFileSync(OUT, lua, { mode: 0o644 });

// Read it back: a deliverable that still says CHANGE_ME is worse than none.
const check = fs.readFileSync(OUT, 'utf8');
if (/CHANGE_ME|100\.101\.102\.103/.test(check)) {
  console.error('Refusing: generated file still contains placeholders.');
  process.exit(5);
}

console.log(`OK wrote ${OUT}`);
console.log(`   host=${ip} port=${port} token=${token.slice(0, 4)}…${token.slice(-4)} (${token.length} chars)`);
console.log(`   ${check.split('\n').length} lines`);
