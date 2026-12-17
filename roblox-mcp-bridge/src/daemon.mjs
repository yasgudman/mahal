#!/usr/bin/env node
/**
 * Roblox Executor MCP Bridge — Daemon
 *
 * Persistent server on the VPS. The Android executor connects OUTBOUND to it
 * (HTTP long-poll, or WebSocket when the executor supports it). MCP servers
 * (Hermes / t3 code / Antigravity) talk to this daemon on loopback.
 *
 * Why a daemon at all: multiple agents must be able to drive ONE executor
 * session without fighting over a port. Agents never bind anything; they are
 * HTTP clients. The daemon owns the port, the auth token, and the queue.
 *
 * Env:
 *   BRIDGE_BIND       bind address (default 0.0.0.0)
 *   BRIDGE_PORT       port (default 8787)
 *   BRIDGE_TOKEN      shared auth token (required)
 *   BRIDGE_POLL_WAIT  long-poll hold seconds (default 25)
 *   BRIDGE_CMD_TIMEOUT per-command timeout seconds (default 30)
 */
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { randomUUID, timingSafeEqual } from 'node:crypto';
import { WebSocketServer } from 'ws';

const BIND = process.env.BRIDGE_BIND || '0.0.0.0';
const PORT = Number(process.env.BRIDGE_PORT || 8787);
const TOKEN = process.env.BRIDGE_TOKEN || '';
const POLL_WAIT_MS = Number(process.env.BRIDGE_POLL_WAIT || 25) * 1000;
const CMD_TIMEOUT_MS = Number(process.env.BRIDGE_CMD_TIMEOUT || 30) * 1000;
const MAX_BODY = 2 * 1024 * 1024;
const DELIVERY_GRACE_MS = Number(process.env.BRIDGE_DELIVERY_GRACE || 4) * 1000;

if (!TOKEN || TOKEN.length < 16) {
  console.error('[bridge] BRIDGE_TOKEN missing or shorter than 16 chars; refusing to start');
  process.exit(1);
}

/* ------------------------------------------------------------------ auth */
const tokenBuf = Buffer.from(TOKEN);
function tokenOk(candidate) {
  if (typeof candidate !== 'string') return false;
  const b = Buffer.from(candidate);
  if (b.length !== tokenBuf.length) return false;
  return timingSafeEqual(b, tokenBuf);
}
function authOf(req, url) {
  const h = req.headers.authorization;
  if (h && h.startsWith('Bearer ')) return h.slice(7).trim();
  const q = url.searchParams.get('token');
  return q || '';
}

/* --------------------------------------------------------------- sessions */
/**
 * A session is one executor instance (one Roblox client process).
 *   sid      stable id chosen by the Lua client for its lifetime
 *   meta     placeId / gameName / localPlayer / executor name
 *   transport "poll" | "ws"
 *   queue    commands waiting to be picked up
 *   inflight command currently executing (at most 1: executors are single threaded)
 */
const sessions = new Map();

function getSession(sid) {
  let s = sessions.get(sid);
  if (!s) {
    s = {
      sid,
      meta: {},
      transport: 'poll',
      lastSeen: Date.now(),
      connectedAt: Date.now(),
      queue: [],
      inflight: null,
      pollWaiter: null,
      ws: null,
      commandsRun: 0,
    };
    sessions.set(sid, s);
    console.log(`[bridge] session ${sid} registered`);
  }
  return s;
}

/**
 * Session that should receive work: explicitly named, else freshest.
 *
 * Uses REACHABLE, not ALIVE: `alive` is the generous window shown in status,
 * while "reachable" means the executor is actually listening right now. A
 * polling client refreshes lastSeen on every poll, so once it stops, it must
 * stop receiving commands immediately instead of holding them until timeout.
 */
function pickSession(preferredSid) {
  if (preferredSid) {
    const s = sessions.get(preferredSid);
    return s && isReachable(s) ? s : null;
  }
  const reachable = [...sessions.values()].filter(isReachable).sort((a, b) => b.lastSeen - a.lastSeen);
  return reachable[0] || null;
}

const ALIVE_MS = Number(process.env.BRIDGE_ALIVE_SEC || 90) * 1000;
function isAlive(s) {
  if (s.ws && s.ws.readyState === 1) return true;
  return Date.now() - s.lastSeen < ALIVE_MS;
}

const REACH_MS = Number(process.env.BRIDGE_REACH_SEC || 0) * 1000 || POLL_WAIT_MS + 5000;
/**
 * "Reachable" = the executor is listening for work right now.
 *
 * A parked long-poll is a live connection, even though lastSeen only refreshes
 * when the poll returns — without this check a normal 25s park would look like
 * a dead session and every command sent during it would fail.
 */
function isReachable(s) {
  if (s.ws && s.ws.readyState === 1) return true;
  // A parked poll only counts when its socket is still alive; a phone that lost
  // signal leaves a dead response object behind until 'close' fires.
  if (s.pollWaiter && resUsable(s.pollWaiter.res)) return true;
  if (s.pollWaiter) s.pollWaiter = null;
  return Date.now() - s.lastSeen < REACH_MS;
}

/**
 * Settle commands that can never be delivered. Without this a client that
 * unplugged mid-command would hold the agent until the full timeout.
 */
function sweepOrphans() {
  const now = Date.now();
  for (const s of sessions.values()) {
    if (!s.inflight) continue;
    const cmd = s.inflight;
    if (!isReachable(s) && now - s.lastSeen > REACH_MS) {
      // Let settle() do the state transition: setting settled here first would
      // make its own guard return early and the caller's promise would hang.
      cmd.settle({ ok: false, error: 'executor_disconnected', detail: 'executor stopped polling before answering', commandId: cmd.id });
    }
  }
}
setInterval(sweepOrphans, 2000).unref();

function reapSessions() {
  const now = Date.now();
  for (const [sid, s] of sessions) {
    if (s.isClosedByClient) { sessions.delete(sid); console.log(`[bridge] session ${sid} removed`); continue; }
    const gone = !isReachable(s) && now - s.lastSeen > REACH_MS * 2;
    if (gone || now - s.lastSeen > ALIVE_MS * 10) {
      sessions.delete(sid);
      console.log(`[bridge] session ${sid} reaped (stale, idle ${Math.round((now - s.lastSeen) / 1000)}s)`);
    }
  }
}
setInterval(reapSessions, 30_000).unref();

/* --------------------------------------------------------------- commands */
/**
 * Enqueue a command and resolve when the executor posts its result.
 *
 * Only one command per session may be delivered at a time: an executor runs
 * Luau on one VM, so overlapping commands would interleave output and could
 * not be attributed. The queue plus takeNext() enforces that.
 */
function runCommand(session, op, args, timeoutMs = CMD_TIMEOUT_MS) {
  return new Promise((resolve) => {
    if (!session || !isReachable(session)) {
      resolve({ ok: false, error: 'no_executor_connected', detail: 'no executor is polling right now' });
      return;
    }
    const id = randomUUID();
    const deadline = Date.now() + timeoutMs;

    const finish = (payload) => {
      if (cmd.settled) return;
      cmd.settled = true;
      clearTimeout(timer);
      if (session.inflight === cmd) session.inflight = null;
      resolve(payload);
      // Hand the executor the next queued command if there is one.
      pump(session);
    };

    const timer = setTimeout(() => {
      finish({ ok: false, error: 'timeout', detail: `executor did not answer within ${timeoutMs}ms`, commandId: id });
    }, timeoutMs);

    const cmd = { id, op, args: args || {}, deadline, settled: false, settle: finish, timer };
    session.queue.push(cmd);

    // A command that is never delivered must fail fast, not burn the caller's
    // full timeout. The executor re-polls ~immediately after a 204, so a small
    // grace window covers the gap between two polls.
    const deliveryTimer = setTimeout(() => {
      if (cmd.settled || cmd.delivered) return;
      session.queue = session.queue.filter((c) => c !== cmd);
      finish({ ok: false, error: 'no_executor_connected', detail: 'executor is not collecting commands', commandId: id });
    }, DELIVERY_GRACE_MS);
    cmd.deliveryTimer = deliveryTimer;

    pump(session);
  });
}

/**
 * Push whatever the session can take right now: one command, over whichever
 * transport is live. Long-poll gets priority because the executor is already
 * parked waiting for it.
 */
function pump(session) {
  if (session.pollWaiter) {
    const w = session.pollWaiter;
    session.pollWaiter = null;
    clearTimeout(w.timer);

    // A parked response can already be dead (phone lost signal, socket reset).
    // Handing a command to it would mark it delivered and then hang until the
    // timeout, so validate the socket first and requeue on failure.
    if (!resUsable(w.res)) {
      logDeadWaiter(session);
      return;
    }
    const next = takeNext(session);
    if (next) send(w.res, 200, { command: publicCmd(next) });
    else { try { w.res.writeHead(204, { 'cache-control': 'no-store' }); w.res.end(); } catch {} }
    return;
  }
  if (session.ws && session.ws.readyState === 1) {
    const next = takeNext(session);
    if (next) session.ws.send(JSON.stringify({ type: 'command', command: publicCmd(next) }));
  }
}

function resUsable(res) {
  return !!res && !res.destroyed && !res.writableEnded && res.socket && !res.socket.destroyed;
}

function logDeadWaiter(session) {
  if (!session._deadWaiterLogged) {
    session._deadWaiterLogged = true;
    console.log(`[bridge] session ${session.sid} parked poll was already closed; command stays queued`);
  }
}

function publicCmd(cmd) {
  return { id: cmd.id, op: cmd.op, args: cmd.args, timeoutMs: Math.max(1000, cmd.deadline - Date.now()) };
}

function takeNext(session) {
  // Never hand out a second command while one is executing.
  if (session.inflight) return null;
  const cmd = session.queue.shift();
  if (!cmd) return null;
  if (cmd.settled) return takeNext(session);
  cmd.delivered = true;
  if (cmd.deliveryTimer) clearTimeout(cmd.deliveryTimer);
  session.inflight = cmd;
  return cmd;
}

function settleResult(session, payload) {
  const id = payload?.id;
  const cmd = session.inflight && session.inflight.id === id ? session.inflight : null;
  if (!cmd) {
    // Late result for a timed-out command: keep it out of the way.
    return false;
  }
  session.commandsRun += 1;
  cmd.settle({
    ok: payload.ok !== false,
    commandId: id,
    data: payload.data ?? null,
    logs: payload.logs ?? [],
    error: payload.error ?? null,
    durationMs: payload.durationMs ?? null,
  });
  return true;
}

/* ------------------------------------------------------------------- http */
function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (c) => {
      size += c.length;
      if (size > MAX_BODY) { reject(new Error('payload_too_large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

function send(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': Buffer.byteLength(body),
    'cache-control': 'no-store',
  });
  res.end(body);
}

/** Park a long-poll until a command exists or the hold expires. */
function park(req, res, url, session) {
  const cmd = takeNext(session);
  if (cmd) return send(res, 200, { command: publicCmd(cmd) });

  const t = setTimeout(() => {
    if (session.pollWaiter && session.pollWaiter.res === res) session.pollWaiter = null;
    // 204 keeps mobile HTTP clients cheap: no body, retry at once.
    try { res.writeHead(204, { 'cache-control': 'no-store' }); res.end(); } catch {}
  }, POLL_WAIT_MS);
  session.pollWaiter = { req, res, url, timer: t };
  req.on('close', () => {
    clearTimeout(t);
    if (session.pollWaiter && session.pollWaiter.res === res) session.pollWaiter = null;
    // 'close' fires on every finished request too — a delivered command or a
    // normal 204 ends right here. Only treat it as a disconnect when the
    // response never completed, otherwise each delivered command marks the
    // session dead and sweepOrphans kills the very command in flight.
    if (res.writableEnded) return;
    if (!session.ws || session.ws.readyState !== 1) {
      session.lastSeen = Math.min(session.lastSeen, Date.now() - REACH_MS - 1);
      console.log(`[bridge] session ${session.sid} poll closed (dropped)`);
    }
  });
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const p = url.pathname.replace(/\/+$/, '') || '/';

  if (p === '/healthz') return send(res, 200, { ok: true, uptime: process.uptime(), sessions: sessions.size });

  if (!tokenOk(authOf(req, url))) return send(res, 401, { ok: false, error: 'unauthorized' });

  try {
    /* ---------------- executor: long-poll for the next command ---------- */
    if (p === '/v1/poll' && req.method === 'GET') {
      const sid = url.searchParams.get('sid') || '';
      if (!sid) return send(res, 400, { ok: false, error: 'sid_required' });
      const s = getSession(sid);
      s.transport = 'poll';
      s.lastSeen = Date.now();
      s.meta = mergeMeta(s.meta, url);
      // Send back ack of registration once, then park.
      if (url.searchParams.get('hello') === '1') {
        return send(res, 200, { ack: true, serverTime: Date.now(), sessionId: sid });
      }
      // A new poll can arrive while a command is already queued (e.g. the
      // previous poll died); drain first, otherwise work stalls.
      return park(req, res, url, s);
    }

    /* ---------------- executor: post a command result ------------------ */
    if (p === '/v1/result' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req));
      const sid = body.sid || url.searchParams.get('sid') || '';
      const s = sessions.get(sid);
      if (!s) return send(res, 404, { ok: false, error: 'unknown_session' });
      s.lastSeen = Date.now();
      if (body.meta) s.meta = mergeMeta(s.meta, null, body.meta);
      const accepted = settleResult(s, body);
      return send(res, accepted ? 200 : 409, { ok: accepted });
    }

    /* ---------------- executor: heartbeat ------------------------------ */
    if (p === '/v1/heartbeat' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req) || '{}');
      const sid = body.sid || url.searchParams.get('sid') || '';
      if (!sid) return send(res, 400, { ok: false, error: 'sid_required' });
      const s = getSession(sid);
      s.lastSeen = Date.now();
      if (body.meta) s.meta = mergeMeta(s.meta, null, body.meta);
      if (body.goodbye) s.isClosedByClient = true;
      return send(res, 200, { ok: true, pending: s.queue.length, inflight: !!s.inflight });
    }

    /* ---------------- agent: status ------------------------------------ */
    if (p === '/v1/status' && req.method === 'GET') {
      const list = [...sessions.values()].map(describeSession);
      const active = pickSession(url.searchParams.get('sid'));
      return send(res, 200, {
        ok: true,
        activeSessionId: active?.sid ?? null,
        // connected = an executor can take a command right now. `alive` on each
        // session is the looser historical window; do not conflate the two.
        connected: !!active,
        sessions: list,
        daemon: { version: 1, uptime: process.uptime(), bind: BIND, port: PORT },
      });
    }

    /* ---------------- agent: run one command --------------------------- */
    if (p === '/v1/call' && req.method === 'POST') {
      const body = JSON.parse(await readBody(req) || '{}');
      const op = String(body.op || '');
      if (!ALLOWED_OPS.has(op)) return send(res, 400, { ok: false, error: 'unknown_op', detail: op });
      const session = pickSession(body.sid);
      if (!session) {
        return send(res, 503, {
          ok: false,
          error: 'no_executor_connected',
          detail: 'no executor is polling the bridge right now',
        });
      }
      const timeoutMs = Math.min(120_000, Number(body.timeoutMs) || CMD_TIMEOUT_MS);
      const out = await runCommand(session, op, body.args, timeoutMs);
      return send(res, 200, { ...out, sessionId: session.sid });
    }

    return send(res, 404, { ok: false, error: 'not_found', path: p });
  } catch (err) {
    return send(res, 500, { ok: false, error: 'daemon_error', detail: String(err?.message || err) });
  }
});

const ALLOWED_OPS = new Set(['status', 'execute', 'inspect', 'find_remotes']);

function mergeMeta(prev, url, body) {
  const meta = { ...(prev || {}) };
  const src = body || {};
  const q = (k) => url?.searchParams.get(k) ?? undefined;
  const set = (k, v) => { if (v !== undefined && v !== null && v !== '') meta[k] = v; };
  const pid = src.placeId ?? q('placeId');
  set('placeId', pid === undefined || pid === null || pid === '' ? undefined : Number(pid) || undefined);
  set('jobId', src.jobId ?? q('jobId'));
  set('gameName', src.gameName ?? q('gameName'));
  set('localPlayer', src.localPlayer ?? q('localPlayer'));
  set('executor', src.executor ?? q('executor'));
  set('clientVersion', src.clientVersion ?? q('clientVersion'));
  meta.updatedAt = Date.now();
  return meta;
}

function describeSession(s) {
  return {
    sid: s.sid,
    reachable: isReachable(s),
    alive: isAlive(s),
    idleMs: Date.now() - s.lastSeen,
    meta: s.meta,
    connectedAt: s.connectedAt,
    lastSeen: s.lastSeen,
    queueDepth: s.queue.length,
    busy: !!s.inflight,
    commandsRun: s.commandsRun,
  };
}

/* --------------------------------------------------------------- websocket */
const wss = new WebSocketServer({ noServer: true });

server.on('upgrade', (req, socket, head) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  if (url.pathname.replace(/\/+$/, '') !== '/v1/ws') { socket.destroy(); return; }
  if (!tokenOk(authOf(req, url))) {
    socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
    socket.destroy();
    return;
  }
  wss.handleUpgrade(req, socket, head, (ws) => {
    const sid = url.searchParams.get('sid') || `ws-${randomUUID().slice(0, 8)}`;
    const s = getSession(sid);
    s.ws = ws;
    s.transport = 'ws';
    s.lastSeen = Date.now();
    s.meta = mergeMeta(s.meta, url);
    console.log(`[bridge] session ${sid} websocket attached`);
    ws.send(JSON.stringify({ type: 'welcome', sessionId: sid, serverTime: Date.now() }));

    ws.on('message', (raw) => {
      let msg;
      try { msg = JSON.parse(raw.toString()); } catch { return; }
      s.lastSeen = Date.now();
      if (msg.type === 'result') {
        if (msg.meta) s.meta = mergeMeta(s.meta, null, msg.meta);
        const accepted = settleResult(s, msg);
        ws.send(JSON.stringify({ type: 'result_ack', id: msg.id, accepted }));
      } else if (msg.type === 'hello') {
        if (msg.meta) s.meta = mergeMeta(s.meta, null, msg.meta);
        ws.send(JSON.stringify({ type: 'welcome', sessionId: sid, serverTime: Date.now() }));
      } else if (msg.type === 'ping') {
        ws.send(JSON.stringify({ type: 'pong', serverTime: Date.now() }));
      }
    });
    ws.on('close', () => {
      s.lastSeen = Date.now();
      console.log(`[bridge] session ${sid} websocket closed`);
    });
    ws.on('error', () => {});
  });
});

server.listen(PORT, BIND, () => {
  console.log(`[bridge] listening on ${BIND}:${PORT} (poll wait ${POLL_WAIT_MS / 1000}s, cmd timeout ${CMD_TIMEOUT_MS / 1000}s)`);
});

for (const sig of ['SIGTERM', 'SIGINT']) {
  process.on(sig, () => {
    console.log(`[bridge] ${sig} received, shutting down`);
    for (const s of sessions.values()) { try { s.ws?.close(); } catch {} }
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 3000).unref();
  });
}
