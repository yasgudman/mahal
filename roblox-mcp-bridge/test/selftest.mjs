#!/usr/bin/env node
/**
 * End-to-end selftest, no Roblox needed.
 *
 *   fake executor (long-poll, same wire protocol as the Lua client)
 *        ⇅ HTTP
 *   bridge daemon
 *        ⇅ HTTP
 *   MCP server over stdio  <- assertions run here
 */
import { spawn } from 'node:child_process';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const PORT = 18877;
const TOKEN = 'selftest-token-0123456789abcdef';
const BASE = `http://127.0.0.1:${PORT}`;

const results = [];
function check(name, cond, detail) {
  results.push({ name, pass: !!cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  → ' + JSON.stringify(detail)}`);
}

function req(method, p, body) {
  const payload = body === undefined ? null : Buffer.from(JSON.stringify(body));
  let handle = null;
  const promise = new Promise((resolve, reject) => {
    handle = http.request(
      `${BASE}${p}`,
      {
        method,
        headers: {
          authorization: `Bearer ${TOKEN}`,
          ...(payload ? { 'content-type': 'application/json', 'content-length': payload.length } : {}),
        },
      },
      (res) => {
        let raw = '';
        res.setEncoding('utf8');
        res.on('data', (c) => (raw += c));
        res.on('end', () => {
          let json = null;
          try { json = raw ? JSON.parse(raw) : null; } catch { json = { ok: false, error: 'non_json', raw: raw.slice(0, 200) }; }
          resolve({ status: res.statusCode, json });
        });
      }
    );
    handle.on('error', reject);
    if (payload) handle.write(payload);
    handle.end();
  });
  promise.handle = () => handle;
  return promise;
}

/* ------------------------------------------------------------ the daemon */
const daemon = spawn(process.execPath, [path.join(ROOT, 'src/daemon.mjs')], {
  env: {
    ...process.env,
    BRIDGE_BIND: '127.0.0.1',
    BRIDGE_PORT: String(PORT),
    BRIDGE_TOKEN: TOKEN,
    BRIDGE_POLL_WAIT: '5',
    BRIDGE_CMD_TIMEOUT: '10',
  },
  stdio: ['ignore', 'pipe', 'pipe'],
});
let dlog = '';
daemon.stdout.on('data', (d) => (dlog += d.toString()));
daemon.stderr.on('data', (d) => (dlog += d.toString()));

await new Promise((r) => setTimeout(r, 1200));
check('daemon starts and answers /healthz', (await req('GET', '/healthz')).json?.ok === true, dlog.slice(0, 300));

/* ------------------------------------------------------- fake executor */
const SID = 'test-sid-1';
const seen = [];

/** Pretends to be the Lua client: long-polls, answers like a real client. */
function handleCommand(cmd) {
  seen.push(cmd.op);
  console.log('    [fake-exec] got', cmd.op, JSON.stringify(cmd.args || {}).slice(0,60));
  if (cmd.op === 'status') {
    return {
      id: cmd.id, ok: true,
      data: { placeId: 142823291, gameName: 'Fish It', localPlayer: 'cob', executor: 'Delta' },
      logs: [], durationMs: 3,
    };
  }
  if (cmd.op === 'execute') {
    const code = cmd.args?.code || '';
    if (code.includes('syntax_error')) {
      return { id: cmd.id, ok: false, error: 'bridge:1: Expected identifier', logs: [], durationMs: 1 };
    }
    if (code.includes('throw')) {
      return { id: cmd.id, ok: false, error: 'bridge:1: boom', logs: ['before crash'], durationMs: 2 };
    }
    return {
      id: cmd.id, ok: true,
      data: { result: { echo: code, ran: true }, returnCount: 1 },
      logs: ['hello from luau'], durationMs: 4,
    };
  }
  if (cmd.op === 'inspect') {
    return {
      id: cmd.id, ok: true,
      data: {
        path: cmd.args?.path,
        className: 'ReplicatedStorage',
        childCount: 2,
        childrenPreview: ['Remotes (Folder)', 'Shared (Folder)'],
        properties: { Name: 'ReplicatedStorage', ClassName: 'ReplicatedStorage' },
        attributes: {},
      },
      logs: [], durationMs: 2,
    };
  }
  if (cmd.op === 'find_remotes') {
    return {
      id: cmd.id, ok: true,
      data: {
        total: 2, remoteEvents: 2, remoteFunctions: 0, bindableEvents: 0, returned: 2,
        remotes: [
          { path: 'ReplicatedStorage.Remotes.CastLine', name: 'CastLine', className: 'RemoteEvent', parentClass: 'Folder' },
          { path: 'ReplicatedStorage.Remotes.SellFish', name: 'SellFish', className: 'RemoteEvent', parentClass: 'Folder' },
        ],
      },
      logs: [], durationMs: 5,
    };
  }
  return { id: cmd.id, ok: false, error: 'unknown_op' };
}

let polling = true;
let activePoll = null;   // lets the test cut the connection like a real disconnect
async function pollLoop() {
  let hello = true;
  while (polling) {
    try {
      const q = `/v1/poll?sid=${SID}&placeId=142823291&gameName=Fish%20It&localPlayer=cob${hello ? '&hello=1' : ''}`;
      const resPromise = req('GET', q);
      activePoll = resPromise.handle();
      const res = await resPromise;
      activePoll = null;
      hello = false;
      if (res.status === 200 && res.json?.command) {
        const out = handleCommand(res.json.command);
        await req('POST', '/v1/result', { ...out, sid: SID });
      } else {
        await new Promise((r) => setTimeout(r, 50));
      }
    } catch {
      await new Promise((r) => setTimeout(r, 200));
    }
  }
}
const poller = pollLoop();
await new Promise((r) => setTimeout(r, 1200));

/* --------------------------------------------------------- MCP server */
const mcp = spawn(process.execPath, [path.join(ROOT, 'src/mcp-server.mjs')], {
  env: { ...process.env, BRIDGE_URL: BASE, BRIDGE_TOKEN: TOKEN },
  stdio: ['pipe', 'pipe', 'pipe'],
});
let mbuf = '';
const pending = new Map();
let nextId = 1;
mcp.stdout.setEncoding('utf8');
mcp.stdout.on('data', (d) => {
  mbuf += d;
  let i;
  while ((i = mbuf.indexOf('\n')) >= 0) {
    const line = mbuf.slice(0, i).trim();
    mbuf = mbuf.slice(i + 1);
    if (!line) continue;
    let msg;
    try { msg = JSON.parse(line); } catch { continue; }
    if (msg.id && pending.has(msg.id)) { pending.get(msg.id)(msg); pending.delete(msg.id); }
  }
});
let merr = '';
mcp.stderr.on('data', (d) => (merr += d.toString()));

function rpc(method, params) {
  const id = nextId++;
  return new Promise((resolve, reject) => {
    pending.set(id, resolve);
    mcp.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
    setTimeout(() => {
      if (pending.has(id)) {
        pending.delete(id);
        reject(new Error('rpc timeout ' + method + ' ' + JSON.stringify(params?.name || '') + ' ' + JSON.stringify(params?.arguments || {})));
      }
    }, 20_000);
  });
}

const init = await rpc('initialize', { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'selftest', version: '1' } });
check('MCP initialize handshake', init.result?.serverInfo?.name === 'roblox-executor-bridge', init);

mcp.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized', params: {} }) + '\n');

const list = await rpc('tools/list', {});
const names = (list.result?.tools || []).map((t) => t.name).sort();
check('exposes exactly the 4 required tools',
  JSON.stringify(names) === JSON.stringify(['roblox_execute', 'roblox_find_remotes', 'roblox_inspect', 'roblox_status']),
  names);

const call = (name, args) => rpc('tools/call', { name, arguments: args || {} });
const textOf = (r) => (r.result?.content || []).map((c) => c.text).join('\n');

/* ---- roblox_status ---- */
const st = await call('roblox_status');
check('roblox_status reports the executor', /Fish It/.test(textOf(st)), textOf(st).slice(0, 300));
check('roblox_status exposes placeId + localPlayer',
  (() => { const j = JSON.parse((st.result.content[1] || {}).text || '{}'); const s = j.sessions?.[0]; return s?.meta?.placeId === 142823291 && s?.meta?.localPlayer === 'cob'; })(),
  textOf(st));

/* ---- roblox_execute ---- */
const ex = await call('roblox_execute', { code: 'return "hi"' });
check('roblox_execute returns the Luau return value',
  (() => {
    try {
      const j = JSON.parse((ex.result.content[1] || {}).text || '{}');
      // Shape is now { data: { result, returnCount }, logs, durationMs }.
      return (j.data?.result?.echo ?? j.result?.echo) === 'return "hi"';
    } catch { return false; }
  })(),
  textOf(ex));

const exErr = await call('roblox_execute', { code: 'syntax_error' });
check('roblox_execute surfaces a Luau compile error as isError', exErr.result?.isError === true && /Expected identifier/.test(textOf(exErr)), textOf(exErr));

/* ---- roblox_inspect ---- */
const ins = await call('roblox_inspect', { path: 'game.ReplicatedStorage', depth: 1 });
check('roblox_inspect returns className + children',
  (() => { const j = JSON.parse((ins.result.content[1] || {}).text || '{}'); return j.className === 'ReplicatedStorage' && Array.isArray(j.childrenPreview); })(),
  textOf(ins));

/* ---- roblox_find_remotes ---- */
const rem = await call('roblox_find_remotes', {});
check('roblox_find_remotes lists RemoteEvents with full paths',
  (() => { const j = JSON.parse((rem.result.content[1] || {}).text || '{}'); return j.remotes?.some((r) => r.path === 'ReplicatedStorage.Remotes.CastLine'); })(),
  textOf(rem));

/* ---- concurrency: three agents at once on the same daemon ---- */
const agent2 = spawn(process.execPath, [path.join(ROOT, 'src/mcp-server.mjs')], {
  env: { ...process.env, BRIDGE_URL: BASE, BRIDGE_TOKEN: TOKEN },
  stdio: ['pipe', 'pipe', 'pipe'],
});
let b2 = '';
const pend2 = new Map();
let id2 = 1;
agent2.stdout.setEncoding('utf8');
agent2.stdout.on('data', (d) => {
  b2 += d;
  let i;
  while ((i = b2.indexOf('\n')) >= 0) {
    const line = b2.slice(0, i).trim(); b2 = b2.slice(i + 1);
    if (!line) continue;
    let m; try { m = JSON.parse(line); } catch { continue; }
    if (m.id && pend2.has(m.id)) { pend2.get(m.id)(m); pend2.delete(m.id); }
  }
});
const rpc2 = (method, params) => {
  const id = id2++;
  return new Promise((res, rej) => {
    pend2.set(id, res);
    agent2.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
    setTimeout(() => rej(new Error('timeout2')), 20_000);
  });
};
await rpc2('initialize', { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'a2', version: '1' } });
const [a, b, c] = await Promise.all([
  call('roblox_execute', { code: 'return 1' }),
  rpc2('tools/call', { name: 'roblox_execute', arguments: { code: 'return 2' } }),
  call('roblox_status'),
]);
check('three concurrent calls across two agents all succeed',
  !a.result?.isError && !b.result?.isError && !c.result?.isError,
  { a: textOf(a).slice(0, 120), b: textOf(b).slice(0, 120), c: textOf(c).slice(0, 120) });

/* ---- auth is actually enforced ---- */
const bad = await new Promise((resolve) => {
  const r = http.request(`${BASE}/v1/status`, { headers: { authorization: 'Bearer wrong-token-xxxxxxxxxx' } }, (res) => {
    let raw = ''; res.on('data', (c) => (raw += c)); res.on('end', () => resolve({ status: res.statusCode, raw }));
  });
  r.on('error', () => resolve({ status: 0 })); r.end();
});
check('requests with a wrong token get 401', bad.status === 401, bad);

console.log('--- daemon log before offline check ---');
console.log(dlog.split('\n').slice(-12).join('\n'));

/* ---- no executor connected ---- */
polling = false;
// A real disconnect kills the parked request; just flipping the flag would
// leave the executor still parked and reachable.
if (activePoll) { try { activePoll.destroy(); } catch {} }
await poller.catch(() => {});
await new Promise((r) => setTimeout(r, 300));
const off = await call('roblox_execute', { code: 'return 1' });
check('calling execute with no executor returns a clean error, not a crash',
  off.result?.isError === true && /no_executor_connected/.test(textOf(off)), textOf(off));

/* --------------------------------------------------------------- teardown */
for (const p of [mcp, agent2, daemon]) { try { p.kill('SIGTERM'); } catch {} }
await new Promise((r) => setTimeout(r, 400));

const passed = results.filter((r) => r.pass).length;
console.log(`\n${passed}/${results.length} checks passed`);
if (merr.trim()) console.log('mcp stderr:', merr.slice(0, 400));
process.exit(passed === results.length ? 0 : 1);
