#!/usr/bin/env node
// Verify the LIVE systemd daemon through the MCP server, with a real separate
// executor process that can be killed.
import { spawn } from 'node:child_process';
import http from 'node:http';
import fs from 'node:fs';

const TOKEN = fs.readFileSync('/root/roblox-mcp-bridge/.token', 'utf8').trim();
const BASE = 'http://127.0.0.1:8787';

function req(method, p, body) {
  return new Promise((resolve) => {
    const payload = body === undefined ? null : Buffer.from(JSON.stringify(body));
    const r = http.request(`${BASE}${p}`, { method, headers: { authorization: `Bearer ${TOKEN}`, ...(payload ? { 'content-type': 'application/json', 'content-length': payload.length } : {}) } }, (res) => {
      let raw = ''; res.setEncoding('utf8');
      res.on('data', (c) => (raw += c));
      res.on('end', () => { let j = null; try { j = raw ? JSON.parse(raw) : null; } catch { j = null; } resolve({ status: res.statusCode, json: j }); });
    });
    r.on('error', (e) => resolve({ status: -1, json: { error: e.message } }));
    if (payload) r.write(payload);
    r.end();
  });
}

const mcp = spawn(process.execPath, ['/root/roblox-mcp-bridge/src/mcp-server.mjs'], {
  env: { ...process.env, BRIDGE_URL: BASE, BRIDGE_TOKEN: TOKEN }, stdio: ['pipe', 'pipe', 'inherit'],
});
let buf = ''; const pending = new Map(); let n = 1;
mcp.stdout.setEncoding('utf8');
mcp.stdout.on('data', (d) => {
  buf += d; let i;
  while ((i = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
    if (!line) continue;
    let m; try { m = JSON.parse(line); } catch { continue; }
    if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); }
  }
});
const rpc = (method, params) => { const id = n++; return new Promise((res) => { pending.set(id, res); mcp.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n'); }); };
const call = async (name, args) => (await rpc('tools/call', { name, arguments: args || {} })).result;
const firstLine = (r) => r.content[0].text.split('\n')[0];

await rpc('initialize', { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'verify', version: '1' } });

console.log('1. status with no executor:');
console.log('   ', firstLine(await call('roblox_status')));

console.log('2. execute with no executor (must be a clean error):');
const e1 = await call('roblox_execute', { code: 'return 1' });
// Errors put the JSON in content[0]; success puts a human header there first.
const jsonOf = (r) => {
  const blocks = r.content.map((c) => c.text || '');
  for (const b of blocks) { try { return JSON.parse(b); } catch {} }
  return { raw: blocks.join('\n') };
};
console.log('   ', JSON.stringify(jsonOf(e1)));

console.log('3. starting a separate fake executor process...');
const ex = spawn(process.execPath, ['/root/roblox-mcp-bridge/test/fake-executor.mjs'], {
  env: { ...process.env, BRIDGE_URL: BASE, SID: 'android-sim' }, stdio: 'ignore',
});
await new Promise((r) => setTimeout(r, 1200));

console.log('4. status with executor:');
console.log('   ', firstLine(await call('roblox_status')));

console.log('5. execute:');
const e2 = await call('roblox_execute', { code: 'return 42' });
console.log('   ', JSON.stringify(jsonOf(e2)));

console.log('6. inspect:');
const i2 = await call('roblox_inspect', { path: 'game.ReplicatedStorage' });
console.log('   ', JSON.stringify(jsonOf(i2)).slice(0, 140));

console.log('7. find_remotes:');
console.log('   ', firstLine(await call('roblox_find_remotes', {})));

console.log('8. killing the executor process...');
ex.kill('SIGKILL');
const started = Date.now();
let flipped = 0;
while (Date.now() - started < 60_000) {
  const st = (await req('GET', '/v1/status')).json;
  if (st && st.connected === false) { flipped = Date.now() - started; break; }
  await new Promise((r) => setTimeout(r, 1000));
}
console.log('    connected -> false after', flipped, 'ms');
console.log('9. status after disconnect:');
console.log('   ', firstLine(await call('roblox_status')));

const e3 = await call('roblox_execute', { code: 'return 1' });
console.log('10. execute after disconnect:', JSON.stringify(jsonOf(e3)));

mcp.kill('SIGTERM');
process.exit(flipped > 0 ? 0 : 1);
