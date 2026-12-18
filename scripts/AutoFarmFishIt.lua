-- ============================================================
-- Fish It! Auto-Farm (Delta-friendly)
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
-- auto-farm Fish It! — lewat API publik Coordinator (jalur yang sama dengan
-- auto-fishing resmi), BUKAN remote mentah dari script ini.
--
-- Kontrak yang dipakai (terverifikasi dari decompile Auto + Coordinator):
--   FC:GetSnapshot()                -> { Phase, InputSource, ActivatedAt, ... }
--   FC:GetAvailability()            -> { Ready, Reason, WakeAt }
--   FC:PrepareAuto(predicate)       -> bool
--   FC:RequestChargeFishingRod(mousePos: Vector2, isAuto: bool)
--   FC:RequestFishingMinigameClick("Auto")
--   FC:NoInventorySpace(predicate)  -> jual saat inventory penuh
--
-- Stop: getgenv().FISHAUTO_STOP = true

local rs = game:GetService("ReplicatedStorage")
local player = game:GetService("Players").LocalPlayer
local FC = require(rs.Controllers.FishingController)
local Replion = require(rs.Packages.Replion)
local data = Replion.Client:GetReplion("Data") or Replion.Client:WaitReplion("Data")

if getgenv().FISHAUTO_RUNNING then
  print("[AutoFarm] sudah jalan. Stop: getgenv().FISHAUTO_STOP = true")
  return { already = true }
end

local LOG = {}
getgenv().FISHAUTO_LOG = LOG
getgenv().FISHAUTO_STOP = false
getgenv().FISHAUTO_STATS = { clicks = 0, charges = 0, sells = 0, errors = 0 }
getgenv().FISHAUTO_RUNNING = true

local stats = getgenv().FISHAUTO_STATS
local CLICK_DELAY = 0.19   -- GetClickTiming hardcode 0.19
local logCount = 0

local function log(msg)
  logCount = logCount + 1
  LOG[#LOG + 1] = string.format("%.2f %s", os.clock(), msg)
  if #LOG > 400 then table.remove(LOG, 1) end
  print("[AutoFarm] " .. tostring(msg))
end

local function blocked()
  if player:GetAttribute("InCutscene") or player:GetAttribute("IsTrading")
    or player:GetAttribute("SellAll") then
    return true
  end
  if data:Get("EquippedType") ~= "Fishing Rods" then
    return true
  end
  return false
end

-- predicate yang dipakai PrepareAuto / NoInventorySpace (sama seperti Auto)
local function guard()
  if getgenv().FISHAUTO_STOP then return false end
  if blocked() then return false end
  return FC.Core:HasLivingCharacter()
end

task.spawn(function()
  log("start auto-farm (Coordinator)")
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

      if blocked() then
        task.wait(0.5)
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
  log("stop auto-farm")
  getgenv().FISHAUTO_RUNNING = false
end)

return { started = true, api = "Coordinator", stop = "set getgenv().FISHAUTO_STOP = true" }
