--[[
  Runs the REAL lua/bridge-client.lua under LuaJIT with a minimal Roblox shim,
  driven by a single-threaded pump.

  Why not emulate the scheduler: task.spawn/task.wait come from the executor, so
  a coroutine shim here tests the shim, not the client. This harness instead
  pulls the client's own OPS table out of the file (one appended return line)
  and drives poll -> handleCommand -> post-result itself. Path resolution,
  Luau execution + print capture, remote scanning, HTTP, auth and JSON are all
  the client's own code.
]]

io.stdout:setvbuf("line")

local okS, socket = pcall(require, "socket")
local sockethttp = require("socket.http")
local okL, ltn12 = pcall(require, "ltn12")
if not okS or not okL then io.stderr:write("harness: luasocket missing\n"); os.exit(3) end
sockethttp.TIMEOUT = 40

---------------------------------------------------------------- json
local function enc(v)
  local t = type(v)
  if v == nil then return "null" end
  if t == "boolean" then return tostring(v) end
  if t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "null" end
    if math.floor(v) == v and math.abs(v) < 1e15 then return string.format("%d", v) end
    return string.format("%.14g", v)
  end
  if t == "string" then
    local s = v:gsub('[%c"\\]', function(c)
      local m = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
      return m[c] or string.format("\\u%04x", c:byte())
    end)
    return '"' .. s .. '"'
  end
  if t == "table" then
    local n, keys = 0, 0
    for _ in pairs(v) do keys = keys + 1 end
    for _ in ipairs(v) do n = n + 1 end
    if keys > 0 and n == keys then
      local out = {}
      for i = 1, n do out[i] = enc(v[i]) end
      return "[" .. table.concat(out, ",") .. "]"
    end
    local out = {}
    for k, val in pairs(v) do
      if type(val) ~= "function" then out[#out + 1] = enc(tostring(k)) .. ":" .. enc(val) end
    end
    return "{" .. table.concat(out, ",") .. "}"
  end
  return "null"
end

local function dec(str)
  local pos = 1
  local function skip() while pos <= #str and str:sub(pos, pos):match("%s") do pos = pos + 1 end end
  local parseValue
  local function parseString()
    pos = pos + 1
    local out = {}
    while true do
      local c = str:sub(pos, pos)
      if c == "" then error("unterminated string") end
      if c == '"' then pos = pos + 1; break end
      if c == "\\" then
        local e = str:sub(pos + 1, pos + 1)
        local map = { n = "\n", r = "\r", t = "\t", b = "\b", f = "\f", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
        if map[e] then out[#out + 1] = map[e]; pos = pos + 2
        elseif e == "u" then
          local hex = str:sub(pos + 2, pos + 5)
          local code = tonumber(hex, 16) or 63
          out[#out + 1] = (code < 128) and string.char(code) or "?"
          pos = pos + 6
        else error("bad escape") end
      else out[#out + 1] = c; pos = pos + 1 end
    end
    return table.concat(out)
  end
  function parseValue()
    skip()
    local c = str:sub(pos, pos)
    if c == "{" then
      pos = pos + 1
      local obj = {}
      skip()
      if str:sub(pos, pos) == "}" then pos = pos + 1; return obj end
      while true do
        skip()
        local k = parseString()
        skip(); pos = pos + 1
        obj[k] = parseValue()
        skip()
        local d = str:sub(pos, pos); pos = pos + 1
        if d == "}" then break elseif d ~= "," then error("bad object at " .. pos) end
      end
      return obj
    elseif c == "[" then
      pos = pos + 1
      local arr = {}
      skip()
      if str:sub(pos, pos) == "]" then pos = pos + 1; return arr end
      while true do
        arr[#arr + 1] = parseValue()
        skip()
        local d = str:sub(pos, pos); pos = pos + 1
        if d == "]" then break elseif d ~= "," then error("bad array at " .. pos) end
      end
      return arr
    elseif c == '"' then return parseString()
    elseif str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
    elseif str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
    elseif str:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
    else
      local num = str:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
      if not num or num == "" then error("bad value at " .. pos) end
      pos = pos + #num
      return tonumber(num)
    end
  end
  local okr, res = pcall(parseValue)
  if not okr then return nil end
  return res
end

local function urlencode(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

---------------------------------------------------------------- instances
local InstanceMT = {}
local tree = {}

function InstanceMT:GetChildren() return self.children end
function InstanceMT:FindFirstChild(n)
  for _, c in ipairs(self.children) do if c.Name == n then return c end end
end
function InstanceMT:GetFullName()
  local parts, cur = {}, self
  while cur and cur ~= tree.game do parts[#parts + 1] = cur.Name; cur = cur.parent end
  local out = {}
  for i = #parts, 1, -1 do out[#out + 1] = parts[i] end
  return table.concat(out, ".")
end
function InstanceMT:IsA(cls) return self.ClassName == cls end
function InstanceMT:GetDescendants()
  local out = {}
  local function walk(node)
    for _, c in ipairs(node.children) do
      out[#out + 1] = c
      walk(c)
    end
  end
  walk(self)
  return out
end
function InstanceMT:WaitForChild(n) return self:FindFirstChild(n) end
function InstanceMT:BindToClose(fn) end
function InstanceMT:GetAttribute(n) return (self.attributes or {})[n] end
InstanceMT.__index = InstanceMT

local function makeInstance(className, name, props, children)
  local inst = setmetatable({ ClassName = className, Name = name, children = {}, attributes = {} }, InstanceMT)
  for k, v in pairs(props or {}) do
    if k == "attributes" then
      for ak, av in pairs(v) do inst.attributes[ak] = av end
    else inst[k] = v end
  end
  for _, c in ipairs(children or {}) do c.parent = inst; table.insert(inst.children, c) end
  return inst
end

local remotes = makeInstance("Folder", "Remotes", nil, {
  makeInstance("RemoteEvent", "CastLine", { attributes = { Cooldown = 0.4 } }),
  makeInstance("RemoteEvent", "SellFish"),
  makeInstance("RemoteEvent", "ReelIn"),
  makeInstance("RemoteFunction", "GetInventory"),
})
local repStorage = makeInstance("ReplicatedStorage", "ReplicatedStorage", nil, {
  remotes,
  makeInstance("ModuleScript", "FishConfig", { Source = "-- fish table" }),
})
local wsSvc = makeInstance("Workspace", "Workspace", nil, {
  makeInstance("Model", "Campfire", { attributes = { Level = 3 } }),
  makeInstance("Part", "Ocean"),
})
local players = makeInstance("Players", "Players")
local marketplace = makeInstance("MarketplaceService", "MarketplaceService")
local gameObj = makeInstance("DataModel", "Game", { PlaceId = 142823291, JobId = "sim-job-0001" })

tree.game, tree.workspace, tree.players = gameObj, wsSvc, players
tree.services = {
  Workspace = wsSvc, ReplicatedStorage = repStorage, Players = players,
  MarketplaceService = marketplace, RunService = makeInstance("RunService", "RunService"),
}
for _, svc in pairs(tree.services) do svc.parent = gameObj; table.insert(gameObj.children, svc) end

function InstanceMT:GetService(name)
  if self ~= tree.game then return nil end
  local svc = tree.services[name]
  if not svc then
    svc = makeInstance(name, name)
    svc.parent = gameObj
    tree.services[name] = svc
    table.insert(gameObj.children, svc)
  end
  return svc
end
function InstanceMT:FindService(name) return tree.services[name] end
function marketplace:GetProductInfo(placeId) return { Name = "Fish It", PlaceId = placeId } end

local character = makeInstance("Model", "cob_char", nil, { makeInstance("Part", "HumanoidRootPart") })
local localPlayer = makeInstance("Player", "cob", { Character = character }, { character })
table.insert(players.children, localPlayer)
players.LocalPlayer = localPlayer

game, workspace = gameObj, wsSvc

function typeof(v)
  if type(v) == "table" and getmetatable(v) == InstanceMT then return "Instance" end
  return type(v)
end

local HttpService = { HttpEnabled = true }
function HttpService:JSONEncode(v) return enc(v) end
function HttpService:JSONDecode(v) return dec(v) end
function HttpService:UrlEncode(v) return urlencode(v) end
HttpService.parent = gameObj
tree.services.HttpService = HttpService
table.insert(gameObj.children, HttpService)

function getgenv() return _G end
function warn(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
  print("[warn] " .. table.concat(parts, " "))
end

function request(opts)
  local chunks = {}
  -- luasocket returns (ok, code, headers, status). pcall prepends its own
  -- success flag, so the HTTP code is the THIRD value, not the second.
  local okr, luaOk, code = pcall(function()
    return sockethttp.request{
      url = opts.Url,
      method = opts.Method or "GET",
      headers = opts.Headers,
      source = opts.Body and ltn12.source.string(opts.Body) or nil,
      sink = ltn12.sink.table(chunks),
    }
  end)
  if not okr or luaOk == nil then return { StatusCode = 0, Body = "" } end
  local codeNum = tonumber(code) or 0
  return { StatusCode = codeNum, Body = table.concat(chunks), Success = codeNum >= 200 and codeNum < 300 }
end
http_request = request

---------------------------------------------------------------- load the REAL client
local SRC = "/root/roblox-mcp-bridge/lua/bridge-client.lua"
local raw = assert(io.open(SRC, "r")):read("*a")
local host = os.getenv("BRIDGE_HOST") or "127.0.0.1"
local port = os.getenv("BRIDGE_PORT") or "8787"
local token = assert(io.open(os.getenv("BRIDGE_TOKEN_FILE") or "/root/roblox-mcp-bridge/.token", "r")):read("*a"):gsub("%s+$", "")

local patched, n1 = raw:gsub('local BRIDGE_HOST = "(.-)"', 'local BRIDGE_HOST = "' .. host .. '"')
patched = patched:gsub('local BRIDGE_PORT = %d+', 'local BRIDGE_PORT = ' .. port)
patched, n2 = patched:gsub('local BRIDGE_TOKEN = "(.-)"', function() return 'local BRIDGE_TOKEN = "' .. token .. '"' end)
if n1 ~= 1 or n2 ~= 1 then
  io.stderr:write("harness: could not patch constants (n1=" .. n1 .. ", n2=" .. n2 .. ")\n")
  os.exit(5)
end

-- Expose the client's own internals; nothing else about the file changes.
patched = patched .. "\nreturn { OPS = OPS, http = http, meta = meta, SESSION_ID = SESSION_ID, handleCommand = handleCommand }\n"

-- The client calls task.spawn/task.wait at boot. Make them no-ops so loading
-- defines OPS instead of starting a scheduler nobody pumps.
task = { spawn = function() end, wait = function() end, delay = function() end, defer = function() end }

local chunk, cerr = loadstring(patched, "@bridge-client.lua")
if not chunk then io.stderr:write("compile failed: " .. tostring(cerr) .. "\n"); os.exit(4) end
local okb, C = pcall(chunk)
if not okb or type(C) ~= "table" then
  io.stderr:write("load failed: " .. tostring(C) .. "\n"); os.exit(4)
end
local opCount = 0
for _, opName in ipairs({ "status", "execute", "inspect", "find_remotes" }) do
  if type(C.OPS) == "table" and type(C.OPS[opName]) == "function" then opCount = opCount + 1 end
end
print("harness: client loaded, sid=" .. C.SESSION_ID .. ", ops=" .. opCount .. "/4")

---------------------------------------------------------------- single-threaded pump
local function pumpOnce(hello)
  local meta = C.meta()
  local path = string.format("/v1/poll?sid=%s&placeId=%s&gameName=%s&localPlayer=%s%s",
    C.SESSION_ID, tostring(meta.placeId),
    HttpService:UrlEncode(meta.gameName or ""), HttpService:UrlEncode(meta.localPlayer or ""),
    hello and "&hello=1" or "")
  local res = C.http("GET", path)
  if not res then print("harness: poll returned nil"); io.stdout:flush(); return "no_response" end
  print(string.format("harness: poll -> %s bodylen=%d json=%s", tostring(res.status), #tostring(res.body or ""), res.json and "yes" or "no"))
  io.stdout:flush()
  if res.status == 200 and not res.json then print("harness: 200 but body not JSON: " .. tostring(res.body):sub(1,120)); io.stdout:flush() end
  if res.status == 200 and res.json and res.json.command then
    local cmd = res.json.command
    print("harness: running op " .. tostring(cmd.op))
    io.stdout:flush()
    local okH, out = pcall(C.handleCommand, cmd)
    if not okH then
      print("harness: handleCommand ERROR " .. tostring(out))
      out = { id = cmd.id, ok = false, error = tostring(out) }
    end
    out.sid = C.SESSION_ID
    out.meta = meta
    local posted = C.http("POST", "/v1/result", out)
    print("harness: result posted -> " .. tostring(posted and posted.status))
    io.stdout:flush()
    return "ran"
  end
  return "idle:" .. tostring(res.status)
end

local runFor = tonumber(os.getenv("HARNESS_SECONDS") or "60")
local deadline = os.time() + runFor
local hello, polls = true, 0
while os.time() < deadline do
  polls = polls + 1
  local status = pumpOnce(hello)
  hello = false
  if status == "no_response" then os.execute("sleep 1") end
end
print("harness: done after " .. polls .. " polls")
