#!/usr/bin/env node
// Drive all four MCP tools against the REAL Lua client running under LuaJIT.
// Proves the Lua file works, not just the Node fake executor.
import { spawn } from 'node:child_process';

const TOKEN = (await import('node:fs')).readFileSync(process.env.BRIDGE_TOKEN_FILE || '/root/roblox-mcp-bridge/.token', 'utf8').trim();
// Point this at a throwaway daemon (see test/run-isolated.sh). Left on the
// production port it drives the REAL phone client, so assertions about the
// fake DataModel (Remotes/CastLine) fail for reasons that aren't bugs.
const BASE = process.env.BRIDGE_URL || 'http://127.0.0.1:8787';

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
const show = (label, r) => {
  const blocks = r.content.map((c) => c.text);
  console.log(`\n### ${label}`);
  for (const b of blocks) console.log(b.length > 400 ? b.slice(0, 400) + '…' : b);
};

await rpc('initialize', { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'lua-e2e', version: '1' } });

const results = {};
show('roblox_status', results.status = await call('roblox_status'));
show('roblox_execute (arithmetic)', results.exec1 = await call('roblox_execute', { code: 'return 6 * 7' }));
show('roblox_execute (print capture)', results.exec2 = await call('roblox_execute', { code: 'print("hello from the phone")\nreturn #game:GetService("ReplicatedStorage"):GetChildren()' }));
show('roblox_execute (error path)', results.exec3 = await call('roblox_execute', { code: 'error("intentional failure")' }));
show('roblox_inspect (game.ReplicatedStorage)', results.inspect = await call('roblox_inspect', { path: 'game.ReplicatedStorage' }));
show('roblox_inspect (nested path)', results.inspect2 = await call('roblox_inspect', { path: 'game.ReplicatedStorage.Remotes' }));
show('roblox_find_remotes', results.remotes = await call('roblox_find_remotes', {}));

mcp.kill('SIGTERM');

// Verdict, printed as plain lines the shell can count.
// content is an array of {type, text} blocks, not strings.
const txt = (r) => r.content.map((c) => c.text || '').join('\n');
const checks = [
  ['status says connected', /connected|Fish It/i.test(txt(results.status))],
  ['execute returns 42', /"result":\s*42/.test(txt(results.exec1))],
  ['execute captures stdout', /hello from the phone/.test(txt(results.exec2))],
  ['execute reports errors', /intentional failure/.test(txt(results.exec3))],
  ['inspect lists Remotes', /Remotes/.test(txt(results.inspect))],
  ['inspect resolves nested', /CastLine/.test(txt(results.inspect2))],
  ['find_remotes finds CastLine', /CastLine/.test(txt(results.remotes))],
  ['find_remotes sees RemoteFunction', /GetInventory/.test(txt(results.remotes))],
];
let pass = 0;
console.log('\n=== verdict ===');
for (const [name, ok] of checks) { console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}`); if (ok) pass++; }
console.log(`\n${pass}/${checks.length} checks passed`);
process.exit(pass === checks.length ? 0 : 1);
