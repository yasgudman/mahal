#!/usr/bin/env node
/**
 * Roblox Executor MCP Bridge — MCP server (stdio)
 *
 * A thin, reusable MCP wrapper over the local bridge daemon. Any number of
 * these can run at once (Hermes, t3 code, Antigravity CLI) because they only
 * make HTTP requests to 127.0.0.1 — they never bind a port or own the session.
 *
 * Env:
 *   BRIDGE_URL    daemon base url (default http://127.0.0.1:8787)
 *   BRIDGE_TOKEN  shared auth token (required)
 *   BRIDGE_SID    pin to one executor session (optional)
 */
import http from 'node:http';
import https from 'node:https';

const BRIDGE_URL = process.env.BRIDGE_URL || 'http://127.0.0.1:8787';
const TOKEN = process.env.BRIDGE_TOKEN || '';
const PIN_SID = process.env.BRIDGE_SID || '';
const SERVER_INFO = { name: 'roblox-executor-bridge', version: '1.0.0' };

if (!TOKEN) {
  // stderr only: stdout is the MCP channel and must stay clean JSON.
  console.error('[mcp] BRIDGE_TOKEN is not set');
}

/* ------------------------------------------------------------- http client */
function request(method, path, body, timeoutMs = 150_000) {
  return new Promise((resolve, reject) => {
    const url = new URL(path, BRIDGE_URL);
    const payload = body === undefined ? null : Buffer.from(JSON.stringify(body));
    const lib = url.protocol === 'https:' ? https : http;
    const req = lib.request(
      {
        method,
        hostname: url.hostname,
        port: url.port,
        path: url.pathname + url.search,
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
          if (!raw) return resolve({ status: res.statusCode, json: null });
          try { resolve({ status: res.statusCode, json: JSON.parse(raw) }); }
          catch { resolve({ status: res.statusCode, json: { ok: false, error: 'bad_json', raw: raw.slice(0, 400) } }); }
        });
      }
    );
    req.setTimeout(timeoutMs, () => req.destroy(new Error('bridge_timeout')));
    req.on('error', reject);
    if (payload) req.write(payload);
    req.end();
  });
}

function withSid(args) {
  const sid = args?.sid || PIN_SID;
  return sid ? { sid } : {};
}

/* ---------------------------------------------------------------- MCP tools */
const TOOLS = [
  {
    name: 'roblox_status',
    description:
      'Check whether a Roblox executor is connected to the bridge, and report its PlaceId, game name, LocalPlayer and executor name. Call this first: it tells you if any other roblox_* call can work.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
  {
    name: 'roblox_execute',
    description:
      'Run Luau source on the connected Roblox client and return its return value, printed output and error. Runs on the client (LocalScript context) via loadstring. The value returned from the chunk is serialized back to JSON-friendly form.',
    inputSchema: {
      type: 'object',
      properties: {
        code: { type: 'string', description: 'Luau source to execute on the client.' },
        timeout_ms: { type: 'integer', description: 'Max wait for the executor, default 30000, max 120000.', minimum: 1000, maximum: 120000 },
        sid: { type: 'string', description: 'Target executor session id. Omit to use the most recently active one.' },
      },
      required: ['code'],
      additionalProperties: false,
    },
  },
  {
    name: 'roblox_inspect',
    description:
      'Inspect an instance in the live DataModel by dot path (e.g. "game.Workspace.FishingZones"). Returns className, selected properties, attributes and a children summary. Use depth/children_limit to control payload size.',
    inputSchema: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Dot path starting with "game", e.g. game.ReplicatedStorage.Remotes.' },
        properties: {
          type: 'array',
          items: { type: 'string' },
          description: 'Extra property names to read. Common ones (Name, ClassName, Parent) are always included.',
        },
        depth: { type: 'integer', description: 'Child recursion depth, 0 = direct children only. Default 0, max 3.', minimum: 0, maximum: 3 },
        children_limit: { type: 'integer', description: 'Max children listed per level. Default 50, max 200.', minimum: 1, maximum: 200 },
        sid: { type: 'string', description: 'Target executor session id. Omit for the active one.' },
      },
      required: ['path'],
      additionalProperties: false,
    },
  },
  {
    name: 'roblox_find_remotes',
    description:
      'Scan for RemoteEvent and RemoteFunction instances under ReplicatedStorage (and optionally Workspace). Returns full paths and class names — use it to map the game\'s client-server surface before hooking anything.',
    inputSchema: {
      type: 'object',
      properties: {
        include_workspace: { type: 'boolean', description: 'Also scan Workspace. Default false (keeps the result small).' },
        name_filter: { type: 'string', description: 'Only return remotes whose full path contains this substring (case-insensitive).' },
        limit: { type: 'integer', description: 'Max remotes returned. Default 300, max 1000.', minimum: 1, maximum: 1000 },
        sid: { type: 'string', description: 'Target executor session id. Omit for the active one.' },
      },
      additionalProperties: false,
    },
  },
];

function ok(text, obj) {
  return { content: [{ type: 'text', text: text }, ...(obj ? [{ type: 'text', text: JSON.stringify(obj, null, 2) }] : [])], isError: false };
}
function fail(error, detail) {
  const payload = { ok: false, error, ...(detail ? { detail } : {}) };
  return { content: [{ type: 'text', text: JSON.stringify(payload, null, 2) }], isError: true };
}

async function callTool(name, args) {
  if (name === 'roblox_status') {
    const { status, json } = await request('GET', '/v1/status', undefined, 15_000);
    if (status !== 200 || !json?.ok) return fail('daemon_unreachable', json?.error || `http ${status}`);
    const active = (json.sessions || []).find((s) => s.sid === json.activeSessionId);
    let text;
    if (json.connected && active) {
      const m = active.meta || {};
      text =
        `Executor connected: ${m.gameName || 'unknown game'} ` +
        `(place ${m.placeId ?? '?'}, player ${m.localPlayer || '?'}` +
        `${m.executor ? ', ' + m.executor : ''})`;
    } else {
      text = 'No executor connected. Start the Lua client (AutoExec) on the Android executor.';
      const stale = (json.sessions || [])[0];
      if (stale) {
        const secs = Math.round((stale.idleMs || 0) / 1000);
        text += ` Last known session ${stale.sid} has been unreachable for ${secs}s.`;
      }
    }
    return ok(text, json);
  }

  if (name === 'roblox_execute') {
    if (!args?.code || typeof args.code !== 'string') return fail('code_required');
    const { status, json } = await request(
      'POST',
      '/v1/call',
      { op: 'execute', args: { code: args.code }, timeoutMs: args.timeout_ms || 30_000, ...withSid(args) },
      150_000
    );
    if (status !== 200) {
      return fail(json?.error || 'bridge_error', json?.detail || `bridge returned HTTP ${status}`);
    }
    if (!json.ok) return fail(json.error || 'execute_failed', json.detail);
    // Printed output is the point of running `print()` on the client — do not
    // drop it. Show it above the JSON so the agent sees it without parsing.
    const logs = Array.isArray(json.logs) ? json.logs : [];
    const header = logs.length ? `Executed on client. Client output:\n${logs.join('\n')}` : 'Executed on client.';
    return ok(header, { data: json.data, logs, durationMs: json.durationMs ?? null });
  }

  if (name === 'roblox_inspect') {
    if (!args?.path) return fail('path_required');
    const { status, json } = await request(
      'POST',
      '/v1/call',
      {
        op: 'inspect',
        args: {
          path: args.path,
          properties: args.properties || [],
          depth: args.depth ?? 0,
          childrenLimit: args.children_limit ?? 50,
        },
        timeoutMs: 30_000,
        ...withSid(args),
      },
      90_000
    );
    if (status !== 200) {
      return fail(json?.error || 'bridge_error', json?.detail || `bridge returned HTTP ${status}`);
    }
    if (!json.ok) return fail(json.error || 'inspect_failed', json.detail);
    return ok(`Inspected ${args.path}`, json.data);
  }

  if (name === 'roblox_find_remotes') {
    const { status, json } = await request(
      'POST',
      '/v1/call',
      {
        op: 'find_remotes',
        args: {
          includeWorkspace: args?.include_workspace === true,
          nameFilter: args?.name_filter || '',
          limit: args?.limit ?? 300,
        },
        timeoutMs: 30_000,
        ...withSid(args || {}),
      },
      90_000
    );
    if (status !== 200) {
      return fail(json?.error || 'bridge_error', json?.detail || `bridge returned HTTP ${status}`);
    }
    if (!json.ok) return fail(json.error || 'find_remotes_failed', json.detail);
    const n = Array.isArray(json.data?.remotes) ? json.data.remotes.length : 0;
    return ok(`Found ${n} remote(s).`, json.data);
  }

  return fail('unknown_tool', name);
}

/* ------------------------------------------------------------ JSON-RPC loop */
let buf = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk) => {
  buf += chunk;
  let idx;
  while ((idx = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, idx).trim();
    buf = buf.slice(idx + 1);
    if (!line) continue;
    let msg;
    try { msg = JSON.parse(line); } catch { continue; }
    handle(msg);
  }
});

function write(obj) {
  process.stdout.write(JSON.stringify(obj) + '\n');
}

async function handle(msg) {
  const { id, method, params } = msg;
  const isNotification = id === undefined || id === null;

  try {
    if (method === 'initialize') {
      return write({
        jsonrpc: '2.0',
        id,
        result: {
          protocolVersion: params?.protocolVersion || '2024-11-05',
          capabilities: { tools: { listChanged: false } },
          serverInfo: SERVER_INFO,
          instructions:
            'Roblox executor bridge. Call roblox_status first. roblox_execute runs Luau on the client; roblox_inspect walks the DataModel; roblox_find_remotes lists RemoteEvents/RemoteFunctions.',
        },
      });
    }
    if (method === 'notifications/initialized') return;
    if (method === 'ping') return write({ jsonrpc: '2.0', id, result: {} });
    if (method === 'tools/list') return write({ jsonrpc: '2.0', id, result: { tools: TOOLS } });
    if (method === 'tools/call') {
      const out = await callTool(params?.name, params?.arguments || {});
      return write({ jsonrpc: '2.0', id, result: out });
    }
    if (isNotification) return;
    return write({ jsonrpc: '2.0', id, error: { code: -32601, message: `Method not found: ${method}` } });
  } catch (err) {
    if (isNotification) return;
    return write({
      jsonrpc: '2.0',
      id,
      error: { code: -32603, message: String(err?.message || err) },
    });
  }
}

process.stdin.on('end', () => process.exit(0));
