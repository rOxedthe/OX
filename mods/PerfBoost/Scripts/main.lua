--[[
    PerfBoost (OX) - applies rendering CVars live via UKismetSystemLibrary.
    Config files (Engine.ini, boot hotfix) are ignored by this build, but
    ExecuteConsoleCommand at runtime works, and every value is read back so the
    log proves what actually applied.

    F11      toggle on/off (restores the game's own values) - compare FPS in place
    !perf    status in chat (match only; log otherwise)
    perf.txt the CVar list (edit, then F11 twice or restart)

    Runs only from the LoopAsync -> ExecuteInGameThread path (no delayed callbacks).
]]

local OX = require("OXCommon")
local Log = OX.Logger("PerfBoost")
local MOD_DIR = OX.ModDir()
local CONFIG_PATH = MOD_DIR .. "perf.txt"
local POLL_MS = 1000

local Enabled = true
local CVars = {}          -- { {name=, value=} }
local Original = {}       -- name -> value before we touched it (string)
local AppliedWorld = 0    -- gamestate address we last applied for
local ApplyAt = nil       -- os.clock() deadline for the next apply
local LastReport = ""

local Left = {}           -- groups the player switched off on the launcher's Customize page: pattern list
local function LeftAlone(name)
    for _, p in ipairs(Left) do if name:find(p) then return true end end
    return false
end
local function LoadConfig()
    CVars, Left = {}, {}
    local f = io.open(CONFIG_PATH, "r")
    if not f then Log("No perf.txt found at " .. CONFIG_PATH) return end
    for line in f:lines() do
        local l = OX.Trim(line)
        if l ~= "" and l:sub(1, 1) ~= "#" then
            local name, value = l:match("^(%S+)%s+(%S+)")
            if name then table.insert(CVars, { name = name, value = value }) end
        end
    end
    f:close()
    -- switches from the launcher's Customize page (OXCustom\\custom.txt): "key = off" leaves those settings to the game
    local GROUP = { perf_weapon_anims = "^1047%.cosmetics%.", perf_portals = "^portal%.features%.", perf_background = "IdleWhen",
                    perf_lighting = "Lumen", perf_effects = "^fx%.Budget" }
    local c = io.open((MOD_DIR:gsub("PerfBoost\\?$", "")) .. "OXCustom\\custom.txt", "r")
    if c then
        for line in c:lines() do
            local k, v = line:match("^%s*([%w_]+)%s*=%s*(%w+)")
            if k and GROUP[k] and v == "off" then
                Left[#Left + 1] = GROUP[k]
                if k == "perf_lighting" then Left[#Left + 1] = "^r%.DynamicGlobalIlluminationMethod$"; Left[#Left + 1] = "^r%.ReflectionMethod$" end
                for i = #CVars, 1, -1 do if LeftAlone(CVars[i].name) then table.remove(CVars, i) end end
                Log(k .. " is off (Customize page)")
            end
        end
        c:close()
    end
    Log("Loaded " .. #CVars .. " CVars from perf.txt")
end

local KSL = nil
local function Lib()
    if OX.Valid(KSL) then return KSL end
    KSL = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    return OX.Valid(KSL) and KSL or nil
end

local function ReadCVar(name)
    local lib = Lib()
    if not lib then return nil end
    local v = nil
    pcall(function() v = lib:GetConsoleVariableFloatValue(name) end)
    if type(v) ~= "number" then
        pcall(function() v = lib:GetConsoleVariableIntValue(name) end)
    end
    return v
end

local function ReadCVarText(name)
    local lib = Lib()
    if not lib then return nil end
    local v = nil
    pcall(function() v = lib:GetConsoleVariableStringValue(name) end)
    if v ~= nil and type(v) ~= "string" then pcall(function() v = v:ToString() end) end
    return type(v) == "string" and v or nil
end

local function Exec(pc, cmd)
    local lib = Lib()
    if not lib then return false end
    return pcall(function() lib:ExecuteConsoleCommand(pc, cmd, pc) end)
end

local function Close(a, b)
    a, b = tonumber(a), tonumber(b)
    return a ~= nil and b ~= nil and math.abs(a - b) < 0.001
end

-- NEVER HEAVIER (2026-12-15). On Low the game uses r.ViewDistanceScale 0.4, foliage LOD 0.25, mesh LOD 2.0 and no
-- CSM cascades; perf.txt forced 0.9 / 0.7 / 1.5 / 1, so "boost" made Low players draw MORE. Each setting now has a
-- cheap direction and is clamped to the player's own value. Same idea as BetterPerf in Splitgate Reborn
-- (github.com/Splitgate-Architects/Splitgate-Mods, MIT, (c) 2026 Daniel Klingel).
local CHEAP_LOW = {}
for _, n in ipairs({ "r.ViewDistanceScale", "foliage.LODDistanceScale", "r.Shadow.MaxResolution", "r.Shadow.MaxCSMResolution",
    "r.Shadow.CSM.MaxCascades", "r.BloomQuality", "r.ShadowQuality", "fx.Niagara.QualityLevel", "r.EmitterSpawnRateScale",
    "r.ParticleLightQuality", "r.DetailMode", "r.ScreenPercentage", "r.TranslucencyLightingVolumeDim",
    "fx.Budget.GameThread", "fx.Budget.RenderThread", "fx.Budget.GameThreadConcurrent" }) do CHEAP_LOW[n] = true end
local CHEAP_HIGH = {}
for _, n in ipairs({ "r.StaticMeshLODDistanceScale", "r.Nanite.MaxPixelsPerEdge", "r.Shadow.RadiusThreshold",
    "r.Shadow.Virtual.ResolutionLodBiasDirectional", "r.Shadow.Virtual.ResolutionLodBiasLocal",
    "r.SkeletalMeshLODBias" }) do CHEAP_HIGH[n] = true end
local function NeverHeavier(name, value, own)
    local v, o = tonumber(value), tonumber(own)
    if not v or not o then return value end
    if (CHEAP_LOW[name] and v > o) or (CHEAP_HIGH[name] and v < o) then return tostring(own) end
    return value
end

-- Apply the list (or restore originals) and verify by reading back.
local Logged = {}
local function Apply(restore)
    local pc = OX.LocalPC()
    if not pc then return false end
    local ok, verified, missing = 0, 0, {}
    for _, cv in ipairs(CVars) do
        if Original[cv.name] == nil then
            local cur = ReadCVar(cv.name)
            if cur ~= nil then Original[cv.name] = tostring(cur) end
        end
        local target = restore and Original[cv.name] or NeverHeavier(cv.name, cv.value, Original[cv.name])
        if not restore and not Logged[cv.name] then
            Logged[cv.name] = true
            if target ~= cv.value then
                Log("  " .. cv.name .. ": kept at your own " .. tostring(target) .. " (ours, " .. cv.value .. ", would be heavier)")
            elseif Original[cv.name] ~= nil and not Close(Original[cv.name], cv.value) then
                Log("  " .. cv.name .. ": " .. tostring(Original[cv.name]) .. " -> " .. cv.value)
            end
        end
        -- PERF: re-sending an unchanged render cvar can still rebuild render state (a 4.5 s
        -- freeze at match load, 2026-11-29). Only send what actually differs.
        local before = target ~= nil and ReadCVar(cv.name) or nil
        if target ~= nil and Close(before, target) then
            ok = ok + 1; verified = verified + 1
        elseif target ~= nil and Exec(pc, cv.name .. " " .. target) then
            ok = ok + 1
            local now = ReadCVar(cv.name)
            if Close(now, target) then verified = verified + 1 else table.insert(missing, cv.name .. "=" .. tostring(now)) end
        end
    end
    LastReport = string.format("%s: %d/%d sent, %d verified", restore and "restored" or "boost ON",
        ok, #CVars, verified)
    Log(LastReport)
    if #missing > 0 then Log("  not confirmed (read-only, cheat-flagged or overridden): " .. table.concat(missing, ", ")) end
    return true
end

-- forward declarations: Tick re-applies host mode after a map change, but host mode is
-- defined further down (selene found Tick using undefined globals, 2026-11-30)
local HostOn, HostMode

-- LOG SPAM: "Log <category> off" was sent here from 2026-12-16 to 12-25 and never worked: the shipping game answers
-- "Command not recognized" (PortalWars2.log). Removed. The flood (radar death markers) comes when players die, FPS is best then.
local function Tick()
    local gs = OX.GetGameState()
    local addr = OX.Addr(gs)
    -- New world (menu or match): maps/scalability can reset CVars, so re-apply shortly after.
    if addr ~= 0 and addr ~= AppliedWorld then
        AppliedWorld = addr
        ApplyAt = os.clock() + 3
    end
    if ApplyAt and os.clock() >= ApplyAt then
        ApplyAt = nil
        if Enabled then Apply(false) end
        if HostOn then HostMode(true) end
    end
end

--------------------------------------------------------------------------------
-- FPS meter v2 (2026-11-30): REAL frames / REAL time. ~8x a second it reads the engine
-- frame counter (KismetSystemLibrary:GetFrameCount) and the wall clock; each sample is
-- one window {f = frames rendered, t = seconds}. Average FPS = all frames / all time,
-- exactly what an FPS counter shows. Lows = the slowest windows (5th / 1st percentile).
-- v1 read GetWorldDeltaSeconds, which in a BR match sits at ~1/30 s no matter the real
-- frame rate: it logged "avg 30-48, 1% low 30" while the game's own counter showed
-- 94-100 (2026-11-30 02:55-03:02), and the auto tier lowered quality off those numbers.
--------------------------------------------------------------------------------
local GS = nil
local Samples = {}            -- recent windows { f = frames, t = seconds }
local MAX_SAMPLES = 400
local LastF, LastT = nil, nil
-- FRAME BREAKDOWN (2026-11-30): the game's own stat subsystem (the data behind its perf
-- overlay). EGF1047PerformanceStat: 4 game thread ms, 5 render thread ms, 7 GPU ms.
-- Shows per minute WHICH part limits the frame (2026-11-30 03:33: GPU 22% busy, the game
-- thread one full core = game-thread bound).
local PSS, PSSTries, PSSAt = nil, 0, -100
local Thread = { gt = {}, rt = {}, gpu = {} }
local function SampleThreads()
    if not OX.Valid(PSS) then
        PSS = nil
        if PSSTries >= 5 or os.clock() - PSSAt < 30 then return end
        PSSTries, PSSAt = PSSTries + 1, os.clock()
        -- 1. the engine's own subsystem getter (FindAllOf found nothing on 2026-11-30 04:14)
        pcall(function()
            local lib = StaticFindObject("/Script/Engine.Default__SubsystemBlueprintLibrary")
            local cls = StaticFindObject("/Script/GameFramework1047.GF1047PerformanceStatSubsystem")
            local pc = OX.LocalPC()
            if OX.Valid(lib) and OX.Valid(cls) and OX.Valid(pc) then
                local s = lib:GetGameInstanceSubsystem(pc, cls)
                if OX.Valid(s) then PSS = s end
            end
        end)
        -- 2. fallback: search
        if not PSS then
            local ok, l = pcall(FindAllOf, "GF1047PerformanceStatSubsystem")
            if ok and type(l) == "table" then
                for _, o in ipairs(l) do if OX.Valid(o) and not OX.IsCDO(o) then PSS = o break end end
            end
        end
        Log("frame breakdown: stat subsystem " .. (PSS and "found" or "not found (try " .. PSSTries .. "/5)"))
        if not PSS then return end
    end
    for key, stat in pairs({ gt = 4, rt = 5, gpu = 7 }) do
        local v = nil
        pcall(function() v = PSS:GetStat(stat) end)
        v = tonumber(v)
        -- the game reports SECONDS (0.0066); this was logged as "0.0 ms" until 2026-12-15
        if v and v > 0 and v < 0.5 then v = v * 1000 end
        if v and v > 0 and v < 1000 then
            local list = Thread[key]
            table.insert(list, v)
            if #list > MAX_SAMPLES then table.remove(list, 1) end
        end
    end
end
local function ThreadText()
    local function avg(l) local s = 0; for _, v in ipairs(l) do s = s + v end; return #l > 0 and s / #l or nil end
    local gt, rt, gpu = avg(Thread.gt), avg(Thread.rt), avg(Thread.gpu)
    if not gt then return "frame breakdown: n/a" end
    local sorted = {}
    for _, v in ipairs(Thread.gt) do table.insert(sorted, v) end
    table.sort(sorted)
    local p95 = sorted[math.max(1, math.ceil(#sorted * 0.95))]
    local limit = "game thread"
    if gpu and gpu > gt and gpu > (rt or 0) then limit = "GPU" elseif rt and rt > gt then limit = "render thread" end
    return string.format("game thread %.1f ms (p95 %.1f), render %.1f ms, GPU %.1f ms -> limited by %s",
        gt, p95, rt or 0, gpu or 0, limit)
end
local function SampleFrame()
    local lib = Lib()
    if not lib then return end
    local f = nil
    pcall(function() f = lib:GetFrameCount() end)
    local t = os.clock()
    if type(f) ~= "number" then return end
    if LastF and t > LastT then
        local df, dt = f - LastF, t - LastT
        -- dt >= 2 s = a loading screen or alt-tab, not gameplay: start a fresh window
        if df >= 0 and dt < 2 then
            table.insert(Samples, { f = df, t = dt })
            if #Samples > MAX_SAMPLES then table.remove(Samples, 1) end
        end
    end
    LastF, LastT = f, t
    pcall(SampleThreads)
end
-- list of windows -> avg FPS, 5% low, n, 1% low, % of windows under 30 FPS
local function Stats(list)
    list = list or Samples
    if #list < 5 then return nil end
    local frames, secs, fps = 0, 0, {}
    for _, w in ipairs(list) do
        frames = frames + w.f; secs = secs + w.t
        table.insert(fps, w.f / w.t)
    end
    if secs <= 0 then return nil end
    table.sort(fps)
    local low5 = fps[math.max(1, math.ceil(#fps * 0.05))]
    local low1 = fps[math.max(1, math.ceil(#fps * 0.01))]
    local slow = 0
    for _, v in ipairs(fps) do if v < 30 then slow = slow + 1 end end
    return frames / secs, low5, #list, low1, slow / #list * 100
end
local function FpsText()
    local avg, low, n, low1, hitch = Stats()
    if not avg then return "FPS: not enough samples yet" end
    local players = 0
    pcall(function() players = #OX.PlayerStates() end)
    return string.format("FPS avg %.0f, 5%% low %.0f, 1%% low %.0f, slow %.1f%% (windows under 30 FPS) | %d players | %d samples, PerfBoost %s | %s",
        avg, low, low1, hitch, players, n, Enabled and "ON" or "OFF", ThreadText())
end

--------------------------------------------------------------------------------
-- AUTO TIERS (2026-11-29): every player's game picks its own quality level.
-- Tier 0 = perf.txt only. Tier 1 = + tier1.txt. Tier 2 = + tier1.txt + tier2.txt.
-- Every 30 s in a match: 1% low under TIER_LOW_FPS -> step down one tier. If a step
-- down did not improve the 1% low by 10% (CPU-bound stutter: graphics are not the
-- cause), it is undone and auto stays put for the session. Very high FPS for 3
-- windows in a row -> step back up. The chosen tier is remembered across sessions.
-- !tier [0|1|2|auto] in chat, or "tier N" / "tier auto" in perf_cmd.txt.
--------------------------------------------------------------------------------
local TIER_LOW_FPS = 50        -- 1% low below this = not smooth
local TIER_UP_AVG = 140        -- avg above this ...
local TIER_UP_LOW = 90         -- ... and 1% low above this, 3 windows running = room to spare
local TIER_WINDOW = 30         -- seconds per decision
local TIER_STATE = MOD_DIR .. "tier_state.txt"

local function ListFile(name)
    local list = {}
    local f = io.open(MOD_DIR .. name, "r")
    if not f then return list end
    for line in f:lines() do
        local n, v = line:match("^%s*([%w%._]+)%s+(%S+)")
        if n and line:sub(1, 1) ~= "#" then table.insert(list, { name = n, value = v }) end
    end
    f:close()
    return list
end

local Tier = { level = 0, auto = true, locked = false, orig = {}, windowAt = nil, upStreak = 0,
               pending = nil }
do
    local f = io.open(TIER_STATE, "r")
    if f then
        local l = f:read("*l") or ""
        f:close()
        local lv, mode = l:match("^(%d)%s*(%a*)")
        if lv then Tier.level = math.max(0, math.min(2, tonumber(lv))); Tier.auto = (mode ~= "manual") end
    end
end
local function SaveTier()
    local f = io.open(TIER_STATE, "w")
    if f then f:write(Tier.level .. " " .. (Tier.auto and "auto" or "manual")); f:close() end
end

-- apply the lists for `level`, restoring anything a higher tier changed
local function ApplyTier(level, why)
    local pc = OX.LocalPC()
    if not pc then return false end
    local want = {}
    if level >= 1 then for _, cv in ipairs(ListFile("tier1.txt")) do want[cv.name] = cv.value end end
    if level >= 2 then for _, cv in ipairs(ListFile("tier2.txt")) do want[cv.name] = cv.value end end
    local all = {}
    for _, cv in ipairs(ListFile("tier1.txt")) do all[cv.name] = true end
    for _, cv in ipairs(ListFile("tier2.txt")) do all[cv.name] = true end
    for name in pairs(all) do
        if Tier.orig[name] == nil then
            local cur = ReadCVar(name)
            if cur ~= nil then Tier.orig[name] = tostring(cur) end
        end
        local target = want[name] and NeverHeavier(name, want[name], Tier.orig[name]) or Tier.orig[name]
        if target ~= nil and not Close(ReadCVar(name), target) then Exec(pc, name .. " " .. target) end
    end
    Tier.level = level
    SaveTier()
    Log(string.format("quality tier %d (%s)", level, why or "set"))
    return true
end

local function TierWindowStats()
    local n = math.min(#Samples, math.floor(TIER_WINDOW * 8))
    if n < 60 then return nil end
    local sub = {}
    for i = #Samples - n + 1, #Samples do table.insert(sub, Samples[i]) end
    local avg, _, _, low1 = Stats(sub)
    return avg, low1
end

local function TierTick()
    if not Tier.auto or not Enabled then return end
    if not OX.InMatch() then Tier.windowAt = nil return end
    local now = os.clock()
    if not Tier.windowAt then Tier.windowAt = now + 90 return end   -- skip pre-game + loading
    if now < Tier.windowAt then return end
    Tier.windowAt = now + TIER_WINDOW
    if Tier.queued then return end                  -- a change is waiting for the next load
    -- a window with any loading-size stall (>0.25 s) is not gameplay: don't judge it
    local n = math.min(#Samples, math.floor(TIER_WINDOW * 8))
    for i = #Samples - n + 1, #Samples do
        local w = Samples[i]
        if w and w.t > 0.25 and w.f <= 1 then return end   -- a single 250 ms+ frame
    end
    local avg, low1 = TierWindowStats()
    if not avg then return end
    -- judge the last step down
    if Tier.pending then
        local p = Tier.pending
        Tier.pending = nil
        if low1 < p.low1 * 1.10 then
            Tier.queued = { level = p.from, why = string.format("undo: 1%% low %.0f -> %.0f, graphics are not the bottleneck", p.low1, low1) }
            Tier.locked = true
            Log("tier: " .. Tier.queued.why .. " (applies at the next loading screen)")
            return
        end
        Log(string.format("tier %d helped: 1%% low %.0f -> %.0f", Tier.level, p.low1, low1))
    end
    if low1 < TIER_LOW_FPS and Tier.level < 2 and not Tier.locked then
        Tier.pending = { from = Tier.level, low1 = low1 }
        Tier.upStreak = 0
        Tier.queued = { level = Tier.level + 1, why = string.format("auto: avg %.0f, 1%% low %.0f", avg, low1) }
        Log("tier: going to " .. Tier.queued.level .. " at the next loading screen (" .. Tier.queued.why .. ")")
        return
    end
    if avg > TIER_UP_AVG and low1 > TIER_UP_LOW and Tier.level > 0 then
        Tier.upStreak = Tier.upStreak + 1
        if Tier.upStreak >= 3 then
            Tier.upStreak = 0
            Tier.queued = { level = Tier.level - 1, why = string.format("auto: room to spare (avg %.0f, 1%% low %.0f)", avg, low1) }
            Log("tier: going to " .. Tier.queued.level .. " at the next loading screen")
        end
    else
        Tier.upStreak = 0
    end
end

local function TierCommand(arg)
    arg = OX.Lower(OX.Trim(arg or ""))
    if arg == "auto" then
        Tier.auto, Tier.locked = true, false
        SaveTier()
        return "Quality tier: AUTO (now " .. Tier.level .. ")"
    end
    local n = tonumber(arg)
    if n and n >= 0 and n <= 2 then
        Tier.auto = false
        ApplyTier(math.floor(n), "manual")
        return "Quality tier set to " .. math.floor(n) .. " (auto off; !tier auto to turn it back on)"
    end
    return string.format("Quality tier %d (%s%s). !tier 0|1|2|auto", Tier.level, Tier.auto and "auto" or "manual",
        Tier.locked and ", auto paused: graphics weren't the bottleneck" or "")
end

-- BR HOST PROFILE (2026-11-30): br.txt applies only on BR maps (24 players + bots; the
-- host simulates all of it). Any other mode gets the original values back.
local BR = { applied = false, orig = {} }
local function IsBRWorld(gs)
    local full = ""
    pcall(function() full = gs:GetFullName() end)
    full = OX.Lower(full)
    if full:find("hangman", 1, true) or full:find("royale", 1, true) then return true end
    -- 2026-12-25: BR also runs on Onslaught / arena maps (MultiTeam_Erosion, Zenith_Main), where the name says nothing, so this
    -- profile NEVER came on there (friend logs 12-15..12-23). The BR round component is the sign (as in HostTools, MatchReporter).
    local yes = false
    pcall(function()
        local cls = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
        if OX.Valid(cls) then yes = OX.Valid(gs:GetComponentByClass(cls)) end
    end)
    return yes
end
local function BRProfile(on, why)
    local pc = OX.LocalPC()
    if not pc then return false end
    local n = 0
    for _, cv in ipairs(ListFile("br.txt")) do
        -- list values like "1,5,10,44" are strings: read / compare them as text
        local isText = tonumber(cv.value) == nil
        local read = isText and ReadCVarText or ReadCVar
        local same = isText and function(a, b) return a ~= nil and tostring(a) == tostring(b) end or Close
        if on and LeftAlone(cv.name) then                      -- br.txt has some of the same settings: the player's switch wins
        elseif on then
            if BR.orig[cv.name] == nil then
                local cur = read(cv.name)
                if cur ~= nil and cur ~= "" then BR.orig[cv.name] = tostring(cur) end
            end
            if not same(read(cv.name), cv.value) and Exec(pc, cv.name .. " " .. cv.value) then n = n + 1 end
        elseif BR.orig[cv.name] ~= nil and not same(read(cv.name), BR.orig[cv.name]) then
            if Exec(pc, cv.name .. " " .. BR.orig[cv.name]) then n = n + 1 end
        end
    end
    -- the game's own switch for the animation budget allocator (a.Budget.Enabled alone may
    -- be overridden by it). Default parameters kept on purpose: on the host, animation places
    -- the hitboxes, so far / off-screen players are not starved (Reborn uses 2 off-screen).
    pcall(function()
        local cfg = StaticFindObject("/Script/GameFramework1047.Default__GF1047AnimBudgeterConfig")
        if not OX.Valid(cfg) then return end
        if BR.animOrig == nil then
            BR.animOrig = cfg.bEnableAnimationBudgetAllocator == true
            local p = cfg.DefaultParameters
            Log(string.format("anim budgeter (game default): enabled=%s budget=%.2f ms minQuality=%.2f maxTickRate=%s offscreen=%s",
                tostring(BR.animOrig), tonumber(p.BudgetInMs) or -1, tonumber(p.MinQuality) or -1,
                tostring(p.MaxTickRate), tostring(p.MaxTickedOffsreenComponents)))
        end
        local want = on or BR.animOrig
        if (cfg.bEnableAnimationBudgetAllocator == true) ~= want then
            cfg.bEnableAnimationBudgetAllocator = want
            n = n + 1
        end
    end)
    BR.applied = on
    Log(string.format("BR host profile %s (%d values changed, %s)", on and "ON" or "OFF", n, why))
    return true
end
local function BRCheck(why)
    local gs = OX.GetGameState()
    local want = Enabled and gs ~= nil and IsBRWorld(gs)
    if want ~= BR.applied then BRProfile(want, why) end
end
-- The BR round component can arrive after the map (the mode loads last): look again every 3 s until the profile is on.
-- Only ever switches ON; going back is the map change's job, so a missing game state can't make it flap.
local BRLookAt = 0
local function BRLook()
    if BR.applied or not Enabled or os.clock() < BRLookAt then return end
    BRLookAt = os.clock() + 3
    local gs = OX.GetGameState()
    if gs and OX.InMatch(gs) and IsBRWorld(gs) then BRProfile(true, "BR mode found") end
end

-- BOT COST ON THE HOST (2026-12-25), found with the engine profiler (hosted match, game thread) + the UE 5.5.4 source:
--   sight 4.4 %      every line-of-sight check is a raycast on the game thread. The engine can do them on worker threads
--                    (UAISense_Sight.bUseAsynchronousTraceForDefaultSightQueries, read on every check); answer one frame later.
--   navigation 3.8 % all changed tiles are prepared in ONE frame, up to 2 per CPU core. Now a few at a time (the engine's own setter).
--                    NOT bDoFullyAsyncNavDataGathering: that reads collision from another thread while things spawn and move.
--   EQS 2.2 %        "where should I stand" searches may take up to 10 ms of one frame. Now 2 ms, the rest continues next frame.
-- Host only, with 6+ bots. These objects belong to the map, so nothing carries over; F11 puts the values back at once.
local BOT_MIN, EQS_S, NAV_JOBS = 6, 0.002, 3
local BotCost = { world = 0, at = 0, orig = nil, on = false, off = true }
local function BotParts(gs)
    local sight, eqs, nav, mesh
    pcall(function()
        local world = gs:GetOuter():GetOuter()
        local ai = world.AISystem
        if OX.Valid(ai) then
            eqs = ai.EnvironmentQueryManager
            local ps = ai.PerceptionSystem
            if OX.Valid(ps) then
                OX.EachObj(ps.Senses, function(o)
                    if OX.Valid(o) and type(OX.Prop(o, "bUseAsynchronousTraceForDefaultSightQueries")) == "boolean" then sight = o end
                end)
            end
        end
        nav = world.NavigationSystem
        if OX.Valid(nav) then mesh = nav.MainNavData end
    end)
    return OX.Valid(sight) and sight or nil, OX.Valid(eqs) and eqs or nil, OX.Valid(nav) and nav or nil, OX.Valid(mesh) and mesh or nil
end
local function BotCostSet(on, why)
    local gs = OX.GetGameState()
    if not gs then return end
    local sight, eqs, nav, mesh = BotParts(gs)
    if BotCost.orig == nil then
        BotCost.orig = { sight = sight and OX.Prop(sight, "bUseAsynchronousTraceForDefaultSightQueries"),
                         eqs = eqs and tonumber(OX.Prop(eqs, "MaxAllowedTestingTime")),
                         nav = mesh and tonumber(OX.Prop(mesh, "MaxSimultaneousTileGenerationJobsCount")) }
    end
    local o, said = BotCost.orig, {}
    if sight and o.sight ~= nil then
        pcall(function() sight.bUseAsynchronousTraceForDefaultSightQueries = on or o.sight end)
        said[#said + 1] = string.format("sight on worker threads %s -> %s", tostring(o.sight), tostring(OX.Prop(sight, "bUseAsynchronousTraceForDefaultSightQueries")))
    end
    if eqs and o.eqs and o.eqs > 0 then
        pcall(function() eqs.MaxAllowedTestingTime = on and math.min(o.eqs, EQS_S) or o.eqs end)
        said[#said + 1] = string.format("position searches %.1f -> %.1f ms", o.eqs * 1000, (tonumber(OX.Prop(eqs, "MaxAllowedTestingTime")) or 0) * 1000)
    end
    if nav and o.nav and o.nav > 0 then
        pcall(function() nav:SetMaxSimultaneousTileGenerationJobsCount(math.floor(on and math.min(o.nav, NAV_JOBS) or o.nav)) end)
        said[#said + 1] = string.format("navigation tiles at once %d -> %s", o.nav, tostring(OX.Prop(mesh, "MaxSimultaneousTileGenerationJobsCount")))
    end
    BotCost.on = on
    Log("bot cost " .. (on and "ON" or "OFF") .. " (" .. why .. "): " .. (#said > 0 and table.concat(said, " | ") or "nothing found to change"))
end
local function BotCostTick()
    if os.clock() < BotCost.at then return end
    BotCost.at = os.clock() + 3
    local gs = OX.GetGameState()
    if not gs then return end
    local a = OX.Addr(gs)
    if a ~= BotCost.world then BotCost.world, BotCost.orig, BotCost.on = a, nil, false end
    if not Enabled then
        if BotCost.on then BotCostSet(false, "PerfBoost off") end
        return
    end
    if BotCost.on or BotCost.off or not OX.InMatch(gs) or not OX.IsHost(gs) then return end
    local bots = 0
    for _, ps in ipairs(OX.PlayerStates(gs)) do if OX.PSIsBot(ps) then bots = bots + 1 end end
    if bots >= BOT_MIN then BotCostSet(true, bots .. " bots") end
end

local TierWorld, TierApplyAt = 0, nil
-- AUTO CENSUS (2026-11-30): the first time a map is loaded, count it once (while the
-- loading screen is still up) -> census_<map>.txt. Never again for that map.
local Census   -- defined further down
local function AutoCensus()   -- census v3 files: census3_<map>.txt
    -- 2026-12-11: a 1.7 s freeze on every player's first visit to each map (149k objects walked), for a file
    -- only the owner reads. Off unless PerfBoost\autocensus.txt exists; "!census" still works on request.
    local on = io.open(MOD_DIR .. "autocensus.txt", "r")
    if not on then return end
    on:close()
    local gs = OX.GetGameState()
    if not gs then return end
    local world = nil
    pcall(function() world = gs:GetFullName():match("([%w_]+)%.[%w_]+:PersistentLevel") end)
    if not world or OX.Lower(world):find("menu", 1, true) then return end
    local f = io.open(MOD_DIR .. "census3_" .. world .. ".txt", "r")
    if f then f:close() return end
    Log("auto census: first visit to " .. world)
    local ok, msg = pcall(Census)
    if not ok then Log("auto census failed: " .. tostring(msg)) end
end

-- MAP PASS (2026-11-30): see mappass.txt. One ForEachUObject walk per BR map load (behind
-- the loading screen) sets the tick interval of listed cosmetic classes. Off when the list
-- is empty or PerfBoost is off (F11). "ab mappass" can't toggle it (it needs a reload).
local MapPassWorld = 0
local function MapPass()
    local want = {}
    local n = 0
    for _, cv in ipairs(ListFile("mappass.txt")) do
        local iv = tonumber(cv.value)
        if iv and iv > 0 and iv <= 2 then want[cv.name] = iv; n = n + 1 end
    end
    if n == 0 or not Enabled then return end
    local gs = OX.GetGameState()
    if not gs or not IsBRWorld(gs) or OX.Addr(gs) == MapPassWorld then return end
    MapPassWorld = OX.Addr(gs)
    local t0 = os.clock()
    local done, failed = {}, 0
    ForEachUObject(function(obj)
        local c = OX.ClassName(obj)
        local iv = want[c]
        if iv and not OX.IsCDO(obj) then
            -- components have SetComponentTickInterval, actors SetActorTickInterval (void UFunctions:
            -- check the function exists, then call it; a Lua error = failed)
            local fn = nil
            pcall(function() if obj.SetComponentTickInterval then fn = "SetComponentTickInterval" end end)
            if not fn then pcall(function() if obj.SetActorTickInterval then fn = "SetActorTickInterval" end end) end
            local ok = fn ~= nil and pcall(function() obj[fn](obj, iv) end)
            if ok then done[c] = (done[c] or 0) + 1 else failed = failed + 1 end
        end
    end)
    local parts = {}
    for c, k in pairs(done) do table.insert(parts, c .. " x" .. k .. " @" .. want[c] .. "s") end
    Log(string.format("map pass: %s (%d failed) in %.0f ms", #parts > 0 and table.concat(parts, ", ") or "nothing matched",
        failed, (os.clock() - t0) * 1000))
end

local function TierWorldTick()
    local gs = OX.GetGameState()
    local a = gs and OX.Addr(gs) or 0
    if a ~= 0 and a ~= TierWorld then
        TierWorld = a
        TierApplyAt = os.clock() + 1                -- still behind the loading screen
    end
    if TierApplyAt and os.clock() >= TierApplyAt then
        TierApplyAt = nil
        if Tier.queued and Enabled then
            local q = Tier.queued
            Tier.queued = nil
            ApplyTier(q.level, q.why)
        elseif Enabled and Tier.level > 0 then
            ApplyTier(Tier.level, "re-applied after map change")
        end
        pcall(BRCheck, "map change")
        pcall(AutoCensus)
        local okm, em = pcall(MapPass)
        if not okm then Log("map pass ERROR: " .. tostring(em)) end
    end
end


-- Bench: boost ON / OFF / ON, `secs` each, results in the log. Started by writing
-- "bench <secs>" into Mods\PerfBoost\perf_cmd.txt (or !perfbench in chat).
-- A/B TESTER (2026-11-30): "ab <name> [secs]" in perf_cmd.txt (or !ab <name>) tests the
-- settings in ab_<name>.txt: ON / OFF / ON / OFF, `secs` each (default 30, 3 s settle), one
-- log line per stage + an ON vs OFF result. Original values are always put back. Lets the
-- OX dev test engine options while the host just plays.
local AB = nil
local function ABSet(on)
    local pc = OX.LocalPC()
    if not pc or not AB then return end
    for _, cv in ipairs(AB.list) do
        local v = on and cv.value or AB.orig[cv.name]
        if v ~= nil and cv.name == "host.botcost" then
            local want = tonumber(v) == 1
            BotCost.off = not want
            if BotCost.on ~= want then BotCostSet(want, "A/B test") end
        elseif v ~= nil then Exec(pc, cv.name .. " " .. v) end
    end
end
local function ABStart(name, secs)
    -- a second start would read the test's own values as "original" (2026-12-15: that voided a result)
    if AB then Log("ab: " .. AB.name .. " is still running, ignored") return "an A/B test is already running" end
    name = OX.Lower(OX.Trim(name or ""))
    local list = {}
    local f = io.open(MOD_DIR .. "ab_" .. name .. ".txt", "r")
    if f then
        for line in f:lines() do
            local n, v = line:match("^%s*([%w%._]+)%s+(%S+)")
            if n and line:sub(1, 1) ~= "#" then table.insert(list, { name = n, value = v }) end
        end
        f:close()
    end
    if #list == 0 then Log("ab: nothing to test in ab_" .. name .. ".txt") return "no ab_" .. name .. ".txt" end
    local orig = {}
    for _, cv in ipairs(list) do local v = ReadCVar(cv.name); if cv.name == "host.botcost" then v = BotCost.on and 1 or 0 end; if v ~= nil then orig[cv.name] = tostring(v) end end
    AB = { name = name, world = OX.Addr(OX.GetGameState()), list = list, orig = orig, secs = math.max(10, math.min(60, tonumber(secs) or 30)),
           stage = 0, res = { on = {}, off = {} } }
    Log(string.format("ab %s: starting (%d settings, %ds per stage, ON/OFF/ON/OFF)", name, #list, AB.secs))
    return "A/B test '" .. name .. "' started (about " .. math.floor((AB.secs + 3) * 4 / 60 + 0.5) .. " min)"
end
local function ABTick()
    if not AB then return end
    if OX.Addr(OX.GetGameState()) ~= AB.world then      -- match ended: put everything back, no result
        BotCost.off = false
        for i = #AB.list, 1, -1 do if AB.list[i].name == "host.botcost" then table.remove(AB.list, i) end end
        ABSet(false)
        Log("ab " .. AB.name .. ": cancelled (map changed)")
        AB = nil
        return
    end
    local now = os.clock()
    if AB.stage == 0 or now >= AB.stageEnd then
        if AB.stage > 0 then
            local avg, _, n, low1, slow = Stats(AB.samples)
            table.insert(AB.res[AB.on and "on" or "off"], { avg = avg or 0, low = low1 or 0, slow = slow or 0 })
            Log(string.format("ab %s stage %d %s: avg %.1f, 1%% low %.1f, slow %.1f%% (%d)", AB.name, AB.stage,
                AB.on and "ON " or "OFF", avg or 0, low1 or 0, slow or 0, n or 0))
        end
        AB.stage = AB.stage + 1
        if AB.stage > 4 then
            ABSet(false)
            local function m(l, k) local t = 0; for _, r in ipairs(l) do t = t + r[k] end; return #l > 0 and t / #l or 0 end
            local on, off = AB.res.on, AB.res.off
            Log(string.format("ab %s RESULT: ON avg %.1f / 1%% low %.1f / slow %.1f%%  vs  OFF avg %.1f / 1%% low %.1f / slow %.1f%%  -> %+.1f FPS",
                AB.name, m(on, "avg"), m(on, "low"), m(on, "slow"), m(off, "avg"), m(off, "low"), m(off, "slow"),
                m(on, "avg") - m(off, "avg")))
            AB = nil
            return
        end
        AB.on = (AB.stage % 2 == 1)
        ABSet(AB.on)
        AB.samples, AB.settleUntil, AB.stageEnd = {}, now + 3, now + 3 + AB.secs
    end
    if now >= AB.settleUntil and #Samples > 0 then table.insert(AB.samples, Samples[#Samples]) end
end

local Bench = nil
local function BenchStart(secs)
    Bench = { secs = math.max(5, math.min(120, secs or 20)), stage = 0, results = {} }
    -- the menu (and many setups) are frame-capped: lift the cap + vsync while measuring,
    -- and put the player's values back when the bench ends
    local pc = OX.LocalPC()
    Bench.restore = { ["t.MaxFPS"] = ReadCVar("t.MaxFPS"), ["r.VSync"] = ReadCVar("r.VSync") }
    if pc then Exec(pc, "t.MaxFPS 0"); Exec(pc, "r.VSync 0") end
    Log(string.format("bench: starting, %ds per stage (cap lifted; was t.MaxFPS=%s r.VSync=%s)", Bench.secs,
        tostring(Bench.restore["t.MaxFPS"]), tostring(Bench.restore["r.VSync"])))
end
local function BenchRestore()
    local pc = OX.LocalPC()
    if not pc or not Bench or not Bench.restore then return end
    for k, v in pairs(Bench.restore) do if v ~= nil then Exec(pc, k .. " " .. tostring(v)) end end
end
local function BenchTick()
    if not Bench then return end
    if Bench.stage == 0 or os.clock() >= Bench.stageEnd then
        if Bench.stage > 0 then
            local avg, low, n = Stats(Bench.samples)
            table.insert(Bench.results, string.format("%s: avg %.0f low %.0f (%d)", Bench.label, avg or 0, low or 0, n or 0))
        end
        Bench.stage = Bench.stage + 1
        if Bench.stage > 3 then
            Log("bench result: " .. table.concat(Bench.results, " | "))
            BenchRestore()
            Bench = nil
            return
        end
        local on = (Bench.stage ~= 2)
        if Enabled ~= on then Enabled = on; if on then LoadConfig() end; Apply(not on) end
        Bench.label = on and "ON" or "OFF"
        Bench.samples = {}
        Bench.settleUntil = os.clock() + 3            -- let the new settings settle
        Bench.stageEnd = os.clock() + 3 + Bench.secs
    end
    if os.clock() >= Bench.settleUntil and #Samples > 0 then table.insert(Bench.samples, Samples[#Samples]) end
end

-- HOST MODE: extra cuts from hostmode.txt for a PC that hosts / spectates (CPU does the
-- match; this PC's own rendering is cut to almost nothing). Off restores every value.
local HOST_PATH = MOD_DIR .. "hostmode.txt"
HostOn = false
local HostOriginal = {}
local function HostList()
    local list = {}
    local f = io.open(HOST_PATH, "r")
    if not f then return list end
    for line in f:lines() do
        local n, v = line:match("^%s*([%w%._]+)%s+(%S+)")
        if n and line:sub(1, 1) ~= "#" then table.insert(list, { name = n, value = v }) end
    end
    f:close()
    return list
end
HostMode = function(on)
    local pc = OX.LocalPC()
    if not pc then return "no player controller" end
    local sent = 0
    for _, cv in ipairs(HostList()) do
        if on then
            if HostOriginal[cv.name] == nil then
                local cur = ReadCVar(cv.name)
                if cur ~= nil then HostOriginal[cv.name] = tostring(cur) end
            end
            if Exec(pc, cv.name .. " " .. cv.value) then sent = sent + 1 end
        elseif HostOriginal[cv.name] ~= nil then
            if Exec(pc, cv.name .. " " .. HostOriginal[cv.name]) then sent = sent + 1 end
        end
    end
    HostOn = on
    local msg = string.format("HOST MODE %s (%d settings %s)", on and "ON" or "OFF", sent, on and "applied" or "restored")
    Log(msg)
    return msg
end

-- NET BOOST (2026-11-29): player-hosted matches use the engine's listen-server limits
-- (bClampListenServerTickRate, per-client bandwidth caps), tuned for official dedicated
-- servers. NetProbe logs them; !netboost on raises them on the net driver DEFAULTS, so
-- the next match's net driver starts with them (host it AFTER turning it on).
local NET_CDOS = {
    "/Script/OnlineSubsystemSteam.Default__SteamNetDriver",
    "/Script/OnlineSubsystemUtils.Default__IpNetDriver",
    "/Script/Engine.Default__NetDriver",
}
local NET_FIELDS = { "NetServerMaxTickRate", "MaxNetTickRate", "bClampListenServerTickRate",
                     "MaxClientRate", "MaxInternetClientRate", "ConnectionTimeout" }
local NET_BOOST = { NetServerMaxTickRate = 60, MaxClientRate = 100000, MaxInternetClientRate = 100000,
                    bClampListenServerTickRate = false }
local NetOriginal = {}
local function NetProbe(tag)
    local out = {}
    for _, path in ipairs(NET_CDOS) do
        local o = StaticFindObject(path)
        if OX.Valid(o) then
            local vals = {}
            for _, f in ipairs(NET_FIELDS) do
                local ok, v = pcall(function() return o[f] end)
                table.insert(vals, f .. "=" .. (ok and tostring(v) or "?"))
            end
            table.insert(out, path:match("Default__(%w+)") .. ": " .. table.concat(vals, " "))
        end
    end
    local lp = StaticFindObject("/Script/Engine.Default__LocalPlayer")
    if OX.Valid(lp) then
        local ok, v = pcall(function() return lp.ConfiguredInternetSpeed end)
        table.insert(out, "LocalPlayer: ConfiguredInternetSpeed=" .. (ok and tostring(v) or "?"))
    end
    for _, l in ipairs(out) do Log("net " .. tag .. ": " .. l) end
    return out
end
local function NetBoost(on)
    local n = 0
    for _, path in ipairs(NET_CDOS) do
        local o = StaticFindObject(path)
        if OX.Valid(o) then
            NetOriginal[path] = NetOriginal[path] or {}
            for f, v in pairs(NET_BOOST) do
                local ok, cur = pcall(function() return o[f] end)
                if ok and cur ~= nil then
                    if NetOriginal[path][f] == nil then NetOriginal[path][f] = cur end
                    local target = v
                    if on and type(v) == "number" and type(cur) == "number" and cur > v then target = cur end
                    if not on then target = NetOriginal[path][f] end
                    if pcall(function() o[f] = target end) then n = n + 1 end
                end
            end
        end
    end
    local lp = StaticFindObject("/Script/Engine.Default__LocalPlayer")
    if OX.Valid(lp) then
        local ok, cur = pcall(function() return lp.ConfiguredInternetSpeed end)
        if ok and cur then
            NetOriginal.lp = NetOriginal.lp or cur
            pcall(function() lp.ConfiguredInternetSpeed = on and math.max(cur, 100000) or NetOriginal.lp end)
            n = n + 1
        end
    end
    NetProbe(on and "after boost" or "restored")
    return string.format("NET BOOST %s (%d values). Host a NEW match for it to apply.", on and "ON" or "OFF", n)
end

-- MAP CENSUS (2026-11-30): one walk over every object, counted by class, written to
-- census.txt. For each class a few objects are sampled for "does it tick every frame".
-- Heavy (one long frame), so it only runs on request: !census in chat, or "census" in
-- perf_cmd.txt. Best moment: the BR pre-game, before the drop.
Census = function()
    local t0 = os.clock()
    local counts, samples, total = {}, {}, 0
    ForEachUObject(function(obj)
        total = total + 1
        local c = OX.ClassName(obj)
        if c ~= "" then
            counts[c] = (counts[c] or 0) + 1
            -- v3 (2026-11-30): sample only objects placed in the world. The first objects of a
            -- class are its default object and Blueprint templates, which never tick (v2 said
            -- "ticks 0/5" even for character meshes). At most 40 tries per class.
            local sm = samples[c]
            if not sm then sm = { tries = 0 }; samples[c] = sm end
            if #sm < 5 and sm.tries < 40 then
                sm.tries = sm.tries + 1
                local full = ""
                pcall(function() full = obj:GetFullName() end)
                if full:find(":PersistentLevel.", 1, true) then table.insert(sm, obj) end
            end
        end
    end)
    local walk = os.clock() - t0
    local list = {}
    for c, n in pairs(counts) do table.insert(list, { c = c, n = n }) end
    table.sort(list, function(a, b) return a.n > b.n end)
    -- tick check v2 (2026-11-30): ask the engine (UFunctions), not the struct bitfields -
    -- v1 read PrimaryComponentTick.bCanEverTick and got "no" even for Niagara components.
    local tickTotal = 0
    local function ticks(objs, count)
        local yes, seen, intervals = 0, 0, {}
        for _, o in ipairs(objs) do
            local on = OX.Call(o, "IsComponentTickEnabled")
            local iv = nil
            if on ~= nil then iv = OX.Call(o, "GetComponentTickInterval")
            else
                on = OX.Call(o, "IsActorTickEnabled")
                if on ~= nil then iv = OX.Call(o, "GetActorTickInterval") end
            end
            if on ~= nil then
                seen = seen + 1
                if on == true then
                    yes = yes + 1
                    table.insert(intervals, tonumber(iv) or 0)
                end
            end
        end
        if seen == 0 then return "" end
        tickTotal = tickTotal + math.floor(count * yes / seen + 0.5)
        local every = ""
        if #intervals > 0 then
            table.sort(intervals)
            local iv = intervals[math.ceil(#intervals / 2)]
            every = iv > 0 and string.format(" every %.2fs", iv) or " EVERY FRAME"
        end
        return string.format("ticks %d/%d%s", yes, seen, every)
    end
    local gs = OX.GetGameState()
    local world = "unknown"
    pcall(function() world = gs:GetFullName():match("([%w_]+)%.[%w_]+:PersistentLevel") or "unknown" end)
    local out = { string.format("# OX map census %s | world: %s | %d objects, walk %.0f ms",
        os.date("%Y-%m-%d %H:%M:%S"), world, total, walk * 1000), "# count  class  (tick sample)" }
    for i, e in ipairs(list) do
        if i > 250 then break end
        table.insert(out, string.format("%7d  %s  %s", e.n, e.c, ticks(samples[e.c], e.n)))
    end
    table.insert(out, string.format("# estimated ticking objects in the top 250 classes: %d", tickTotal))
    local fname = "census3_" .. world .. ".txt"
    local f = io.open(MOD_DIR .. fname, "w")
    if f then f:write(table.concat(out, "\n"), "\n"); f:close() end
    local msg = string.format("census: %d objects, %d classes -> PerfBoost/%s (%.0f ms)", total, #list, fname, (os.clock() - t0) * 1000)
    Log(msg)
    return msg
end

-- NET SCALING (2026-11-30). The host shares AGameNetworkManager.TotalNetBandwidth among
-- all clients, each clamped to Min/MaxDynamicBandwidth (bytes/s). Unreal's stock values
-- (32000 / 4000 / 7000) leave ~4 KB/s per client with 23 real players: rubber-banding,
-- late hits, desyncs. Host only. Values are only ever RAISED, scaled to the number of
-- humans (bots use no bandwidth); the game's own values are logged once per match.
local NetErrLogged = false
local NET_PER_PLAYER, NET_MIN, NET_MAX, NET_BASE = 100000, 25000, 100000, 2400000
local Net = { world = 0, at = -100, logged = false }
local function NetScaleTick()
    if os.clock() - Net.at < 10 then return end
    Net.at = os.clock()
    local gs = OX.GetGameState()
    if not gs or not OX.InMatch(gs) then return end
    if not OX.IsHost(gs) then
        if not Net.notHostLogged then Net.notHostLogged = true; Log("net scaling: not the host here, skipped") end
        return
    end
    local a = OX.Addr(gs)
    if a ~= Net.world then Net.world, Net.logged = a, false end
    local nm = nil
    pcall(function()
        local lvl = gs:GetOuter()
        local world = OX.Valid(lvl) and lvl:GetOuter() or nil
        if OX.Valid(world) then nm = world.NetworkManager end
    end)
    if not OX.Valid(nm) then
        if not Net.logged then Net.logged = true; Log("net scaling: no NetworkManager in this world") end
        return
    end
    local humans = 0
    for _, ps in ipairs(OX.PlayerStates(gs)) do if not OX.PSIsBot(ps) then humans = humans + 1 end end
    local total, mn, mx = tonumber(OX.Prop(nm, "TotalNetBandwidth")), tonumber(OX.Prop(nm, "MinDynamicBandwidth")),
        tonumber(OX.Prop(nm, "MaxDynamicBandwidth"))
    if not total or not mn or not mx then
        if not Net.logged then
            Net.logged = true
            Log("net scaling: can't read bandwidth values (total=" .. tostring(OX.Prop(nm, "TotalNetBandwidth")) ..
                " min=" .. tostring(OX.Prop(nm, "MinDynamicBandwidth")) .. " max=" .. tostring(OX.Prop(nm, "MaxDynamicBandwidth")) ..
                ", NetworkManager " .. OX.ClassName(nm) .. ")")
        end
        return
    end
    if not Net.logged then
        Net.logged = true
        Log(string.format("net scaling: game values total=%.0f min=%.0f max=%.0f B/s, %d humans (=%.0f B/s each)",
            total, mn, mx, humans, math.max(mn, math.min(mx, math.floor(total / math.max(1, humans - 1))))))
    end
    local wantTotal = math.max(total, NET_BASE, humans * NET_PER_PLAYER)
    local wantMin, wantMax = math.max(mn, NET_MIN), math.max(mx, NET_MAX)
    if wantTotal ~= total or wantMin ~= mn or wantMax ~= mx then
        pcall(function()
            nm.TotalNetBandwidth = wantTotal
            nm.MinDynamicBandwidth = wantMin
            nm.MaxDynamicBandwidth = wantMax
        end)
        Log(string.format("net scaling: raised to total=%.0f min=%.0f max=%.0f B/s for %d humans", wantTotal, wantMin, wantMax, humans))
    end
end

local CMD_PATH = MOD_DIR .. "perf_cmd.txt"
local function CmdFile()
    local f = io.open(CMD_PATH, "r")
    if not f then return end
    local c = OX.Trim(f:read("*a") or "")
    f:close()
    os.remove(CMD_PATH)
    local verb, arg = c:match("^(%a+)%s*(.*)$")
    verb = OX.Lower(verb or "")
    if verb == "ab" then
        local nm, secs = arg:match("^(%S+)%s*(%d*)")
        Log(ABStart(nm, tonumber(secs)))
    elseif verb == "bench" then BenchStart(tonumber(arg))
    elseif verb == "on" or verb == "off" then
        local on = verb == "on"
        if Enabled ~= on then Enabled = on; if on then LoadConfig() end; Apply(not on) end
    elseif verb == "fps" then Log(FpsText())
    elseif verb == "tier" then Log(TierCommand(arg))
    elseif verb == "census" then local okc, msg = pcall(Census); Log(okc and msg or ("census failed: " .. tostring(msg)))
    elseif verb == "host" then HostMode(OX.Lower(arg) ~= "off")
    elseif verb == "net" then
        if OX.Lower(arg) == "probe" or arg == "" then NetProbe("probe") else NetBoost(OX.Lower(arg) ~= "off") end
    end
end

local PollChat = OX.ChatPoller(function(text, sender, isLocal)
    if not isLocal then return end
    local cmd = text:match("^!(%a+)")
    cmd = cmd and OX.Lower(cmd)
    if cmd == "perf" then
        OX.Say("PerfBoost " .. (Enabled and "ON" or "OFF") .. " - " .. LastReport, Log)
    elseif cmd == "fps" then
        OX.Say(FpsText(), Log)
    elseif cmd == "tier" then
        OX.Say(TierCommand(text:match("^!%a+%s*(.*)$") or ""), Log)
    elseif cmd == "netboost" then
        local arg = OX.Lower(OX.Trim(text:match("^!%a+%s*(.*)$") or ""))
        if arg == "" or arg == "status" then
            local l = NetProbe("status")
            OX.Say(l[1] or "net driver not found", Log)
        else OX.Say(NetBoost(arg ~= "off"), Log) end
    elseif cmd == "hostmode" then
        local arg = OX.Lower(OX.Trim(text:match("^!%a+%s*(.*)$") or ""))
        OX.Say(HostMode(arg ~= "off"), Log)
    elseif cmd == "census" then
        OX.Say("PerfBoost: map census running (one long frame)...", Log)
        local okc, msg = pcall(Census)
        OX.Say(okc and msg or ("census failed: " .. tostring(msg)), Log)
    elseif cmd == "ab" then
        local nm, secs = (text:match("^!%a+%s*(.*)$") or ""):match("^(%S+)%s*(%d*)")
        OX.Say(ABStart(nm, tonumber(secs)) or "usage: !ab <name>", Log)
    elseif cmd == "perfbench" then
        BenchStart(20)
        OX.Say("PerfBoost bench: ON / OFF / ON for 20s each - keep playing normally, results in about 70s", Log)
    end
end)

LoadConfig()

OX.GameLoop(POLL_MS, function()
    local ok, err = pcall(function()
            PollChat(); Tick(); CmdFile()
            local okn, en = pcall(NetScaleTick)
            if not okn and not NetErrLogged then NetErrLogged = true; Log("net scaling ERROR: " .. tostring(en)) end
        end)
    if not ok then Log("ERROR: " .. tostring(err)) end
end)

-- HOST SCORE (2026-12-10, for the OX queue's host picking): once a minute while THIS PC hosts a match
-- with 8+ players, remember that minute's average FPS (the host's frame rate is the match's tick rate).
-- host_score.txt = "score | minutes | updated": score = median of the last 30 such minutes.
-- Fewer than 3 minutes recorded = no score yet (the queue then treats this PC as untested).
local HOST_SCORE_PATH = MOD_DIR .. "host_score.txt"
local HostMinutes = {}
do
    local f = io.open(MOD_DIR .. "host_minutes.txt", "r")
    if f then
        for l in f:lines() do local v = tonumber(l) if v then table.insert(HostMinutes, v) end end
        f:close()
    end
end
local function RecordHostMinute()
    if not OX.InMatch() or not OX.IsHost() then return end
    local players = 0
    pcall(function() players = #OX.PlayerStates() end)
    if players < 8 then return end
    local avg = Stats()
    if not avg then return end
    table.insert(HostMinutes, avg)
    while #HostMinutes > 30 do table.remove(HostMinutes, 1) end
    local f = io.open(MOD_DIR .. "host_minutes.txt", "w")
    if f then for _, v in ipairs(HostMinutes) do f:write(string.format("%.1f\n", v)) end f:close() end
    local sorted = {}
    for _, v in ipairs(HostMinutes) do table.insert(sorted, v) end
    table.sort(sorted)
    local score = #sorted >= 3 and sorted[math.ceil(#sorted / 2)] or 0
    local g = io.open(HOST_SCORE_PATH, "w")
    if g then g:write(string.format("%.0f | %d | %s\n", score, #sorted, os.date("%Y-%m-%d %H:%M"))) g:close() end
end

local LastFpsLog = os.clock()
OX.GameLoop(125, function()
    local ok, err = pcall(function()
        SampleFrame()
        pcall(TierWorldTick)
        pcall(BRLook)
        local okb, eb = pcall(BotCostTick)
        if not okb and not BotCost.err then BotCost.err = true; Log("bot cost ERROR: " .. tostring(eb)) end
        pcall(TierTick)
        BenchTick()
        pcall(ABTick)
        if os.clock() - LastFpsLog >= 60 then LastFpsLog = os.clock(); Log(FpsText()); pcall(RecordHostMinute) end
    end)
    if not ok then Log("fps ERROR: " .. tostring(err)) end
end)

RegisterKeyBind(Key.F11, function()
    ExecuteInGameThread(function()
        Enabled = not Enabled
        if Enabled then LoadConfig() end
        Apply(not Enabled)
        pcall(BRCheck, "F11")
        OX.Say("PerfBoost " .. (Enabled and "ON" or "OFF"), Log)
    end)
end)

Log("Loaded. F11 toggles | !perf | !fps | !perfbench | !hostmode on/off | !netboost on/off/status")
OX.Later(8000, function() pcall(NetProbe, "startup") end)

-- HITS ON PLAYERS THE HOST DOESN'T SEE (2026-12-25, owner: shields can't be popped, "whenever dubl spectates me it works").
-- The host's PC decides if a shot hits. A character's bones are only moved there while it is drawn on the host's screen (UE Character.cpp:
-- AlwaysTickPose, SkinnedMeshComponent ShouldUpdateTransform), so far players can stand there in an old pose. For real players in a
-- match this PC hosts, the bones now always move. NOT PROVEN yet: the log says what the game had set and how many were not drawn.
-- nohitpose.txt next to this mod turns it off.
HITPOSE = { was = {}, n = 0, hidden = 0, at = 0 }
function HITPOSE.One(pawn)                                 -- true = changed now
    local k = OX.Addr(pawn)
    local m = OX.Prop(pawn, "Mesh")
    if not OX.Valid(m) then return false end
    if OX.Bool(OX.Prop(m, "bRecentlyRendered")) == false then HITPOSE.hidden = HITPOSE.hidden + 1 end
    if HITPOSE.was[k] == OX.Addr(m) then return false end
    local old, uro = tonumber(OX.Prop(m, "VisibilityBasedAnimTickOption")), OX.Bool(OX.Prop(m, "bEnableUpdateRateOptimizations"))
    if old == nil then return false end
    local ok, err = pcall(function()
        m.VisibilityBasedAnimTickOption = 0                -- 0 = always move the bones
        m.bEnableUpdateRateOptimizations = false
    end)
    HITPOSE.was[k] = OX.Addr(m)
    HITPOSE.n = HITPOSE.n + 1
    if HITPOSE.n <= 3 or not ok then
        Log(string.format("hit poses: %s had bones=%d slower-far=%s, now %s%s", OX.ClassName(m), old, tostring(uro),
            tostring(OX.Prop(m, "VisibilityBasedAnimTickOption")), ok and "" or (" FAILED: " .. tostring(err))))
    end
    return ok
end
function HITPOSE.Tick()
    local gs = OX.GetGameState()
    if not OX.InMatch(gs) or not OX.IsHost(gs) then return end
    if HITPOSE.world ~= OX.Addr(gs) then HITPOSE.world, HITPOSE.was, HITPOSE.n, HITPOSE.looks = OX.Addr(gs), {}, 0, 0 end
    local people = 0
    HITPOSE.hidden = 0
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local pawn = not OX.PSIsBot(ps) and OX.Prop(ps, "PawnPrivate") or nil
        if OX.Valid(pawn) and not OX.Bool(OX.Prop(pawn, "bTearOff")) then people = people + 1; HITPOSE.One(pawn) end
    end
    if people > 1 and os.clock() - HITPOSE.at > 60 then
        HITPOSE.at = os.clock()
        Log(string.format("hit poses: %d players, %d not drawn on this screen, %d set so far", people, HITPOSE.hidden, HITPOSE.n))
    end
end
do
    local f = io.open((debug.getinfo(1, "S").source:match("^@(.*[\\/])") or ""):gsub("[Ss]cripts[\\/]$", "") .. "nohitpose.txt", "r")
    if f then f:close(); Log("hit poses: off (nohitpose.txt)")
    else
        OX.GameLoop(1000, function()
            if HITPOSE.err then return end
            local ok, err = pcall(HITPOSE.Tick)
            if not ok then HITPOSE.err = true; Log("hit poses ERROR: " .. tostring(err)) end
        end)
    end
end
-- END HITPOSE

-- WHAT DOES THE HOST SEND? (2026-12-26, owner's PC only: needs netcount.txt next to this mod.) Reads, changes nothing.
-- UE source: a hosting player sends every frame (NetDriver.cpp TickFlush); NetServerMaxTickRate only sets how many frames lie between
-- two checks of an object (rate / the object's own NetUpdateFrequency), so LOWERING it means MORE checks. The numbers that matter are
-- how many objects there are and how often each kind asks to be checked. Once per hosted match, a minute in, 40 objects per pass.
NETCOUNT = { from = 60, per = 40 }
function NETCOUNT.One(a, by)
    if not OX.Valid(a) or OX.Bool(OX.Prop(a, "bReplicates")) ~= true or tonumber(OX.Prop(a, "Role")) ~= 3 then return end
    local hz, dorm = tonumber(OX.Prop(a, "NetUpdateFrequency")) or 0, tonumber(OX.Prop(a, "NetDormancy")) or 0
    local k = OX.ClassName(a)
    local e = by[k] or { name = k, n = 0, hz = 0, asleep = 0 }
    by[k] = e
    e.n = e.n + 1
    if dorm >= 2 then e.asleep = e.asleep + 1 else e.hz = e.hz + math.min(hz, 60) end      -- 2 and up = asleep, not checked
end
function NETCOUNT.Report(by)
    local list, n, hz, asleep = {}, 0, 0, 0
    for _, e in pairs(by) do list[#list + 1] = e; n, hz, asleep = n + e.n, hz + e.hz, asleep + e.asleep end
    table.sort(list, function(a, b) if a.hz ~= b.hz then return a.hz > b.hz end return a.name < b.name end)
    Log(string.format("net count: %d sent objects, %d asleep, about %.0f checks a second at 60 FPS", n, asleep, hz))
    for i = 1, math.min(15, #list) do
        local e = list[i]
        Log(string.format("net count: %5.0f a second: %d x %s (%d asleep)", e.hz, e.n, e.name, e.asleep))
    end
end
function NETCOUNT.Tick()
    local gs = OX.GetGameState()
    if not OX.InMatch(gs) or not OX.IsHost(gs) then NETCOUNT.world, NETCOUNT.list = nil, nil return end
    local w = OX.Addr(gs)
    if NETCOUNT.world ~= w then NETCOUNT.world, NETCOUNT.at, NETCOUNT.list, NETCOUNT.done = w, os.clock(), nil, false end
    if NETCOUNT.done or os.clock() - NETCOUNT.at < NETCOUNT.from then return end
    if not NETCOUNT.list then
        local gsl, cls, got = StaticFindObject("/Script/Engine.Default__GameplayStatics"), StaticFindObject("/Script/Engine.Actor"), {}
        local pc = OX.LocalPC()
        if not OX.Valid(gsl) or not OX.Valid(cls) or not OX.Valid(pc) then NETCOUNT.done = true return end
        gsl:GetAllActorsOfClass(pc, cls, got)
        NETCOUNT.list, NETCOUNT.i, NETCOUNT.by = {}, 0, {}
        OX.EachObj(got, function(a) NETCOUNT.list[#NETCOUNT.list + 1] = a end)      -- now: the raw entries may point into memory that is gone next frame
        return
    end
    local part = {}
    for i = NETCOUNT.i + 1, math.min(NETCOUNT.i + NETCOUNT.per, #NETCOUNT.list) do part[#part + 1] = NETCOUNT.list[i] end
    NETCOUNT.i = NETCOUNT.i + NETCOUNT.per
    OX.EachObj(part, function(a) NETCOUNT.One(a, NETCOUNT.by) end)
    if NETCOUNT.i >= #NETCOUNT.list then NETCOUNT.done, NETCOUNT.list = true, nil; NETCOUNT.Report(NETCOUNT.by) end
end
do
    local f = io.open((debug.getinfo(1, "S").source:match("^@(.*[\\/])") or ""):gsub("[Ss]cripts[\\/]$", "") .. "netcount.txt", "r")
    if f then
        f:close(); Log("net count: on (netcount.txt), a minute into a match you host")
        OX.GameLoop(100, function()
            if NETCOUNT.err then return end
            local ok, err = pcall(NETCOUNT.Tick)
            if not ok then NETCOUNT.err, NETCOUNT.list = true, nil; Log("net count ERROR: " .. tostring(err)) end
        end)
    end
end
-- END NETCOUNT
