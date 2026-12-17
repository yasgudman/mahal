#!/usr/bin/env node
// Print ready-to-paste MCP config blocks with the real token inlined.
import fs from 'node:fs';

const token = fs.readFileSync('/root/roblox-mcp-bridge/.token', 'utf8').trim();
const url = process.env.BRIDGE_URL || 'http://127.0.0.1:8787';
const entry = {
  command: 'node',
  args: ['/root/roblox-mcp-bridge/src/mcp-server.mjs'],
  env: { BRIDGE_URL: url, BRIDGE_TOKEN: token },
};

console.log('=== t3 code (~/.t3/userdata/mcp.json or project .mcp.json) ===');
console.log(JSON.stringify({ mcpServers: { roblox: entry } }, null, 2));

console.log('\n=== Antigravity CLI (~/.gemini/config/mcp_config.json) ===');
console.log(JSON.stringify({ mcpServers: { roblox: entry } }, null, 2));

console.log('\n=== Antigravity on another machine (Tailscale) ===');
const remote = { ...entry, env: { ...entry.env, BRIDGE_URL: 'http://100.122.39.103:8787' } };
console.log(JSON.stringify({ mcpServers: { roblox: remote } }, null, 2));
