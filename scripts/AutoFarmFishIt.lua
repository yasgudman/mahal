-- ============================================================
-- Fish It! Auto-Farm v2 (Delta-friendly)
--
-- Loader GitHub biasa:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()
--
-- Alternatif (Roblox-native, bisa di-cache):
--   local Http = game:GetService("HttpService")
--   loadstring(Http:GetHttpAsset("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()
--
-- Stop: getgenv().FISHAUTO_STOP = true
-- ============================================================
--
-- Fitur v2:
--   - Auto equip fishing rod dari hotbar (via BackpackController:ToolbarInput -> EquipToolFromHotbar)
--   - Auto cari & jalan ke area mancing valid (PathfindingService + RaycastUtility + AreaUtility)
--   - Auto face air jika sudah dekat air tapi salah hadap
--   - Auto fish + auto reel + auto sell saat inventory penuh (via FishingController / Coordinator)
--
-- Stop: getgenv().FISHAUTO_STOP = true

local rs = game:GetService("ReplicatedStorage")
local PathfindingService = game:GetService("PathfindingService")
local player = game:GetService("Players").LocalPlayer

local FC = require(rs.Controllers.FishingController)
local BC = require(rs.Controllers.BackpackController)
local Replion = require(rs.Packages.Replion)
local AreaUtility = require(rs.Shared.AreaUtility)
local RaycastUtility = require(rs.Shared.RaycastUtility)
local Constants = require(rs.Shared.Constants)
local data = Replion.Client:GetReplion("Data") or Replion.Client:WaitReplion("Data")

if getgenv().FISHAUTO_RUNNING then
  print("[AutoFarm] sudah jalan. Stop: getgenv().FISHAUTO_STOP = true")
  return { already = true }
end

local LOG = {}
getgenv().FISHAUTO_LOG = LOG
getgenv().FISHAUTO_STOP = false
getgenv().FISHAUTO_STATS = {
  clicks = 0,
  charges = 0,
  sells = 0,
  equips = 0,
  walks = 0,
  errors = 0,
}
getgenv().FISHAUTO_RUNNING = true

local stats = getgenv().FISHAUTO_STATS
local CLICK_DELAY = 0.19 -- GetClickTiming hardcode 0.19
local CAST_DIST_AUTO = 17.5 -- Core: 10 + 15 * 0.5 (InputSource == "Auto")
local needsRelocate = false
local lastNoRodLog = 0
local lastNoSpotLog = 0

local function log(msg)
  LOG[#LOG + 1] = string.format("%.2f %s", os.clock(), msg)
  if #LOG > 400 then table.remove(LOG, 1) end
  print("[AutoFarm] " .. tostring(msg))
end

local function isBusyBlocked()
  if player:GetAttribute("Loading") == nil then return true end
  if player:GetAttribute("InCutscene") or player:GetAttribute("IsTrading")
    or player:GetAttribute("SellAll") then
    return true
  end
  return false
end

local function findRodInHotbar()
  local eqItems = data:Get("EquippedItems")
  local inv = data:Get("Inventory")
  local rods = inv and inv["Fishing Rods"]
  if type(eqItems) ~= "table" or type(rods) ~= "table" then return nil, nil end

  local rodSet = {}
  for _, item in ipairs(rods) do
    if type(item) == "table" and item.UUID then
      rodSet[item.UUID] = true
    end
  end

  for slot, uuid in ipairs(eqItems) do
    if rodSet[uuid] then
      return slot, uuid
    end
  end
  return nil, nil
end

local function ensureRodEquipped()
  if data:Get("EquippedType") == "Fishing Rods" then
    return true
  end
  local slot, rodUuid = findRodInHotbar()
  if not slot then
    if os.clock() - lastNoRodLog > 5 then
      lastNoRodLog = os.clock()
      log("tidak ada rod di hotbar (EquippedItems)")
    end
    return false
  end

  BC:ToolbarInput(slot, rodUuid, "")
  stats.equips = stats.equips + 1
  log("auto-equip rod slot " .. tostring(slot))

  local deadline = os.clock() + 2.0
  while os.clock() < deadline and not getgenv().FISHAUTO_STOP do
    if data:Get("EquippedType") == "Fishing Rods" then
      return true
    end
    task.wait(0.1)
  end
  return data:Get("EquippedType") == "Fishing Rods"
end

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

local function getGroundAt(xzPos, startY, char)
  local gp = RaycastParams.new()
  gp.RespectCanCollide = true
  gp.FilterType = Enum.RaycastFilterType.Exclude
  gp.FilterDescendantsInstances = { char }
  local hit = workspace:Raycast(Vector3.new(xzPos.X, startY, xzPos.Z), Vector3.new(0, -40, 0), gp)
  if not hit then return nil end
  if hit.Material == Enum.Material.Water then return nil end
  return hit
end

local function faceDirection(hrp, dir)
  local flat = Vector3.new(dir.X, 0, dir.Z)
  if flat.Magnitude < 0.01 then return end
  hrp.CFrame = CFrame.lookAt(hrp.Position, hrp.Position + flat.Unit)
end

local function moveToPoint(hum, hrp, targetPos, timeoutSec)
  local done = false
  local conn
  conn = hum.MoveToFinished:Connect(function()
    done = true
  end)
  hum:MoveTo(targetPos)
  local deadline = os.clock() + timeoutSec
  while not done and os.clock() < deadline and not getgenv().FISHAUTO_STOP do
    if (hrp.Position - targetPos).Magnitude < 3.5 then
      done = true
      break
    end
    task.wait(0.08)
  end
  if conn then conn:Disconnect() end
  return done
end

local function walkPath(hum, hrp, targetPos)
  local path = PathfindingService:CreatePath({
    AgentRadius = 2,
    AgentHeight = 5,
    AgentCanJump = true,
  })
  local ok = pcall(function()
    path:ComputeAsync(hrp.Position, targetPos)
  end)
  if ok and path.Status == Enum.PathStatus.Success then
    local wps = path:GetWaypoints()
    for i, wp in ipairs(wps) do
      if getgenv().FISHAUTO_STOP or isBusyBlocked() then return false end
      if not (i == 1 and (wp.Position - hrp.Position).Magnitude < 2.5) then
        if wp.Action == Enum.PathWaypointAction.Jump then
          hum.Jump = true
        end
        moveToPoint(hum, hrp, wp.Position, 3.0)
      end
    end
    return true
  end
  -- Fallback jika navmesh gagal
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

  -- 1) Cek 16 arah dari posisi sekarang (mungkin sudah di pinggir air tapi salah hadap)
  if onLand and not needsRelocate then
    for i = 0, 15 do
      local rad = math.rad(i * 22.5)
      local dir = Vector3.new(math.sin(rad), 0, math.cos(rad))
      if canFishFrom(hrp.Position, dir, fishParams) then
        faceDirection(hrp, dir)
        task.wait(0.15)
        log("putar arah ke air")
        return true
      end
    end
  end

  -- 2) Cari daratan terdekat yang menghadap ke air valid
  local bestStand, bestDir = nil, nil
  local radii = { 12, 24, 36, 48, 64, 80, 100, 125, 150, 180 }
  for _, r in ipairs(radii) do
    for i = 0, 15 do
      local rad = math.rad(i * 22.5)
      local cx = hrp.Position.X + math.sin(rad) * r
      local cz = hrp.Position.Z + math.cos(rad) * r
      local gHit = getGroundAt(Vector3.new(cx, 0, cz), hrp.Position.Y + 16, char)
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
      log("area mancing tidak ditemukan dalam radius 180 stud")
    end
    return false
  end

  needsRelocate = false
  stats.walks = stats.walks + 1
  log(string.format("jalan ke spot mancing (%.1f, %.1f, %.1f)", bestStand.X, bestStand.Y, bestStand.Z))
  walkPath(hum, hrp, bestStand)
  if getgenv().FISHAUTO_STOP then return false end

  faceDirection(hrp, bestDir)
  task.wait(0.2)
  return canFishFrom(hrp.Position, hrp.CFrame.LookVector, fishParams)
end

local function guard()
  if getgenv().FISHAUTO_STOP then return false end
  if isBusyBlocked() then return false end
  if data:Get("EquippedType") ~= "Fishing Rods" then return false end
  return FC.Core:HasLivingCharacter()
end

local rejConn
if FC.Core and FC.Core.RequestRejected then
  rejConn = FC.Core.RequestRejected:Connect(function(reason)
    needsRelocate = true
    log("cast ditolak (" .. tostring(reason) .. "), cari spot baru")
  end)
end

task.spawn(function()
  log("start auto-farm v2 (auto-equip + auto-walk + Coordinator)")
  local lastPhase = nil
  while not getgenv().FISHAUTO_STOP do
    local ok, err = pcall(function()
      local snap = FC:GetSnapshot()
      if snap.Phase ~= lastPhase then
        log("phase " .. tostring(lastPhase) .. " -> " .. tostring(snap.Phase))
        lastPhase = snap.Phase
      end

      if snap.Phase == "Reeling" then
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
        task.wait(0.5)
        return
      end

      if not ensureRodEquipped() then
        task.wait(0.5)
        return
      end

      if not ensureFishingSpot() then
        task.wait(1.0)
        return
      end

      local av = FC:GetAvailability()
      if av.Ready then
        task.wait(0.25)
        if FC:PrepareAuto(guard) then
          local cam = workspace.CurrentCamera
          if cam then
            FC:RequestChargeFishingRod(cam.ViewportSize / 2, true)
            stats.charges = stats.charges + 1
            log("charge")
          end
        end
        return
      end

      if av.Reason == "Inventory" then
        if FC:NoInventorySpace(guard) then
          stats.sells = stats.sells + 1
          log("sell-all")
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
  if rejConn then rejConn:Disconnect() end
  log("stop auto-farm")
  getgenv().FISHAUTO_RUNNING = false
end)

return {
  started = true,
  version = 2,
  api = "Coordinator + BackpackController + PathfindingService",
  stop = "set getgenv().FISHAUTO_STOP = true",
}
