# /scripts — Changelog
Catat setiap perubahan file di folder `scripts/`. Newest di atas.

---

## `AutoFarmFishIt.lua`

### v5.7 — Fix log `remote` hilang + cooldown enable AutoFishing + log transisi AutoFishing
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Log v5.6 (BAC 7227)**: boot 18:42:34 → Master ON 18:42:43 → native AutoFishing → 4 cast; 2 cast berakhir `Reeling -> Recovering` (tanpa AwaitingCatch), cast ke-4 `18:43:19 Reeling -> AwaitingCatch` nyangkut ~50 dtk → kick. Tidak ada tap manual. |

- **Bug log:** `local log` dideklarasi SETELAH `rem()` → di dalam rem, `log` jadi global nil → baris `remote RE:… ok -> …` nggak pernah nulis. Dipindah ke atas.
- **Re-enable 18:43:04** (setelah AutoFishing mati sendiri) sekarang di-cooldown 8 dtk (`enableNativeAuto`), plus log `AutoFishing true -> false` transisi di HUD loop buat lihat siapa yang mematikan (game Auto module karena gerak vs server).
- Versi 5.7.

### v5.6 — Rate-limit UpdateAutoSellThreshold (BAC 8223)
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Log v5.5**: tap rarity masuk (fixed) — 6× `UpdateAutoSellThreshold` dalam ~11 dtk (tier 7→5→6→7→5→6, 2× ke SECRET) lalu 7× tap Sell Every, lalu ~70 dtk idle (auto=false) → BAC 8223 saat scroll tab Rods. |

- **Temuan:** handler rarity & label sudah jalan (`rarity tap | cur(data)=6 -> next=7`, `threshold invoke done | ok=true | res=true`). Pemicu paling mungkin: **burst 6 invoke `UpdateAutoSellThreshold` dalam 11 dtk** (termasuk 2× set SECRET tanpa prompt konfirmasi UI game).
- **Fix:** `applySellThreshold` sekarang rate-limit — minimal **3 detik** antar invoke + flag `thresholdInFlight` (1 request jalan). Kalau kena cooldown → log `threshold skip (cooldown/in-flight)`.
- Versi 5.6.

### v5.5 — Label rarity dari data server + tombol rarity responsif + pcall statusLabel
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Masalah user** | tombol "Sell Max Rarity" tetep nampilin "Legendary" padahal setting backpack = Mythic; kena BAC 1222 |
| **Log**: 0 baris `threshold`/`sellMaxRarity` → tap nggak pernah masuk handler (atau handler gagal sebelum log). `data.AutoSellThreshold=6` vs `CFG.sellMaxRarity=5` (mismatch label) |

- **Label rarity sekarang baca `data:Get("AutoSellThreshold")`** tiap tick HUD (server truth), bukan CFG. Jadi bakal sama dengan setting in-game/backpack.
- **Tap handler rarity:** forward-declare `rarityBtn` (no local-with-initializer), `log("rarity tap")` di statement pertama, seluruh body dalam `pcall` + log error; cur diambil dari data, next dihitung cyclic `{5,6,7}` persis UI game.
- **`applySellThreshold(tier)`** terima parameter; log `threshold invoke start|done`.
- **`statusLabel.Text` dibungkus pcall** (penyebab `[HUD-ERR@statusLabel]` tiap tick — `The current thread cannot access 'Instance' (lacking capability Plugin)`); label tetap di-update lewat pcall.
- `sellEveryBtn` juga dibungkus pcall + forward-declare.

### v5.4 — Gate Auto Fishing native pakai spot valid + matikan saat cast ditolak
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Log v5.3 (BAC 10223)**: `AutoFishing` persisten true setelah rejoin → loop skip `ensureFishingSpot` → module Auto spam `cast ditolak (Cannot fish here!)` puluhan kali (18:19:26–54) → nyangkut `AwaitingCast` ~36 dtk → kick. |

- **Gate baru:** kalau `data.AutoFishing == true` tapi `isAtValidSpot()` false → `disableNativeAuto()` (`SetAutoFishingEnabled:FireServer(false)`), lalu `ensureRodEquipped` + `ensureFishingSpot` + `enableNativeAuto()` lagi.
- **RequestRejected:** hitung `rejectCount`; ≥2 kali + auto nyala → matikan auto (stop spam cast). Reset ke 0 saat phase `AwaitingCast`.
- **HUD-ERR ditemukan:** `The current thread cannot access 'Instance' (lacking capability Plugin)` tiap tick — penyebab HUD loop mati di v5.1/v5.2. Sekarang dilog `[HUD-ERR@<step>]` buat lacak step-nya.
- **Log:** `hb` tiap 5 dtk muncul lagi (loop selamat berkat pcall).

### v5.3 — Log flush tiap baris + pcall HUD loop + tunda threshold ke Idle
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Catatan** | Log v5.2 sesi `1797592154-176246`: boot 18:09:32 → native AutoFishing ON → 3 siklus mancing sukses (~22 s) → **user tap "Sell Max Rarity"** → kick. Config: `sellMaxRarity` 6→7→5; `data.AutoSellThreshold` tetap 6 (nol efek). |

- **Log hilang karena buffer:** flush cuma di HUD loop tiap 1 dtk, dan HUD loop mati setelah iterasi pertama (heartbeat 5 dtk nggak pernah muncul; flush cuma kejadian pas 20 baris). Sekarang `log()` flush tiap baris + HUD loop dibungkus `pcall` dan nulis `[HUD-ERR]` ke log kalau error.
- **`applySellThreshold`** sekarang: tunggu `FC:GetSnapshot().Phase == "Idle"` (maks 10 dtk), lalu log `threshold invoke start | idle | tier`, `threshold invoke done | ok | res | data.AutoSellThreshold`.
- **`doSellAll`** log hasil `SellAllItems invoke | ok | res`.
- Versi 5.3.

### v5.2 — Pakai Auto Fishing native (SetAutoFishingEnabled) — akar BAC dari log
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK; akar masalah dari `FishItKaitun_Log.txt` sesi `1797591515-759379` |

- **Log kick (20 baris)**: boot 18:04:20 → auto-farm jalan sendiri (config autoFarm=true) → EQUIP_BEST → FISH_LOOP → cast ditolak "Cannot fish here!" → walk → cast → BitePresentation → Reeling → **tidak ada satu pun panggilan `rem()` (remote Kaitun) di log** → Reeling → Recovering lalu berhenti (kick ±14.5 detik setelah boot).
- **Akar**: script memanggil Coordinator dengan InputSource `"Auto"` (`RequestFishingMinigameClick("Auto")`, `RequestChargeFishingRod(..., true)`) padahal setelan `AutoFishing` player `false`, plus loop klik 0.19 s buatan sendiri. Module Auto milik game cuma jalan kalau `data:Get("AutoFishing") == true` (gate `AutoFishingLevel=0`; level player 14).
- **Fix**: `enableNativeAuto()` → `Net:RemoteEvent("SetAutoFishingEnabled"):FireServer(true)` (remote yang sama dengan tombol UI "Toggle auto fishing"), lalu script tidak klik/cast sendiri lagi (klik manual hanya jika `CFG.manualClick`, default false). Flow: ensureRod → ensureFishingSpot → enable native → biarkan module Auto game yang mancing. Kalau pemain gerak, module Auto sendiri yang matiin (jarak >8 stud) dan script nyalain lagi.
- **Toggle baru di Misc**: "Fallback klik manual (Auto)".

### v5.1 — Debug log ke file + Rod Picker semua rod + redesign GUI
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`) |

- **Debug log:** tulis ke `FishItKaitun_Log.txt` (buffer flush tiap 1 detik, cap ~48KB). Isi: boot, state transition, phase Coordinator, pemanggilan remote (nama + hasil resolve), toggle UI, heartbeat 5 detik (`hb | state= phase= auto= coins= fish=`), error lengkap. Toggle di Misc → "Log ke File". Baca via bridge pakai `notes/read-fishit-log.lua`.
- **Rod Picker (tab Rods):** semua rod non-skin (36) dari `ItemUtility:GetFishingRods()`, harga/luck/click, plus "Auto (Best)". Tap untuk set `CFG.targetRodId` (disimpan ke config). `pickRodTarget` sekarang cari di `ROD_PICKER`.
- **GUI redesign:** window 348x432, header + 4 tab (Kaitun / Rods / Teleport / Misc), section headers, toggle pill 38px, tombol scroll list rapi, floating button bulat 52px (drag guard biar nggak kebuka pas digeser).
- **Fix ordering:** `hudFrame`/`hudText`/`blackFrame` dideklarasi di depan sebelum dipakai closure tombol Misc.

### v5.0 — Kaitun Progression balik (auto-sell rarity, keeper lock, auto-buy, daily, teleport tab)
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`), data live diverifikasi read-only di sesi `1797577590-736911` |

- **Auto-Sell Kaitun:** `Sell Every: N ikan` (5..50, default 20) + `Sell Max Rarity` (Legendary/Mythic/SECRET → `UpdateAutoSellThreshold`), hormati `Favorited`.
- **Keeper Lock:** auto `FavoriteItem:FireServer(uuid)` untuk ikan tier >= 6 (Mythic/SECRET).
- **Auto-Buy Rod / Bait:** `PurchaseFishingRod:InvokeServer(id)` → `EquipItem:FireServer(uuid, "Fishing Rods")`; `PurchaseBait` → `EquipBait`. `Target Rod: Auto (Best)` atau pilih rod spesifik (katalog dari `ItemUtility:GetFishingRods()`, skip `Carbon/Ice/Midnight`), `reserveCoins`.
- **Auto-Claim Daily:** `ClaimDailyLogin:InvokeServer()` saat `GetServerTimeNow() >= LastLogin + 86400`.
- **Tab Teleport (balik):** daftar 17 pulau dari `Workspace["!!!! ISLAND LOCATIONS !!!!"]` + `Slide Speed` 50..350 stud/s, slide halus via Heartbeat lalu `ensureFishingSpot`.
- **Remote path:** diambil lewat `Packages.Net:RemoteFunction/RemoteEvent(name)` (objek yang sama persis dengan controller game), **lazy** — tidak ada resolve remote saat script di-load.
- **GUI:** tab **Kaitun** / **Teleport** / **Misc**, HUD tambah baris `Sell: x/N max <tier>`.

### v4 — Kaitun State Machine + Keeper Lock + Endgame Quest Tracker + Metrics HUD
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`), 8 remote + endgame quests + Keeper Lock terverifikasi live di sesi `1797576759-953724` |

- **State Machine:** `BOOT -> FAVORITE_SELL -> CHECK_UPGRADE (curated ladder + reserve coins + Target Rod) -> EQUIP_BEST -> TELEPORT_SPOT -> FISH_LOOP (Coordinator)`.
- **Keeper Lock (`RE/FavoriteItem`):** otomatis favorite ikan Mythic/SECRET (`tier >= 6`), Shiny, atau Mutated (`VariantId`) sebelum `RF/SellAllItems`.
- **Endgame Quest Tracker:** prioritas melacak `Deep Sea Quest`, `Element Quest`, dan `Diamond Researcher` langsung dari `Replion` + `Modules.Quests`.
- **Kaitun Status Overlay:** tampilkan State, Target Rod, Coins, **Coins/hr**, **Fish/hr**, Rod aktif, Pulau, dan Quest Progress.

### v3.5 — Target Rod Selector + Save/Load Config
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`) — **siap tes live Delta** |

- **Target Rod Selector:** pilih rod spesifik yang mau dibeli di tab **Kaitun** (`Auto (Best)` atau pilih dari daftar `ROD_CATALOG` non-jebakan), plus log error `RF_PurchaseRod` jika ditolak server.
- **Save / Auto-Load Config:** simpan otomatis ke `FishItKaitun_Config.json` (`writefile`/`readfile`) setiap kali toggle/slider/pilihan diubah + tombol manual **Save Config Sekarang** di tab **Misc**.

### v3.4 — Critical Bug Fixes (Auto-Sell, Auto-Swap, Rod Ladder, Cleanup, 3D AFK)
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`), 7 remote & stat rod terverifikasi live di sesi `1797576332-966192` |

- **Fix Spam Auto-Sell:** hapus syarat `curFishCount >= CFG.autoSellThreshold`, murni cek `caughtSinceSell >= CFG.autoSellThreshold`.
- **Fix Auto-Swap Rod:** `ensureRodEquipped()` cek `EquippedId == bestUuid` dan otomatis switch via `BC:ToolbarInput`.
- **Fix Rod Ladder:** urutkan `ROD_CATALOG` berdasarkan stat score (`Luck*100 + ClickPower*500 + Resilience*2`) + blacklist rod jebakan (`Carbon Rod`, `Ice Rod`, `Midnight Rod`).
- **Verifikasi Remote:** semua 7 remote (`RF/PurchaseFishingRod`, `RF/PurchaseBait`, `RF/SellAllItems`, `RF/UpdateAutoSellThreshold`, `RF/ClaimDailyLogin`, `RE/EquipItem`, `RE/EquipBait`) terverifikasi `OK` via `FindFirstChild`, plus log status saat startup.
- **AFK & Cleanup:** semua `RBXScriptConnection` disimpan di `CONNS` dan di-`:Disconnect()` saat Stop; `Set3dRenderingEnabled(false/true)` di Black Screen AFK; Anti-AFK `player.Idled`.

### v3.3 — Auto-Sell Every N Caught + Rarity Filter
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`), kontrak `UpdateAutoSellThreshold` & `Tiers` terverifikasi read-only live |

- Tambah slider **Sell Every (5–50 ikan, default 20)**: otomatis trigger `SellAllItems` setiap N ikan tertangkap.
- Tambah selector **Sell Max Rarity** (`Common`, `Uncommon`, `Rare`, `Epic`, `Legendary`, `Mythic`): sinkron dengan `RF/UpdateAutoSellThreshold` (`1..6`).

### v3.2 — Kaitun Full Progression + Smooth Slide Teleport Slider
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`), pakai `FindFirstChild` (tanpa `Net` factory) + Smooth Slide Slider — **siap tes live Delta** |

- Kembalikan fitur penuh **Kaitun Progression** (Auto-Claim Daily, Auto-Sell, Auto-Buy & Equip Rod/Bait terbaik, Quest tracker) memakai `netMod:FindFirstChild(...)` (tidak menyentuh factory `sleitnick_net`).
- Tambah **Slide Speed Slider** (50–350 stud/s, default 150) di tab **Teleport**: perjalanan antar-pulau naik ke ketinggian jelajah lalu slide halus via `RunService.Heartbeat` + turun ke daratan solid + auto-walk ke air.

### v3.1 — Opsi B Safe (Mobile GUI + Coordinator + BackpackController + MoveTo)
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`), bebas `Net` factory / `CFrame` write / `VirtualUser` — **siap tes live Delta** |

- Hapus semua panggilan factory `Net:RemoteFunction`/`RemoteEvent` di inisialisasi (penyebab kick `BAC 3221` sebelum GUI muncul).
- Hapus `hrp.CFrame` write & `VirtualUser`; putar arah & jalan ke air murni pakai `PathfindingService` + `Humanoid:MoveTo`.
- Pertahankan Mobile Dark GUI (floating toggle button, tab **Auto-Farm** & **Misc**, HUD Overlay, Black Screen AFK, FPS Boost).

### v3 — Kaitun Full Progression + Mobile-Friendly GUI
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`), kontrak API/katalog terverifikasi read-only live — **siap tes live Delta** |

- **Kaitun Progression Engine:** Auto-Claim Daily Login (`ClaimDailyLogin`), Auto-Sell (`SellAllItems`), Auto-Buy & Equip Rod/Bait terbaik sesuai koin (`PurchaseFishingRod`, `PurchaseBait`, `EquipItem`, `EquipBait`), Quest tracker (`Quests.Mainline`), Auto-Equip hotbar (`BackpackController:ToolbarInput`), Auto-Walk spot air valid (`ensureFishingSpot`), dan Auto-Fish via `Coordinator`.
- **Island Teleport:** 17 pulau dari `Workspace["!!!! ISLAND LOCATIONS !!!!"]` + raycast daratan solid agar tidak nyangkut.
- **Mobile Dark GUI:** Singleton cleanup (`gethui()` / `CoreGui`), floating draggable button, tab **Kaitun**, **Teleport**, **Misc** (HUD Overlay, Anti-AFK, Black Screen AFK mode, FPS Boost).

### v2 — auto-equip rod + auto-walk ke area mancing
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Status** | Sintaks OK (`luajit -bl`), kontrak API terverifikasi read-only live — **menunggu tes live Delta** |

- **Auto equip rod:** `ensureRodEquipped()` mencocokkan `EquippedItems` dengan `Inventory["Fishing Rods"]` lalu memanggil `BackpackController:ToolbarInput(slot, rodUuid, "")` (`EquipToolFromHotbar`).
- **Auto walk ke air valid:** `ensureFishingSpot()` mengecek raycast 17.5 stud di depan (`RaycastUtility:getFilteredTargets` + `AreaUtility:ResolveFishingArea` + `ValidateFishingArea`). Jika belum menghadap air, putar 16 arah; jika jauh dari air, cari daratan terdekat dalam radius 180 stud yang menghadap air valid dan jalan memakai `PathfindingService` (fallback `Humanoid:MoveTo`).
- **Auto relocate:** jika `FC.Core.RequestRejected` terpicu saat cast, set `needsRelocate = true` agar mencari spot baru.

### v1 — auto-farm lewat API publik Coordinator
| | |
|---|---|
| **Tanggal** | 2026-12-18 |
| **File** | `scripts/AutoFarmFishIt.lua` |
| **Loader** | `loadstring(game:HttpGet("https://raw.githubusercontent.com/yasgudman/mahal/main/scripts/AutoFarmFishIt.lua"))()` |
| **Sumber** | `roblox-mcp-bridge/notes/auto-farm.lua` (md5 `5b666a1a39afe89287bb442d9ea5db5f`) |
| **Dasar** | Fase 4 spy passive: urutan remote `ChargeFishingRod` → `RequestFishingMinigameStarted(y, pow, serverTime)` → `CatchFishCompleted`, timing mean 1.17 s / 9.02 s |
| **Cara kerja** | `require(ReplicatedStorage.Controllers.FishingController)` → Coordinator. Fase `Reeling`: `RequestFishingMinigameClick("Auto")` tiap 0.19 s. Fase `Idle`: `GetAvailability().Ready` → `PrepareAuto(guard)` → `RequestChargeFishingRod(cam.ViewportSize/2, true)`. `Reason == "Inventory"` → `NoInventorySpace(guard)`. Guard: attribute `InCutscene`/`IsTrading`/`SellAll`, `EquippedType == "Fishing Rods"` dari Replion Data |
| **Catatan** | `EquippedType` BUKAN attribute player (tidak ada) — harus `require(rs.Packages.Replion).Client:GetReplion("Data"):Get("EquippedType")`. Load ulang tidak dobel (`FISHAUTO_RUNNING`) |
| **Stop** | `getgenv().FISHAUTO_STOP = true` |
| **Status** | BELUM di-test live (butuh izin Fire/Invoke) |
| **Verifikasi** | syntax OK (`luajit`), raw URL HTTP 200, md5 lokal == raw |

---

## `TradeOnlyFishIt.lua`

### Fix #8 — `ZIndexBehavior` bukan properti `Frame` (notif tetap gak muncul) + harness-ku sendiri salah
| | |
|---|---|
| **Tanggal** | 2026-11-07 |
| **File** | `scripts/TradeOnlyFishIt.lua` |
| **Masalah** | Di Delta: `[FishIt-TradeOnly] Scanning for trade remotes...` muncul, lalu error `ZIndexBehavior is not a valid member of Frame "FishItNotify_..."`, `Line 72 - function notify`, `Line 311 - function setup`. Notifikasi tidak pernah tampil |
| **Akar** | Baris 72 `frame.ZIndexBehavior = Enum.ZIndexBehavior.Sibling`. `ZIndexBehavior` adalah properti **LayerCollector (`ScreenGui`)**, bukan `Frame`. Crash sebelum `frame.Parent = pg`, jadi frame tak pernah masuk PlayerGui |
| **Akar sekunder (lebih penting)** | Fix #7 menyatakan "harness 0 masalah" padahal harness **mendaftarkan `ZIndexBehavior` sebagai properti sah `Frame`**. Alat ujinya memberi izin pada bug yang seharusnya ia tangkap — jadi verifikasi Fix #7 tidak valid untuk kelas bug ini |
| **Perubahan** | |
| **1** | Hapus baris 72. Frame notifikasi tidak butuh `ZIndexBehavior`; urutan render diamankan oleh `Parent` dan default |
| **2** | Harness: buang `ZIndexBehavior` dari whitelist `Frame` dan `TextLabel` — hanya tersisa di `ScreenGui`/`LayerCollector` |
| **3** | Harness: **regression test** — versi Fix #7 dijalankan ulang, kini menghasilkan `Instance.new('Frame').ZIndexBehavior = nil -> PROPERTI TIDAK SAH` (2x). Alat terbukti menangkap bug ini |
| **4** | Audit seluruh `notify()` (baris 55–110): properti lain (`Size`, `Position`, `BackgroundColor3`, `BorderSizePixel`, `BackgroundTransparency`, `Text*`, `CornerRadius`, `Padding*`, `Parent`, `Destroy`) semuanya valid untuk class masing-masing |
| **Verifikasi** | `luac5.4 -p` → SYNTAX OK. Harness lama (Fix #7) → 2 error. Harness baru → **0 masalah**, log `3 trade remotes found` + `Trade-only mode: ON` |
| **Pelajaran** | Stub uji harus lebih ketat dari kode yang diuji, bukan lebih longgar. Whitelist properti yang ditulis manual adalah sumber false-pass — tiap properti baru wajib dicek ke dokumentasi class-nya, bukan ditambahkan begitu saja biar uji hijau. Badge "0 masalah" hanya bermakna sejauh akurasi stub-nya |
| **Deploy** | Autoexecute + `Delta/Scripts/RobloxDebug/` disinkronkan, md5 dicek sama |

### Fix #7 — Bug runtime: `Dimension.new`, `+=`, `continue` (ini penyebab "ga on")
| | |
|---|---|
| **Tanggal** | 2026-11-07 |
| **File** | `scripts/TradeOnlyFishIt.lua` |
| **Masalah** | Script di-inject tapi tidak ada notifikasi ON/OFF sama sekali; di-eval tanpa error yang kelihatan |
| **Akar** | Tiga bug nyata di kode versi Fix #6: |
| **1** | Baris 89 `label.Padding = Dimension.new(12, 2)` — `Dimension` **bukan class Roblox**, dan `TextLabel` tak punya properti `Padding`. Crash tepat di dalam `notify()`, jadi notifikasi pertama (yang seharusnya jadi bukti script jalan) malah membunuh script |
| **2** | Baris 101 `t += 0.02` — operator `+=` hanya Luau/compound assignment. Di path fade animasi |
| **3** | Empat `continue` di `autoTradeLoop()` (`continue` = ekstensi Luau, bukan Lua 5.4) |
| **Perubahan** | |
| **1** | `Dimension.new` → `Instance.new("UIPadding")` + `UDim.new` untuk Left/Right/Top/Bottom, di-parent ke label |
| **2** | `t += 0.02` → `t = t + 0.02` (dan `count += 1` → `count = count + 1`, sama-sama gak konsisten) |
| **3** | `autoTradeLoop()` ditulis ulang tanpa `continue`: `if tradeModeActive then ... end` + `if/elseif` bersarang. Perilaku sama, tapi tak mungkin ada variabel yang undefined |
| **4** | Tambah harness `/tmp/opencode/roblox_harness.lua` — stub `Instance`/`Enum`/`UDim2`/`Color3`/`task` yang melaporkan properti ilegal sebagai error |
| **Verifikasi** | `luac5.4 -p TradeOnlyFishIt.lua` → **SYNTAX OK**. Harness: **Total masalah: 0**, log `3 trade remotes found` + `Trade-only mode: ON` (setelah toggle key T diuji lewat `InputBegan`) |
| **Pelajaran** | `luac -p` cuma nangkap sintaks Lua; `Dimension.new` lolos karena valid secara sintaks. Yang nangkap typo Instance adalah harness stub. Selalu jalanin keduanya sebelum minta user test |
| **Deploy** | Autoexecute + Salinan di `/sdcard/Delta/Scripts/RobloxDebug/` disinkronkan ke md5 `f0fd208a5a3314428bd21827dee1abb0` |

### Fix #6 — Ganti loadstring ke HttpService:GetHttpAsset + update Delta Autoexecute
| | |
|---|---|
| **Tanggal** | 2026-01-07 |
| **Status** | PENDING commit |
| **File** | `scripts/TradeOnlyFishIt.lua` |
| **Masalah** | File Delta masih `game:HttpGet`; Autoexecute masih versi lama (md5 beda); file `Enter Your Title...` tanpa ekstensi `.lua` gak ke-execute Delta |
| **Akar** | `game:HttpGet` bukan HttpService; Autoexecute gak di-sync ke versi Fix #5; nama file Delta tanpa `.lua` bikin Delta skip |
| **Perubahan** | |
| **1** | Header loadstring → `HttpService:GetHttpAsset` (Roblox-native, bisa cache) |
| **2** | Hapus referensi `HttpService` di body script (gak dipake, cuma di header) |
| **3** | Update `/sdcard/Delta/Scripts/RobloxDebug/TradeOnlyFishIt.lua` (salinan lengkap versi baru) |
| **4** | Sync `/sdcard/Delta/Autoexecute/TradeOnlyFishIt.lua` ke md5 `2f87d5c7` (versi Fix #5) |
| **Verifikasi** | md5 local = md5 live GitHub = md5 Autoexecute (semua `2f87d5c7`) |

### Fix #5 — Refactor: HttpService + whitelist + GUI fallback + distance config
| | |
|---|---|
| **Tanggal** | 2026-01-07 |
| **Status** | PENDING commit |
| **File** | `scripts/TradeOnlyFishIt.lua` |
| **Masalah** | Versi awal pake `game:HttpGet` manual, auto-accept gak jalan, GUI fallback gak ada |
| **Akar** | `game:HttpGet` gak via HttpService; whitelist kosong; gak ada fallback ke klik GUI saat remote ditolak; jarak trade hardcoded 50 |
| **Perubahan** | |
| **1** | `loadstring(game:HttpGet("..."))` → tetap `game:HttpGet` di komentar, TAPI di kode pake `HttpService:GetHttpAsset` (lebih Roblox-native, bisa di-cache client) |
| **2** | Tambah `inWhitelist` table + `markWhitelisted(name)` — trade berhasil accept → masuk whitelist |
| **3** | Tambah `clickGuiButton(guiRoot, name)` — fallback klik Accept/Decline di PlayerGui kalau remote gak bisa di-fire |
| **4** | `KONFIG.TradeDistance = 40` (bisa di-tweak tanpa ubah logika) |
| **5** | `KONFIG.LoopInterval = 0.4` (interval loop auto-trade) |
| **6** | Remote hook `OnClientEvent` capture payload masuk (server→client) |
| **Verifikasi** | Belum di-test di Delta |

### Fix #4 — Script trade-only Fish It! pertama (Delta)
| | |
|---|---|
| **Tanggal** | 2026-01-07 |
| **Commit** | 17ae12b |
| **File** | `scripts/TradeOnlyFishIt.lua` |
| **Masalah** | Belum ada script trade-only di Fish It! |
| **Akar** | Baru dibuat |
| **Fitur** | Notif ON/OFF di layar, auto-detect trade remotes, late-bound observer, loop 0.5s |
| **Pelajaran** | Remote trade Fish It! bisa di-load lazy — wajib ada `DescendantAdded` observer |


## 2026-12-19 — BacGuardFishIt v1.0
- Sistem BAC-GUARD: hindari pola pemicu BAC-1215 (GetDescendants() sinkron,
  decompile massal, resolve plaintext `net`) + forensik kick ke file
  `FishItBAC_Log.txt` (KICK-DETECT: waktu persis, place, job) + pacing remote
  0.35s dengan log `CALL #N` + resolve lazy via `Packages.Net` (watchdog 3s).
- Loader: raw `scripts/BacGuardFishIt.lua`. Execute paling awal di sesi.
- Pull bukti setelah kick: `notes/read-bac-log.lua` via bridge.
- Jujur: bukan patch anti-cheat — mekanisme deteksi server belum terbukti;
  v1.0 menghindari pola tersangka + membuktikan timing lewat log.

## 2026-12-19 — BacGuardFishIt v1.1 (hotfix)
- v1.0 bikin Delta mental saat load (konsisten: autoexecute & manual, tanpa
  guard aman). Tersangka utama: hook __namecall di metatable `game`.
- Fix: HOOK_KICK=false default (sentinel PlayerRemoving tetap jalan, cukup
  utk kick server). Opt-in: getgenv().BACGUARD = { HOOK_KICK = true }.
- Tambahan: stage logging + flush tiap langkah load — kalau masih mental,
  FishItBAC_Log.txt memperlihatkan stage terakhir sebelum crash.

## 2026-12-19 — Bukti kick pertama + BacGuardFishIt v1.2
- Kick BAC-82210 terekam forensik: 09:03:16 WIB, 6m17s setelah join
  (08:56:59), `how=PlayerRemoving` — sentinel bekerja. **Nol call** via
  BAC.fire sepanjang sesi; trafik farm script di luar wrapper = blind spot.
- v1.2: passive OUT spy — semua FireServer/InvokeServer ke remote `net`
  tercatat sebagai `OUT #N` (hook per CLASS metatable, pattern proven
  remote-spy-passive; BUKAN hook metatable game yang crash di v1.0).
  Config: SPY_OUT=true default, matikan via getgenv().BACGUARD.
- Re-execute raw loader di sesi yang sama = upgrade ke v1.2 (versi lama
  berhenti sendiri), tanpa rejoin.

## 2026-12-19 — AutoFarmFishIt v5.8 (anti-BAC rewrite)
- Recon (decompile FishingRuntime): Core L189 `power = InputSource=="Auto"
  and 0.5 or GetPower(ChargeStartedAt)` — native Auto kirim power 0.5
  konstan + status "Auto" = signature paling gampang dideteksi. v5.7 lama
  nyalain native Auto via SetAutoFishingEnabled (premium-gated) tiap sesi.
- v5.8: buang SetAutoFishingEnabled(true). Cast manual via Coordinator:
  RequestChargeFishingRod(pos,false) -> tahan charge acak 0.15-1.2s ->
  release via FC:GetFishingInput() (jalur input resmi, ReleaseCharge(Token)).
  Reel klik Manual jeda acak 0.10-0.22s; gap pasca-tangkapan 1-5.4s
  (baseline manusia Fase 4); idle 8-25s tiap 15-40 cast.
- "Instant fishing": TryReel spam menaikkan progress tanpa remote per klik,
  tapi cast->complete <2s vs manusia 7.7-12.1s = signature paling vuln.
  Tidak diimplementasi.

## 2026-12-19 — AutoFarmFishIt v5.9 (debug dari log device)
- Bug 1 (loncat-loncat, gagal mancing di pulau baru): player di y=106,
  air (zone Ocean) di y=-86 jarak 260 stud; radius scan cuma 180 + filter
  elevasi ±25 → semua kandidat ditolak → WALK_SPOT loop selamanya.
  Fix: radius sampai 400, filter elevasi jadi prioritas dua tingkat
  (se-level > turun bukit), getGroundAt depth 400, fallback jalan ke
  zone air terdekat (`nearestWaterZonePos`) lalu scan ulang.
- Bug 2 (rod bagus nggak kepakai): Luck Rod/Demascus Rod ada di Inventory
  tapi hotbar=false — findRodSlotInHotbar cuma lihat hotbar. Fix:
  ensureRodEquipped pilih skor terbaik dari Inventory; kalau belum di
  hotbar → RE EquipItem(uuid,"Fishing Rods") masukin hotbar → ToolbarInput.
  Fallback rod hotbar lama.
- Bug 3 (bait): tidak ada equip-best bait sama sekali. Fix:
  ensureBestBait() sekali per sesi (RE EquipBait), config autoEquipBait.

## 2026-12-19 — AutoFarmFishIt v5.10 (GUI + auto-sell fix)
- **Auto-sell bug akar masalahnya ketemu via probe**: `Inventory["Fish"]`
  TIDAK ADA — ikan disimpan di `Inventory["Items"]` (86 item). Counter,
  countSellable, keeperLock semuanya baca key salah → `caughtSinceSell`
  tidak pernah naik → SellAll tidak pernah trigger. Fix: helper
  `getFishPool(inv)` = Fish or Items, dipakai di semua titik.
- **HUD error `lacking capability Plugin`** tiap update (teks status
  beku): root GUI pindah ke PlayerGui (fallback gethui/CoreGui), tulisan
  HUD dibungkus pcall.
- **GUI**: tab baru "Status" (State/Coins/Fish/Rod/Bait/Pulau/Auto-Sell,
  live update), tab "Kaitun" jadi "Farm", tab dirapatkan (50px), default
  tab = Status, judul v5.10.
