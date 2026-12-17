-- AUTO-GENERATED from lua/bridge-client.lua by tools/make-public-client.mjs
-- Do not edit here; edit the template and regenerate.
--[[
    Roblox Executor MCP Bridge — client for Android executors
    Put this in your executor's AutoExec folder (or run once per session).

    It connects OUTBOUND to the bridge daemon on your VPS and long-polls for
    commands. Nothing needs to listen on the phone.

    Works on executors that expose request/http_request (Delta, Codex, Fluxus,
    Hydrogen, AWP, Wave, Cryptic, Appleware...) and uses WebSocket automatically
    when the executor has one that behaves.

    ── Edit these three lines ────────────────────────────────────────────────
]]

local BRIDGE_HOST = "100.122.39.103"   -- VPS Tailscale IP
local BRIDGE_PORT = 8787
local BRIDGE_TOKEN = "FtVvCjsSlC9IIQh7NdE0nbB9NDK66jH7Sd9qOv9K"

--[[ ─────────────────────────────────────────────────────────────────────── ]]

local CONFIG = {
    USE_WEBSOCKET   = false,     -- long-poll only: Delta's WS handshake spams the console
    POLL_WAIT_MS    = 25000,     -- keep below the daemon's hold window
    HEARTBEAT_SEC   = 20,
    ALIVE_LOG_SEC   = 60,        -- console liveness line, so "no output" != "dead"
    LOG_PREFIX      = "[bridge]",
    LOCAL_PLAYER_RETRY = 30,     -- seconds to wait for the character
}

local Players    = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")

local LP = Players.LocalPlayer

-- A session id that survives for this client process only.
local SESSION_ID = tostring(math.floor(os.time())) .. "-" ..
                   tostring(math.random(100000, 999999))

-- Liveness counters. The client is otherwise silent after its two boot lines,
-- which reads as "the script died" when you're staring at the console.
local commandCount = 0

local BASE = string.format("http://%s:%d", BRIDGE_HOST, BRIDGE_PORT)
local WS_BASE = string.format("ws://%s:%d", BRIDGE_HOST, BRIDGE_PORT)

----------------------------------------------------------------------
-- executor capability probing
----------------------------------------------------------------------
local function getRequestFn()
    if typeof(request) == "function" then return request end
    if typeof(http_request) == "function" then return http_request end
    if syn and typeof(syn.request) == "function" then return syn.request end
    if fluxus and typeof(fluxus.request) == "function" then return fluxus.request end
    return nil
end

local requestFn = getRequestFn()
if not requestFn then
    warn(CONFIG.LOG_PREFIX, "no HTTP request function found — this executor is not supported")
    return
end

local function log(...)
    print(CONFIG.LOG_PREFIX, ...)
end

--- Normalised request that works across executors.
local function http(method, path, bodyObj)
    local url = BASE .. path
    local headers = {
        ["Authorization"] = "Bearer " .. BRIDGE_TOKEN,
        ["Content-Type"]  = "application/json",
        ["Accept"]        = "application/json",
    }
    local payload = bodyObj and HttpService:JSONEncode(bodyObj) or nil

    local ok, res = pcall(function()
        return requestFn({
            Url = url,
            Method = method,
            Headers = headers,
            Body = payload,
        })
    end)

    if not ok or not res then
        return nil, tostring(res)
    end

    -- Executors disagree: some return {StatusCode=, Body=}, some {success=, body=},
    -- some return the raw string.
    local status = res.StatusCode or res.status or res.Status or 0
    local body   = res.Body or res.body or (typeof(res) == "string" and res) or ""

    local decoded
    if typeof(body) == "string" and #body > 0 then
        local okj, parsed = pcall(function() return HttpService:JSONDecode(body) end)
        if okj then decoded = parsed end
    end
    return { status = tonumber(status) or 0, body = body, json = decoded }
end

----------------------------------------------------------------------
-- metadata sent with every call
----------------------------------------------------------------------
local function meta()
    local placeId, jobId, gameName = 0, "", ""
    pcall(function()
        placeId = game.PlaceId
        jobId = game.JobId
    end)
    pcall(function()
        gameName = game:GetService("MarketplaceService"):GetProductInfo(placeId).Name
    end)
    local execName = ""
    for _, n in ipairs({ "Delta", "Codex", "Fluxus", "Hydrogen", "AWP", "Wave", "Cryptic", "Appleware", "Solara" }) do
        if typeof(_G[n]) ~= "nil" or (getgenv and getgenv()[n] ~= nil) then execName = n break end
    end
    return {
        placeId     = placeId,
        jobId       = jobId,
        gameName    = gameName or "",
        localPlayer = LP and LP.Name or "",
        executor    = execName,
        clientVersion = (typeof(version) == "function" and tostring(select(1, version()))) or "",
    }
end

----------------------------------------------------------------------
-- the four operations
----------------------------------------------------------------------
local OPS = {}

--- helpers -----------------------------------------------------------

local function resolvePath(pathStr)
    if type(pathStr) ~= "string" or pathStr == "" then return nil, "path_required" end
    local current = game
    for segment in string.gmatch(pathStr, "[^%.]+") do
        if segment == "game" then
            current = game
        elseif current == game then
            local svc = game:FindService(segment)
            if not svc then return nil, "service_not_found: " .. segment end
            current = svc
        else
            local child = current:FindFirstChild(segment)
            if not child then
                -- try a case-insensitive pass; executors' games rename things a lot
                for _, c in ipairs(current:GetChildren()) do
                    if string.lower(c.Name) == string.lower(segment) then child = c break end
                end
            end
            if not child then return nil, "not_found: " .. segment end
            current = child
        end
    end
    return current
end

local function safeRead(inst, prop)
    local ok, value = pcall(function() return inst[prop] end)
    if not ok then return nil end
    local t = typeof(value)
    if t == "Vector3" then return { x = value.X, y = value.Y, z = value.Z } end
    if t == "CFrame" then
        local p = value.Position
        return { x = p.X, y = p.Y, z = p.Z }
    end
    if t == "Instance" then return value:GetFullName() end
    if t == "EnumItem" then return value.Name end
    if t == "Color3" then return { r = value.R, g = value.G, b = value.B } end
    if t == "UDim2" then
        return { xScale = value.X.Scale, xOffset = value.X.Offset,
                 yScale = value.Y.Scale, yOffset = value.Y.Offset }
    end
    if t == "number" or t == "string" or t == "boolean" then return value end
    if t == "table" then
        -- shallow copy so JSONEncode cannot explode on cycles
        local out = {}
        local n = 0
        for k, v in pairs(value) do
            n = n + 1
            if n > 100 then break end
            if type(v) ~= "table" and type(v) ~= "userdata" and type(v) ~= "function" then
                out[tostring(k)] = v
            end
        end
        return out
    end
    return nil
end

--- status ------------------------------------------------------------
OPS.status = function(args)
    return {
        placeId = game.PlaceId,
        jobId = game.JobId,
        localPlayer = LP and LP.Name or nil,
        character = LP and LP.Character and LP.Character:FindFirstChild("HumanoidRootPart") and "spawned" or "not_spawned",
        executor = meta().executor,
        serverTime = os.time(),
        children = #workspace:GetChildren(),
    }
end

--- execute -----------------------------------------------------------
OPS.execute = function(args)
    local code = args and args.code
    if type(code) ~= "string" or code == "" then return nil, "code_required" end
    if typeof(loadstring) ~= "function" then return nil, "loadstring_not_available" end

    local logs = {}
    local env = getgenv and getgenv() or _G
    -- `env` is the sandbox the user's chunk will run in (setfenv below), and
    -- `print` inside that chunk resolves through `env`, NOT through this
    -- script's own globals. Both have to be swapped, or print() inside the
    -- executed code goes straight to the real console and never reaches
    -- `logs`. (Observed on Delta: logs always came back empty.)
    local oldPrint = print
    local oldEnvPrint = env.print
    local oldWarn = env.warn
    local function record(prefix, ...)
        local parts = {}
        for i = 1, select("#", ...) do
            parts[#parts + 1] = tostring(select(i, ...))
        end
        logs[#logs + 1] = prefix .. table.concat(parts, " ")
        if #logs > 200 then table.remove(logs, 1) end
    end
    local function capture(...)
        record("", ...)
        pcall(oldPrint, ...)
    end
    local function captureWarn(...)
        record("warn: ", ...)
        if oldWarn then pcall(oldWarn, ...) end
    end

    local chunk, compileErr = loadstring(code, "=bridge")
    if not chunk then
        return { ok = false, error = tostring(compileErr), logs = logs }
    end

    if setfenv then pcall(setfenv, chunk, env) end

    print = capture
    env.print = capture
    if oldWarn then env.warn = captureWarn end
    local started = (tick and tick()) or os.clock()
    local results = { pcall(chunk) }
    local duration = (((tick and tick()) or os.clock()) - started) * 1000
    print = oldPrint
    env.print = oldEnvPrint
    if oldWarn then env.warn = oldWarn end

    local success = table.remove(results, 1)
    if not success then
        return {
            ok = false,
            error = tostring(results[1]),
            logs = logs,
            durationMs = math.floor(duration),
        }
    end

    -- Serialise the first return value when it is useful.
    local first = results[1]
    local data = nil
    if type(first) == "table" or type(first) == "number" or type(first) == "string" or type(first) == "boolean" then
        data = { result = first, returnCount = #results }
        local okEnc = pcall(function() HttpService:JSONEncode(data) end)
        if not okEnc then
            data = { result = tostring(first), returnCount = #results, note = "result was not JSON-serialisable" }
        end
    elseif first ~= nil then
        data = { result = tostring(first), returnCount = #results }
    else
        data = { result = nil, returnCount = #results }
    end

    return {
        ok = true,
        data = data,
        logs = logs,
        durationMs = math.floor(duration),
    }
end

--- inspect -----------------------------------------------------------
OPS.inspect = function(args)
    local inst, err = resolvePath(args and args.path)
    if not inst then return nil, err end

    local depth = tonumber(args.depth) or 0
    local limit = tonumber(args.childrenLimit) or 50

    local function describe(node, level)
        local attrs = {}
        local okA = pcall(function()
            for k, v in pairs( node:GetAttributes() ) do
                if type(v) ~= "table" and type(v) ~= "userdata" then attrs[k] = v end
            end
        end)

        local entry = {
            name = node.Name,
            className = node.ClassName,
            childCount = #node:GetChildren(),
            attributes = okA and attrs or {},
        }

        if level < depth then
            local children = {}
            local all = node:GetChildren()
            for i = 1, math.min(#all, limit) do
                children[#children + 1] = describe(all[i], level + 1)
            end
            entry.children = children
        else
            local names = {}
            local all = node:GetChildren()
            for i = 1, math.min(#all, limit) do
                names[#names + 1] = all[i].Name .. " (" .. all[i].ClassName .. ")"
            end
            entry.childrenPreview = names
        end
        return entry
    end

    local base = describe(inst, 0)
    base.path = inst:GetFullName()

    -- Extra properties the caller asked for.
    local props = (args and args.properties) or {}
    base.properties = {
        Name = inst.Name,
        ClassName = inst.ClassName,
        Parent = inst.Parent and inst.Parent:GetFullName() or nil,
    }
    for _, prop in ipairs(props) do
        base.properties[prop] = safeRead(inst, prop)
    end

    return base
end

--- find_remotes ------------------------------------------------------
OPS.find_remotes = function(args)
    local includeWs = args and args.includeWorkspace == true
    local filter = string.lower((args and args.nameFilter) or "")
    local limit = tonumber(args and args.limit) or 300

    local remotes = {}
    local counts = { RemoteEvent = 0, RemoteFunction = 0, BindableEvent = 0 }

    local function scan(root)
        for _, inst in ipairs(root:GetDescendants()) do
            local cls = inst.ClassName
            if cls == "RemoteEvent" or cls == "RemoteFunction" or cls == "BindableEvent" then
                counts[cls] = (counts[cls] or 0) + 1
                local full = inst:GetFullName()
                if filter == "" or string.find(string.lower(full), filter, 1, true) then
                    if #remotes < limit then
                        remotes[#remotes + 1] = {
                            path = full,
                            name = inst.Name,
                            className = cls,
                            parentClass = inst.Parent and inst.Parent.ClassName or "",
                        }
                    end
                end
            end
        end
    end

    local okRs, err = pcall(function()
        scan(game:GetService("ReplicatedStorage"))
    end)
    if not okRs then return nil, "scan_failed_replicatedstorage: " .. tostring(err) end

    if includeWs then
        pcall(function() scan(workspace) end)
    end

    -- Also catch remotes hidden in the player's own containers, which some games use.
    pcall(function()
        for _, p in ipairs(Players:GetPlayers()) do
            scan(p)
        end
    end)

    table.sort(remotes, function(a, b) return a.path < b.path end)

    return {
        total = counts.RemoteEvent + counts.RemoteFunction,
        remoteEvents = counts.RemoteEvent,
        remoteFunctions = counts.RemoteFunction,
        bindableEvents = counts.BindableEvent,
        returned = #remotes,
        remotes = remotes,
    }
end

----------------------------------------------------------------------
-- long-poll transport
----------------------------------------------------------------------
local stopped = false
local function handleCommand(cmd)
    local op = cmd.op
    local fn = OPS[op]
    local started = os.clock()
    commandCount = commandCount + 1
    busy = true

    if not fn then
        return {
            id = cmd.id,
            ok = false,
            error = "unknown_op: " .. tostring(op),
        }
    end

    local ok, result, err = pcall(fn, cmd.args or {})
    if not ok then
        return {
            id = cmd.id,
            ok = false,
            error = "op_crashed: " .. tostring(result),
            durationMs = math.floor((os.clock() - started) * 1000),
        }
    end
    if not result then
        return {
            id = cmd.id,
            ok = false,
            error = err or "op_failed",
            durationMs = math.floor((os.clock() - started) * 1000),
        }
    end

    -- ops that return {ok=..., data=...} vs ops that return a plain table
    if result.ok == false then
        return {
            id = cmd.id,
            ok = false,
            error = result.error,
            logs = result.logs,
            durationMs = result.durationMs or math.floor((os.clock() - started) * 1000),
        }
    end

    local data = result.data ~= nil and result.data or result
    return {
        id = cmd.id,
        ok = true,
        data = data,
        logs = result.logs or {},
        durationMs = result.durationMs or math.floor((os.clock() - started) * 1000),
    }
end

local function postResult(payload)
    payload.sid = SESSION_ID
    payload.meta = meta()
    local res, err = http("POST", "/v1/result", payload)
    if not res then
        warn(CONFIG.LOG_PREFIX, "result post failed:", err)
    elseif res.status ~= 200 then
        warn(CONFIG.LOG_PREFIX, "result rejected:", res.status, tostring(res.body):sub(1, 200))
    end
end

local function pollLoop()
    local hello = true
    local failures = 0

    while not stopped do
        local path = string.format(
            "/v1/poll?sid=%s&placeId=%d&gameName=%s&localPlayer=%s%s",
            SESSION_ID,
            game.PlaceId,
            HttpService:UrlEncode(meta().gameName or ""),
            HttpService:UrlEncode(LP and LP.Name or ""),
            hello and "&hello=1" or ""
        )

        local res, err = http("GET", path)
        hello = false

        if not res then
            failures = failures + 1
            if failures == 1 then warn(CONFIG.LOG_PREFIX, "poll failed:", err) end
            task.wait(math.min(2 ^ math.min(failures, 5), 15))
        elseif res.status == 200 and res.json and res.json.command then
            failures = 0
            local out = handleCommand(res.json.command)
            out.sid = SESSION_ID
            postResult(out)
        elseif res.status == 204 then
            failures = 0
            task.wait(0.1)   -- daemon said "nothing yet", come straight back
        elseif res.status == 401 then
            warn(CONFIG.LOG_PREFIX, "unauthorized — check BRIDGE_TOKEN")
            task.wait(10)
        else
            failures = failures + 1
            task.wait(math.min(2 ^ math.min(failures, 5), 15))
        end
    end
end

----------------------------------------------------------------------
-- websocket transport (preferred when the executor behaves)
----------------------------------------------------------------------
local function websocketLoop()
    local wsFn = (typeof(WebSocket) == "function" and WebSocket)
              or (typeof(WebSocket) == "table" and WebSocket.connect and WebSocket)
              or nil
    if not wsFn then return false end

    local url = string.format("%s/v1/ws?sid=%s&token=%s", WS_BASE, SESSION_ID,
        HttpService:UrlEncode(BRIDGE_TOKEN))

    local ok, socket = pcall(function()
        if typeof(WebSocket) == "function" then
            return WebSocket(url)
        end
        return WebSocket.connect(url)
    end)
    if not ok or not socket then return false end

    local send, close, onMessage
    if type(socket.Send) == "function" or socket.Send then
        send = function(obj) socket:Send(HttpService:JSONEncode(obj)) end
        onMessage = function(fn)
            if socket.OnMessage then
                socket:OnMessage(function(raw)
                    local okd, msg = pcall(function() return HttpService:JSONDecode(raw) end)
                    if okd then fn(msg) end
                end)
            end
        end
    elseif type(socket.send) == "function" or socket.send then
        send = function(obj) socket:send(HttpService:JSONEncode(obj)) end
        onMessage = function(fn)
            socket.onMessage = function(raw, isBinary)
                if isBinary then return end
                local okd, msg = pcall(function() return HttpService:JSONDecode(raw) end)
                if okd then fn(msg) end
            end
        end
    else
        pcall(function() socket:Close() end)
        return false
    end

    onMessage(function(msg)
        if msg.type == "command" and msg.command then
            local out = handleCommand(msg.command)
            out.type = "result"
            local okSend = pcall(send, out)
            if not okSend then postResult(out) end
        elseif msg.type == "welcome" then
            log("websocket connected, session", SESSION_ID)
        end
    end)

    pcall(send, { type = "hello", meta = meta() })

    -- Keep the socket warm and the daemon's session fresh.
    task.spawn(function()
        while not stopped do
            task.wait(CONFIG.HEARTBEAT_SEC)
            pcall(send, { type = "ping" })
        end
    end)

    return true
end

----------------------------------------------------------------------
-- boot
----------------------------------------------------------------------
local function boot()
    -- Wait for the character so LocalPlayer data is real.
    local waited = 0
    while (not LP or not LP.Character) and waited < CONFIG.LOCAL_PLAYER_RETRY do
        task.wait(1)
        waited = waited + 1
    end

    log("session", SESSION_ID, "→", BASE)

    if CONFIG.USE_WEBSOCKET and websocketLoop() then
        log("transport: websocket")
    else
        log("transport: long-poll")
        task.spawn(pollLoop)
    end

    -- Heartbeat also over HTTP, so a WS-only registration still shows up as alive.
    task.spawn(function()
        local ticks = 0
        while not stopped do
            task.wait(CONFIG.HEARTBEAT_SEC)
            http("POST", "/v1/heartbeat", { sid = SESSION_ID, meta = meta() })

            -- Print liveness every CONFIG.ALIVE_LOG_SEC so the console proves the
            -- script is alive. Silent long-polling looks identical to a dead
            -- script from the outside, which caused a false "it stopped at
            -- 18:06" report while the session was in fact polling until 18:13.
            ticks = ticks + 1
            local every = math.max(1, math.floor(CONFIG.ALIVE_LOG_SEC / CONFIG.HEARTBEAT_SEC))
            if ticks % every == 0 then
                log(string.format("alive — %d command(s), up %ds", commandCount, ticks * CONFIG.HEARTBEAT_SEC))
            end
        end
    end)

    -- NOTE: deliberately no game:BindToClose. Firing an HTTP request inside a
    -- close hook prints executor warnings when the player leaves, and the
    -- daemon already reaps the session via its own idle timeout.
end

task.spawn(function()
    local ok, err = pcall(boot)
    if not ok then
        warn(CONFIG.LOG_PREFIX, "boot failed:", tostring(err))
    end
end)
