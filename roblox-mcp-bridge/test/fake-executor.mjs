#!/usr/bin/env node
// Standalone fake Android executor: separate process so tests can kill it.
// Mirrors the wire protocol of lua/bridge-client.lua (long-poll transport).
import http from 'node:http';
import fs from 'node:fs';

const TOKEN = fs.readFileSync('/root/roblox-mcp-bridge/.token', 'utf8').trim();
const BASE = process.env.BRIDGE_URL || 'http://127.0.0.1:8787';
const SID = process.env.SID || 'android-sim';
const META = { placeId: 142823291, gameName: 'Fish It', localPlayer: 'cob', executor: 'Delta' };

function req(method, p, body) {
  return new Promise((resolve) => {
    const payload = body === undefined ? null : Buffer.from(JSON.stringify(body));
    const r = http.request(`${BASE}${p}`, {
      method,
      headers: {
        authorization: `Bearer ${TOKEN}`,
        ...(payload ? { 'content-type': 'application/json', 'content-length': payload.length } : {}),
      },
    }, (res) => {
      let raw = '';
      res.setEncoding('utf8');
      res.on('data', (c) => (raw += c));
      res.on('end', () => {
        let json = null;
        try { json = raw ? JSON.parse(raw) : null; } catch { json = null; }
        resolve({ status: res.statusCode, json });
      });
    });
    r.on('error', (e) => resolve({ status: -1, json: { error: e.message } }));
    if (payload) r.write(payload);
    r.end();
  });
}

function answer(cmd) {
  switch (cmd.op) {
    case 'status':
      return { id: cmd.id, ok: true, data: { placeId: META.placeId, gameName: META.gameName, localPlayer: META.localPlayer }, logs: [], durationMs: 2 };
    case 'execute':
      return { id: cmd.id, ok: true, data: { result: { ran: cmd.args.code }, returnCount: 1 }, logs: ['sim ok'], durationMs: 3 };
    case 'inspect':
      return { id: cmd.id, ok: true, data: { path: cmd.args.path, className: 'Folder', childCount: 1, childrenPreview: ['Remotes (Folder)'], properties: {}, attributes: {} }, logs: [], durationMs: 2 };
    case 'find_remotes':
      return { id: cmd.id, ok: true, data: { total: 1, remoteEvents: 1, remoteFunctions: 0, bindableEvents: 0, returned: 1, remotes: [{ path: 'ReplicatedStorage.Remotes.CastLine', name: 'CastLine', className: 'RemoteEvent', parentClass: 'Folder' }] }, logs: [], durationMs: 2 };
    default:
      return { id: cmd.id, ok: false, error: 'unknown_op: ' + cmd.op };
  }
}

let hello = true;
process.on('SIGTERM', () => process.exit(0));

while (true) {
  const q = `/v1/poll?sid=${SID}&placeId=${META.placeId}&gameName=${encodeURIComponent(META.gameName)}&localPlayer=${META.localPlayer}&executor=Delta${hello ? '&hello=1' : ''}`;
  const res = await req('GET', q);
  hello = false;
  if (res.status === 200 && res.json?.command) {
    await req('POST', '/v1/result', { ...answer(res.json.command), sid: SID });
  } else if (res.status !== 204) {
    await new Promise((r) => setTimeout(r, 300));
  }
}
