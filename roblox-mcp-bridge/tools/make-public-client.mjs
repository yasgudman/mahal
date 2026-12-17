#!/usr/bin/env node
// Build the PUBLIC, token-bearing client that is served from raw.githubusercontent.
//
// Why a separate file: lua/bridge-client.lua stays a clean template (placeholder
// token) and lua/bridge-client.ready.lua stays gitignored for local use. This one
// is intentionally committed so the phone can `loadstring(game:HttpGet(url))`.
// The repo is public, so treat the token inside as compromised-by-design.
import fs from 'node:fs';
import { execFileSync } from 'node:child_process';

const ROOT = '/root/roblox-mcp-bridge';
const SRC = `${ROOT}/lua/bridge-client.lua`;
const OUT = `${ROOT}/client.lua`;

const OWNER = process.env.GH_OWNER || 'yasgudman';
const REPO = process.env.GH_REPO || 'mahal';
const BRANCH = process.env.GH_BRANCH || 'main';
const PATH_IN_REPO = 'roblox-mcp-bridge/client.lua';

const ip = process.env.BRIDGE_PUBLIC_HOST || (() => {
  try {
    const got = execFileSync('tailscale', ['ip', '-4'], { encoding: 'utf8', timeout: 8000 })
      .trim().split('\n')[0];
    return /^100\./.test(got) ? got : null;
  } catch { return null; }
})();

const token = (process.env.BRIDGE_TOKEN || fs.readFileSync(`${ROOT}/.token`, 'utf8')).trim();
const port = process.env.BRIDGE_PORT_PUBLIC || '8787';

if (!ip) { console.error('No Tailscale IPv4. Nothing written.'); process.exit(2); }
if (token.length < 16) { console.error('Token too short. Nothing written.'); process.exit(3); }

let lua = fs.readFileSync(SRC, 'utf8');
const before = lua;
lua = lua
  .replace(/^local BRIDGE_HOST = ".*?"/m, `local BRIDGE_HOST = "${ip}"`)
  .replace(/^local BRIDGE_PORT = \d+/m, `local BRIDGE_PORT = ${port}`)
  .replace(/^local BRIDGE_TOKEN = ".*?"/m, `local BRIDGE_TOKEN = "${token}"`);

if (lua === before) { console.error('No placeholder lines matched. Nothing written.'); process.exit(4); }

lua = `-- AUTO-GENERATED from lua/bridge-client.lua by tools/make-public-client.mjs\n` +
      `-- Do not edit here; edit the template and regenerate.\n` + lua;

fs.writeFileSync(OUT, lua, { mode: 0o644 });

const written = fs.readFileSync(OUT, 'utf8');
if (/CHANGE_ME|100\.101\.102\.103/.test(written)) {
  console.error('Refusing: output still contains placeholders.');
  process.exit(5);
}

const raw = `https://raw.githubusercontent.com/${OWNER}/${REPO}/${BRANCH}/${PATH_IN_REPO}`;
const ver = Date.now().toString(36);

console.log(`wrote ${OUT} (${written.length} bytes, ${written.split('\n').length} lines)`);
console.log(`host=${ip} port=${port} token=${token.slice(0, 4)}…${token.slice(-4)}`);
console.log('\n--- loader for Delta ---');
console.log(`loadstring(game:HttpGet("${raw}?v=${ver}", true))()`);
