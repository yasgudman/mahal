# Roblox Executor MCP Bridge

Drive a Roblox **executor on an Android phone** from Hermes, t3 code, and
Antigravity CLI at the same time — over Tailscale, with the phone connecting
outbound to this VPS.

```
 Android executor (Lua AutoExec)
        │  outbound HTTP long-poll / WebSocket over Tailscale
        ▼
 Bridge Daemon   VPS:8787   ← owns the port, the token, and the queue
        ▲
        │  127.0.0.1 HTTP (one client per agent, no port conflicts)
        ├── MCP server (stdio) ── Hermes
        ├── MCP server (stdio) ── t3 code
        └── MCP server (stdio) ── Antigravity CLI
```

## Why two layers

An MCP server cannot be shared: each agent spawns its own stdio child, and if
that child owned the listener, two agents would fight over the port and over the
single executor session.

So the port and the queue live in **one daemon**, and every agent runs its own
**stateless MCP wrapper** that only makes loopback HTTP calls. Three agents, one
phone, no arbitration.

## Layout

| Path | What it is |
|---|---|
| `src/daemon.mjs` | Persistent bridge daemon (systemd service `roblox-bridge`) |
| `src/mcp-server.mjs` | stdio MCP server exposing the 4 tools |
| `lua/bridge-client.lua` | AutoExec script for the Android executor |
| `test/selftest.mjs` | Offline suite: fake executor + 2 agents, no Roblox needed |
| `test/verify-live.mjs` | Verifies the running systemd daemon end to end |
| `.env` | Bind, port, token (chmod 600) |
| `.token` | The shared auth token |

## Tools

| Tool | Purpose |
|---|---|
| `roblox_status` | Is an executor connected? PlaceId, game, LocalPlayer, executor name |
| `roblox_execute` | Run Luau on the client; returns the chunk's value, printed logs, and errors |
| `roblox_inspect` | Walk the DataModel by dot path: className, properties, attributes, children |
| `roblox_find_remotes` | List RemoteEvent / RemoteFunction / BindableEvent with full paths |

## Setup on the VPS

```bash
# 1. Token (already generated here; regenerate with:)
head -c 32 /dev/urandom | base64 | tr -d '/+=' | head -c 40 > /root/roblox-mcp-bridge/.token

# 2. Environment
cat > /root/roblox-mcp-bridge/.env <<EOF
BRIDGE_BIND=0.0.0.0
BRIDGE_PORT=8787
BRIDGE_TOKEN=$(cat /root/roblox-mcp-bridge/.token)
BRIDGE_POLL_WAIT=25
BRIDGE_CMD_TIMEOUT=30
EOF
chmod 600 /root/roblox-mcp-bridge/.env

# 3. Service
sudo install -m 644 deploy/roblox-bridge.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now roblox-bridge
systemctl status roblox-bridge --no-pager

# 4. Health
curl -s -H "Authorization: Bearer $(cat /root/roblox-mcp-bridge/.token)" \
  http://127.0.0.1:8787/v1/status
```

### Tailscale (required)

The phone must reach the VPS on the tailnet:

```bash
sudo tailscale up --auth-key=tskey-auth-XXXX   # or: sudo tailscale up  (browser login)
tailscale ip -4                                # → 100.x.y.z, put this in the Lua script
```

Binding `0.0.0.0` means the daemon also answers on the public interface. The
token is the only gate there, so either keep Tailscale as the only path in
(firewall 8787 to the tailnet) or set `BRIDGE_BIND` to the Tailscale IP:

```bash
# Recommended once Tailscale is up:
sudo sed -i 's/^BRIDGE_BIND=.*/BRIDGE_BIND=100.x.y.z/' /root/roblox-mcp-bridge/.env
sudo systemctl restart roblox-bridge
```

## Setup on the phone

1. Install the executor, enable its **AutoExec** feature.
2. Edit the three constants at the top of `lua/bridge-client.lua`:
   `BRIDGE_HOST` = VPS Tailscale IP, `BRIDGE_PORT` = `8787`, `BRIDGE_TOKEN` = the token.
3. Put the file in the executor's AutoExec folder. It connects on join and polls
   for work; it falls back to long-polling automatically when the executor has no
   usable WebSocket.

## Environment variables

| Var | Default | Meaning |
|---|---|---|
| `BRIDGE_BIND` | `0.0.0.0` | Listen address |
| `BRIDGE_PORT` | `8787` | Listen port |
| `BRIDGE_TOKEN` | — | Shared secret, required, min 16 chars |
| `BRIDGE_POLL_WAIT` | `25` | Seconds a long-poll is held before 204 |
| `BRIDGE_CMD_TIMEOUT` | `30` | Default per-command timeout |
| `BRIDGE_DELIVERY_GRACE` | `4` | Seconds a command may sit undelivered before failing fast |
| `BRIDGE_ALIVE_SEC` | `90` | How long a silent session still shows as `alive` |
| `BRIDGE_REACH_SEC` | `POLL_WAIT+5` | Window for treating a session as able to take work |

## Agent configuration

Each agent runs the same wrapper with the same token. They never bind anything.

**t3 code** (`~/.t3/mcp.json` or the project's `.mcp.json`):

```json
{
  "mcpServers": {
    "roblox": {
      "command": "node",
      "args": ["/root/roblox-mcp-bridge/src/mcp-server.mjs"],
      "env": {
        "BRIDGE_URL": "http://127.0.0.1:8787",
        "BRIDGE_TOKEN": "<paste token>"
      }
    }
  }
}
```

**Antigravity CLI** (`~/.gemini/config/mcp_config.json`):

```json
{
  "mcpServers": {
    "roblox": {
      "command": "node",
      "args": ["/root/roblox-mcp-bridge/src/mcp-server.mjs"],
      "env": {
        "BRIDGE_URL": "http://127.0.0.1:8787",
        "BRIDGE_TOKEN": "<paste token>"
      }
    }
  }
}
```

If an agent runs on a **different machine**, point `BRIDGE_URL` at the VPS
Tailscale address instead (`http://100.x.y.z:8787`) — or tunnel it:
`ssh -N -L 8787:127.0.0.1:8787 root@vps`.

## Tests

```bash
cd /root/roblox-mcp-bridge
node test/selftest.mjs     # 12 checks, no Roblox, no network
node test/verify-live.mjs  # drives the running service with a fake executor
```

## Protocol (for reference)

| Endpoint | Used by | Purpose |
|---|---|---|
| `GET /v1/poll?sid=…` | executor | Long-poll for the next command (200 with command, 204 when idle) |
| `POST /v1/result` | executor | Post `{id, ok, data, logs, error, durationMs}` |
| `POST /v1/heartbeat` | executor | Keep-alive; `goodbye:true` retires the session |
| `GET /v1/status` | agent | Connected sessions and their metadata |
| `POST /v1/call` | agent | `{op, args, sid?, timeoutMs?}` → runs one command |
| `WS /v1/ws?sid=…&token=…` | executor | Push transport; same message shapes |
| `GET /healthz` | anyone | Liveness, no token |

Auth is `Authorization: Bearer <token>` (or `?token=` for WebSocket clients
that cannot set headers). One command per session is in flight at a time, because
an executor runs Luau on a single VM — overlapping calls could not be attributed.
