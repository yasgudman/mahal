-- ============================================================
-- Fish It! Kaitun Full Progression v4 + Mobile-Friendly GUI
-- Blueprint: RESEARCH-Fish-It.md + fishit-survey.md + fishit-changelog.md
--
-- Loader:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()
--
-- Stop: getgenv().FISHAUTO_STOP = true
-- ============================================================
--
-- State Machine:
--   BOOT -> EQUIP_BEST -> CHECK_UPGRADE -> TELEPORT_SPOT
--        -> FISH_LOOP -> FAVORITE_AND_SELL -> QUEST_CHECK
--
-- Aturan BAC:
--   - TANPA Workspace:GetDescendants() / ReplicatedStorage:GetDescendants()
--   - TANPA panggilan factory Net:RemoteFunction / Net:RemoteEvent (murni FindFirstChild)
--   - Auto-Fish via FishingController (Coordinator), Auto-Equip via BackpackController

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

-- Singleton cleanup jika di-re-execute
if getgenv().FISHAUTO_RUNNING then
  getgenv().FISHAUTO_STOP = true
  task.wait(0.3)
end

local uiRoot = (type(gethui) == "function" and gethui()) or CoreGui
local oldGui = uiRoot:FindFirstChild("FishItKaitunUI")
if oldGui then oldGui:Destroy() end

-- Modules
local FC = require(ReplicatedStorage.Controllers.FishingController)
local BC = require(ReplicatedStorage.Controllers.BackpackController)
local Replion = require(ReplicatedStorage.Packages.Replion)
local AreaUtility = require(ReplicatedStorage.Shared.AreaUtility)
local RaycastUtility = require(ReplicatedStorage.Shared.RaycastUtility)
local Constants = require(ReplicatedStorage.Shared.Constants)
local ItemUtility = require(ReplicatedStorage.Shared.ItemUtility)
local TierUtility = require(ReplicatedStorage.Shared.TierUtility)
local QuestsMod = require(ReplicatedStorage.Modules.Quests)
local data = Replion.Client:GetReplion("Data") or Replion.Client:WaitReplion("Data")

-- Remote lookup aman via FindFirstChild (TANPA factory sleitnick_net)
local netMod = ReplicatedStorage:FindFirstChild("Packages")
  and ReplicatedStorage.Packages:FindFirstChild("_Index")
  and ReplicatedStorage.Packages._Index:FindFirstChild("sleitnick_net@0.2.0")
  and ReplicatedStorage.Packages._Index["sleitnick_net@0.2.0"]:FindFirstChild("net")

local function findRemote(fullChildName)
  if not netMod then return nil end
  return netMod:FindFirstChild(fullChildName)
end

local RF_PurchaseRod = findRemote("RF/PurchaseFishingRod")
local RF_PurchaseBait = findRemote("RF/PurchaseBait")
local RF_SellAll = findRemote("RF/SellAllItems")
local RF_UpdateSellTier = findRemote("RF/UpdateAutoSellThreshold")
local RF_ClaimDaily = findRemote("RF/ClaimDailyLogin")
local RE_EquipItem = findRemote("RE/EquipItem")
local RE_EquipBait = findRemote("RE/EquipBait")
local RE_FavoriteItem = findRemote("RE/FavoriteItem")

local CONNS = {}
local gui = nil
local isSliding = false

local function addConn(conn)
  if conn then CONNS[#CONNS + 1] = conn end
  return conn
end

local function cleanupAll()
  isSliding = false
  getgenv().FISHAUTO_STOP = true
  getgenv().FISHAUTO_RUNNING = false
  pcall(function() RunService:Set3dRenderingEnabled(true) end)
  for i = #CONNS, 1, -1 do
    pcall(function() CONNS[i]:Disconnect() end)
    CONNS[i] = nil
  end
  if gui and gui.Parent then
    gui:Destroy()
  end
end

local RARITY_TIERS = {
  { tier = 1, name = "Common" },
  { tier = 2, name = "Uncommon" },
  { tier = 3, name = "Rare" },
  { tier = 4, name = "Epic" },
  { tier = 5, name = "Legendary" },
  { tier = 6, name = "Mythic" },
}

-- Blacklist rod jebakan (sesuai RESEARCH-Fish-It.md & data live ItemUtility)
local TRAP_RODS = {
  ["Carbon Rod"] = true,
  ["Ice Rod"] = true,
  ["Midnight Rod"] = true,
}

-- Katalog Rod & Bait dari ItemUtility (diurutkan berdasarkan stat score)
local ROD_CATALOG = {}
local ROD_NAMES = {}
for _, r in ipairs(ItemUtility:GetFishingRods()) do
  if type(r) == "table" and r.Data and r.Data.Id then
    local luck = r.Luck or (r.RollData and r.RollData.BaseLuck) or r.Data.Luck or 0
    local click = r.ClickPower or r.Data.ClickPower or 0
    local res = r.Resilience or r.Data.Resilience or 0
    local score = (luck * 100) + (click * 500) + (res * 2)
    ROD_NAMES[r.Data.Id] = { name = r.Data.Name, price = r.Price or 0, score = score }
    if type(r.Price) == "number" and not r.Unpurchasable and not r.HiddenInShop and not TRAP_RODS[r.Data.Name] then
      ROD_CATALOG[#ROD_CATALOG + 1] = {
        id = r.Data.Id,
        name = r.Data.Name,
        price = r.Price,
        luck = luck,
        click = click,
        score = score,
      }
    end
  end
end
table.sort(ROD_CATALOG, function(a, b) return a.score < b.score end)

local BAIT_CATALOG = {}
for _, b in ipairs(ItemUtility:GetBaits()) do
  if type(b) == "table" and b.Data and type(b.Price) == "number" and not b.HiddenInShop and not b.Data.Hidden then
    BAIT_CATALOG[#BAIT_CATALOG + 1] = {
      id = b.Data.Id,
      name = b.Data.Name,
      price = b.Price,
      luck = (b.Modifiers and b.Modifiers.BaseLuck) or b.BaseLuck or 0,
    }
  end
end
table.sort(BAIT_CATALOG, function(a, b) return a.price < b.price end)

-- Daftar pulau dari Workspace["!!!! ISLAND LOCATIONS !!!!"] + Ocean dari Zones
local ISLANDS = {}
local islandSeen = {}
local islandFolder = workspace:FindFirstChild("!!!! ISLAND LOCATIONS !!!!")
if islandFolder then
  for _, c in ipairs(islandFolder:GetChildren()) do
    local p = c:IsA("BasePart") and c or c:FindFirstChildWhichIsA("BasePart", true)
    if p and not islandSeen[c.Name] then
      islandSeen[c.Name] = true
      ISLANDS[#ISLANDS + 1] = { name = c.Name, pos = p.Position }
    end
  end
end
local zonesFolder = workspace:FindFirstChild("Zones")
if zonesFolder then
  for _, z in ipairs(zonesFolder:GetChildren()) do
    if not islandSeen[z.Name] then
      local p = z:IsA("BasePart") and z or z:FindFirstChildWhichIsA("BasePart")
      if p then
        islandSeen[z.Name] = true
        ISLANDS[#ISLANDS + 1] = { name = z.Name, pos = Vector3.new(p.Position.X, p.Position.Y + p.Size.Y / 2 + 20, p.Position.Z) }
      end
    end
  end
end
table.sort(ISLANDS, function(a, b) return a.name < b.name end)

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
  buys = 0,
  favorites = 0,
  teleports = 0,
  fishCaught = 0,
  errors = 0,
}
local stats = getgenv().FISHAUTO_STATS

local CFG = {
  kaitunEnabled = false,
  autoEquip = true,
  autoWalk = true,
  autoBuyRod = true,
  autoBuyBait = true,
  keeperLock = true, -- Auto-Favorite Mythic/SECRET/Shiny/Mutated sebelum sell
  autoSell = true,
  antiAfk = true,
  hudVisible = true,
  blackScreen = false,
  autoSellThreshold = 20,
  sellRarityIdx = 3, -- 1=Common .. 6=Mythic
  targetRodId = 0, -- 0 = Auto (Best Affordable)
  reserveCoins = 0, -- Sisakan koin cadangan saat upgrade
  slideSpeed = 150, -- stud/s untuk smooth slide teleport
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

local stateName = "BOOT"
local statusText = "Booting..."
local needsRelocate = false
local caughtSinceSell = 0
local lastFishCount = 0
local lastAppliedSellTier = nil
local lastNoRodLog = 0
local lastNoSpotLog = 0
local lastBuyFailLog = 0
local lastDailyCheck = 0
local sessionStartClock = os.clock()
local sessionStartCoins = data:Get("Coins") or 0
local CAST_DIST_AUTO = 17.5
local CLICK_DELAY = 0.19

local function log(msg)
  LOG[#LOG + 1] = string.format("%.2f %s", os.clock(), msg)
  if #LOG > 300 then table.remove(LOG, 1) end
  print("[Kaitun] " .. tostring(msg))
end

local function setState(st, txt)
  stateName = st
  statusText = txt or st
end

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
-- 1. Rod, Bait & Keeper Lock (Favorite Item) Helpers
-- ============================================================
local function getOwnedRodMap()
  local inv = data:Get("Inventory")
  local rods = inv and inv["Fishing Rods"]
  local byId, byUuid = {}, {}
  if type(rods) == "table" then
    for _, item in ipairs(rods) do
      if type(item) == "table" and item.Id and item.UUID then
        byId[item.Id] = item.UUID
        byUuid[item.UUID] = item.Id
      end
    end
  end
  return byId, byUuid
end

local function getOwnedBaitSet()
  local inv = data:Get("Inventory")
  local baits = inv and inv["Baits"]
  local owned = {}
  if type(baits) == "table" then
    for _, item in ipairs(baits) do
      if type(item) == "table" and item.Id then
        owned[item.Id] = true
      end
    end
  end
  return owned
end

local function getActiveRodName()
  local eqId = data:Get("EquippedId")
  if not eqId or eqId == "" then return "Unarmed" end
  local _, byUuid = getOwnedRodMap()
  local id = byUuid[eqId]
  local info = id and ROD_NAMES[id]
  return (info and info.name) or (id and ("Rod #" .. tostring(id))) or "Unknown"
end

local function getNextTargetRod()
  local byId = getOwnedRodMap()
  if CFG.targetRodId and CFG.targetRodId > 0 then
    for _, r in ipairs(ROD_CATALOG) do
      if r.id == CFG.targetRodId then
        return (not byId[r.id]) and r or nil
      end
    end
    return nil
  end
  local bestOwnedIdx = 1
  for i, r in ipairs(ROD_CATALOG) do
    if byId[r.id] then bestOwnedIdx = i end
  end
  return ROD_CATALOG[bestOwnedIdx + 1]
end

local function findRodSlotInHotbar()
  local eqItems = data:Get("EquippedItems")
  local _, byUuid = getOwnedRodMap()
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

local function stateEquipBest()
  if not CFG.autoEquip then
    return data:Get("EquippedType") == "Fishing Rods"
  end

  local slot, rodUuid = findRodSlotInHotbar()
  local byId = getOwnedRodMap()
  local bestOwnedUuid = nil
  for i = #ROD_CATALOG, 1, -1 do
    local uuid = byId[ROD_CATALOG[i].id]
    if uuid then bestOwnedUuid = uuid break end
  end
  if bestOwnedUuid and bestOwnedUuid ~= rodUuid and RE_EquipItem then
    RE_EquipItem:FireServer(bestOwnedUuid, "Fishing Rods")
    task.wait(0.4)
    slot, rodUuid = findRodSlotInHotbar()
  end

  if data:Get("EquippedType") == "Fishing Rods" and (not rodUuid or data:Get("EquippedId") == rodUuid) then
    return true
  end

  if not slot then
    if os.clock() - lastNoRodLog > 5 then
      lastNoRodLog = os.clock()
      log("tidak ada rod di hotbar")
    end
    return false
  end

  setState("EQUIP_BEST", "Equip rod slot " .. tostring(slot))
  BC:ToolbarInput(slot, rodUuid, "")
  stats.equips = stats.equips + 1

  local deadline = os.clock() + 2.0
  while os.clock() < deadline and not getgenv().FISHAUTO_STOP do
    if data:Get("EquippedType") == "Fishing Rods" and data:Get("EquippedId") == rodUuid then
      return true
    end
    task.wait(0.1)
  end
  return data:Get("EquippedType") == "Fishing Rods"
end

-- Keeper Lock: auto-favorite Mythic (>=6), SECRET (>=7), Shiny, atau Mutated sebelum SellAll
local function runKeeperLock()
  if not CFG.keeperLock or not RE_FavoriteItem then return end
  local inv = data:Get("Inventory")
  local fish = inv and inv["Fish"]
  if type(fish) ~= "table" then return end

  for _, item in ipairs(fish) do
    if type(item) == "table" and item.UUID and not item.Favorited then
      local keep = false
      local meta = item.Metadata
      if type(meta) == "table" and (meta.Shiny == true or meta.VariantId ~= nil) then
        keep = true
      end
      if not keep and item.Id then
        local okD, itemData = pcall(function() return ItemUtility:GetItemData("Fish", item.Id) end)
        if okD and type(itemData) == "table" then
          local prob = itemData.Probability and itemData.Probability.Chance
          local tier = TierUtility:GetItemTier(prob, itemData.Tier)
          if type(tier) == "number" and tier >= 6 then
            keep = true
          end
        end
      end
      if keep then
        pcall(function() RE_FavoriteItem:FireServer(item.UUID) end)
        stats.favorites = stats.favorites + 1
        task.wait(0.05)
      end
    end
  end
end

-- ============================================================
-- 2. Fishing Spot & Pathfinding + Smooth Slide Travel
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
      if getgenv().FISHAUTO_STOP or isBusyBlocked() or isSliding then return false end
      if not (i == 1 and (wp.Position - hrp.Position).Magnitude < 2.5) then
        if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
        moveToPoint(hum, hrp, wp.Position, 3.0)
      end
    end
    return true
  end
  return moveToPoint(hum, hrp, targetPos, 5.0)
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

  local bestStand, bestDir = nil, nil
  local radii = { 12, 24, 36, 48, 64, 80, 100, 125, 150, 180 }
  for _, r in ipairs(radii) do
    for i = 0, 15 do
      local rad = math.rad(i * 22.5)
      local cx = hrp.Position.X + math.sin(rad) * r
      local cz = hrp.Position.Z + math.cos(rad) * r
      local gHit = getGroundAt(Vector3.new(cx, 0, cz), hrp.Position.Y + 16, char, 40)
      if gHit and math.abs(gHit.Position.Y - hrp.Position.Y) <= 25 then
        local standPos = gHit.Position + Vector3.new(0, 3, 0)
        for j = 0, 7 do
          local drad = math.rad(j * 45)
          local dir = Vector3.new(math.sin(drad), 0, math.cos(drad))
          if canFishFrom(standPos, dir, fishParams) then
            bestStand = standPos
            bestDir = dir
            break
          end
        end
      end
      if bestStand then break end
    end
    if bestStand then break end
  end

  if not bestStand then
    if os.clock() - lastNoSpotLog > 5 then
      lastNoSpotLog = os.clock()
      log("spot mancing tidak ditemukan dalam 180 stud")
    end
    return false
  end

  needsRelocate = false
  stats.walks = stats.walks + 1
  setState("TELEPORT_SPOT", "Jalan ke spot air...")
  walkPath(hum, hrp, bestStand)
  if getgenv().FISHAUTO_STOP then return false end

  turnTowardByWalk(hum, hrp, bestDir, char)
  task.wait(0.2)
  return canFishFrom(hrp.Position, hrp.CFrame.LookVector, fishParams)
end

local function slideToPosition(hum, hrp, goalPos)
  local startPos = hrp.Position
  local dist = (goalPos - startPos).Magnitude
  if dist < 2 then return true end

  local duration = math.max(0.15, dist / math.max(30, CFG.slideSpeed))
  local elapsed = 0
  local done = false
  hum.PlatformStand = true

  local conn
  conn = RunService.Heartbeat:Connect(function(dt)
    if getgenv().FISHAUTO_STOP or not isSliding or not hrp.Parent then
      done = true
      if conn then conn:Disconnect() end
      return
    end
    elapsed = elapsed + dt
    local alpha = math.clamp(elapsed / duration, 0, 1)
    local cur = startPos:Lerp(goalPos, alpha)
    hrp.AssemblyLinearVelocity = Vector3.zero
    hrp.AssemblyAngularVelocity = Vector3.zero
    hrp.CFrame = CFrame.new(cur)
    if alpha >= 1 then
      done = true
      if conn then conn:Disconnect() end
    end
  end)

  while not done and not getgenv().FISHAUTO_STOP do
    task.wait(0.05)
  end
  if conn then conn:Disconnect() end
  hum.PlatformStand = false
  hrp.AssemblyLinearVelocity = Vector3.zero
  return not getgenv().FISHAUTO_STOP
end

local function slideToIsland(islandName)
  if isSliding then
    isSliding = false
    task.wait(0.15)
  end

  local targetPos = nil
  for _, isl in ipairs(ISLANDS) do
    if isl.name == islandName then
      targetPos = isl.pos
      break
    end
  end
  if not targetPos then
    log("pulau tidak ditemukan: " .. tostring(islandName))
    return false
  end

  local char = player.Character
  local hrp = char and char:FindFirstChild("HumanoidRootPart")
  local hum = char and char:FindFirstChildOfClass("Humanoid")
  if not hrp or not hum or hum.Health <= 0 then return false end

  isSliding = true
  stats.teleports = stats.teleports + 1
  setState("TELEPORT_SPOT", string.format("Slide (%d st/s) -> %s", CFG.slideSpeed, islandName))

  local cruiseY = math.max(hrp.Position.Y + 40, targetPos.Y + 20, 180)
  slideToPosition(hum, hrp, Vector3.new(hrp.Position.X, cruiseY, hrp.Position.Z))
  if isSliding and not getgenv().FISHAUTO_STOP then
    slideToPosition(hum, hrp, Vector3.new(targetPos.X, cruiseY, targetPos.Z))
  end

  if isSliding and not getgenv().FISHAUTO_STOP then
    task.wait(0.25)
    local groundHit = getGroundAt(targetPos, cruiseY + 20, char, 500)
    if not groundHit then
      for _, r in ipairs({ 15, 30, 50, 75, 100 }) do
        for i = 0, 7 do
          local rad = math.rad(i * 45)
          local p = Vector3.new(targetPos.X + math.sin(rad) * r, 0, targetPos.Z + math.cos(rad) * r)
          groundHit = getGroundAt(p, cruiseY + 20, char, 500)
          if groundHit then break end
        end
        if groundHit then break end
      end
    end
    if groundHit then
      slideToPosition(hum, hrp, groundHit.Position + Vector3.new(0, 4, 0))
    end
  end

  isSliding = false
  needsRelocate = true
  ensureFishingSpot()
  log("slide selesai: " .. islandName)
  return true
end

-- ============================================================
-- 3. State Machine Steps: CHECK_UPGRADE, FAVORITE & SELL, QUEST_CHECK
-- ============================================================
local function checkDailyLogin()
  if os.clock() - lastDailyCheck < 60 then return end
  lastDailyCheck = os.clock()
  if not RF_ClaimDaily then return end
  local lastLogin = data:Get("LastLogin") or 0
  if workspace:GetServerTimeNow() >= lastLogin + 86400 then
    pcall(function()
      RF_ClaimDaily:InvokeServer()
      log("claim daily login")
    end)
  end
end

local function stateFavoriteAndSell()
  local inv = data:Get("Inventory")
  local fish = inv and inv["Fish"]
  local curFishCount = type(fish) == "table" and #fish or 0
  if curFishCount > lastFishCount then
    local diff = curFishCount - lastFishCount
    caughtSinceSell = caughtSinceSell + diff
    stats.fishCaught = stats.fishCaught + diff
  end
  lastFishCount = curFishCount

  if CFG.autoSell and RF_SellAll and caughtSinceSell >= CFG.autoSellThreshold then
    setState("FAVORITE_SELL", "Keeper Lock + Auto-Sell...")
    runKeeperLock()

    local tierInfo = RARITY_TIERS[CFG.sellRarityIdx] or RARITY_TIERS[1]
    if RF_UpdateSellTier and lastAppliedSellTier ~= tierInfo.tier then
      pcall(function() RF_UpdateSellTier:InvokeServer(tierInfo.tier) end)
      lastAppliedSellTier = tierInfo.tier
    end

    local ok = pcall(function() RF_SellAll:InvokeServer() end)
    if ok then
      stats.sells = stats.sells + 1
      caughtSinceSell = 0
      local afterInv = data:Get("Inventory")
      lastFishCount = (afterInv and afterInv["Fish"] and #afterInv["Fish"]) or 0
      log("auto-sell fish (<= " .. tierInfo.name .. ")")
      task.wait(0.3)
    end
  end
end

local function stateCheckUpgrade()
  checkDailyLogin()
  local coins = data:Get("Coins") or 0
  local spendable = math.max(0, coins - (CFG.reserveCoins or 0))

  -- Auto-Buy Rod (curated ladder atau Target Rod pilihan user)
  if CFG.autoBuyRod and RF_PurchaseRod then
    local byId = getOwnedRodMap()
    local target = nil

    if CFG.targetRodId and CFG.targetRodId > 0 then
      for _, r in ipairs(ROD_CATALOG) do
        if r.id == CFG.targetRodId then
          if not byId[r.id] and spendable >= r.price then
            target = r
          end
          break
        end
      end
    else
      local bestOwnedIdx = 1
      for i, r in ipairs(ROD_CATALOG) do
        if byId[r.id] then bestOwnedIdx = i end
      end
      for i = #ROD_CATALOG, bestOwnedIdx + 1, -1 do
        if spendable >= ROD_CATALOG[i].price then
          target = ROD_CATALOG[i]
          break
        end
      end
    end

    if target then
      setState("CHECK_UPGRADE", "Beli Rod: " .. target.name)
      local ok, res, uuid = pcall(function() return RF_PurchaseRod:InvokeServer(target.id) end)
      if ok and res then
        stats.buys = stats.buys + 1
        log("beli rod: " .. target.name)
        if uuid and RE_EquipItem then
          RE_EquipItem:FireServer(uuid, "Fishing Rods")
        end
        task.wait(0.3)
        coins = data:Get("Coins") or 0
        spendable = math.max(0, coins - (CFG.reserveCoins or 0))
      elseif os.clock() - lastBuyFailLog > 5 then
        lastBuyFailLog = os.clock()
        log(string.format("gagal beli rod %s: ok=%s res=%s err=%s", target.name, tostring(ok), tostring(res), tostring(uuid)))
      end
    end
  end

  -- Auto-Buy Bait
  if CFG.autoBuyBait and RF_PurchaseBait then
    local ownedBaits = getOwnedBaitSet()
    local eqBaitId = data:Get("EquippedBaitId") or 1
    local bestOwnedIdx = 0
    for i, b in ipairs(BAIT_CATALOG) do
      if ownedBaits[b.id] or eqBaitId == b.id then bestOwnedIdx = i end
    end
    for i = #BAIT_CATALOG, bestOwnedIdx + 1, -1 do
      local target = BAIT_CATALOG[i]
      if spendable >= target.price then
        setState("CHECK_UPGRADE", "Beli Bait: " .. target.name)
        local ok, res = pcall(function() return RF_PurchaseBait:InvokeServer(target.id) end)
        if ok and res then
          stats.buys = stats.buys + 1
          log("beli bait: " .. target.name)
          if RE_EquipBait then
            RE_EquipBait:FireServer(target.id)
          end
          task.wait(0.3)
        end
        break
      end
    end
  end
end

local function getQuestProgressSummary()
  local qData = data:Get("Quests")
  if type(qData) ~= "table" or type(qData.Mainline) ~= "table" then
    return "None"
  end
  -- Prioritaskan tampilan Deep Sea / Element / Diamond Quest jika aktif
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
-- 4. Mobile-Friendly Dark GUI + Kaitun Status Overlay
-- ============================================================
gui = Instance.new("ScreenGui")
gui.Name = "FishItKaitunUI"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = uiRoot

local function addCorner(obj, r)
  local c = Instance.new("UICorner")
  c.CornerRadius = UDim.new(0, r or 8)
  c.Parent = obj
  return c
end

local function makeDraggable(handle, target)
  local dragging, dragStart, startPos
  addConn(handle.InputBegan:Connect(function(inp)
    if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
      dragging = true
      dragStart = inp.Position
      startPos = target.Position
    end
  end))
  addConn(UserInputService.InputChanged:Connect(function(inp)
    if dragging and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
      local delta = inp.Position - dragStart
      target.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
    end
  end))
  addConn(UserInputService.InputEnded:Connect(function(inp)
    if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
      dragging = false
    end
  end))
end

-- Floating Toggle Button
local floatBtn = Instance.new("TextButton")
floatBtn.Size = UDim2.new(0, 96, 0, 34)
floatBtn.Position = UDim2.new(0, 14, 0.5, -17)
floatBtn.BackgroundColor3 = Color3.fromRGB(22, 26, 35)
floatBtn.TextColor3 = Color3.fromRGB(240, 244, 255)
floatBtn.Font = Enum.Font.GothamBold
floatBtn.TextSize = 13
floatBtn.Text = "🐟 Kaitun"
floatBtn.Parent = gui
addCorner(floatBtn, 17)
local floatStroke = Instance.new("UIStroke")
floatStroke.Color = Color3.fromRGB(59, 130, 246)
floatStroke.Thickness = 1.5
floatStroke.Parent = floatBtn
makeDraggable(floatBtn, floatBtn)

-- Main Panel
local main = Instance.new("Frame")
main.Size = UDim2.new(0, 340, 0, 300)
main.Position = UDim2.new(0.5, -170, 0.5, -150)
main.BackgroundColor3 = Color3.fromRGB(17, 19, 24)
main.BorderSizePixel = 0
main.Parent = gui
addCorner(main, 12)
local mainStroke = Instance.new("UIStroke")
mainStroke.Color = Color3.fromRGB(45, 52, 68)
mainStroke.Thickness = 1
mainStroke.Parent = main

floatBtn.MouseButton1Click:Connect(function()
  main.Visible = not main.Visible
end)

-- Header
local header = Instance.new("Frame")
header.Size = UDim2.new(1, 0, 0, 36)
header.BackgroundColor3 = Color3.fromRGB(24, 28, 36)
header.BorderSizePixel = 0
header.Parent = main
addCorner(header, 12)
makeDraggable(header, main)

local titleLbl = Instance.new("TextLabel")
titleLbl.Size = UDim2.new(1, -70, 1, 0)
titleLbl.Position = UDim2.new(0, 12, 0, 0)
titleLbl.BackgroundTransparency = 1
titleLbl.Text = "Fish It! Kaitun v4"
titleLbl.TextColor3 = Color3.fromRGB(240, 244, 255)
titleLbl.Font = Enum.Font.GothamBold
titleLbl.TextSize = 14
titleLbl.TextXAlignment = Enum.TextXAlignment.Left
titleLbl.Parent = header

local minBtn = Instance.new("TextButton")
minBtn.Size = UDim2.new(0, 28, 0, 24)
minBtn.Position = UDim2.new(1, -34, 0, 6)
minBtn.BackgroundColor3 = Color3.fromRGB(38, 44, 58)
minBtn.Text = "—"
minBtn.TextColor3 = Color3.fromRGB(220, 225, 240)
minBtn.Font = Enum.Font.GothamBold
minBtn.TextSize = 13
minBtn.Parent = header
addCorner(minBtn, 6)
minBtn.MouseButton1Click:Connect(function() main.Visible = false end)

-- Tab Bar
local tabBar = Instance.new("Frame")
tabBar.Size = UDim2.new(1, -16, 0, 28)
tabBar.Position = UDim2.new(0, 8, 0, 42)
tabBar.BackgroundTransparency = 1
tabBar.Parent = main
local tabLayout = Instance.new("UIListLayout")
tabLayout.FillDirection = Enum.FillDirection.Horizontal
tabLayout.Padding = UDim.new(0, 6)
tabLayout.Parent = tabBar

local pages = {}
local tabButtons = {}

local function createPage(name)
  local p = Instance.new("ScrollingFrame")
  p.Size = UDim2.new(1, -16, 1, -84)
  p.Position = UDim2.new(0, 8, 0, 76)
  p.BackgroundTransparency = 1
  p.ScrollBarThickness = 3
  p.CanvasSize = UDim2.new(0, 0, 0, 0)
  p.AutomaticCanvasSize = Enum.AutomaticSize.Y
  p.Visible = false
  p.Parent = main
  local l = Instance.new("UIListLayout")
  l.Padding = UDim.new(0, 6)
  l.Parent = p
  pages[name] = p

  local b = Instance.new("TextButton")
  b.Size = UDim2.new(0.32, 0, 1, 0)
  b.BackgroundColor3 = Color3.fromRGB(28, 32, 42)
  b.TextColor3 = Color3.fromRGB(180, 190, 210)
  b.Font = Enum.Font.GothamSemibold
  b.TextSize = 12
  b.Text = name
  b.Parent = tabBar
  addCorner(b, 6)
  tabButtons[name] = b

  b.MouseButton1Click:Connect(function()
    for k, pg in pairs(pages) do
      pg.Visible = (k == name)
      tabButtons[k].BackgroundColor3 = (k == name) and Color3.fromRGB(59, 130, 246) or Color3.fromRGB(28, 32, 42)
      tabButtons[k].TextColor3 = (k == name) and Color3.fromRGB(255, 255, 255) or Color3.fromRGB(180, 190, 210)
    end
  end)
  return p
end

local function addToggle(parent, label, defaultVal, onChange)
  local row = Instance.new("TextButton")
  row.Size = UDim2.new(1, -4, 0, 32)
  row.BackgroundColor3 = Color3.fromRGB(25, 29, 38)
  row.Text = ""
  row.Parent = parent
  addCorner(row, 8)

  local lbl = Instance.new("TextLabel")
  lbl.Size = UDim2.new(1, -64, 1, 0)
  lbl.Position = UDim2.new(0, 10, 0, 0)
  lbl.BackgroundTransparency = 1
  lbl.Text = label
  lbl.TextColor3 = Color3.fromRGB(230, 235, 245)
  lbl.Font = Enum.Font.Gotham
  lbl.TextSize = 12
  lbl.TextXAlignment = Enum.TextXAlignment.Left
  lbl.Parent = row

  local pill = Instance.new("TextLabel")
  pill.Size = UDim2.new(0, 46, 0, 20)
  pill.Position = UDim2.new(1, -54, 0.5, -10)
  pill.Font = Enum.Font.GothamBold
  pill.TextSize = 11
  pill.TextColor3 = Color3.fromRGB(255, 255, 255)
  pill.Parent = row
  addCorner(pill, 10)

  local val = defaultVal
  local function refresh()
    pill.Text = val and "ON" or "OFF"
    pill.BackgroundColor3 = val and Color3.fromRGB(16, 185, 129) or Color3.fromRGB(75, 85, 99)
  end
  refresh()

  row.MouseButton1Click:Connect(function()
    val = not val
    refresh()
    onChange(val)
  end)
end

local function addActionBtn(parent, label, color, onClick)
  local b = Instance.new("TextButton")
  b.Size = UDim2.new(1, -4, 0, 32)
  b.BackgroundColor3 = color or Color3.fromRGB(37, 99, 235)
  b.TextColor3 = Color3.fromRGB(255, 255, 255)
  b.Font = Enum.Font.GothamSemibold
  b.TextSize = 12
  b.Text = label
  b.Parent = parent
  addCorner(b, 8)
  b.MouseButton1Click:Connect(onClick)
  return b
end

local function addSlider(parent, label, unit, minVal, maxVal, defaultVal, onChange)
  local box = Instance.new("Frame")
  box.Size = UDim2.new(1, -4, 0, 48)
  box.BackgroundColor3 = Color3.fromRGB(25, 29, 38)
  box.Parent = parent
  addCorner(box, 8)

  local lbl = Instance.new("TextLabel")
  lbl.Size = UDim2.new(1, -20, 0, 20)
  lbl.Position = UDim2.new(0, 10, 0, 4)
  lbl.BackgroundTransparency = 1
  lbl.Text = string.format("%s: %d %s", label, defaultVal, unit)
  lbl.TextColor3 = Color3.fromRGB(230, 235, 245)
  lbl.Font = Enum.Font.GothamSemibold
  lbl.TextSize = 11
  lbl.TextXAlignment = Enum.TextXAlignment.Left
  lbl.Parent = box

  local track = Instance.new("TextButton")
  track.Size = UDim2.new(1, -20, 0, 12)
  track.Position = UDim2.new(0, 10, 0, 28)
  track.BackgroundColor3 = Color3.fromRGB(45, 52, 68)
  track.Text = ""
  track.Parent = box
  addCorner(track, 6)

  local fill = Instance.new("Frame")
  local ratio0 = math.clamp((defaultVal - minVal) / math.max(1, maxVal - minVal), 0, 1)
  fill.Size = UDim2.new(ratio0, 0, 1, 0)
  fill.BackgroundColor3 = Color3.fromRGB(59, 130, 246)
  fill.BorderSizePixel = 0
  fill.Parent = track
  addCorner(fill, 6)

  local sliding = false
  local function updateFromInput(inp)
    local rel = math.clamp((inp.Position.X - track.AbsolutePosition.X) / math.max(1, track.AbsoluteSize.X), 0, 1)
    local val = math.floor(minVal + (maxVal - minVal) * rel + 0.5)
    fill.Size = UDim2.new(rel, 0, 1, 0)
    lbl.Text = string.format("%s: %d %s", label, val, unit)
    onChange(val)
  end

  addConn(track.InputBegan:Connect(function(inp)
    if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
      sliding = true
      updateFromInput(inp)
    end
  end))
  addConn(UserInputService.InputChanged:Connect(function(inp)
    if sliding and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
      updateFromInput(inp)
    end
  end))
  addConn(UserInputService.InputEnded:Connect(function(inp)
    if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
      sliding = false
    end
  end))
end

local pKaitun = createPage("Kaitun")
local pTeleport = createPage("Teleport")
local pMisc = createPage("Misc")
tabButtons["Kaitun"].BackgroundColor3 = Color3.fromRGB(59, 130, 246)
tabButtons["Kaitun"].TextColor3 = Color3.fromRGB(255, 255, 255)
pKaitun.Visible = true

-- Kaitun Tab Controls
local statusLabel = Instance.new("TextLabel")
statusLabel.Size = UDim2.new(1, -4, 0, 26)
statusLabel.BackgroundColor3 = Color3.fromRGB(21, 24, 32)
statusLabel.TextColor3 = Color3.fromRGB(147, 197, 253)
statusLabel.Font = Enum.Font.GothamSemibold
statusLabel.TextSize = 11
statusLabel.Text = "State: BOOT"
statusLabel.Parent = pKaitun
addCorner(statusLabel, 6)

addToggle(pKaitun, "Master Kaitun Auto-Farm", CFG.kaitunEnabled, function(v)
  CFG.kaitunEnabled = v
  setState(v and "EQUIP_BEST" or "IDLE", v and "Memulai Kaitun..." or "Pause (OFF)")
  saveConfig()
end)
addToggle(pKaitun, "Auto-Equip Best Rod", CFG.autoEquip, function(v) CFG.autoEquip = v; saveConfig() end)
addToggle(pKaitun, "Auto-Walk ke Spot Air", CFG.autoWalk, function(v) CFG.autoWalk = v; saveConfig() end)
addToggle(pKaitun, "Auto-Buy Rod (Curated)", CFG.autoBuyRod, function(v) CFG.autoBuyRod = v; saveConfig() end)

local function getTargetRodLabel()
  if not CFG.targetRodId or CFG.targetRodId == 0 then
    return "🎣 Target Rod: Auto (Best)"
  end
  for _, r in ipairs(ROD_CATALOG) do
    if r.id == CFG.targetRodId then
      return string.format("🎣 Target: %s (%s)", r.name, formatCoins(r.price))
    end
  end
  return "🎣 Target Rod: Auto (Best)"
end

local targetRodBtn
targetRodBtn = addActionBtn(pKaitun, getTargetRodLabel(), Color3.fromRGB(30, 64, 175), function()
  local curIdx = 0
  for i, r in ipairs(ROD_CATALOG) do
    if r.id == CFG.targetRodId then curIdx = i break end
  end
  local nextIdx = curIdx + 1
  if nextIdx > #ROD_CATALOG then
    CFG.targetRodId = 0
  else
    CFG.targetRodId = ROD_CATALOG[nextIdx].id
  end
  targetRodBtn.Text = getTargetRodLabel()
  saveConfig()
end)

addSlider(pKaitun, "Reserve Coins", "coins", 0, 50000, CFG.reserveCoins, function(val)
  CFG.reserveCoins = val
  saveConfig()
end)
addToggle(pKaitun, "Auto-Buy & Equip Bait", CFG.autoBuyBait, function(v) CFG.autoBuyBait = v; saveConfig() end)
addToggle(pKaitun, "Keeper Lock (Auto-Fav Mythic+)", CFG.keeperLock, function(v) CFG.keeperLock = v; saveConfig() end)
addToggle(pKaitun, "Auto-Sell Every N Caught", CFG.autoSell, function(v) CFG.autoSell = v; saveConfig() end)
addSlider(pKaitun, "Sell Every", "ikan", 5, 50, CFG.autoSellThreshold, function(val)
  CFG.autoSellThreshold = val
  saveConfig()
end)

local rarityBtn
rarityBtn = addActionBtn(pKaitun, "🐟 Sell Max Rarity: " .. RARITY_TIERS[CFG.sellRarityIdx].name, Color3.fromRGB(30, 64, 175), function()
  CFG.sellRarityIdx = (CFG.sellRarityIdx % #RARITY_TIERS) + 1
  local t = RARITY_TIERS[CFG.sellRarityIdx]
  rarityBtn.Text = "🐟 Sell Max Rarity: " .. t.name
  saveConfig()
  if RF_UpdateSellTier then
    task.spawn(function()
      pcall(function() RF_UpdateSellTier:InvokeServer(t.tier) end)
      lastAppliedSellTier = t.tier
    end)
  end
end)

-- Teleport Tab Controls
addSlider(pTeleport, "Slide Speed", "stud/s", 50, 350, CFG.slideSpeed, function(val)
  CFG.slideSpeed = val
  saveConfig()
end)
addActionBtn(pTeleport, "⛔ Cancel Slide", Color3.fromRGB(153, 27, 27), function()
  isSliding = false
  setState("IDLE", "Slide dibatalkan")
end)
for _, isl in ipairs(ISLANDS) do
  addActionBtn(pTeleport, "🏝️ " .. isl.name, Color3.fromRGB(30, 41, 59), function()
    task.spawn(function() slideToIsland(isl.name) end)
  end)
end

-- Kaitun Status Overlay (HUD)
local hudFrame = Instance.new("Frame")
hudFrame.Size = UDim2.new(0, 270, 0, 104)
hudFrame.Position = UDim2.new(0.5, -135, 0, 8)
hudFrame.BackgroundColor3 = Color3.fromRGB(17, 19, 24)
hudFrame.BackgroundTransparency = 0.15
hudFrame.Visible = CFG.hudVisible
hudFrame.Parent = gui
addCorner(hudFrame, 10)
local hudStroke = Instance.new("UIStroke")
hudStroke.Color = Color3.fromRGB(59, 130, 246)
hudStroke.Thickness = 1
hudStroke.Parent = hudFrame
makeDraggable(hudFrame, hudFrame)

local hudText = Instance.new("TextLabel")
hudText.Size = UDim2.new(1, -12, 1, -8)
hudText.Position = UDim2.new(0, 6, 0, 4)
hudText.BackgroundTransparency = 1
hudText.TextColor3 = Color3.fromRGB(235, 240, 250)
hudText.Font = Enum.Font.Gotham
hudText.TextSize = 11
hudText.TextWrapped = true
hudText.TextYAlignment = Enum.TextYAlignment.Top
hudText.TextXAlignment = Enum.TextXAlignment.Left
hudText.Text = "Kaitun Overlay"
hudText.Parent = hudFrame

-- Black Screen AFK (CPU Saver / Disable 3D)
local blackFrame = Instance.new("TextButton")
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

-- Misc Tab Controls
addToggle(pMisc, "Kaitun Status Overlay", CFG.hudVisible, function(v)
  CFG.hudVisible = v
  hudFrame.Visible = v
  saveConfig()
end)
addToggle(pMisc, "Anti-AFK (20m Idle)", CFG.antiAfk, function(v) CFG.antiAfk = v; saveConfig() end)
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
addActionBtn(pMisc, "💾 Save Config Sekarang", Color3.fromRGB(16, 185, 129), function()
  local ok = saveConfig()
  log(ok and ("config tersimpan ke " .. CONFIG_FILE) or "saveConfig tidak didukung executor")
end)
addActionBtn(pMisc, "🛑 Stop & Destroy GUI", Color3.fromRGB(153, 27, 27), function()
  cleanupAll()
end)

-- Anti-AFK Listener
addConn(player.Idled:Connect(function()
  if CFG.antiAfk then
    pcall(function()
      VirtualUser:CaptureController()
      VirtualUser:ClickButton2(Vector2.new())
    end)
  end
end))

-- HUD Overlay Refresh Loop (Target Rod, Coins, Coins/hr, Fish/hr, Quest Progress)
task.spawn(function()
  while not getgenv().FISHAUTO_STOP and gui.Parent do
    local coinsNow = data:Get("Coins") or 0
    local elapsedHr = math.max(1 / 3600, (os.clock() - sessionStartClock) / 3600)
    local coinsPerHr = math.max(0, (coinsNow - sessionStartCoins) / elapsedHr)
    local fishPerHr = stats.fishCaught / elapsedHr

    local nextRod = getNextTargetRod()
    local targetStr = nextRod and string.format("%s (%s)", nextRod.name, formatCoins(nextRod.price)) or "Max/Owned"
    local rodName = getActiveRodName()
    local loc = tostring(player:GetAttribute("LocationName") or "?")
    local qStr = getQuestProgressSummary()

    statusLabel.Text = string.format("[%s] %s", stateName, statusText)
    if CFG.hudVisible then
      hudText.Text = string.format(
        "[%s] %s\nCoins: %s (%s/hr) | Fish: %d (%.0f/hr)\nRod: %s -> %s\nPulau: %s\nQuest: %s",
        stateName, statusText,
        formatCoins(coinsNow), formatCoins(coinsPerHr),
        stats.fishCaught, fishPerHr,
        rodName, targetStr, loc, qStr
      )
    end
    task.wait(1.0)
  end
end)

-- ============================================================
-- 5. Main Kaitun State Machine Loop
-- ============================================================
local function guard()
  if getgenv().FISHAUTO_STOP or not CFG.kaitunEnabled or isSliding then return false end
  if isBusyBlocked() then return false end
  if data:Get("EquippedType") ~= "Fishing Rods" then return false end
  return FC.Core:HasLivingCharacter()
end

if FC.Core and FC.Core.RequestRejected then
  addConn(FC.Core.RequestRejected:Connect(function(reason)
    needsRelocate = true
    log("cast ditolak (" .. tostring(reason) .. "), cari spot baru")
  end))
end

task.spawn(function()
  setState("BOOT", "Siap")
  log(string.format(
    "remotes: BuyRod=%s BuyBait=%s SellAll=%s SellTier=%s Daily=%s EqItem=%s EqBait=%s Fav=%s",
    RF_PurchaseRod and "OK" or "NIL",
    RF_PurchaseBait and "OK" or "NIL",
    RF_SellAll and "OK" or "NIL",
    RF_UpdateSellTier and "OK" or "NIL",
    RF_ClaimDaily and "OK" or "NIL",
    RE_EquipItem and "OK" or "NIL",
    RE_EquipBait and "OK" or "NIL",
    RE_FavoriteItem and "OK" or "NIL"
  ))

  while not getgenv().FISHAUTO_STOP do
    if not CFG.kaitunEnabled or isSliding then
      task.wait(0.3)
    else
      local ok, err = pcall(function()
        local snap = FC:GetSnapshot()

        if snap.Phase == "Reeling" then
          setState("FISH_LOOP", "Reeling...")
          local notBefore = (snap.InputSource ~= "Auto" or not snap.ActivatedAt)
            and 0 or (snap.ActivatedAt + 0.5)
          if os.clock() >= notBefore then
            FC:RequestFishingMinigameClick("Auto")
            stats.clicks = stats.clicks + 1
          end
          task.wait(CLICK_DELAY)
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

        -- State: FAVORITE & SELL_CHECK
        stateFavoriteAndSell()

        -- State: CHECK_UPGRADE
        stateCheckUpgrade()

        -- State: EQUIP_BEST
        if not stateEquipBest() then
          setState("EQUIP_BEST", "Menunggu rod...")
          task.wait(0.5)
          return
        end

        -- State: TELEPORT_SPOT / WALK_SPOT
        if not ensureFishingSpot() then
          setState("TELEPORT_SPOT", "Mencari spot air...")
          task.wait(1.0)
          return
        end

        -- State: FISH_LOOP
        local av = FC:GetAvailability()
        if av.Ready then
          setState("FISH_LOOP", "Auto-Cast")
          task.wait(0.25)
          if FC:PrepareAuto(guard) then
            local cam = workspace.CurrentCamera
            if cam then
              FC:RequestChargeFishingRod(cam.ViewportSize / 2, true)
              stats.charges = stats.charges + 1
            end
          end
          return
        end

        if av.Reason == "Inventory" and CFG.autoSell then
          setState("FAVORITE_SELL", "Inventory penuh -> Sell All")
          runKeeperLock()
          if FC:NoInventorySpace(guard) then
            stats.sells = stats.sells + 1
            caughtSinceSell = 0
          end
          task.wait(0.5)
          return
        end

        local waitFor = (av.WakeAt and math.max(0.05, av.WakeAt - os.clock())) or 0.3
        task.wait(math.min(waitFor, 1))
      end)
      if not ok then
        stats.errors = stats.errors + 1
        log("err " .. tostring(err))
        task.wait(1)
      end
    end
  end

  cleanupAll()
  log("Kaitun stopped")
end)

return {
  started = true,
  version = 4,
  gui = "FishItKaitunUI",
  rods = #ROD_CATALOG,
  baits = #BAIT_CATALOG,
  islands = #ISLANDS,
  stop = "set getgenv().FISHAUTO_STOP = true",
}
