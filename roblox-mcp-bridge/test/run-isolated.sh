#!/usr/bin/env bash
# Run the full Lua/MCP test suite against a THROWAWAY daemon.
#
# Why: test/e2e-lua.mjs asserts on the harness's shimmed DataModel (Remotes,
# CastLine, GetInventory). Pointed at the production bridge on :8787 it instead
# drives the real phone client, where those names don't exist — so the suite
# reports failures that are not bugs. Isolating also means running tests never
# injects commands into a live game session.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PORT="${TEST_PORT:-18878}"
SID_FILE="/root/.hermes/cache/scratch/e2e-$(date +%s).log"
TMPTOK="/root/.hermes/cache/scratch/e2e-token"

pass=0 fail=0
ok()   { echo "PASS  $1"; pass=$((pass+1)); }
bad()  { echo "FAIL  $1"; fail=$((fail+1)); }

pkill_port() {
  node -e '
    const { execSync } = require("node:child_process");
    const port = process.argv[1];
    let out = "";
    try { out = execSync("ss -ltnp 2>/dev/null").toString(); } catch { process.exit(0); }
    for (const line of out.split("\n")) {
      if (!line.includes(":" + port)) continue;
      const m = line.match(/pid=(\d+)/);
      if (m && Number(m[1]) !== process.pid) { try { process.kill(Number(m[1]), "SIGKILL"); } catch {} }
    }
  ' "$1"
}

pkill_port "$PORT"
sleep 0.3

echo "=== starting isolated daemon on :$PORT ==="
printf 'e2e-token-%s' "$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')" > "$TMPTOK"
chmod 600 "$TMPTOK"
E2E_TOKEN="$(cat "$TMPTOK")"

BRIDGE_BIND=127.0.0.1 BRIDGE_PORT="$PORT" BRIDGE_TOKEN="$E2E_TOKEN" \
  node src/daemon.mjs > "$SID_FILE" 2>&1 &
DPID=$!
for _ in $(seq 1 40); do
  curl -sf "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && break
  sleep 0.15
done
if curl -sf "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; then
  ok "isolated daemon up on :$PORT (log $SID_FILE)"
else
  bad "isolated daemon failed to start — see $SID_FILE"; kill $DPID 2>/dev/null; exit 1
fi

cleanup() { kill $DPID 2>/dev/null; pkill_port "$PORT"; }
trap cleanup EXIT

echo
echo "=== 1/2 selftest (in-process fake executor) ==="
if TEST_PORT="$PORT" node test/selftest.mjs > /root/.hermes/cache/scratch/selftest.out 2>&1; then
  tail -3 /root/.hermes/cache/scratch/selftest.out
  ok "selftest"
else
  echo "--- tail ---"; tail -25 /root/.hermes/cache/scratch/selftest.out
  bad "selftest"
fi

echo
echo "=== 2/2 e2e-lua (REAL bridge-client.lua under LuaJIT) ==="
(
  export BRIDGE_PORT="$PORT" BRIDGE_HOST=127.0.0.1 HARNESS_SECONDS=70 BRIDGE_TOKEN_FILE="$TMPTOK"
  luajit test/lua-harness.lua > /root/.hermes/cache/scratch/harness.out 2>&1 &
  HPID=$!
  sleep 2
  BRIDGE_URL="http://127.0.0.1:$PORT" BRIDGE_TOKEN_FILE="$TMPTOK" node test/e2e-lua.mjs \
    > /root/.hermes/cache/scratch/e2e.out 2>&1
  echo "e2e exit=$?"
  wait $HPID 2>/dev/null
)
grep -E '^(PASS|FAIL)|checks passed' /root/.hermes/cache/scratch/e2e.out | tail -12
if grep -q '8/8 checks passed' /root/.hermes/cache/scratch/e2e.out; then
  ok "e2e-lua 8/8"
else
  bad "e2e-lua — see /root/.hermes/cache/scratch/e2e.out"
fi

echo
echo "=== summary: $pass passed, $fail failed ==="
[ "$fail" -eq 0 ] || exit 1
