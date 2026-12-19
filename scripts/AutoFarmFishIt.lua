-- ============================================================
-- Fish It! Kaitun Progression + Mobile GUI (v5.0)
--
-- Loader:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()
--
-- Stop: getgenv().FISHAUTO_STOP = true
-- ============================================================
--
-- Jalur remote:
--   - Remote Kaitun diambil lewat `Packages.Net:RemoteFunction/RemoteEvent(name)`
--     = objek yang SAMA PERSIS dengan yang dipegang controller game
--     (RodShopController, BaitShopController, VendorController, InventoryController,
--     DailyLoginController). Resolve-nya lazy: baru disentuh saat fitur dipakai.
--   - Anti-fish pakai API publik controller: FishingController (Coordinator),
--     BackpackController:ToolbarInput.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local PathfindingService = game:GetService("PathfindingService")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")
local HttpService = game:GetService("HttpService")
local VirtualUser = game:GetService("VirtualUser")
local CoreGui = game:GetService("CoreGui")

local player = Players.LocalPlayer

if getgenv().FISHAUTO_RUNNING then
  getgenv().FISHAUTO_STOP = true
  task.wait(0.3)
end

local uiRoot
do
  -- v5.10: PlayerGui duluan — gethui/CoreGui memicu error
  -- "lacking capability Plugin" saat ditulis dari thread HUD.
  local pg = game:GetService("Players").LocalPlayer:FindFirstChild("PlayerGui")
  uiRoot = pg or ((type(gethui) == "function" and gethui()) or CoreGui)
end
local oldGui = uiRoot:FindFirstChild("FishItKaitunUI")
if oldGui then oldGui:Destroy() end

-- Modules (read-only + public controller APIs)
local FC = require(ReplicatedStorage.Controllers.FishingController)
local BC = require(ReplicatedStorage.Controllers.BackpackController)
local Replion = require(ReplicatedStorage.Packages.Replion)
local AreaUtility = require(ReplicatedStorage.Shared.AreaUtility)
local RaycastUtility = require(ReplicatedStorage.Shared.RaycastUtility)
local Constants = require(ReplicatedStorage.Shared.Constants)
local ItemUtility = require(ReplicatedStorage.Shared.ItemUtility)
local QuestsMod = require(ReplicatedStorage.Modules.Quests)
local TierUtility = require(ReplicatedStorage.Shared.TierUtility)
local Net = require(ReplicatedStorage.Packages.Net)
local data = Replion.Client:GetReplion("Data") or Replion.Client:WaitReplion("Data")

local log        -- forward; di-assign di bagian State & Config
local flushLog   -- forward

-- Remote Kaitun: objek yang sama persis dengan yang dipakai controller game.
-- Lazy resolve: tidak ada panggilan Net saat script di-load.
local REMOTE_CACHE = {}
local function rem(kind, name)
  local key = kind .. ":" .. name
  local cached = REMOTE_CACHE[key]
  if cached ~= nil then return cached or nil end
  local ok, obj = pcall(function()
    if kind == "RF" then return Net:RemoteFunction(name) end
    return Net:RemoteEvent(name)
  end)
  REMOTE_CACHE[key] = (ok and obj) or false
  if log then
    log("remote " .. key .. (ok and (" ok -> " .. tostring(obj and obj.Name)) or (" FAIL: " .. tostring(obj):sub(1, 80))))
  end
  return REMOTE_CACHE[key] or nil
end

local CONNS = {}
local gui = nil

local function addConn(conn)
  if conn then CONNS[#CONNS + 1] = conn end
  return conn
end

local function cleanupAll()
  getgenv().FISHAUTO_STOP = true
  getgenv().FISHAUTO_RUNNING = false
  pcall(function() RunService:Set3dRenderingEnabled(true) end)
  for i = #CONNS, 1, -1 do
    pcall(function() CONNS[i]:Disconnect() end)
    CONNS[i] = nil
  end
  if log then log("cleanup: stop & destroy") end
  if flushLog then pcall(flushLog) end
  if gui and gui.Parent then
    gui:Destroy()
  end
end

-- Katalog Rod (read-only untuk display & pilih rod terbaik di hotbar)
local ROD_NAMES = {}
local ROD_CATALOG = {}
local TRAP_RODS = { ["Carbon Rod"] = true, ["Ice Rod"] = true, ["Midnight Rod"] = true }
for _, r in ipairs(ItemUtility:GetFishingRods()) do
  if type(r) == "table" and r.Data and r.Data.Id then
    local luck = r.Luck or (r.RollData and r.RollData.BaseLuck) or r.Data.Luck or 0
    local click = r.ClickPower or r.Data.ClickPower or 0
    local res = r.Resilience or r.Data.Resilience or 0
    local score = (luck * 100) + (click * 500) + (res * 2)
    ROD_NAMES[r.Data.Id] = {
      name = r.Data.Name,
      price = r.Price or 0,
      score = score,
    }
    local isRod = r.Data.Type == "Fishing Rods" or r.Data.Type == nil
    if isRod and not r.IsSkin and (r.Price or 0) > 0 and not TRAP_RODS[r.Data.Name] then
      ROD_CATALOG[#ROD_CATALOG + 1] = {
        id = r.Data.Id, name = r.Data.Name, price = r.Price,
        luck = luck, click = click, score = score,
      }
    end
  end
end
table.sort(ROD_CATALOG, function(a, b)
  if a.score == b.score then return a.price < b.price end
  return a.score < b.score
end)

-- Semua rod non-skin untuk picker ("pilih rod mana aja")
local ROD_PICKER = {}
do
  local seen = {}
  for _, r in ipairs(ItemUtility:GetFishingRods()) do
    if type(r) == "table" and r.Data and r.Data.Id and not r.IsSkin
      and (r.Data.Type == "Fishing Rods" or r.Data.Type == nil) and not seen[r.Data.Id] then
      seen[r.Data.Id] = true
      local luck = r.Luck or (r.RollData and r.RollData.BaseLuck) or r.Data.Luck or 0
      local click = r.ClickPower or r.Data.ClickPower or 0
      ROD_PICKER[#ROD_PICKER + 1] = {
        id = r.Data.Id,
        name = r.Data.Name or ("Rod #" .. tostring(r.Data.Id)),
        price = r.Price or 0,
        luck = luck,
        click = click,
      }
    end
  end
  table.sort(ROD_PICKER, function(a, b)
    local ap, bp = a.price > 0, b.price > 0
    if ap ~= bp then return ap end
    if a.price ~= b.price then return a.price < b.price end
    return tostring(a.name) < tostring(b.name)
  end)
end

-- Katalog Bait (untuk auto-buy bait terbaik sesuai koin)
-- Luck bait ada di Modifiers.BaseLuck (bukan field top-level).
local BAIT_CATALOG = {}
for _, b in ipairs(ItemUtility:GetBaits()) do
  if type(b) == "table" and b.Data and b.Data.Id and not b.IsSkin and not b.HiddenInShop then
    local price = b.Price or 0
    if price > 0 then
      local luck = (b.Modifiers and b.Modifiers.BaseLuck) or 0
      BAIT_CATALOG[#BAIT_CATALOG + 1] = {
        id = b.Data.Id, name = b.Data.Name, price = price, luck = luck,
      }
    end
  end
end
table.sort(BAIT_CATALOG, function(a, b)
  if a.luck == b.luck then return a.price < b.price end
  return a.luck < b.luck
end)

-- Daftar pulau (Part di Workspace["!!!! ISLAND LOCATIONS !!!!"])
local ISLANDS = {}
do
  local folder = workspace:FindFirstChild("!!!! ISLAND LOCATIONS !!!!")
  if folder then
    for _, p in ipairs(folder:GetChildren()) do
      if p:IsA("BasePart") then
        ISLANDS[#ISLANDS + 1] = { name = p.Name, pos = p.Position }
      end
    end
    table.sort(ISLANDS, function(a, b) return a.name < b.name end)
  end
end

-- State & Config
local LOG = {}
getgenv().FISHAUTO_LOG = LOG
getgenv().FISHAUTO_STOP = false
getgenv().FISHAUTO_RUNNING = true
getgenv().FISHAUTO_STATS = {
  clicks = 0,
  charges = 0,
  sells = 0,
  equips = 0,
  walks = 0,
  fishCaught = 0,
  errors = 0,
}
local stats = getgenv().FISHAUTO_STATS

local CFG = {
  autoFarm = false,
  autoEquip = true,
  autoWalk = true,
  autoSellFull = true,
  -- Kaitun
  autoSellEvery = 20,        -- jual tiap N ikan (0 = off)
  sellMaxRarity = 6,         -- 5=Legendary 6=Mythic 7=SECRET
  keeperLock = true,         -- favorite ikan tier >= keeperMinTier
  keeperMinTier = 6,
  autoBuyRod = false,
  autoBuyBait = false,
  autoEquipBait = true,      -- v5.9: equip bait terbaik dari inventory
  targetRodId = 0,           -- 0 = auto best
  reserveCoins = 0,
  autoClaimDaily = true,
  autoTeleport = false,
  teleportSpeed = 150,
  -- Misc
  antiAfk = true,
  hudVisible = true,
  blackScreen = false,
  debugLog = true,           -- tulis log ke FishItKaitun_Log.txt
  manualClick = false,       -- false = pakai Auto Fishing native game
}

local CONFIG_FILE = "FishItKaitun_Config.json"

local function saveConfig()
  if type(writefile) ~= "function" then return false end
  local ok = pcall(function()
    writefile(CONFIG_FILE, HttpService:JSONEncode(CFG))
  end)
  return ok
end

local function loadConfig()
  if type(isfile) ~= "function" or type(readfile) ~= "function" then return end
  local ok, raw = pcall(function()
    if isfile(CONFIG_FILE) then return readfile(CONFIG_FILE) end
    return nil
  end)
  if ok and type(raw) == "string" and #raw > 0 then
    local okJ, parsed = pcall(function() return HttpService:JSONDecode(raw) end)
    if okJ and type(parsed) == "table" then
      for k, v in pairs(parsed) do
        if CFG[k] ~= nil and type(v) == type(CFG[k]) then
          CFG[k] = v
        end
      end
    end
  end
end

loadConfig()

-- Override manual: set getgenv().FISHAUTO_CFG = { autoSellEvery = 0, ... }
-- SEBELUM execute untuk menimpa config tersimpan (isolasi eksperimen BAC).
do
  local userCfg = getgenv().FISHAUTO_CFG
  if type(userCfg) == "table" then
    for k, v in pairs(userCfg) do
      if CFG[k] ~= nil and type(v) == type(CFG[k]) then
        CFG[k] = v
        log("cfg override: " .. tostring(k) .. " = " .. tostring(v))
      end
    end
  end
end

local stateName = "IDLE"
local statusText = "Siap (Controller-Only)"
local needsRelocate = false
local lastFishCount = 0
local lastNoRodLog = 0
local lastNoSpotLog = 0
local lastHeartbeat = 0
local lastAutoFishing = nil
local sessionStartClock = os.clock()
local sessionStartCoins = data:Get("Coins") or 0
local CAST_DIST_AUTO = 17.5
local CLICK_DELAY = 0.19

local LOG_FILE = "FishItKaitun_Log.txt"
local LOG_BUF = {}

flushLog = function()
  if #LOG_BUF == 0 then return end
  if type(writefile) ~= "function" then LOG_BUF = {} return end
  local existing = ""
  pcall(function()
    if type(isfile) == "function" and isfile(LOG_FILE) then
      existing = readfile(LOG_FILE) or ""
    end
  end)
  local text = existing .. table.concat(LOG_BUF, "\n") .. "\n"
  if #text > 48000 then text = text:sub(#text - 36000) end
  pcall(function() writefile(LOG_FILE, text) end)
  LOG_BUF = {}
end

log = function(msg)
  local line = string.format("%.2f %s", os.clock(), msg)
  LOG[#LOG + 1] = line
  if #LOG > 400 then table.remove(LOG, 1) end
  print("[AutoFarm] " .. tostring(msg))
  if CFG.debugLog then
    LOG_BUF[#LOG_BUF + 1] = string.format("[%s %.2f] %s", os.date("%H:%M:%S"), os.clock(), tostring(msg))
    flushLog()
  end
end

local lastLoggedState = nil
local function setState(st, txt)
  if st ~= lastLoggedState then
    lastLoggedState = st
    log("state -> " .. tostring(st) .. (txt and (" | " .. tostring(txt)) or ""))
  end
  stateName = st
  statusText = txt or st
end

log(string.format("boot v5.7 | placeId=%s | player=%s | writefile=%s | logFile=%s",
  tostring(game.PlaceId), tostring(player.Name), tostring(type(writefile) == "function"), LOG_FILE))

local function formatCoins(n)
  n = tonumber(n) or 0
  if n >= 1e6 then return string.format("%.2fM", n / 1e6) end
  if n >= 1e3 then return string.format("%.1fK", n / 1e3) end
  return tostring(math.floor(n))
end

local function isBusyBlocked()
  if player:GetAttribute("Loading") == nil then return true end
  if player:GetAttribute("InCutscene") or player:GetAttribute("IsTrading") or player:GetAttribute("SellAll") then
    return true
  end
  return false
end

-- ============================================================
-- 1. Rod Helpers (Hotbar via BackpackController:ToolbarInput)
-- ============================================================
local function getOwnedRodMap()
  local inv = data:Get("Inventory")
  local rods = inv and inv["Fishing Rods"]
  local byUuid = {}
  if type(rods) == "table" then
    for _, item in ipairs(rods) do
      if type(item) == "table" and item.Id and item.UUID then
        byUuid[item.UUID] = item.Id
      end
    end
  end
  return byUuid
end

local function getActiveRodName()
  local eqId = data:Get("EquippedId")
  if not eqId or eqId == "" then return "Unarmed" end
  local byUuid = getOwnedRodMap()
  local id = byUuid[eqId]
  local info = id and ROD_NAMES[id]
  return (info and info.name) or (id and ("Rod #" .. tostring(id))) or "Unknown"
end

local function findRodSlotInHotbar()
  local eqItems = data:Get("EquippedItems")
  local byUuid = getOwnedRodMap()
  if type(eqItems) ~= "table" then return nil, nil end

  local bestSlot, bestUuid, bestScore = nil, nil, -1
  for slot, uuid in ipairs(eqItems) do
    local id = byUuid[uuid]
    if id then
      local info = ROD_NAMES[id]
      local score = info and info.score or 0
      if score > bestScore then
        bestScore = score
        bestSlot = slot
        bestUuid = uuid
      end
    end
  end
  return bestSlot, bestUuid
end

local lastEquipItemAt = 0
local function ensureRodEquipped()
  if not CFG.autoEquip then
    return data:Get("EquippedType") == "Fishing Rods"
  end

  -- v5.9: pilih rod TERBAIK dari INVENTORY (bukan cuma yang sudah di hotbar).
  local inv = data:Get("Inventory")
  local rods = inv and inv["Fishing Rods"]
  local bestUuid, bestScore = nil, -1
  if type(rods) == "table" then
    for _, it in ipairs(rods) do
      if type(it) == "table" and it.Id and it.UUID then
        local info = ROD_NAMES[it.Id]
        local score = info and info.score or 0
        if score > bestScore then
          bestScore, bestUuid = score, it.UUID
        end
      end
    end
  end
  if not bestUuid then return false end

  if data:Get("EquippedType") == "Fishing Rods" and data:Get("EquippedId") == bestUuid then
    return true
  end

  -- Pastikan rod terbaik ada di hotbar (RE EquipItem menambah slot hotbar);
  -- kalau belum, minta server masukkan dulu.
  local slot
  local function rescan()
    local eqItems = data:Get("EquippedItems") or {}
    for s, u in ipairs(eqItems) do
      if u == bestUuid then slot = s; return end
    end
  end
  rescan()
  if not slot then
    if os.clock() - lastEquipItemAt > 5 then
      lastEquipItemAt = os.clock()
      local re = rem("RE", "EquipItem")
      if re then
        pcall(function() re:FireServer(bestUuid, "Fishing Rods") end)
        log("tambah rod terbaik ke hotbar (EquipItem)")
      end
    end
    local deadline = os.clock() + 3
    while os.clock() < deadline and not slot do
      task.wait(0.15)
      rescan()
    end
  end
  if not slot then
    -- fallback: rod hotbar lama supaya tetap bisa mancing
    slot, bestUuid = findRodSlotInHotbar()
    if not slot then
      if os.clock() - lastNoRodLog > 5 then
        lastNoRodLog = os.clock()
        log("tidak ada rod di hotbar")
      end
      return false
    end
  end

  setState("EQUIP_BEST", "Equip rod slot " .. tostring(slot))
  BC:ToolbarInput(slot, bestUuid, "")
  stats.equips = stats.equips + 1

  local deadline = os.clock() + 2.0
  while os.clock() < deadline and not getgenv().FISHAUTO_STOP do
    if data:Get("EquippedType") == "Fishing Rods" and data:Get("EquippedId") == bestUuid then
      return true
    end
    task.wait(0.1)
  end
  return data:Get("EquippedType") == "Fishing Rods"
end

-- ============================================================
-- 2. Auto-Walk ke Spot Air (Murni PathfindingService + MoveTo)
-- ============================================================
local function makeFishRayParams()
  local p = RaycastParams.new()
  p.IgnoreWater = true
  p.RespectCanCollide = false
  p.FilterType = Enum.RaycastFilterType.Exclude
  p.FilterDescendantsInstances = RaycastUtility:getFilteredTargets(player)
  return p
end

local function canFishFrom(pos, dir, fishParams)
  local origin = pos + dir * CAST_DIST_AUTO
  local hit = workspace:Raycast(origin, Vector3.new(0, -Constants.FishingDistance, 0), fishParams)
  if not hit then return false end
  if AreaUtility:ResolveFishingArea(hit.Instance) == nil then return false end
  return AreaUtility:ValidateFishingArea(hit.Instance, data) == true
end

local function getGroundAt(xzPos, startY, char, distDown)
  local gp = RaycastParams.new()
  gp.RespectCanCollide = true
  gp.FilterType = Enum.RaycastFilterType.Exclude
  gp.FilterDescendantsInstances = { char }
  local hit = workspace:Raycast(Vector3.new(xzPos.X, startY, xzPos.Z), Vector3.new(0, -(distDown or 40), 0), gp)
  if not hit then return nil end
  if hit.Material == Enum.Material.Water then return nil end
  return hit
end

local function moveToPoint(hum, hrp, targetPos, timeoutSec)
  local done = false
  local conn = hum.MoveToFinished:Connect(function() done = true end)
  hum:MoveTo(targetPos)
  local deadline = os.clock() + timeoutSec
  while not done and os.clock() < deadline and not getgenv().FISHAUTO_STOP do
    if (hrp.Position - targetPos).Magnitude < 3.0 then
      done = true
      break
    end
    task.wait(0.08)
  end
  if conn then conn:Disconnect() end
  return done
end

local function turnTowardByWalk(hum, hrp, dir, char)
  local flat = Vector3.new(dir.X, 0, dir.Z)
  if flat.Magnitude < 0.01 then return end
  flat = flat.Unit
  local probePos = hrp.Position + flat * 2.0
  local gHit = getGroundAt(probePos, hrp.Position.Y + 6, char, 16)
  local stepTarget = gHit and (gHit.Position + Vector3.new(0, 3, 0)) or (hrp.Position + flat * 0.8)
  moveToPoint(hum, hrp, stepTarget, 1.0)
end

local function walkPath(hum, hrp, targetPos)
  local path = PathfindingService:CreatePath({
    AgentRadius = 2,
    AgentHeight = 5,
    AgentCanJump = true,
  })
  local ok = pcall(function() path:ComputeAsync(hrp.Position, targetPos) end)
  if ok and path.Status == Enum.PathStatus.Success then
    for i, wp in ipairs(path:GetWaypoints()) do
      if getgenv().FISHAUTO_STOP or isBusyBlocked() then return false end
      if not (i == 1 and (wp.Position - hrp.Position).Magnitude < 2.5) then
        if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
        moveToPoint(hum, hrp, wp.Position, 3.0)
      end
    end
    return true
  end
  return moveToPoint(hum, hrp, targetPos, 5.0)
end

local function nearestWaterZonePos(hrp)
  local zones = workspace:FindFirstChild("Zones")
  if not zones then return nil, nil end
  local best, bd = nil, math.huge
  for _, c in ipairs(zones:GetChildren()) do
    for _, g in ipairs(c:GetChildren()) do
      for _, p in ipairs(g:GetChildren()) do
        if p:IsA("BasePart") then
          local flat = Vector3.new(p.Position.X - hrp.Position.X, 0, p.Position.Z - hrp.Position.Z)
          if flat.Magnitude < bd then
            bd = flat.Magnitude
            best = p.Position
          end
        end
      end
    end
  end
  return best, bd
end

local function ensureFishingSpot()
  local char = player.Character
  local hrp = char and char:FindFirstChild("HumanoidRootPart")
  local hum = char and char:FindFirstChildOfClass("Humanoid")
  if not hrp or not hum or hum.Health <= 0 then return false end

  local fishParams = makeFishRayParams()
  local onLand = hum.FloorMaterial ~= Enum.Material.Water

  if onLand and not needsRelocate and canFishFrom(hrp.Position, hrp.CFrame.LookVector, fishParams) then
    return true
  end

  if not CFG.autoWalk then
    return canFishFrom(hrp.Position, hrp.CFrame.LookVector, fishParams)
  end

  if onLand and not needsRelocate then
    for i = 0, 15 do
      local rad = math.rad(i * 22.5)
      local dir = Vector3.new(math.sin(rad), 0, math.cos(rad))
      if canFishFrom(hrp.Position, dir, fishParams) then
        turnTowardByWalk(hum, hrp, dir, char)
        task.wait(0.15)
        return true
      end
    end
  end

  local bestNear, bestNearDir = nil, nil
  local bestFar, bestFarDir = nil, nil
  local radii = { 12, 24, 36, 48, 64, 80, 100, 125, 150, 180, 220, 260, 300, 350, 400 }
  for _, r in ipairs(radii) do
    for i = 0, 15 do
      local rad = math.rad(i * 22.5)
      local cx = hrp.Position.X + math.sin(rad) * r
      local cz = hrp.Position.Z + math.cos(rad) * r
      local gHit = getGroundAt(Vector3.new(cx, 0, cz), hrp.Position.Y + 16, char, 400)
      if gHit then
        local standPos = gHit.Position + Vector3.new(0, 3, 0)
        for j = 0, 7 do
          local drad = math.rad(j * 45)
          local dir = Vector3.new(math.sin(drad), 0, math.cos(drad))
          if canFishFrom(standPos, dir, fishParams) then
            if math.abs(gHit.Position.Y - hrp.Position.Y) <= 25 then
              -- prioritas: spot se-level (gampang dicapai jalan)
              bestNear, bestNearDir = standPos, dir
            elseif not bestFar then
              -- cadangan: spot lebih rendah/tinggi (turun bukit dsb.)
              bestFar, bestFarDir = standPos, dir
            end
            break
          end
        end
      end
      if bestNear then break end
    end
    if bestNear then break end
  end

  local bestStand, bestDir = bestNear or bestFar, bestNearDir or bestFarDir

  if not bestStand then
    -- fallback v5.9: jalan menuju zone air terdekat, lalu scan ulang
    -- dari posisi baru (loop berikutnya).
    local zpos, zdist = nearestWaterZonePos(hrp)
    if zpos and zdist and zdist > 20 then
      if os.clock() - lastNoSpotLog > 5 then
        lastNoSpotLog = os.clock()
        log(string.format("spot scan gagal -> jalan ke arah air (%.0f stud)", zdist))
      end
      walkPath(hum, hrp, Vector3.new(zpos.X, hrp.Position.Y, zpos.Z))
      return false
    end
    if os.clock() - lastNoSpotLog > 5 then
      lastNoSpotLog = os.clock()
      log("spot mancing tidak ditemukan dalam 400 stud")
    end
    return false
  end

  needsRelocate = false
  stats.walks = stats.walks + 1
  setState("WALK_SPOT", "Jalan ke spot air...")
  walkPath(hum, hrp, bestStand)
  if getgenv().FISHAUTO_STOP then return false end

  turnTowardByWalk(hum, hrp, bestDir, char)
  task.wait(0.2)
  return canFishFrom(hrp.Position, hrp.CFrame.LookVector, fishParams)
end

-- ============================================================
-- 2b. Kaitun Progression Helpers
-- ============================================================
local TIER_NAMES = { [1] = "Common", [2] = "Uncommon", [3] = "Rare", [4] = "Epic",
  [5] = "Legendary", [6] = "Mythic", [7] = "SECRET", [8] = "FORGOTTEN" }

local function fishTier(item)
  local ok, d = pcall(function() return ItemUtility:GetItemData(item.Id) end)
  if not ok or type(d) ~= "table" then return 0 end
  local r = d.Probability or d.ForcedProbability
  local ok2, t = pcall(function()
    if r and r.Chance then return TierUtility:GetTierFromRarity(r.Chance) end
    if d.Data and d.Data.Tier then return TierUtility:GetTierFromRarity(d.Data.Tier) end
  end)
  if ok2 and type(t) == "table" then return t.Tier or 0 end
  return 0
end

local keeperSent = {}
local function keeperLockPass()
  if not CFG.keeperLock then return end
  local inv = data:Get("Inventory")
  local fish = getFishPool(inv)
  if type(fish) ~= "table" then return end
  local re = nil
  for _, item in ipairs(fish) do
    if type(item) == "table" and item.UUID and not item.Favorited and not keeperSent[item.UUID] then
      if fishTier(item) >= (CFG.keeperMinTier or 6) then
        re = re or rem("RE", "FavoriteItem")
        if re then
          keeperSent[item.UUID] = true
          pcall(function() re:FireServer(item.UUID) end)
        end
      end
    end
  end
end

local caughtSinceSell = 0
local lastFishSeen = 0

-- v5.10: ikan ternyata disimpan di Inventory["Items"], BUKAN "Fish"
-- (probe: Inventory.Fish tidak ada; Items=86). Tetap cek "Fish" dulu
-- buat kompatibilitas bila struktur berubah.
local function getFishPool(inv)
  if type(inv) ~= "table" then return nil end
  return inv["Fish"] or inv["Items"]
end

local function refreshCaughtCounter()
  local inv = data:Get("Inventory")
  local fish = getFishPool(inv)
  local n = type(fish) == "table" and #fish or 0
  if n > lastFishSeen then
    caughtSinceSell = caughtSinceSell + (n - lastFishSeen)
  end
  lastFishSeen = n
end

local function countSellable()
  local inv = data:Get("Inventory")
  local fish = getFishPool(inv)
  if type(fish) ~= "table" then return 0 end
  local n = 0
  for _, item in ipairs(fish) do
    if type(item) == "table" and not item.Favorited and fishTier(item) <= CFG.sellMaxRarity then
      n = n + 1
    end
  end
  return n
end

local function doSellAll(reason)
  local n = countSellable()
  if n == 0 then return false end
  local rf = rem("RF", "SellAllItems")
  if not rf then return false end
  local ok, res = pcall(function() return rf:InvokeServer() end)
  log("SellAllItems invoke | ok=" .. tostring(ok) .. " | res=" .. tostring(res))
  if ok then
    stats.sells = stats.sells + 1
    caughtSinceSell = 0
    log("jual (" .. tostring(reason) .. ") sellable=" .. n)
    return true
  end
  log("gagal sell: " .. tostring(res):sub(1, 80))
  return false
end

local function waitIdle(timeoutSec)
  local t0 = os.clock()
  while os.clock() - t0 < (timeoutSec or 10) do
    if getgenv().FISHAUTO_STOP then return false end
    local ok, snap = pcall(function() return FC:GetSnapshot() end)
    if ok and snap and snap.Phase == "Idle" then return true end
    task.wait(0.2)
  end
  return false
end

local lastThresholdAt = 0
local thresholdInFlight = false
local THRESHOLD_MIN_GAP = 3

local function applySellThreshold(tier)
  local t = tonumber(tier) or tonumber(data:Get("AutoSellThreshold")) or CFG.sellMaxRarity
  if thresholdInFlight or (os.clock() - lastThresholdAt) < THRESHOLD_MIN_GAP then
    log("threshold skip (cooldown/in-flight) | tier=" .. tostring(t))
    return false
  end
  local rf = rem("RF", "UpdateAutoSellThreshold")
  if not rf then return false end
  thresholdInFlight = true
  lastThresholdAt = os.clock()
  task.spawn(function()
    local idle = waitIdle(10)
    log("threshold invoke start | idle=" .. tostring(idle) .. " | tier=" .. tostring(t))
    local ok, res = pcall(function() return rf:InvokeServer(t) end)
    log("threshold invoke done | ok=" .. tostring(ok) .. " | res=" .. tostring(res)
      .. " | data.AutoSellThreshold=" .. tostring(data:Get("AutoSellThreshold")))
    thresholdInFlight = false
  end)
  return true
end

local function getOwnedRodIds()
  local set = {}
  local inv = data:Get("Inventory")
  local rods = inv and inv["Fishing Rods"]
  if type(rods) == "table" then
    for _, it in ipairs(rods) do
      if type(it) == "table" and it.Id then set[it.Id] = true end
    end
  end
  return set
end

local function pickRodTarget()
  local owned = getOwnedRodIds()
  local coins = tonumber(data:Get("Coins")) or 0
  local budget = coins - (CFG.reserveCoins or 0)

  if (CFG.targetRodId or 0) > 0 then
    for _, r in ipairs(ROD_PICKER) do
      if r.id == CFG.targetRodId then
        if owned[r.id] then return nil end
        if r.price <= budget then return r end
        return nil
      end
    end
    return nil
  end

  local base = 0
  for id in pairs(owned) do
    local info = ROD_NAMES[id]
    if info and info.score > base then base = info.score end
  end
  local pick = nil
  for _, r in ipairs(ROD_CATALOG) do
    if not owned[r.id] and r.score > base and r.price <= budget then
      if not pick or r.score > pick.score then pick = r end
    end
  end
  return pick
end

local lastBuyAttempt = 0
local function buyRodPass()
  if not CFG.autoBuyRod then return end
  if os.clock() - lastBuyAttempt < 3 then return end
  local target = pickRodTarget()
  if not target then return end
  lastBuyAttempt = os.clock()
  local rf = rem("RF", "PurchaseFishingRod")
  if not rf then return end
  local ok, res, uuid = pcall(function() return rf:InvokeServer(target.id) end)
  log("beli rod " .. target.name .. " ok=" .. tostring(ok) .. " res=" .. tostring(res) .. " uuid=" .. tostring(type(uuid) == "string" and uuid:sub(1, 8) or uuid))
  if ok and type(uuid) == "string" then
    local re = rem("RE", "EquipItem")
    if re then pcall(function() re:FireServer(uuid, "Fishing Rods") end) end
  end
end

-- v5.9: equip bait terbaik yang dimiliki (sekali per sesi; state bait server
-- tidak terekspos di Replion Data, jadi tanpa perbandingan current).
local baitTried = false
local function ensureBestBait()
  if not CFG.autoEquipBait or baitTried then return end
  baitTried = true
  local inv = data:Get("Inventory")
  local baits = inv and inv["Baits"]
  if type(baits) ~= "table" then return end
  local byId = {}
  for _, it in ipairs(baits) do
    if type(it) == "table" and it.Id then byId[it.Id] = true end
  end
  local pick = nil
  for _, b in ipairs(BAIT_CATALOG) do
    if byId[b.id] and (not pick or b.luck > pick.luck) then pick = b end
  end
  if not pick then
    log("tidak ada bait di inventory -> skip equip")
    return
  end
  local re = rem("RE", "EquipBait")
  if not re then return end
  pcall(function() re:FireServer(pick.id) end)
  log("equip bait terbaik: " .. tostring(pick.name) .. " (luck " .. tostring(pick.luck) .. ")")
end

local function getBestBaitName()
  local inv = data:Get("Inventory")
  local baits = inv and inv["Baits"]
  if type(baits) ~= "table" then return "-" end
  local byId = {}
  for _, it in ipairs(baits) do
    if type(it) == "table" and it.Id then byId[it.Id] = true end
  end
  local pick = nil
  for _, b in ipairs(BAIT_CATALOG) do
    if byId[b.id] and (not pick or b.luck > pick.luck) then pick = b end
  end
  return pick and pick.name or "-"
end

local lastBaitAttempt = 0
local function buyBaitPass()
  if not CFG.autoBuyBait then return end
  if os.clock() - lastBaitAttempt < 3 then return end
  lastBaitAttempt = os.clock()
  local coins = tonumber(data:Get("Coins")) or 0
  local budget = coins - (CFG.reserveCoins or 0)
  local inv = data:Get("Inventory")
  local baits = inv and inv["Baits"]
  local owned = {}
  if type(baits) == "table" then
    for _, it in ipairs(baits) do if type(it) == "table" and it.Id then owned[it.Id] = true end end
  end
  local pick = nil
  for _, b in ipairs(BAIT_CATALOG) do
    if not owned[b.id] and b.price <= budget and (not pick or b.luck > pick.luck) then pick = b end
  end
  if not pick then return end
  local rf = rem("RF", "PurchaseBait")
  if not rf then return end
  local ok, res = pcall(function() return rf:InvokeServer(pick.id) end)
  log("beli bait " .. pick.name .. " ok=" .. tostring(ok) .. " res=" .. tostring(res))
  if ok then
    local re = rem("RE", "EquipBait")
    if re then pcall(function() re:FireServer(pick.id) end) end
  end
end

local dailyTried = false
local function claimDailyPass()
  if not CFG.autoClaimDaily or dailyTried then return end
  local lastLogin = tonumber(data:Get("LastLogin")) or 0
  if workspace:GetServerTimeNow() >= lastLogin + 86400 then
    dailyTried = true
    local rf = rem("RF", "ClaimDailyLogin")
    if rf then
      local ok, res = pcall(function() return rf:InvokeServer() end)
      log("klaim daily ok=" .. tostring(ok) .. " res=" .. tostring(res):sub(1, 40))
    end
  end
end

local function slideToIsland(isl)
  local char = player.Character
  local hrp = char and char:FindFirstChild("HumanoidRootPart")
  if not hrp then return false end
  local speed = math.clamp(tonumber(CFG.teleportSpeed) or 150, 50, 400)
  local start = hrp.Position
  local destHigh = Vector3.new(isl.pos.X, math.max(start.Y, isl.pos.Y) + 60, isl.pos.Z)
  local destLow = Vector3.new(isl.pos.X, isl.pos.Y + 10, isl.pos.Z)
  local function slide(target)
    while (hrp.Position - target).Magnitude > 4 and not getgenv().FISHAUTO_STOP do
      local dt = math.max(task.wait(), 1 / 60)
      local cur = hrp.Position
      local dir = target - cur
      local step = math.min(dir.Magnitude, speed * dt)
      hrp.CFrame = CFrame.new(cur + dir.Unit * step)
    end
  end
  setState("TELEPORT", "Slide ke " .. isl.name)
  slide(destHigh)
  slide(destLow)
  local deadline = os.clock() + 3
  while os.clock() < deadline do
    local hum = char:FindFirstChildOfClass("Humanoid")
    if hum and hum.FloorMaterial ~= Enum.Material.Air then break end
    task.wait(0.1)
  end
  needsRelocate = true
  return true
end

local function isAtValidSpot()
  local char = player.Character
  local hrp = char and char:FindFirstChild("HumanoidRootPart")
  local hum = char and char:FindFirstChildOfClass("Humanoid")
  if not hrp or not hum or hum.Health <= 0 then return false end
  if hum.FloorMaterial == Enum.Material.Water then return false end
  local fishParams = makeFishRayParams()
  return canFishFrom(hrp.Position, hrp.CFrame.LookVector, fishParams)
end

local function getQuestProgressSummary()
  local qData = data:Get("Quests")
  if type(qData) ~= "table" or type(qData.Mainline) ~= "table" then
    return "None"
  end
  local priority = { "Deep Sea Quest", "Element Quest", "Diamond Researcher" }
  for _, qName in ipairs(priority) do
    local qState = qData.Mainline[qName]
    if qState then
      local def = QuestsMod.Mainline and QuestsMod.Mainline[qName]
      local objIdx = qState.CurrentObj or 1
      local objDef = def and def.Objectives and def.Objectives[objIdx]
      local objProg = qState.Objectives and qState.Objectives[objIdx] and qState.Objectives[objIdx].Progress or 0
      local goal = objDef and objDef.Goal or "?"
      return string.format("%s: %s/%s", qName, tostring(objProg), tostring(goal))
    end
  end
  for qName, qState in pairs(qData.Mainline) do
    local def = QuestsMod.Mainline and QuestsMod.Mainline[qName]
    local objIdx = qState.CurrentObj or 1
    local objDef = def and def.Objectives and def.Objectives[objIdx]
    local objProg = qState.Objectives and qState.Objectives[objIdx] and qState.Objectives[objIdx].Progress or 0
    local goal = objDef and objDef.Goal or "?"
    return string.format("%s (%s/%s)", qName, tostring(objProg), tostring(goal))
  end
  return "Completed"
end

-- ============================================================
-- 3. Mobile-Friendly Dark GUI + HUD Overlay
-- ============================================================
gui = Instance.new("ScreenGui")
gui.Name = "FishItKaitunUI"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = uiRoot

local C = {
  bg     = Color3.fromRGB(12, 15, 21),
  panel  = Color3.fromRGB(20, 24, 33),
  row    = Color3.fromRGB(27, 32, 44),
  rowHi  = Color3.fromRGB(36, 45, 62),
  line   = Color3.fromRGB(47, 58, 80),
  accent = Color3.fromRGB(56, 132, 255),
  green  = Color3.fromRGB(22, 163, 115),
  red    = Color3.fromRGB(185, 45, 55),
  text   = Color3.fromRGB(236, 241, 250),
  muted  = Color3.fromRGB(139, 152, 173),
}

local function addCorner(obj, r)
  local c = Instance.new("UICorner")
  c.CornerRadius = UDim.new(0, r or 10)
  c.Parent = obj
  return c
end

local function addStroke(obj, color, thickness)
  local s = Instance.new("UIStroke")
  s.Color = color or C.line
  s.Thickness = thickness or 1
  s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
  s.Parent = obj
  return s
end

local function newLabel(parent, text, size, color, bold)
  local l = Instance.new("TextLabel")
  l.BackgroundTransparency = 1
  l.Text = text
  l.TextColor3 = color or C.text
  l.Font = bold and Enum.Font.GothamBold or Enum.Font.Gotham
  l.TextSize = size or 12
  l.TextXAlignment = Enum.TextXAlignment.Left
  l.Parent = parent
  return l
end

local function makeDraggable(handle, target)
  local dragging, dragStart, startPos = false, nil, nil
  local state = { moved = false }
  addConn(handle.InputBegan:Connect(function(inp)
    if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
      dragging = true
      state.moved = false
      dragStart = inp.Position
      startPos = target.Position
    end
  end))
  addConn(UserInputService.InputChanged:Connect(function(inp)
    if not dragging then return end
    if inp.UserInputType ~= Enum.UserInputType.MouseMovement and inp.UserInputType ~= Enum.UserInputType.Touch then return end
    local delta = inp.Position - dragStart
    if math.abs(delta.X) + math.abs(delta.Y) > 4 then state.moved = true end
    target.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
  end))
  addConn(UserInputService.InputEnded:Connect(function(inp)
    if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
      dragging = false
    end
  end))
  return state
end

-- Floating toggle button
local floatBtn = Instance.new("TextButton")
floatBtn.Size = UDim2.new(0, 52, 0, 52)
floatBtn.Position = UDim2.new(0, 12, 0.5, -26)
floatBtn.BackgroundColor3 = C.panel
floatBtn.TextColor3 = C.text
floatBtn.Font = Enum.Font.GothamBold
floatBtn.TextSize = 24
floatBtn.Text = "🐟"
floatBtn.Parent = gui
addCorner(floatBtn, 26)
addStroke(floatBtn, C.accent, 1.5)
local floatDrag = makeDraggable(floatBtn, floatBtn)

-- Main window
local main = Instance.new("Frame")
main.Size = UDim2.new(0, 348, 0, 432)
main.Position = UDim2.new(0.5, -174, 0.5, -216)
main.BackgroundColor3 = C.bg
main.BorderSizePixel = 0
main.ClipsDescendants = true
main.Parent = gui
addCorner(main, 14)
addStroke(main, C.line, 1)

floatBtn.MouseButton1Click:Connect(function()
  if floatDrag.moved then floatDrag.moved = false return end
  main.Visible = not main.Visible
end)

-- Header
local header = Instance.new("Frame")
header.Size = UDim2.new(1, 0, 0, 44)
header.BackgroundColor3 = C.panel
header.BorderSizePixel = 0
header.Parent = main
addCorner(header, 14)

local titleDot = Instance.new("Frame")
titleDot.Size = UDim2.new(0, 8, 0, 8)
titleDot.Position = UDim2.new(0, 14, 0.5, -4)
titleDot.BackgroundColor3 = C.accent
titleDot.BorderSizePixel = 0
titleDot.Parent = header
addCorner(titleDot, 4)

local titleLbl = Instance.new("TextLabel")
titleLbl.Size = UDim2.new(1, -96, 1, 0)
titleLbl.Position = UDim2.new(0, 28, 0, 0)
titleLbl.BackgroundTransparency = 1
titleLbl.Text = "Fish It! Kaitun  ·  v5.10"
titleLbl.TextColor3 = C.text
titleLbl.Font = Enum.Font.GothamBold
titleLbl.TextSize = 14
titleLbl.TextXAlignment = Enum.TextXAlignment.Left
titleLbl.Parent = header

local function headerBtn(txt, xoff, onClick)
  local b = Instance.new("TextButton")
  b.Size = UDim2.new(0, 28, 0, 26)
  b.Position = UDim2.new(1, xoff, 0.5, -13)
  b.BackgroundColor3 = C.row
  b.TextColor3 = C.muted
  b.Font = Enum.Font.GothamBold
  b.TextSize = 13
  b.Text = txt
  b.Parent = header
  addCorner(b, 7)
  b.MouseButton1Click:Connect(onClick)
  return b
end
headerBtn("—", -66, function() main.Visible = false end)
headerBtn("✕", -34, function() main.Visible = false end)
makeDraggable(header, main)

-- Tabs
local TAB_W = 50
local tabBar = Instance.new("Frame")
tabBar.Size = UDim2.new(1, -20, 0, 30)
tabBar.Position = UDim2.new(0, 10, 0, 50)
tabBar.BackgroundTransparency = 1
tabBar.Parent = main
local tabLayout = Instance.new("UIListLayout")
tabLayout.FillDirection = Enum.FillDirection.Horizontal
tabLayout.Padding = UDim.new(0, 5)
tabLayout.Parent = tabBar

local pages = {}
local tabButtons = {}
local selectTab

local function createPage(name)
  local p = Instance.new("ScrollingFrame")
  p.Size = UDim2.new(1, -20, 1, -92)
  p.Position = UDim2.new(0, 10, 0, 86)
  p.BackgroundTransparency = 1
  p.BorderSizePixel = 0
  p.ScrollBarThickness = 3
  p.ScrollBarImageColor3 = C.line
  p.CanvasSize = UDim2.new(0, 0, 0, 0)
  p.AutomaticCanvasSize = Enum.AutomaticSize.Y
  p.Visible = false
  p.Parent = main
  local l = Instance.new("UIListLayout")
  l.Padding = UDim.new(0, 6)
  l.SortOrder = Enum.SortOrder.LayoutOrder
  l.Parent = p
  pages[name] = p

  local b = Instance.new("TextButton")
  b.Size = UDim2.new(0, TAB_W, 0, 30)
  b.BackgroundColor3 = C.row
  b.TextColor3 = C.muted
  b.Font = Enum.Font.GothamSemibold
  b.TextSize = 12
  b.Text = name
  b.Parent = tabBar
  addCorner(b, 8)
  tabButtons[name] = b

  b.MouseButton1Click:Connect(function() selectTab(name) end)
  return p
end

selectTab = function(name)
  for k, pg in pairs(pages) do
    pg.Visible = (k == name)
    local tb = tabButtons[k]
    tb.BackgroundColor3 = (k == name) and C.accent or C.row
    tb.TextColor3 = (k == name) and Color3.fromRGB(255, 255, 255) or C.muted
  end
end

local function addSection(parent, label)
  local l = newLabel(parent, string.upper(label), 10, C.muted, true)
  l.Size = UDim2.new(1, -4, 0, 18)
  return l
end

local function addToggle(parent, label, defaultVal, onChange)
  local row = Instance.new("TextButton")
  row.Size = UDim2.new(1, -4, 0, 38)
  row.BackgroundColor3 = C.row
  row.Text = ""
  row.AutoButtonColor = false
  row.Parent = parent
  addCorner(row, 10)

  local lbl = newLabel(row, label, 12, C.text, false)
  lbl.Size = UDim2.new(1, -70, 1, 0)
  lbl.Position = UDim2.new(0, 12, 0, 0)

  local pill = Instance.new("TextLabel")
  pill.Size = UDim2.new(0, 48, 0, 22)
  pill.Position = UDim2.new(1, -58, 0.5, -11)
  pill.Font = Enum.Font.GothamBold
  pill.TextSize = 10
  pill.TextColor3 = Color3.fromRGB(255, 255, 255)
  pill.Parent = row
  addCorner(pill, 11)

  local val = defaultVal
  local function refresh()
    pill.Text = val and "ON" or "OFF"
    pill.BackgroundColor3 = val and C.green or Color3.fromRGB(64, 74, 92)
    row.BackgroundColor3 = val and C.rowHi or C.row
  end
  refresh()

  row.MouseButton1Click:Connect(function()
    val = not val
    refresh()
    onChange(val)
  end)
  return row
end

local function addActionBtn(parent, label, color, onClick)
  local b = Instance.new("TextButton")
  b.Size = UDim2.new(1, -4, 0, 38)
  b.BackgroundColor3 = color or C.accent
  b.TextColor3 = Color3.fromRGB(255, 255, 255)
  b.Font = Enum.Font.GothamSemibold
  b.TextSize = 12
  b.Text = label
  b.TextXAlignment = Enum.TextXAlignment.Left
  b.TextTruncate = Enum.TextTruncate.AtEnd
  b.Parent = parent
  addCorner(b, 10)
  local pad = Instance.new("UIPadding")
  pad.PaddingLeft = UDim.new(0, 12)
  pad.PaddingRight = UDim.new(0, 12)
  pad.Parent = b
  b.MouseButton1Click:Connect(onClick)
  return b
end

-- ===== Halaman Status (tab pertama, diupdate HUD loop) =====
local pStatus = createPage("Status")
local statusRows = {}
local function addStatusRow(label, key)
  local row = Instance.new("Frame")
  row.Size = UDim2.new(1, -4, 0, 36)
  row.BackgroundColor3 = C.row
  row.BorderSizePixel = 0
  row.Parent = pStatus
  addCorner(row, 9)
  local l = newLabel(row, label, 11, C.muted, false)
  l.Size = UDim2.new(0, 96, 1, 0)
  l.Position = UDim2.new(0, 10, 0, 0)
  local v = newLabel(row, "-", 12, C.text, true)
  v.Size = UDim2.new(1, -120, 1, 0)
  v.Position = UDim2.new(0, 110, 0, 0)
  v.TextXAlignment = Enum.TextXAlignment.Right
  v.TextTruncate = Enum.TextTruncate.AtEnd
  statusRows[key] = v
end
addStatusRow("State", "state")
addStatusRow("Coins", "coins")
addStatusRow("Fish", "fish")
addStatusRow("Rod", "rod")
addStatusRow("Bait", "bait")
addStatusRow("Pulau", "island")
addStatusRow("Auto-Sell", "sell")

local pFarm = createPage("Farm")
local pRods = createPage("Rods")
local pTele = createPage("Teleport")
local pMisc = createPage("Misc")
selectTab("Status")

local statusLabel = Instance.new("TextLabel")
statusLabel.Size = UDim2.new(1, -4, 0, 30)
statusLabel.BackgroundColor3 = C.row
statusLabel.TextColor3 = Color3.fromRGB(147, 197, 253)
statusLabel.Font = Enum.Font.GothamSemibold
statusLabel.TextSize = 11
statusLabel.Text = " [IDLE] Siap"
statusLabel.TextXAlignment = Enum.TextXAlignment.Left
statusLabel.Parent = pFarm
addCorner(statusLabel, 8)

-- ===== Kaitun page =====
local hudFrame, hudText, blackFrame
addSection(pFarm, "Kontrol")
addToggle(pFarm, "Master Kaitun", CFG.autoFarm, function(v)
  CFG.autoFarm = v
  log("toggle Master Kaitun -> " .. tostring(v))
  setState(v and "EQUIP_BEST" or "IDLE", v and "Memulai..." or "Pause (OFF)")
  saveConfig()
end)
addToggle(pFarm, "Auto-Equip Rod (Hotbar)", CFG.autoEquip, function(v) CFG.autoEquip = v; log("autoEquip -> " .. tostring(v)); saveConfig() end)
addToggle(pFarm, "Auto-Walk ke Spot Air", CFG.autoWalk, function(v) CFG.autoWalk = v; log("autoWalk -> " .. tostring(v)); saveConfig() end)
addToggle(pFarm, "Auto-Sell saat Penuh (Coordinator)", CFG.autoSellFull, function(v) CFG.autoSellFull = v; log("autoSellFull -> " .. tostring(v)); saveConfig() end)

addSection(pFarm, "Kaitun")
addToggle(pFarm, "Keeper Lock (Favorite Mythic+)", CFG.keeperLock, function(v) CFG.keeperLock = v; log("keeperLock -> " .. tostring(v)); saveConfig() end)
addToggle(pFarm, "Auto-Buy Rod", CFG.autoBuyRod, function(v) CFG.autoBuyRod = v; log("autoBuyRod -> " .. tostring(v)); saveConfig() end)
addToggle(pFarm, "Auto-Buy Bait", CFG.autoBuyBait, function(v) CFG.autoBuyBait = v; log("autoBuyBait -> " .. tostring(v)); saveConfig() end)
addToggle(pFarm, "Auto-Claim Daily", CFG.autoClaimDaily, function(v) CFG.autoClaimDaily = v; log("autoClaimDaily -> " .. tostring(v)); saveConfig() end)

addSection(pFarm, "Auto-Sell")
local SELL_TIERS = { 5, 6, 7 }
local rarityBtn
rarityBtn = addActionBtn(pFarm, "Sell Max Rarity: ?", C.accent, function()
  log("rarity tap")
  local ok, err = pcall(function()
    local cur = tonumber(data:Get("AutoSellThreshold")) or CFG.sellMaxRarity or 6
    local idx = 1
    for i, t in ipairs(SELL_TIERS) do if t == cur then idx = i end end
    local nextT = SELL_TIERS[idx % #SELL_TIERS + 1]
    CFG.sellMaxRarity = nextT
    rarityBtn.Text = "Sell Max Rarity: " .. (TIER_NAMES[nextT] or tostring(nextT)) .. " …"
    log("rarity tap | cur(data)=" .. tostring(cur) .. " -> next=" .. tostring(nextT))
    saveConfig()
    applySellThreshold(nextT)
  end)
  if not ok then log("rarity tap err: " .. tostring(err)) end
end)
rarityBtn.Text = "Sell Max Rarity: " .. (TIER_NAMES[tonumber(data:Get("AutoSellThreshold")) or CFG.sellMaxRarity] or "?")

local SELL_EVERY_STEPS = { 5, 10, 15, 20, 25, 30, 40, 50 }
local sellEveryBtn
sellEveryBtn = addActionBtn(pFarm, "Sell Every: ?", C.accent, function()
  local ok, err = pcall(function()
    local idx = 1
    for i, v in ipairs(SELL_EVERY_STEPS) do if v == CFG.autoSellEvery then idx = i end end
    local nextN = SELL_EVERY_STEPS[idx % #SELL_EVERY_STEPS + 1]
    CFG.autoSellEvery = nextN
    sellEveryBtn.Text = "Sell Every: " .. tostring(nextN) .. " ikan"
    log("autoSellEvery -> " .. tostring(nextN))
    saveConfig()
  end)
  if not ok then log("sellEvery tap err: " .. tostring(err)) end
end)
sellEveryBtn.Text = "Sell Every: " .. tostring(CFG.autoSellEvery) .. " ikan"

addSection(pFarm, "Target Rod")
local targetRodLbl = newLabel(pFarm, "Target: Auto (Best)", 11, C.muted, false)
targetRodLbl.Size = UDim2.new(1, -4, 0, 18)
addActionBtn(pFarm, "🎯 Buka Pemilih Rod (tab Rods)", C.accent, function() selectTab("Rods") end)

addSection(pFarm, "Aksi")
addActionBtn(pFarm, "🚶 Jalan ke Spot Air Terdekat", Color3.fromRGB(30, 64, 175), function()
  task.spawn(function()
    needsRelocate = true
    ensureFishingSpot()
  end)
end)

-- ===== Rods page =====
addSection(pRods, "PILIH TARGET ROD AUTO-BUY")
local rodInfoLbl = newLabel(pRods, "Target: Auto (Best)", 11, C.muted, false)
rodInfoLbl.Size = UDim2.new(1, -4, 0, 18)

local rodButtons = {}
local function refreshRodButtons()
  local sel = CFG.targetRodId or 0
  for id, btn in pairs(rodButtons) do
    local active = (id == sel)
    btn.BackgroundColor3 = active and C.accent or C.row
    btn.TextColor3 = active and Color3.fromRGB(255, 255, 255) or C.text
  end
end

local function setTargetRod(id)
  CFG.targetRodId = id or 0
  saveConfig()
  local nm = "Auto (Best)"
  if CFG.targetRodId > 0 then
    for _, r in ipairs(ROD_PICKER) do
      if r.id == CFG.targetRodId then nm = r.name break end
    end
  end
  rodInfoLbl.Text = "Target: " .. nm
  if targetRodLbl then targetRodLbl.Text = "Target: " .. nm end
  refreshRodButtons()
  log("target rod -> " .. tostring(CFG.targetRodId) .. " (" .. tostring(nm) .. ")")
end

local autoRodBtn = addActionBtn(pRods, "⭐ Auto (Best) — upgrade termurah yang lebih bagus", C.accent, function() setTargetRod(0) end)
rodButtons[0] = autoRodBtn
for _, r in ipairs(ROD_PICKER) do
  local txt = string.format("%s   ·   %s   ·   luck %s  click %s",
    r.name,
    r.price > 0 and formatCoins(r.price) or "craft/event",
    tostring(r.luck), tostring(r.click))
  local b = addActionBtn(pRods, txt, C.row, function() setTargetRod(r.id) end)
  rodButtons[r.id] = b
end
refreshRodButtons()
setTargetRod(CFG.targetRodId or 0)

-- ===== Teleport page =====
addSection(pTele, "SLIDE TELEPORT")
local speedBtn
speedBtn = addActionBtn(pTele, "Slide Speed: ?", C.accent, function()
  local steps = { 50, 100, 150, 200, 250, 300, 350 }
  local idx = 1
  for i, v in ipairs(steps) do if v == CFG.teleportSpeed then idx = i end end
  CFG.teleportSpeed = steps[idx % #steps + 1]
  speedBtn.Text = "Slide Speed: " .. tostring(CFG.teleportSpeed) .. " stud/s"
  saveConfig()
end)
speedBtn.Text = "Slide Speed: " .. tostring(CFG.teleportSpeed) .. " stud/s"

addSection(pTele, "PULAU")
for _, isl in ipairs(ISLANDS) do
  addActionBtn(pTele, "🏝  " .. isl.name, Color3.fromRGB(30, 58, 138), function()
    log("teleport -> " .. isl.name)
    task.spawn(function() slideToIsland(isl) end)
  end)
end

-- ===== Misc page =====
addSection(pMisc, "TAMPILAN")
addToggle(pMisc, "Status Overlay (HUD)", CFG.hudVisible, function(v)
  CFG.hudVisible = v
  hudFrame.Visible = v
  saveConfig()
end)

addSection(pMisc, "AFK & PERFORMA")
addToggle(pMisc, "Anti-AFK (20m Idle)", CFG.antiAfk, function(v) CFG.antiAfk = v; log("antiAfk -> " .. tostring(v)); saveConfig() end)
addActionBtn(pMisc, "🌑 CPU Saver / Black Screen AFK", Color3.fromRGB(31, 41, 55), function()
  CFG.blackScreen = true
  blackFrame.Visible = true
  pcall(function() RunService:Set3dRenderingEnabled(false) end)
end)
addActionBtn(pMisc, "⚡ FPS Boost (Low Graphics)", Color3.fromRGB(30, 58, 138), function()
  pcall(function()
    Lighting.GlobalShadows = false
    Lighting.FogEnd = 9e9
    workspace.Terrain.WaterWaveSize = 0
    workspace.Terrain.WaterReflectance = 0
  end)
  log("FPS Boost aktif")
end)

addSection(pMisc, "DEBUG & CONFIG")
addToggle(pMisc, "Fallback klik manual (Auto)", CFG.manualClick, function(v) CFG.manualClick = v; saveConfig() end)
addToggle(pMisc, "Log ke File (FishItKaitun_Log.txt)", CFG.debugLog, function(v) CFG.debugLog = v; saveConfig() end)
addActionBtn(pMisc, "💾 Save Config Sekarang", Color3.fromRGB(16, 185, 129), function()
  local ok = saveConfig()
  log(ok and ("config tersimpan ke " .. CONFIG_FILE) or "saveConfig tidak didukung executor")
end)
addActionBtn(pMisc, "🛑 Stop & Destroy GUI", C.red, function()
  cleanupAll()
end)

-- HUD overlay
hudFrame = Instance.new("Frame")
hudFrame.Size = UDim2.new(0, 280, 0, 118)
hudFrame.Position = UDim2.new(0.5, -140, 0, 8)
hudFrame.BackgroundColor3 = C.bg
hudFrame.BackgroundTransparency = 0.1
hudFrame.Visible = CFG.hudVisible
hudFrame.Parent = gui
addCorner(hudFrame, 12)
addStroke(hudFrame, C.accent, 1)
makeDraggable(hudFrame, hudFrame)

hudText = Instance.new("TextLabel")
hudText.Size = UDim2.new(1, -16, 1, -12)
hudText.Position = UDim2.new(0, 8, 0, 6)
hudText.BackgroundTransparency = 1
hudText.TextColor3 = C.text
hudText.Font = Enum.Font.Gotham
hudText.TextSize = 11
hudText.TextWrapped = true
hudText.TextYAlignment = Enum.TextYAlignment.Top
hudText.TextXAlignment = Enum.TextXAlignment.Left
hudText.Text = "FishIt HUD"
hudText.Parent = hudFrame

-- Black Screen AFK
blackFrame = Instance.new("TextButton")
blackFrame.Size = UDim2.new(1, 0, 1, 0)
blackFrame.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
blackFrame.TextColor3 = Color3.fromRGB(160, 170, 185)
blackFrame.Font = Enum.Font.GothamBold
blackFrame.TextSize = 14
blackFrame.Text = "CPU Saver / Black Screen AFK\n(3D Rendering OFF — Tap untuk keluar)"
blackFrame.Visible = false
blackFrame.ZIndex = 50
blackFrame.Parent = gui
blackFrame.MouseButton1Click:Connect(function()
  CFG.blackScreen = false
  blackFrame.Visible = false
  pcall(function() RunService:Set3dRenderingEnabled(true) end)
end)

addConn(player.Idled:Connect(function()
  if CFG.antiAfk then
    pcall(function()
      VirtualUser:CaptureController()
      VirtualUser:ClickButton2(Vector2.new())
    end)
  end
end))

-- HUD Refresh Loop (dibungkus pcall: kalau error, dicatat ke log + tetap jalan)
task.spawn(function()
  while not getgenv().FISHAUTO_STOP and gui.Parent do
    local hudStep = "start"
    local okLoop, errLoop = pcall(function()
      hudStep = "inv"
      local inv = data:Get("Inventory")
      local fish = getFishPool(inv)
      local curFish = type(fish) == "table" and #fish or 0
      if curFish > lastFishCount then
        stats.fishCaught = stats.fishCaught + (curFish - lastFishCount)
      end
      lastFishCount = curFish
      refreshCaughtCounter()

      hudStep = "hb"
      local afNow = data:Get("AutoFishing") == true
      if afNow ~= lastAutoFishing then
        log("AutoFishing " .. tostring(lastAutoFishing) .. " -> " .. tostring(afNow))
        lastAutoFishing = afNow
      end
      local coinsNow = data:Get("Coins") or 0
      if os.clock() - lastHeartbeat >= 5 then
        lastHeartbeat = os.clock()
        local okS, snapNow = pcall(function() return FC:GetSnapshot() end)
        log(string.format("hb | state=%s phase=%s auto=%s coins=%s fish=%d",
          tostring(stateName), tostring(okS and snapNow and snapNow.Phase or "?"),
          tostring(CFG.autoFarm), formatCoins(coinsNow), curFish))
      end
      hudStep = "calc"
      local elapsedHr = math.max(1 / 3600, (os.clock() - sessionStartClock) / 3600)
      local coinsPerHr = math.max(0, (coinsNow - sessionStartCoins) / elapsedHr)
      local fishPerHr = stats.fishCaught / elapsedHr
      hudStep = "activeRod"
      local rodName = getActiveRodName()
      hudStep = "loc"
      local loc = tostring(player:GetAttribute("LocationName") or "?")
      hudStep = "quest"
      local qStr = getQuestProgressSummary()

      hudStep = "statusLabel"
      pcall(function() statusLabel.Text = string.format("[%s] %s", stateName, statusText) end)
      hudStep = "raritySync"
      if rarityBtn then
        local thrNow = tonumber(data:Get("AutoSellThreshold"))
        if thrNow then
          pcall(function() rarityBtn.Text = "Sell Max Rarity: " .. (TIER_NAMES[thrNow] or tostring(thrNow)) end)
        end
      end
      hudStep = "hudText"
      if CFG.hudVisible then
        pcall(function()
          hudText.Text = string.format(
            "[%s] %s\nCoins: %s (%s/hr) | Fish: %d (%.0f/hr)\nRod: %s | Pulau: %s\nQuest: %s\nSell: %d/%d max %s",
            stateName, statusText,
            formatCoins(coinsNow), formatCoins(coinsPerHr),
            stats.fishCaught, fishPerHr,
            rodName, loc, qStr,
            caughtSinceSell, CFG.autoSellEvery or 0,
            TIER_NAMES[CFG.sellMaxRarity] or tostring(CFG.sellMaxRarity)
          )
        end)
      end
      -- v5.10: halaman Status
      pcall(function()
        if statusRows.state then
          statusRows.state.Text = stateName
          statusRows.coins.Text = formatCoins(coinsNow) .. " (" .. formatCoins(coinsPerHr) .. "/hr)"
          statusRows.fish.Text = string.format("%d | jual %d/%d",
            stats.fishCaught, caughtSinceSell, CFG.autoSellEvery or 0)
          statusRows.rod.Text = rodName
          statusRows.bait.Text = getBestBaitName()
          statusRows.island.Text = loc
          statusRows.sell.Text = "max " .. (TIER_NAMES[CFG.sellMaxRarity] or tostring(CFG.sellMaxRarity))
        end
      end)
      hudStep = "flush"
      if #LOG_BUF > 0 then flushLog() end
    end)
    if not okLoop then
      pcall(function()
        local msg = "[HUD-ERR@" .. tostring(hudStep) .. "] " .. tostring(errLoop)
        print(msg)
        local prev = ""
        if type(isfile) == "function" and isfile(LOG_FILE) then prev = readfile(LOG_FILE) or "" end
        if type(writefile) == "function" then
          writefile(LOG_FILE, prev .. os.date("%H:%M:%S ") .. msg .. "\n")
        end
      end)
    end
    task.wait(1.0)
  end
end)

-- ============================================================
-- 4. Main Auto-Farm Loop (Kaitun + Native Auto Fishing)
-- ============================================================
local lastEnableAt = 0
local function enableNativeAuto()
  if os.clock() - lastEnableAt < 8 then
    log("native AutoFishing skip (cooldown)")
    return false
  end
  local re = rem("RE", "SetAutoFishingEnabled")
  if not re then
    log("gagal resolve RE SetAutoFishingEnabled")
    return false
  end
  lastEnableAt = os.clock()
  local ok, err = pcall(function() re:FireServer(true) end)
  if ok then
    stats.nativeEnables = (stats.nativeEnables or 0) + 1
    log("native AutoFishing -> FireServer(true)")
  else
    log("native AutoFishing fire gagal: " .. tostring(err))
  end
  return ok
end

local function disableNativeAuto()
  local re = rem("RE", "SetAutoFishingEnabled")
  if not re then return false end
  local ok = pcall(function() re:FireServer(false) end)
  log("native AutoFishing -> FireServer(false) ok=" .. tostring(ok))
  return ok
end

-- ============================================================
-- 4b. v5.8 — Humanized manual cast (TANPA SetAutoFishingEnabled)
-- ============================================================
-- Alasan: Core line 189 -> power = InputSource=="Auto" and 0.5 or
-- GetPower(ChargeStartedAt). Native Auto mengirim power 0.5 konstan
-- + status "Auto" di trafik = signature paling gampang dideteksi
-- (lihat OUT spy BAC-82210). Jalur Manual meniru pemain asli:
-- power turunan durasi charge, timing acak sesuai baseline manusia.
local HUM = {
  preCast = { 0.20, 0.90 }, -- jeda sebelum mulai charge
  charge = { 0.15, 1.20 }, -- lama charge -> menentukan power (variasi!)
  postCatch = { 1.0, 5.4 }, -- gap complete -> cast berikut (baseline manusia)
  click = { 0.10, 0.22 }, -- jarak antar klik reel
  idleEvery = { 15, 40 }, -- tiap N cast ...
  idleFor = { 8, 25 }, -- ... nganggur selama ini
}
local function rng(t)
  return t[1] + math.random() * (t[2] - t[1])
end

local castCount = 0
local nextIdleAt = math.random(HUM.idleEvery[1], HUM.idleEvery[2])

local function guard()
  if getgenv().FISHAUTO_STOP or not CFG.autoFarm then return false end
  if isBusyBlocked() then return false end
  if data:Get("EquippedType") ~= "Fishing Rods" then return false end
  return FC.Core:HasLivingCharacter()
end

local function humanCast()
  if not FC:PrepareAuto(guard) then return false end
  task.wait(rng(HUM.preCast))
  local cam = workspace.CurrentCamera
  if not cam then return false end
  if not FC:RequestChargeFishingRod(cam.ViewportSize / 2, false) then
    return false -- BeginCharge Manual ditolak (availability/cooldown)
  end
  castCount = castCount + 1
  local chargeDur = rng(HUM.charge)
  task.wait(chargeDur) -- fase Charging: tahan -> menentukan power
  local snap = FC:GetSnapshot()
  if snap.Phase == "Charging" then
    local release = FC:GetFishingInput()
    if release then
      release(nil, false) -- jalur input resmi: Core:ReleaseCharge(Token)
    end
  end
  if getgenv().BAC and getgenv().BAC.log then
    getgenv().BAC.log(string.format("farm cast #%d charge=%.2fs", castCount, chargeDur))
  end
  return true
end

local rejectCount = 0
local lastRejectAt = 0
if FC.Core and FC.Core.RequestRejected then
  addConn(FC.Core.RequestRejected:Connect(function(reason)
    needsRelocate = true
    rejectCount = rejectCount + 1
    lastRejectAt = os.clock()
    log("cast ditolak #" .. rejectCount .. " (" .. tostring(reason) .. "), cari spot baru")
    if rejectCount >= 2 and data:Get("AutoFishing") == true then
      disableNativeAuto()
    end
  end))
end

task.spawn(function()
  log("FishIt v5.10 (GUI Status page + fish pool fix + equip-best) siap")
  local lastPhaseLogged = nil
  while not getgenv().FISHAUTO_STOP do
    if not CFG.autoFarm then
      task.wait(0.3)
    else
      local ok, err = pcall(function()
        local snap = FC:GetSnapshot()
        if snap.Phase ~= lastPhaseLogged then
          local prev = lastPhaseLogged
          log("phase " .. tostring(prev) .. " -> " .. tostring(snap.Phase))
          lastPhaseLogged = snap.Phase
          if snap.Phase == "AwaitingCast" then rejectCount = 0 end
          if snap.Phase == "Idle"
            and (prev == "Reeling" or prev == "AwaitingCatch" or prev == "Recovering") then
            local gap = rng(HUM.postCatch)
            setState("HUMAN_GAP", string.format("jeda pasca-tangkapan %.1fs", gap))
            task.wait(gap)
          end
        end

        if snap.Phase == "Reeling" then
          setState("FISH_LOOP", "Reeling (manual terhumanisasi)")
          -- InputSource "Auto" milik native auto — di jalur manual klik
          -- langsung dengan jeda acak ala manusia.
          FC:RequestFishingMinigameClick("Manual")
          stats.clicks = stats.clicks + 1
          task.wait(rng(HUM.click))
          return
        end

        if snap.Phase ~= "Idle" then
          task.wait(0.1)
          return
        end

        if isBusyBlocked() then
          setState("IDLE", "Menunggu cutscene/trade...")
          task.wait(0.5)
          return
        end

        -- ===== Kaitun passes =====
        claimDailyPass()
        ensureBestBait()
        keeperLockPass()
        if (CFG.autoSellEvery or 0) > 0 and caughtSinceSell >= CFG.autoSellEvery then
          setState("SELL_CHECK", "Auto-Sell " .. caughtSinceSell .. " ikan")
          doSellAll("every " .. CFG.autoSellEvery)
          task.wait(0.3)
        end
        buyRodPass()
        buyBaitPass()
        -- =========================

        -- ======================================================
        -- v5.8: JANGAN pakai native Auto (SetAutoFishingEnabled).
        -- Kalau masih nyala (sisa sesi lama), matikan sekali.
        -- ======================================================
        if data:Get("AutoFishing") == true then
          log("native Auto masih on -> dimatikan (v5.8 jalur manual)")
          disableNativeAuto()
          task.wait(0.3)
        end

        if not ensureRodEquipped() then
          setState("EQUIP_BEST", "Menunggu rod...")
          task.wait(0.5)
          return
        end

        if not ensureFishingSpot() then
          setState("WALK_SPOT", "Mencari spot air...")
          task.wait(1.0)
          return
        end

        -- anti-pola: nganggur berkala
        if castCount >= nextIdleAt then
          local pause = rng(HUM.idleFor)
          setState("HUMAN_IDLE", string.format("nganggur %.0fs", pause))
          task.wait(pause)
          nextIdleAt = castCount + math.random(HUM.idleEvery[1], HUM.idleEvery[2])
          return
        end

        humanCast()
        task.wait(0.6)
      end)
      if not ok then
        stats.errors = stats.errors + 1
        log("err " .. tostring(err))
        task.wait(1)
      end
    end
  end

  cleanupAll()
  log("Auto-Farm stopped")
end)

return {
  started = true,
  version = "5.10-kaitun-manual",
  gui = "FishItKaitunUI",
  stop = "set getgenv().FISHAUTO_STOP = true",
}
