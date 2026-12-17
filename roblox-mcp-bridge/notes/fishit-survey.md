# Fish It — hasil survei dari Delta (sesi 1797504573-786714)

Target: place 121864768012064, job 828dd9a3-1e63-4184-bd3c-b88ee8f8107b
Player: hermexagy (userId 12211543631), executor Delta 2.750.2046

## Kapabilitas Delta (terverifikasi via typeof)
function : hookfunction, hookmetamethod, getscriptbytecode, decompile,
           getrawmetatable, setreadonly, getsenv, getconnections,
           firetouchinterest, getgenv, loadstring, require, identifyexecutor
table    : crypt
nil      : gc

## Player state (saat sesi hidup)
leaderstats : Caught = 0 (IntValue), Rarest Fish = None (StringValue)
Backpack    : kosong (0 tool)
PlayerGui   : 106 children
position    : 123.09, 3.53, 2765.85

## Struktur ReplicatedStorage (52 children, top-level)
Abilities, AceworksUtils, Areas, Assets, Baits, Boats, Booths, Charms,
CmdrClient, Controllers, Egg Hunt, Emotes, EmoteCrates, Enchants, Events,
Finishers, FishPlacementDummy, FishSchoolAssets, FishToReimport,
FishingCrews, GameAnalyticsError, GameAnalyticsRemoteConfigs,
GameplayContext, Halos, Items, Keybinds, Lanterns, ModelProvider, Modules,
NPC, Observers, OnPlayerReadyEvent, Packages, Passives, PetEggs, Pets,
PostieReceived, PostieSent, Potions, ReplicatedIslands, Shared, SkinCrates,
Tiers, TopbarPlusReference, Totems, Types, UGApp, UserGenerated, VFX,
VFXForge, Variants, ZonePlusReference

## Remote: 727 total, 402 RemoteEvent — 300+ disembunyikan
Pola nama: `RE/<sha256>` dan `RF/<sha256>`, dibuat library sleitnick_net@0.2.0
(`ReplicatedStorage.Packages._Index.sleitnick_net@0.2.0.net`). Hash tidak bisa
dibalik tanpa nama asli.

KUNCI: nama asli ketemu dengan `decompile()` module client, lalu regex
`RemoteEvent%(%s*"([%w_]+)"`. Mapping nama tersebar di module per-fitur:
  ReplicatedStorage.Modules.FishingRuntime.WorldVisuals  → BaitSpawned, CaughtFishVisual
  ReplicatedStorage.Observers.MenuPrompt                 → TrackTutorialShopAB
  ReplicatedStorage.Observers.ShopPurchasePrompt         → PurchaseFishingRod,
                                                            PurchaseBait, PurchaseGear,
                                                            PurchaseCharm, ClaimItem
  ReplicatedStorage.Observers.DevProductPurchase         → ProductPurchaseCompleted
  ReplicatedStorage.Observers.LimitedProductPurchase      → PromptLimitedProductPurchase
  ReplicatedStorage.Observers.Lever                      → PlaceLeverItem
  ReplicatedStorage.Observers.PressurePlate              → PlacePressureItem
  ReplicatedStorage.Observers.HideUI                     → FeatureUnlocked
  ReplicatedStorage.Observers.TradingHubTP               → TradePlazaTeleport
  ReplicatedStorage.Observers.PirateCoveMazeWall         → GainAccessToMaze
  ReplicatedStorage.Observers.LeviathanPressurePlate     → PlaceLeviathanPressureItem

## Nama remote yang berhasil dikumpulkan (sebagian, scan terputus)
Economy:      SellItem, SellAllItems, SacrificeAtlantisFish,
              SacrificeAtlantisSellAll, PurchaseMarketItem, PurchaseBoat,
              PurchaseBooth, PurchaseDrink, PurchaseEmote, PurchaseEmoteCrate,
              PurchaseLantern, PurchaseSkinCrate, PurchaseWeatherEvent,
              RollEmoteCrate, RollEnchant, RollSkinCrate, StartCrafting
Auto-fishing: SetAutoFishingEnabled, UpdateAutoFishingState,
              UpdateAutoSellThreshold, RequestFishingMinigameStarted,
              UpdateFishingRadar
Minigame:     RhythmMinigamePlay/Input/Ready/Ended/Cancel,
              RodCraftingMinigameClick, SpinWheel, RequestSpin
Trade:        SetTradingSetting, SetGiftReceiver, RemoveGiftReceiver
Equip:        UnequipAbility, UnequipBaitSkin, UnequipCharm, UnequipEquipment,
              UnequipFinisher, UnequipHalo, UnequipItem, UnequipLantern,
              UnequipOxygenTank, UnequipRodSkin, UnequipToolFromHotbar
Progression:  UnlockBounty, RecievedDailyRewards, RedeemCode, VerifyGroupReward,
              ResetTridentLevels, ToggleTridentLevels, RollEnchant
World:        SpawnBoat, SpawnTotem, SpawnCustomBoatNearby, TotemPickup,
              TreasureChestClaimed, ThroneRoomTeleport, SubmarineTP,
              SubmarineTP2, TriggerSubmarine, ServerHop, ReconnectPlayer,
              ReturnTeleport, WormholeStarted, WormholeCovered,
              SledRaceStart/Finish/Present, ThrowSnowball
Misc:         RF_ClaimMegalodonQuest, RenderDrop, ReplicateCharacter,
              ReplicateCutscene, ReplicateEmoteState, ReplicateTextEffect,
              ReplicateWarp, RequestPlayEmote, RequestStopEmote,
              RespondToSyncEmoteRequest, RenameAvatar, SaveAvatar,
              SetSpawn, ResetPlayerCamera, TakeMeasurement, RelayVideoAd,
              TextNotification, UpdateChangeLog, UpdateChargeState,
              UpdateEnchantState, UpdateOxygen, TestServerProduct,
              SearchItemPickedUp, SetAbilityAura, RemoveGiftReceiver

## Catatan penting
- Fish It PUNYA auto-fishing native: `SetAutoFishingEnabled` +
  `UpdateAutoFishingState` + `UpdateAutoSellThreshold`. Ini remote server-side,
  jadi tidak perlu implement ulang logika mancing di client.
- `SellAllItems` dan `SacrificeAtlantisSellAll` ada — jual cepat tanpa UI.
- 106 PlayerGui children → auto-fish kemungkinan punya toggle UI yang bisa
  dipanggil langsung.
- Sesi diputus daemon pada idle 63s (ALIVE_MS 90s). Client long-poll harusnya
  balik tiap ~25s; kalau HP di-background / game di-minimize, Roblox membekukan
  script → poll berhenti → sesi di-reap. Perlu re-execute loader.
