-- ============================================================================
-- BAC-GUARD v1.0 (Fish It) — lapisan "bypass" BAC-1215 + forensik kick
-- ============================================================================
-- Bukan patch anti-cheat-nya (mekanisme deteksi server belum terbukti).
-- Ini sistem yang:
--   1. Menghindari pola yang TERBUKTI/nampak memicu BAC-1215 dari riset:
--      - enumerasi GetDescendants() penuh sinkron dalam satu tick
--      - decompile() ribuan module dalam satu command
--      - resolve remote plaintext child `net` (v3.2/v4 -> nol efek + BAC)
--   2. Merekam BUKTI kick ke file device (selamat dari disconnect):
--      waktu persis (tick + jam), placeId, executor -> menjawab
--      "instant atau delayed" tanpa nebak dari jurnal bridge.
--   3. Pacing remote + log semua panggilan -> korelasi call <-> kick.
--
-- ATURAN RISET TETAP BERLAKU: modul ini tidak menembak remote apa pun
-- dengan sendirinya. API fire/invoke cuma wrapper ber-pacing + log untuk
-- script yang memang diizinkan user (mis. AutoFarmFishIt.lua).
--
-- Pemakaian:
--   execute di awal sesi (sebelum script lain), lalu:
--   local next = BAC.newDescendantWalker(rs, 400)          -- enumerasi aman
--   while true do local b = next(); if not b then break end
--     for _, inst in ipairs(b) do ... end; task.wait() end
--   local re = BAC.net("RE", "CatchFishCompleted")         -- resolve lazy
--   BAC.fire(re)                                           -- terpacing + log
--   BAC.log("apa pun")                                     -- catatan manual
--   dump getgenv().BAC dekat saat kick: { log = "FishItBAC_Log.txt" }
-- ============================================================================
local VERSION = "bac-guard 1.2"

if getgenv().BAC and getgenv().BAC.version == VERSION then
	return { alreadyLoaded = true }
end
-- Versi lama masih hidup: lanjut upgrade — tabel baru akan menggantikan
-- getgenv().BAC, dan loop heartbeat lama otomatis berhenti (cek identitas).

-- ----------------------------------------------------------------------------
-- 0. Konfigurasi & probe lingkungan
-- ----------------------------------------------------------------------------
local LOG_FILE = "FishItBAC_Log.txt"
local LOG_CAP_BYTES = 49152 -- trim di atas ~48 KB, sisakan ekor 40 KB

local CFG = {
	ENUM_PER_TICK = 400, -- instance per frame saat enumerasi penuh
	ENUM_MAX = 25000, -- batas keras total hasil enumerasi
	DECOMP_PER_TICK = 3, -- module per frame saat decompile batch
	NET_TIMEOUT = 3, -- detik watchdog resolve net (lookup bisa yield selamanya)
	DEFAULT_PACE = 0.35, -- jarak minimal dua call ke remote yang sama (detik)
	HEARTBEAT_S = 5, -- garis detak ke file log
	FLUSH_S = 5, -- interval flush buffer log
	SPY_OUT = true, -- passive OUT spy: catat semua FireServer/InvokeServer
	-- keluar ke remote milik `net`. Pattern proven (remote-spy-passive.lua,
	-- 43 entry di Delta) — hook per CLASS metatable, bukan metatable `game`
	-- (yang itu yang bikin Delta mental di v1.0).
	HOOK_KICK = false, -- hook __namecall "Kick": OFF default — di Delta memicu
	-- crash/mental saat load (laporan 19 Des, konsisten 2x: autoexecute &
	-- manual, tanpa guard aman). Sentinel PlayerRemoving tetap menangkap kick
	-- server; hook ini cuma ekstra utk Kick sisi klien, jadi aman ditinggal.
}

-- Override user: set getgenv().BACGUARD = { HOOK_KICK = true, ... } sebelum
-- execute untuk menimpa konfigurasi di atas.
do
	local user = getgenv().BACGUARD
	if type(user) == "table" then
		for k, v in pairs(user) do
			if CFG[k] ~= nil then CFG[k] = v end
		end
	end
end

local canWrite = type(writefile) == "function"
	and type(isfile) == "function"
	and type(readfile) == "function"
local canAppend = canWrite and type(appendfile) == "function"
local executorName = "unknown"
if type(identifyexecutor) == "function" then
	pcall(function()
		executorName = tostring(identifyexecutor())
	end)
end

local Players = game:GetService("Players")
local LP = Players.LocalPlayer

local function nowStamp()
	local ok, s = pcall(os.date, "%Y-%m-%d %H:%M:%S")
	if ok then return s end
	return tostring(os.time())
end

-- ----------------------------------------------------------------------------
-- 1. Logger file (buffer + flush; file selamat dari kick)
-- ----------------------------------------------------------------------------
local logBuf = {}
local logDirty = false

local function trimLog()
	if not canWrite then return end
	local okF, exists = pcall(isfile, LOG_FILE)
	if not okF or not exists then return end
	local okR, raw = pcall(readfile, LOG_FILE)
	if not okR or type(raw) ~= "string" or #raw <= LOG_CAP_BYTES then return end
	local cut = #raw - 40960
	local nl = raw:find("\n", cut, true)
	pcall(writefile, LOG_FILE, nl and raw:sub(nl + 1) or raw:sub(cut))
end

local function flushLog()
	if not logDirty or not canWrite then
		logDirty = false
		return
	end
	local chunk = table.concat(logBuf, "\n")
	logBuf, logDirty = {}, false
	if canAppend then
		pcall(appendfile, LOG_FILE, chunk .. "\n")
	else
		local prev = ""
		local okF, exists = pcall(isfile, LOG_FILE)
		if okF and exists then
			local okR, raw = pcall(readfile, LOG_FILE)
			if okR and type(raw) == "string" then prev = raw end
		end
		pcall(writefile, LOG_FILE, prev .. chunk .. "\n")
	end
	trimLog()
end

local function log(msg)
	logBuf[#logBuf + 1] = string.format("[%s] %s", nowStamp(), tostring(msg))
	logDirty = true
end

-- ----------------------------------------------------------------------------
-- 2. Kick sentinel — rekam momen kehilangan sesi
-- ----------------------------------------------------------------------------
local function kickEvent(how, extra)
	local pid, jid = "?", "?"
	pcall(function() pid = tostring(game.PlaceId) end)
	pcall(function() jid = tostring(game.JobId) end)
	log(string.format(
		"!!! KICK-DETECT how=%s place=%s job=%s tick=%.3f%s",
		tostring(how), pid, jid, tick(),
		extra and (" " .. tostring(extra)) or ""))
	flushLog()
end

local function installKickSentinel()
	-- (a) PlayerRemoving utk LocalPlayer: jalur paling andal saat disconnect/kick.
	log("stage: sentinel PlayerRemoving...")
	flushLog()
	pcall(function()
		Players.PlayerRemoving:Connect(function(pl)
			if pl == LP then kickEvent("PlayerRemoving") end
		end)
	end)
	log("stage: sentinel PlayerRemoving ok")
	flushLog()
	-- (b) Hook __namecall "Kick" — HANYA menangkap Kick yang dipanggil di sisi
	--     klien (script lain). Kick dari server TIDAK lewat sini; itu tetap
	--     direkam oleh (a) dan heartbeat. Jujur soal batas ini.
	--     DEFAULT OFF (CFG.HOOK_KICK): di Delta memicu crash saat load.
	if not CFG.HOOK_KICK then
		log("stage: namecall hook dilewati (HOOK_KICK=false)")
		flushLog()
		return
	end
	if type(getrawmetatable) == "function" and type(getnamecallmethod) == "function" then
		pcall(function()
			local mt = getrawmetatable(game)
			if not mt or rawget(mt, "__bacguard") then return end
			local old = rawget(mt, "__namecall")
			if type(old) ~= "function" then return end
			local function newnamecall(self, ...)
				if getnamecallmethod() == "Kick" and self == LP then
					local a = { ... }
					kickEvent("namecall-Kick", tostring(a[1] or ""))
				end
				return old(self, ...)
			end
			if type(hookfunction) == "function" then
				hookfunction(old, newnamecall)
			elseif type(hookmetamethod) == "function" then
				hookmetamethod(game, "__namecall", newnamecall)
			else
				return -- tidak ada hook API: lewati, sentinel (a) tetap jalan
			end
			rawset(mt, "__bacguard", true)
			log("kick sentinel: namecall hook terpasang")
		end)
	end
end

-- ----------------------------------------------------------------------------
-- 3. Enumerasi aman — pengganti GetDescendants() sinkron
-- ----------------------------------------------------------------------------
local BAC = {} -- API publik; di-set ke getgenv().BAC di bagian akhir

-- Walker per-batch. Pemicu BAC tersangka = ribuan instance dalam SATU tick;
-- di sini pemanggil menarik maksimum `batch` instance per frame lalu
-- task.wait() sendiri — walker tidak pernah yield, jadi aman dipanggil dari
-- konteks mana pun (termasuk di dalam pcall):
--   local next = BAC.newDescendantWalker(rs, 400)
--   while true do
--     local batch = next(); if not batch then break end
--     for _, inst in ipairs(batch) do ... end
--     task.wait() -- satu frame per batch
--   end
function BAC.newDescendantWalker(root, batch, maxTotal)
	batch = batch or CFG.ENUM_PER_TICK
	maxTotal = maxTotal or CFG.ENUM_MAX
	local queue, head, emitted = { root }, 1, 0
	local pending, pIdx = {}, 1 -- anak node yang sedang dibaca + kursor
	return function()
		if head > #queue and pIdx > #pending then return nil end
		if emitted >= maxTotal then return nil end
		local out = {}
		while #out < batch and emitted < maxTotal do
			if pIdx <= #pending then
				local kid = pending[pIdx]
				pIdx = pIdx + 1
				emitted = emitted + 1
				out[#out + 1] = kid
				queue[#queue + 1] = kid
			elseif head <= #queue then
				local node = queue[head]
				head = head + 1
				pending, pIdx = {}, 1
				pcall(function()
					pending = node:GetChildren()
				end)
			else
				break
			end
		end
		if #out == 0 then return nil end
		return out, emitted
	end
end

-- ----------------------------------------------------------------------------
-- 4. Decompile batch ter-throttle
-- ----------------------------------------------------------------------------
function BAC.decompileBatch(instances, onEach)
	local out = {}
	for i = 1, #instances do
		local ok, src = pcall(decompile, instances[i])
		out[i] = ok and src or ("ERR " .. tostring(src))
		if onEach then pcall(onEach, i, instances[i], out[i]) end
		if i % CFG.DECOMP_PER_TICK == 0 then task.wait() end
	end
	return out
end

-- ----------------------------------------------------------------------------
-- 5. Resolver net lazy (objek yang SAMA dengan yang dipegang controller)
-- ----------------------------------------------------------------------------
-- ATURAN v5: JANGAN index child plaintext `net` (RE/NamaLangsung). Selalu lewat
-- Packages.Net:RemoteEvent/RemoteFunction(nama) — hash factory. Lookup nama
-- yang salah YIELD selamanya -> wajib watchdog.
local netModule
local netCache = {}

local function findNetModule()
	if netModule then return netModule end
	local ok = pcall(function()
		local rs = game:GetService("ReplicatedStorage")
		local pkg = rs:FindFirstChild("Packages")
		local idx = pkg and pkg:FindFirstChild("_Index")
		local netPkg = idx and idx:FindFirstChild("sleitnick_net@0.2.0")
		netModule = netPkg and netPkg:FindFirstChild("net")
	end)
	if ok and netModule then return netModule end
	return nil
end

local function resolve(kind, name)
	local net = findNetModule()
	if not net then return nil, "net module tidak ketemu" end
	local key = kind .. "/" .. name
	if netCache[key] then return netCache[key].obj end
	local result, done = nil, false
	task.spawn(function()
		local okC, obj = pcall(function()
			if kind == "RE" then
				return net:RemoteEvent(name)
			end
			return net:RemoteFunction(name)
		end)
		result = okC and obj or nil
		done = true
	end)
	local t0 = tick()
	while not done and tick() - t0 < CFG.NET_TIMEOUT do
		task.wait(0.05)
	end
	if not done then
		return nil, "resolve timeout (" .. key .. ") — remote kemungkinan tidak ada"
	end
	if not result then
		return nil, "resolve gagal (" .. key .. ")"
	end
	netCache[key] = { obj = result }
	log("resolve " .. key .. " -> " .. result.Name)
	return result
end

function BAC.net(name) return resolve("RE", name) end
function BAC.netFn(name) return resolve("RF", name) end

-- ----------------------------------------------------------------------------
-- 5b. Passive OUT spy — catat SEMUA FireServer/InvokeServer keluar ke remote
--     milik `net`. Print-only: tidak mengubah argumen, tidak membatalkan call.
--     Pattern proven: remote-spy-passive.lua (43 entry, Delta, 18 Des) — hook
--     per CLASS metatable, BUKAN metatable `game` (itu yang crash di v1.0).
--     Tujuan: kick berikutnya, baris OUT terakhir persis sebelum KICK-DETECT
--     menunjukkan call pemicunya.
-- ----------------------------------------------------------------------------
local outCount = 0

local function serArg(v, depth)
	depth = (depth or 0) + 1
	local t = typeof(v)
	if t == "Instance" then
		return v.ClassName .. "[" .. v.Name .. "]"
	elseif t == "table" then
		if depth >= 3 then return "{...}" end
		local parts, n = {}, 0
		for k, val in pairs(v) do
			n = n + 1
			if n > 8 then parts[#parts + 1] = "..." break end
			parts[#parts + 1] = tostring(k) .. "=" .. serArg(val, depth)
		end
		return "{" .. table.concat(parts, ",") .. "}"
	elseif t == "string" then
		return string.format("%q", v):sub(1, 80)
	elseif t == "Vector3" then
		return string.format("V3(%.1f,%.1f,%.1f)", v.X, v.Y, v.Z)
	elseif t == "number" or t == "boolean" or t == "nil" then
		return tostring(v)
	else
		return "<" .. t .. ">"
	end
end

local function installOutSpy()
	if not CFG.SPY_OUT then
		log("stage: OUT spy dilewati (SPY_OUT=false)")
		flushLog()
		return
	end
	if type(getrawmetatable) ~= "function"
		or type(newcclosure) ~= "function"
		or type(setreadonly) ~= "function"
		or type(getnamecallmethod) ~= "function" then
		log("stage: OUT spy dilewati (API hook kurang)")
		flushLog()
		return
	end
	local net = findNetModule()
	if not net then
		log("stage: OUT spy dilewati (net module tidak ada)")
		flushLog()
		return
	end
	local isNetRemote, watched = {}, 0
	pcall(function()
		for _, child in ipairs(net:GetChildren()) do
			if child:IsA("RemoteEvent") or child:IsA("RemoteFunction") then
				isNetRemote[child] = child.Name
				watched = watched + 1
			end
		end
	end)
	local function hookClass(classInst)
		local mt = getrawmetatable(classInst)
		if not mt then return false end
		if rawget(mt, "__bacguard") then return true end
		local old = rawget(mt, "__namecall")
		if type(old) ~= "function" then return false end
		setreadonly(mt, false)
		mt.__namecall = newcclosure(function(self, ...)
			local m = getnamecallmethod()
			if m == "FireServer" or m == "InvokeServer" then
				local nm = isNetRemote[self]
				if nm then
					outCount = outCount + 1
					local args = { ... }
					local a = {}
					for i = 1, math.min(#args, 6) do
						a[i] = serArg(args[i], 0)
					end
					log(string.format("OUT #%d %s %s %s",
						outCount, m, nm, table.concat(a, " ")))
				end
			end
			return old(self, ...)
		end)
		rawset(mt, "__bacguard", true)
		setreadonly(mt, true)
		return true
	end
	local okRE = pcall(hookClass, Instance.new("RemoteEvent"))
	local okRF = pcall(hookClass, Instance.new("RemoteFunction"))
	log(string.format("stage: OUT spy RE=%s RF=%s watched=%d",
		tostring(okRE), tostring(okRF), watched))
	flushLog()
end

-- ----------------------------------------------------------------------------
-- 6. Pacing + log wrapper fire/invoke
-- ----------------------------------------------------------------------------
local lastCall, callCount = {}, 0

local function paced(remote, fn, ...)
	if typeof(remote) ~= "Instance" then
		return false, "bukan Instance"
	end
	local now = tick()
	local last = lastCall[remote] or -math.huge
	local waitMore = CFG.DEFAULT_PACE - (now - last)
	if waitMore > 0 then task.wait(waitMore) end
	lastCall[remote] = tick()
	callCount = callCount + 1
	log(string.format("CALL #%d %s(%s) %s", callCount, fn, remote.Name, nowStamp()))
	flushLog()
	local args = { ... }
	local ok, a, b = pcall(function()
		if fn == "Fire" then
			remote:FireServer(unpack(args))
			return true
		end
		return remote:InvokeServer(unpack(args))
	end)
	if not ok then
		log("CALL-ERR " .. fn .. " " .. remote.Name .. ": " .. tostring(a))
		return false, a
	end
	return true, a, b
end

function BAC.fire(re, ...) return paced(re, "Fire", ...) end
function BAC.invoke(rf, ...) return paced(rf, "Invoke", ...) end

-- ----------------------------------------------------------------------------
-- 7. Heartbeat — bukti hidup/mati dari dalam loop sendiri
-- ----------------------------------------------------------------------------
local hbCount, bootTick = 0, tick()
local function hbLine()
	hbCount = hbCount + 1
	local state = "?"
	pcall(function()
		local ch = LP.Character
		state = ch and "char-ok" or "no-char"
	end)
	log(string.format("hb %d alive %.0fs calls=%d state=%s",
		hbCount, tick() - bootTick, callCount, state))
end

installKickSentinel()
installOutSpy()

log(string.format("BOOT %s executor=%s writefile=%s player=%s place=%s",
	VERSION, executorName, tostring(canWrite),
	tostring(LP and LP.Name or "?"),
	tostring((function() local ok, v = pcall(function() return game.PlaceId end) return ok and v or "?" end)())))
flushLog() -- crash saat load = log harus sudah di disk

-- API publik
BAC.version = VERSION
BAC.cfg = CFG
BAC.logFile = LOG_FILE
BAC.log = log
BAC.flush = flushLog
BAC.kickEvent = kickEvent
BAC.stats = function()
	return { calls = callCount, out = outCount, hb = hbCount,
		bootTick = bootTick, uptime = tick() - bootTick }
end

getgenv().BAC = BAC

task.defer(function()
	local sinceHb, sinceFlush = 0, 0
	while getgenv().BAC == BAC do
		task.wait(1)
		sinceHb, sinceFlush = sinceHb + 1, sinceFlush + 1
		if sinceHb >= CFG.HEARTBEAT_S then
			sinceHb = 0
			hbLine()
		end
		if sinceFlush >= CFG.FLUSH_S then
			sinceFlush = 0
			flushLog()
		end
	end
end)

return BAC
