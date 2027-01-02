--[[
    OXCommon - shared helpers for OX mods (HostTools, MatchReporter, ...).
    Load with: local OX = require("OXCommon")
]]

-- 2026-12-08: optional. UEHelpers ships with a standard UE4SS install (Mods\shared), but not with every
-- UE4SS bundle; when it was missing this require killed OXCommon and with it every OX mod.
local UEH
do local ok, m = pcall(require, "UEHelpers"); if ok then UEH = m end end
local OX = {}

--------------------------------------------------------------------------------
-- LOOKUPS BY NAME (2026-12-17). On this game StaticFindObject has no index: it walks the objects one by one. A hit costs up to 10 ms,
-- a miss about 40 ms, and our mods ask in more than 100 places (the Big Shield tiles alone: 60 ms, 3-4 times a second). Every mod
-- that loads OXCommon gets this version instead:
--   /Script/...   the engine's own classes never unload: remembered for good
--   all others    the answer is remembered for 1 second, also "not there"; a load forgets the misses
-- OX.Finds counts what still had to be searched; the OXPerf minute line shows it.
--------------------------------------------------------------------------------
OX.Finds = { n = 0, ms = 0, worst = 0, path = "" }
do
    local raw, rawLoad = StaticFindObject, LoadAsset
    local forever, recent, count = {}, {}, 0
    local function alive(o)
        local ok, v = pcall(function() return o:IsValid() end)
        return ok and v == true
    end
    local function forget() recent, count = {}, 0 end
    if raw then
        _G.StaticFindObject = function(path, ...)
            if type(path) ~= "string" or select("#", ...) > 0 then return raw(path, ...) end
            local o = forever[path]
            if o ~= nil then
                if alive(o) then return o end
                forever[path] = nil
            end
            local t, r = os.clock(), recent[path]
            if r and t - r.t < 1 and (not r.hit or alive(r.o)) then return r.o end
            o = raw(path)
            local ms = (os.clock() - t) * 1000
            local F = OX.Finds
            F.n, F.ms = F.n + 1, F.ms + ms
            if ms > F.worst then F.worst, F.path = ms, path end
            local hit = o ~= nil and alive(o)
            if hit and path:sub(1, 8) == "/Script/" then forever[path] = o return o end
            if count > 300 then forget() end
            if not recent[path] then count = count + 1 end
            recent[path] = { o = o, hit = hit, t = os.clock() }
            return o
        end
    end
    if rawLoad then _G.LoadAsset = function(...) forget(); return rawLoad(...) end end
end

--------------------------------------------------------------------------------
-- Basics
--------------------------------------------------------------------------------
function OX.Logger(mod)
    return function(m) print("[" .. mod .. "] " .. tostring(m) .. "\n") end
end

--------------------------------------------------------------------------------
-- SHARED VALUES (2026-12-15): every mod runs in its own Lua state; UE4SS can pass small values between them. Used so ONE
-- mod reads chat / checks the world and the rest just read the answer. Pattern from sg2_core.lua in Splitgate Reborn
-- (github.com/Splitgate-Architects/Splitgate-Mods, MIT, (c) 2026 Daniel Klingel). Strings only.
--------------------------------------------------------------------------------
local SharedOK = nil
function OX.ShGet(k)
    local ok, v = pcall(function() return ModRef:GetSharedVariable(k) end)
    if ok and type(v) == "string" then return v end
    return nil
end
function OX.ShSet(k, v) return (pcall(function() ModRef:SetSharedVariable(k, v) end)) end
function OX.HasShared()
    if SharedOK == nil then
        OX.ShSet("OX_SELFTEST", "ok")
        SharedOK = OX.ShGet("OX_SELFTEST") == "ok"
        print("[OXCommon] " .. tostring(OX.PerfMod) .. ": shared values " .. (SharedOK and "ON" or "not available, each mod works alone") .. string.char(10))
    end
    return SharedOK
end

--------------------------------------------------------------------------------
-- Crash tracing: OX.Trace(mod, step) overwrites Mods/<mod>/trace.txt with the
-- current step + time. After a native crash the file shows what was running.
--------------------------------------------------------------------------------

function OX.Valid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

-- NULL-SAFE (2026-11-30, crash 03:40): UE4SS's GetClass / GetOuter / GetFName read the
-- object with NO null check (LuaUObject.hpp). On a wrapper holding nullptr they crash the
-- game with an access violation that pcall cannot catch (dump: GetClass lambda reading
-- 0x28 = ClassPrivate). IsValid is null-checked, so always ask it first.
function OX.IsCDO(o)
    if not OX.Valid(o) then return false end
    local ok, n = pcall(function() return o:GetFName():ToString() end)
    return ok and type(n) == "string" and n:sub(1, 9) == "Default__"
end

function OX.Str(v)
    if v == nil then return "" end
    if type(v) == "string" then return v end
    local ok, s = pcall(function() return v:ToString() end)
    return (ok and type(s) == "string") and s or ""
end

function OX.Prop(o, k)
    if o == nil then return nil end
    local ok, v = pcall(function() return o[k] end)
    if ok then return v end
    return nil
end

function OX.Call(o, fn, ...)
    local args = { ... }
    local ok, r = pcall(function() return o[fn](o, table.unpack(args)) end)
    if ok then return r end
    return nil
end

function OX.Addr(o)
    local ok, a = pcall(function() return o:GetAddress() end)
    return (ok and a) or 0
end

function OX.Trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
function OX.Lower(s) return string.lower(s or "") end
function OX.Bool(v) return v == true or v == 1 end

function OX.EachObj(arr, fn)
    if arr == nil then return end
    -- 2026-12-19 (friends: no zone wall, no zone on the map, no Big Shield - logs "0 map pieces, 0 sent by the host" on every
    -- map): an out-parameter array (GetAllActorsOfClass(pc, cls, got)) comes back as a plain Lua table, which has no :ForEach,
    -- so the pcall below swallowed the error and every BRX.ActorsOf list was empty on every PC. Plain tables are walked here.
    if type(arr) == "table" then
        for _, x in ipairs(arr) do
            local o = x
            if type(x) == "userdata" and not OX.Valid(x) then pcall(function() o = x:get() end) end
            if OX.Valid(o) then fn(o) end
        end
        return
    end
    pcall(function()
        arr:ForEach(function(_, elem)
            local o = elem:get()
            if OX.Valid(o) then fn(o) end
        end)
    end)
end

-- Hex of FUniqueNetIdRepl.ReplicationBytes ("" when the engine hasn't filled it).
function OX.IdHex(netid)
    if netid == nil then return "" end
    local parts = {}
    pcall(function()
        netid.ReplicationBytes:ForEach(function(_, b) table.insert(parts, string.format("%02x", b:get())) end)
    end)
    return table.concat(parts)
end

-- Directory of the calling mod (the folder that contains Scripts\).
function OX.ModDir()
    local src = (debug.getinfo(2, "S").source or ""):gsub("^@", ""):gsub("/", "\\")
    local scripts = src:match("^(.*\\)[^\\]+$") or ""
    return (scripts:gsub("[Ss]cripts\\?$", ""))
end

function OX.ClassName(o)
    if not OX.Valid(o) then return "" end
    local ok, n = pcall(function()
        local c = o:GetClass()
        if not OX.Valid(c) then return "" end
        return c:GetFName():ToString()
    end)
    return ok and n or ""
end

--------------------------------------------------------------------------------
-- World / game state
--------------------------------------------------------------------------------
-- PERF (2026-11-29): every FindAllOf walks ALL objects on the game thread. During a BR
-- map load the fallbacks below ran dozens of times a second across the mods and caused
-- 99 ms game-thread frames (user report: 2 FPS lows hosting a 2-player BR). Every
-- fallback scan is now rate-limited per key; between scans the last result is reused.
local ScanAt = {}
-- LOAD LAG (2026-11-29): while a map loads the normal lookups fail for a few seconds and
-- every mod fell back to a full search at once (6 mods x ~4 searches, right during the BR
-- load). A fallback key must now have been failing for GRACE seconds before it may scan;
-- the normal path recovers well before that, so loads see no searches at all.
local FailSince = {}
local GRACE = { pc = 8, gs = 8, pds = 8, chat_empty = 8 }
local function MayScan(key, every)
    local now = os.clock()
    if GRACE[key] then
        if not FailSince[key] then FailSince[key] = now return false end
        if now - FailSince[key] < GRACE[key] then return false end
    end
    if ScanAt[key] and now - ScanAt[key] < every then return false end
    ScanAt[key] = now
    return true
end
local function Recovered(key) FailSince[key] = nil end
OX.MayScan = MayScan

-- FindAllOf matches the EXACT class only, so list the concrete (often Blueprint)
-- class names too. Returns live, non-CDO instances, deduplicated.
function OX.FindAll(classNames)
    local out, seen = {}, {}
    for _, cls in ipairs(classNames) do
        local ok, list = pcall(FindAllOf, cls)
        if ok and list then
            for _, o in ipairs(list) do
                local a = OX.Addr(o)
                if a ~= 0 and not seen[a] and OX.Valid(o) and not OX.IsCDO(o) then
                    seen[a] = true; table.insert(out, o)
                end
            end
        end
    end
    return out
end

--------------------------------------------------------------------------------
-- Object access.
-- FindAllOf is unreliable on this build (UE4SS can't find FUObjectHashTables).
-- NotifyOnNewObject from two mods deadlocked the game (2026-11-28), so it is NOT used.
-- Instead: find UPortalWarsUIPlayerDataSubsystem once (OX.PDS).
-- It lives all session and links to GameLobbyVM, TextChatVM, PartyLobbyVM,
-- EndOfMatchVM; its Outer is the ULocalPlayer -> PlayerController -> World -> GameState.
--------------------------------------------------------------------------------
-- On-demand: every live (non-CDO) object whose class name contains any of the
-- given lowercase substrings. Walks all objects (short hitch) - use only on commands.
function OX.FindByClassSubstring(subs, allowInMatch)
    local out = {}
    if not allowInMatch and OX.InMatch() then
        print("[OXCommon] object scan skipped: in a live match (unsafe)\n")
        return out
    end
    pcall(function()
        ForEachUObject(function(obj)
            local cn = OX.ClassName(obj); local ok = cn ~= ""
            if ok and cn then
                local low = cn:lower()
                for _, sub in ipairs(subs) do
                    if low:find(sub, 1, true) then
                        if not OX.IsCDO(obj) then table.insert(out, { obj = obj, class = cn }) end
                        break
                    end
                end
            end
        end)
    end)
    return out
end

local PDSCache = nil
function OX.PDS()
    if OX.Valid(PDSCache) then Recovered("pds") return PDSCache end
    PDSCache = nil
    if not MayScan("pds", 10) then return nil end
    local ok, list = pcall(FindAllOf, "PortalWarsUIPlayerDataSubsystem")
    if ok and list then
        for _, o in ipairs(list) do if OX.Valid(o) and not OX.IsCDO(o) then PDSCache = o; return o end end
    end
    -- (2026-11-29) no automatic ForEachUObject fallback: full walks froze/crashed the game.
    -- FindAllOf above is retried every 10 s instead.
    return nil
end

OX.PC_CLASSES = { "BP_PlayerController_C", "PortalWarsPlayerController", "MainMenuPlayerController_BP_C" }

local function LocalPCRaw()
    local pds = OX.PDS()
    if pds then
        local lp = OX.Call(pds, "GetOuter")
        local pc = lp and OX.Prop(lp, "PlayerController")
        if OX.Valid(pc) then OX._pcFallback = nil Recovered("pc") return pc end
    end
    if OX.Valid(OX._pcFallback) then return OX._pcFallback end
    OX._pcFallback = nil
    if not MayScan("pc", 5) then return nil end
    for _, pc in ipairs(OX.FindAll(OX.PC_CLASSES)) do
        if OX.Call(pc, "IsLocalController") == true then OX._pcFallback = pc return pc end
    end
    return nil
end

-- PERF: every mod asks for the PC / game state several times per tick; each answer is a
-- chain of reflection calls. Reuse the answer for 0.3 s while the object is still valid.
local MemoPC, MemoPCAt = nil, -1
function OX.LocalPC()
    local now = os.clock()
    if now - MemoPCAt < 0.3 and OX.Valid(MemoPC) then return MemoPC end
    MemoPC, MemoPCAt = LocalPCRaw(), now
    return MemoPC
end

-- True only while the MAIN MENU is the live map. Asks the player link directly, no cache: the crash below hit on the
-- first frame after a map switch, when a 0.3 s old answer still said "menu".
function OX.InMenuNow()
    local pds = OX.PDS()
    local lp = pds and OX.Call(pds, "GetOuter")
    local pc = lp and OX.Prop(lp, "PlayerController")
    return OX.Valid(pc) and OX.Lower(OX.ClassName(pc)):find("menu", 1, true) ~= nil
end

function OX.LocalPS()
    local pc = OX.LocalPC()
    local ps = pc and OX.Prop(pc, "PlayerState")
    if OX.Valid(ps) then return ps end
    return nil
end

OX.GS_CLASSES = { "BP_GameState_C", "PortalWarsGameStateV2", "PortalWarsGameStateBaseV2",
                  "GF1047GameStateBase", "GameStateBase", "GameState" }

local function okGS(gs) return OX.Valid(gs) and not OX.IsCDO(gs) end

local GetGameStateRaw
local MemoGS, MemoGSAt = nil, -1
function OX.GetGameState()
    local now = os.clock()
    if now - MemoGSAt < 0.3 and (MemoGS == nil or okGS(MemoGS)) then return MemoGS end
    MemoGS, MemoGSAt = GetGameStateRaw(), now
    return MemoGS
end
GetGameStateRaw = function()
    local pc = OX.LocalPC()
    if pc then
        local gs = nil
        -- 1. UGameplayStatics::GetGameState(WorldContextObject) - reflected.
        pcall(function() gs = UEH.GetGameplayStatics():GetGameState(pc) end)
        if okGS(gs) then Recovered("gs") return gs end
        -- (No pc:GetWorld(): crashes on this build.)
        -- 3. Actor -> Level -> World.
        pcall(function()
            local lvl = OX.Valid(pc) and pc:GetOuter() or nil
            local world = OX.Valid(lvl) and lvl:GetOuter() or nil
            if OX.Valid(world) then gs = world.GameState end
        end)
        if okGS(gs) then Recovered("gs") return gs end
    end
    -- Fallback scan (map loading / no PC): reuse the last result, rescan at most every 5s.
    if okGS(OX._gsFallback) then return OX._gsFallback end
    OX._gsFallback = nil
    if not MayScan("gs", 5) then return nil end
    -- Prefer a non-menu game state with players.
    local best, bestScore = nil, -1
    local list = {}
    for _, o in ipairs(OX.FindAll(OX.GS_CLASSES)) do table.insert(list, o) end
    for _, gs in ipairs(list) do
        local score = 0
        if not OX.Lower(OX.ClassName(gs)):find("menu", 1, true) then score = score + 10 end
        local n = 0
        pcall(function() n = gs.PlayerArray:GetArrayNum() end)
        if n > 0 then score = score + 5 end
        if score > bestScore then best, bestScore = gs, score end
    end
    OX._gsFallback = best
    return best
end

-- True when the current world is a real match (not the main menu).
function OX.InMatch(gs)
    gs = gs or OX.GetGameState()
    if not gs then return false end
    if OX.Lower(OX.ClassName(gs)):find("menu", 1, true) then return false end
    local n = 0
    pcall(function() n = gs.PlayerArray:GetArrayNum() end)
    return n > 0
end

function OX.IsHost(gs)
    gs = gs or OX.GetGameState()
    if not gs then return false end
    if OX.Call(gs, "HasAuthority") == true then return true end
    if OX.Valid(OX.Prop(gs, "AuthorityGameMode")) then return true end
    return false
end

function OX.PlayerStates(gs)
    local out = {}
    gs = gs or OX.GetGameState()
    if not gs then return out end
    OX.EachObj(OX.Prop(gs, "PlayerArray"), function(ps) table.insert(out, ps) end)
    return out
end

function OX.PSName(ps)
    local n = OX.Str(OX.Prop(ps, "PlayerNamePrivate"))
    if n == "" then n = OX.Str(OX.Call(ps, "GetPlayerName")) end
    -- 2026-12-18: in some arena lobbies the game shows names as "[5] kup"; every OX list (skins, ratings, bans, pass) knows "kup".
    -- Only a number tag is taken off, so a real clan tag like "[OX] name" stays.
    local bare = n:match("^%[%d+%]%s*(.+)$")
    return bare or n
end

function OX.PSIsBot(ps) return OX.Bool(OX.Prop(ps, "bIsABot")) end

--------------------------------------------------------------------------------
-- Account ids from the game's own log. FUniqueNetIdRepl.ReplicationBytes is
-- empty on this build, but the host's PortalWars2.log records every connecting
-- player:  "Login request: ?Name=X?...?OnlinePlatform=PSN?OnlinePlatformId=N
--           userId: Epic:23 (EAS=[] EOS=[0002dbbb...])"
-- The EOS product user id is stable per account across renames and platforms.
--------------------------------------------------------------------------------
local LOG_PATH = (os.getenv("LOCALAPPDATA") or "") .. "/PortalWars2/Saved/Logs/PortalWars2.log"
local IdsByName = {}
local LogOffset, LastLogRead = 0, -100

local function UrlDecode(s)
    return (s:gsub("+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- 2026-12-15: the first read loaded the whole log (up to 8 MB) and split every line of it in one frame. Now at most
-- 512 KB per step, jumping straight to the login lines; a backlog continues a few frames later.
local LOG_STEP = 512 * 1024
local LogCatchUp = false
local function LoginLine(line)
    local name = line:match("[%?&]Name=([^%?%s]+)")
    local eos = line:match("EOS=%[(%x+)%]")
    if name and eos and eos ~= "" then
        name = UrlDecode(name)
        IdsByName[OX.Lower(name)] = {
            eos = eos, name = name,
            platform = line:match("OnlinePlatform=([%w_]+)") or "",
            platform_id = line:match("OnlinePlatformId=([%w_]+)") or "",
        }
    end
end
local function ScanLog(now)
    if not now and os.clock() - LastLogRead < 2 then return end
    LastLogRead = os.clock()
    local f = io.open(LOG_PATH, "rb")
    if not f then return end
    local size = f:seek("end")
    if size < LogOffset then LogOffset = 0 end
    f:seek("set", LogOffset)
    local chunk = f:read(LOG_STEP) or ""
    f:close()
    local lastNl = chunk:match(".*()\n")
    if not lastNl then
        if #chunk >= LOG_STEP then LogOffset = LogOffset + #chunk end      -- one giant line: skip it
        return
    end
    LogOffset = LogOffset + lastNl
    local pos = 1
    while true do
        local a = chunk:find("Login request:", pos, true)
        if not a or a > lastNl then break end
        local b = chunk:find("\n", a, true) or lastNl
        LoginLine(chunk:sub(a, b - 1))
        pos = b + 1
    end
    if LogOffset < size - 4096 and not LogCatchUp then
        LogCatchUp = true
        OX.Later(60, function() LogCatchUp = false; ScanLog(true) end)
    end
end
-- keeps the ids current, so a player's id is known before anything asks for it
-- 2026-12-16: opening the 7 MB log took ~10 ms and happened every 3 s while hosting (15-19 hitches a minute). A name we know is
-- answered from memory; an unknown one is looked up when it is first seen, then at most every 20 s.
-- 2026-12-16: only while hosting (nobody else needs the ids ahead of time), once a minute: each read is an 8-10 ms hitch
function OX.WatchLogins() OX.GameLoop(60000, function() if OX.InMatch() and OX.IsHost() then ScanLog() end end) end
local MissedAt = {}
local function FromLog(name)
    local k = OX.Lower(name or "")
    if not IdsByName[k] and os.clock() - (MissedAt[k] or -99) > 20 and os.clock() - LastLogRead >= 2 then
        MissedAt[k] = os.clock()
        ScanLog()
    end
    return IdsByName[k]
end

function OX.IdFromLog(name)
    local e = FromLog(name)
    return e and ("eos:" .. e.eos) or ""
end

function OX.PSId(ps)
    local id = OX.IdHex(OX.Prop(ps, "UniqueId"))
    if id ~= "" then return id end
    if OX.PSIsBot(ps) then return "" end
    return OX.IdFromLog(OX.PSName(ps))
end

function OX.PSTeam(ps)
    local t = nil
    pcall(function() t = ps.TeamID.TeamID end)
    return t
end

--------------------------------------------------------------------------------
-- Chat out: host broadcast via APortalWarsGameStateBaseV2::MulticastChatMessage
-- (same path BotChatter uses; visible to unmodded clients). Match only.
--------------------------------------------------------------------------------
local ChatTag = nil
local function GetChatTag()
    if ChatTag then return ChatTag end
    pcall(function()
        local cdo = StaticFindObject("/Script/PortalWarsUI.Default__PortalWarsUIChatHelpers")
        if OX.Valid(cdo) then
            local t = cdo:GetTextChatChannelTagFromChatType(2)  -- EOF1047ChatType::Lobby
            local name = OX.Str(t.TagName)
            if name ~= "" and name ~= "None" then ChatTag = t end
        end
    end)
    ChatTag = ChatTag or { TagName = FName("UI.Chat.Text.Channel.Lobby") }
    return ChatTag
end

-- Returns true if the message went to in-game chat.
function OX.Say(msg, log)
    if log then log(msg) end
    local gs = OX.GetGameState()
    if not OX.InMatch(gs) then return false end
    local ps = OX.LocalPS()
    if not ps then return false end
    local ok, err = pcall(function() gs:MulticastChatMessage(GetChatTag(), ps, FText("[OX] " .. msg)) end)
    if log then
        log("  chat send " .. (ok and "OK" or ("FAILED: " .. tostring(err))) .. " tag=" .. OX.Str(GetChatTag().TagName))
    end
    return ok
end

-- Host only: a chat line without the "[OX] " prefix (machine messages other OX clients read).
function OX.SayRaw(msg)
    local gs = OX.GetGameState()
    if not OX.InMatch(gs) then return false end
    local ps = OX.LocalPS()
    if not ps then return false end
    return (pcall(function() gs:MulticastChatMessage(GetChatTag(), ps, FText(msg)) end))
end

--------------------------------------------------------------------------------
-- Chat in: poll UPortalWarsUITextChatViewModel.ChatEntries for "!" commands.
-- handler(text, sender_name, is_local)
--------------------------------------------------------------------------------
-- Every live text chat view model (one per channel/widget: all, party, whisper...).
-- CRASH HARDENING (2026-11-30): the cache no longer keeps raw object pointers between
-- calls. Two identical UE4SS null-read crashes (02:39 loading, 03:13 menu ~10 min after a
-- match) fit a mod touching a chat VM the menu had freed. Each VM is remembered by its
-- object path and looked up fresh (StaticFindObject) on every call: a freed VM is simply
-- not found. VMs whose path can't be looked up fall back to the old raw-pointer check.
local ChatRefs = {}       -- { path = , addr = } or { raw = vm }
local ChatCache = {}      -- resolved this call only
local function PathOf(o)
    local full = ""
    pcall(function() full = o:GetFullName() end)
    return full:match("^%S+%s+(.+)$")
end
local function Remember(vms)
    -- PERF REVERT (2026-11-30 03:37): the path lookup made HostTools 1.5 -> 15 ms and OXComp
    -- 1.3 -> 7.7 ms per run - StaticFindObject by path is slow on this build (no hash tables).
    -- The crashes were the LoopAsync thread race (fixed in GameLoop v2), not stale VMs, so
    -- plain cached references are used again (dropped on every world change as before).
    if true then
        local refs = {}
        for _, vm in ipairs(vms) do table.insert(refs, { raw = vm }) end
        return refs
    end
    local refs, raw = {}, 0
    for _, vm in ipairs(vms) do
        local p, a = PathOf(vm), OX.Addr(vm)
        local back = nil
        if p then pcall(function() back = StaticFindObject(p) end) end
        if OX.Valid(back) and OX.Addr(back) == a then table.insert(refs, { path = p, addr = a })
        else table.insert(refs, { raw = vm }); raw = raw + 1 end
    end
    if raw > 0 and not OX._chatRawLogged then
        OX._chatRawLogged = true
        print(string.format("[OXCommon] chat: %d of %d view models can't be found by path; raw check used for those",
            raw, #vms) .. string.char(10))
    end
    return refs
end
local function Resolve()
    local out = {}
    for _, r in ipairs(ChatRefs) do
        if r.path then
            local o = nil
            pcall(function() o = StaticFindObject(r.path) end)
            if OX.Valid(o) and OX.Addr(o) == r.addr then table.insert(out, o) end
        elseif OX.Valid(r.raw) then
            table.insert(out, r.raw)
        end
    end
    return out
end
-- shared note from HostTools' settle scan: "<world addr> <extra chat models found by the walk>"
local function ChatNotePath()
    local src = debug.getinfo(1, "S").source or ""
    local dir = src:match("^@(.*[\\/])") or ""
    return dir .. "chat_scan.txt"
end
function OX.WriteChatScanNote(world, extra, linked)
    local f = io.open(ChatNotePath(), "w")
    if f then f:write(string.format("%d %d %d", world, extra, linked)); f:close() end
    print(string.format("[OXCommon] chat settle scan: %d extra chat model(s) beyond the player-data link (%d linked)%s",
        extra, linked, string.char(10)))
end
function OX.ChatScanNote()
    local f = io.open(ChatNotePath(), "r")
    if not f then return nil end
    local t = f:read("*l") or ""
    f:close()
    local w, e = t:match("^(%d+) (%d+)")
    if not w then return nil end
    return { world = tonumber(w), extra = tonumber(e) }
end

function OX.ChatVMs()
    -- drop everything on a world change BEFORE touching anything in it
    local gsNow = OX.GetGameState()
    local gaNow = gsNow and OX.Addr(gsNow) or 0
    if gaNow ~= 0 and gaNow ~= OX._chatCacheWorld then OX._chatCacheWorld = gaNow; ChatRefs = {} end
    local live = Resolve()
    ChatCache = live
    -- known chat VMs: only re-check the cheap PDS link; full scans at most every 60s
    local pds = OX.PDS()
    local pvm = pds and OX.Prop(pds, "TextChatVM")
    local need = #live == 0
    if not need then Recovered("chat_empty") end
    if OX.Valid(pvm) then
        local have = false
        for _, vm in ipairs(live) do if OX.Addr(vm) == OX.Addr(pvm) then have = true end end
        if not have then
            table.insert(ChatCache, pvm)
            for _, r in ipairs(Remember({ pvm })) do table.insert(ChatRefs, r) end
        end
    end
    -- a new world (match start / back to menu) can bring a new chat VM: allow one quick rescan
    local gs = OX.GetGameState()
    local ga = gs and OX.Addr(gs) or 0
    if ga ~= 0 and ga ~= OX._chatWorld then
        OX._chatWorld = ga
        ScanAt["chat"] = os.clock()               -- no scan while the map is still loading
        -- wait for the world to settle; each mod waits a different time (8-20 s) so their
        -- searches don't stack up in the same frames during the BR drop
        local stagger = 0
        for i = 1, #(OX.PerfMod or "") do stagger = stagger + OX.PerfMod:byte(i) end
        ScanAt["chat_world"] = os.clock() + 8 + (stagger % 7) * 2
        -- 2026-12-12: HostTools scans first (8 s); the others wait for its note, at most until this deadline
        if OX.PerfMod == "HostTools" then ScanAt["chat_world"] = os.clock() + 8 end
        ScanAt["chat_world_deadline"] = os.clock() + 40
    end
    local settleScan = false
    if ScanAt["chat_world"] and os.clock() >= ScanAt["chat_world"] then
        ScanAt["chat_world"] = nil
        ScanAt["chat"] = nil
        settleScan = true
        -- 2026-12-12 STUTTER: all 6 mods walked every object twice after each match start (6 hitches of
        -- 20-45 ms in the first 20 s). HostTools scans and notes whether the walk found any chat model the
        -- player-data link doesn't give; the others skip their walk when it found none (the usual case).
        if OX.PerfMod ~= "HostTools" then
            local note = OX.ChatScanNote()
            if note and note.world == ga and note.extra == 0 then
                settleScan = false
            elseif not note or note.world ~= ga then
                if os.clock() < (ScanAt["chat_world_deadline"] or 0) then
                    ScanAt["chat_world"] = os.clock() + 4             -- HostTools hasn't scanned this world yet
                    settleScan = false
                end
            end
        end
    end
    -- PERF (2026-11-30): the 60 s refresh below walked every object twice per mod; with
    -- 5 mods that was ~400 ms of stutter every minute in matches (log 02:55:32, 02:56:32 ...).
    -- In a match the chat VMs don't change after the settle scan, so: no periodic refresh.
    if not need and not settleScan and OX.InMatch(gs) then return ChatCache end
    -- PERF (2026-12-10, user: "a lot of stuttering"): in menus no chat VM is normal, and EACH of 6 mods walked
    -- every object twice every 10 s (+ every 60 s) - a 10-20 ms hitch every ~2 s. Now: 30 s / 180 s, and the
    -- player-data subsystem's own TextChatVM (no object walk) is used first.
    if not need and not settleScan and not MayScan("chat", 180) then return ChatCache end
    if need and not settleScan and not MayScan("chat_empty", 30) then return ChatCache end
    local out, seen = {}, {}
    local function add(vm)
        local a = OX.Addr(vm)
        if OX.Valid(vm) and not OX.IsCDO(vm) and a ~= 0 and not seen[a] then
            seen[a] = true; table.insert(out, vm)
        end
    end
    local pds = OX.PDS()
    if pds then add(OX.Prop(pds, "TextChatVM")) end
    -- 2026-12-25 (friends' logs: 43-60 ms at every match start and return to the lobby): 156 settle scans in all logs never found a
    -- chat the player-data link didn't give. With the link there, no walk; the note tells the other mods to skip theirs too.
    if #out > 0 and settleScan and OX.PerfMod == "HostTools" and ga ~= 0 then pcall(OX.WriteChatScanNote, ga, 0, #out) end
    if #out > 0 then                             -- found without walking objects
        ChatRefs = Remember(out)
        ChatCache = out
        return out
    end
    local before = #out
    local ok, list = pcall(FindAllOf, "PortalWarsUITextChatViewModel")
    if ok and list then for _, vm in ipairs(list) do add(vm) end end
    local ok2, subs = pcall(FindAllOf, "PortalWarsUIPlayerDataSubsystem")
    if ok2 and subs then
        for _, s in ipairs(subs) do if not OX.IsCDO(s) then add(OX.Prop(s, "TextChatVM")) end end
    end
    if settleScan and OX.PerfMod == "HostTools" and ga ~= 0 then pcall(OX.WriteChatScanNote, ga, #out - before, before) end
    ChatRefs = Remember(out)
    ChatCache = out
    return out
end

-- Entries already present when the poller first sees a VM are skipped, so an
-- old "!ban" in chat history doesn't re-run after a mod reload.
local function DirectChatPoller(handler)
    local seen = {}      -- entry key -> true
    local primed = {}    -- vm address -> true once its existing history was marked seen
    local counts = {}    -- vm address -> entry count at the last poll
    local function handle(e, first)
        if not OX.Valid(e) then return end
        local a = OX.Addr(e)
        local msg = OX.Trim(OX.Str(OX.Prop(e, "Message")))
        -- Entries can be recycled (same object, new text), so key on both.
        local key = tostring(a) .. "|" .. msg
        if a == 0 or seen[key] then return end
        seen[key] = true
        if first then return end
        if msg:sub(1, 1) == "/" then msg = "!" .. msg:sub(2) end
        if msg:find("The zone will close on this map", 1, true) then msg = "!oxzone ring" end      -- the host's wall is up
        -- 2026-12-25 !addzone: the start line, or any later circle line for somebody who joined in the middle
        -- 2026-12-29: the circle lines carry the time, so every OX player's own zone line can count down
        do
            local i, n, how, m, s = msg:match("^%[?O?X?%]?%s*Circle (%d+) of (%d+) (%a+) closing %D-(%d+):(%d%d)")
            if i and (how == "starts" or how == "is") then msg = string.format("!oxzone %s %s %s %d", how == "is" and "close" or "wait", i, n, tonumber(m) * 60 + tonumber(s)) end
        end
        if msg:find("^%[?O?X?%]?%s*Last circle %- it stays") then msg = "!oxzone last" end
        if msg:find("A closing zone is on this map", 1, true) or msg:find("^%[OX%] Circle %d of %d ") then msg = "!oxzone ring" end
        do  -- 2026-12-29: party mode news also goes on every OX player's screen (HostTools BRX.PartyRead)
            local p = msg:match("^%[OX%] (.+)$")
            if p then
                for _, f in ipairs({ "^.+ is the JUGGERNAUT %-", "^.+ has the BOMB! %d+ seconds", "^BOOM! ", "^.+ is worth %d+ points %-", "^.+ collected the bounty on .+: %+%d+$",
                    "^The bounty on .+ is gone$", "^.+ is on a streak of %d+ %-", "^Out of blood: ", "^SUPER VAMPIRE: now ", "^ROULETTE: ", "^SWITCHEROO in 5 seconds", "^[A-Z ]+ is ON[%.,]", "^[A-Z ]+ is off%.", "^[A-Z ]+ is over[:%.]", "^.+ wins [A-Z ]+ with %d+ points!" }) do
                    if p:find(f) then msg = "!oxparty line " .. p break end
                end
            end
        end
        do  -- 2026-12-20: the host's Big Shield card as a chat line (HostTools BRX.Share): "[OX] <name> carries N Big Shield ... #<y>"
            local who, y = msg:match("^(.-) carries %d+ Big Shield.-#(%d+)$")
            if who and y then msg = "!oxbig " .. y .. " " .. who end
        end
        -- 2026-12-25 (!addzone asks questions): while a mod waits for an answer, the player's own normal chat lines go to it.
        -- Our own "[OX] ..." lines come under the player's name too: never an answer.
        if OX.Answer and msg ~= "" and msg:sub(1, 1) ~= "!" and not msg:find("^%[OX%]") then
            local mine = OX.Bool(OX.Prop(e, "bSenderIsLocalPlayer"))
            if not mine then                             -- early in a match our own lines aren't marked yet (see below)
                local me = OX.LocalPS()
                local his = OX.Lower((OX.Str(OX.Prop(e, "SenderPlayerName")):gsub("^%s*%[%d+%]%s*", "")))
                mine = me ~= nil and his ~= "" and his == OX.Lower(OX.PSName(me))
            end
            if mine then
                local ok, err = pcall(OX.Answer, msg)
                if not ok then print("[OXCommon] answer error '" .. msg .. "': " .. tostring(err) .. string.char(10)) end
            end
            return
        end
        if msg:sub(1, 1) == "!" then
            msg = msg:gsub("^!%W+", "!")          -- "!@start", "!!start", "! start" (2026-12-16)
            print("[OXCommon] chat command seen: " .. msg .. string.char(10))
            local isLocal = OX.Bool(OX.Prop(e, "bSenderIsLocalPlayer"))
            local sender = OX.Str(OX.Prop(e, "SenderPlayerName"))
            -- 2026-12-19 (owner: "I tried the commands too, they didn't work"): the owner's !start and !swbus seconds after a match
            -- started did nothing, while !kill later in the same match ran. Early in a match the game doesn't flag our own lines
            -- as ours yet. Our own name on the line counts as ours too.
            if not isLocal and sender ~= "" then
                local me = OX.LocalPS()
                local mine = me and OX.Lower(OX.PSName(me)) or ""
                local his = OX.Lower((sender:gsub("^%s*%[%d+%]%s*", "")))
                if mine ~= "" and mine == his then
                    isLocal = true
                    print("[OXCommon] chat: '" .. msg .. "' counted as yours (the game hadn't marked it yet)" .. string.char(10))
                end
            end
            local ok, err = pcall(handler, msg, sender, isLocal)
            if not ok then print("[OXCommon] command error '" .. msg .. "': " .. tostring(err) .. string.char(10)) end
        end
    end
    local function at(entries, i)
        local ok, v = pcall(function() return entries[i] end)
        if not ok or v == nil then return nil end
        if type(v) == "userdata" or (type(v) == "table" and v.get) then
            local ok2, g = pcall(function() return v:get() end)
            if ok2 and g ~= nil then return g end
        end
        return v
    end
    local slowSaid = 0
    return function()
        local t0 = os.clock()
        local vms = OX.ChatVMs()
        local t1, how = os.clock(), {}
        for _, vm in ipairs(vms) do
            local entries = OX.Prop(vm, "ChatEntries")
            local va = OX.Addr(vm)
            if entries then
                local first = not primed[va]
                primed[va] = true
                local num = 0
                pcall(function() num = entries:GetArrayNum() end)
                local last = counts[va]
                counts[va] = num
                -- PERF: only look at what is new. Same count = at most the last 3 entries
                -- (a full chat recycles old entries); shrink or first poll = full walk.
                local from = nil
                if not first and last and num >= last and num > 0 then
                    from = (num > last) and (last + 1) or math.max(1, num - 2)
                end
                local okIdx = from ~= nil
                if okIdx then
                    for i = from, num do
                        local e = at(entries, i)
                        if e == nil then okIdx = false break end
                        handle(e, false)
                    end
                end
                if not okIdx then
                    pcall(function()
                        entries:ForEach(function(_, elem) handle(elem:get(), first) end)
                    end)
                end
                how[#how + 1] = string.format("%d entries %s", num, okIdx and ("from " .. from) or "all")
            end
        end
        -- 2026-12-17 match log: HostTools' chat reading took 9-36 ms every ~10 s. Say which part, at most 8 times.
        local t2 = os.clock()
        if t2 - t0 > 0.008 and slowSaid < 8 then
            slowSaid = slowSaid + 1
            print(string.format("[OXCommon] chat read slow: %.0f ms (finding the chat %.0f ms, reading %.0f ms: %s)%s",
                (t2 - t0) * 1000, (t1 - t0) * 1000, (t2 - t1) * 1000, table.concat(how, ", "), string.char(10)))
        end
    end
end

-- CHAT BUS (2026-12-15): six mods each read the chat list. Now one mod (HostTools; another takes over if it's silent
-- for 6 s) reads it and shares new "!" lines; the others only compare a counter.
local CHAT_RING, CHAT_OLD_S, CHAT_OWNER_S = 64, 15, 6
function OX.ChatPoller(handler)
    local me = tostring(OX.PerfMod)
    local direct, publish = nil, nil
    local lastSeq = nil
    local function seqNow() return tonumber(OX.ShGet("OX_CHAT_SEQ") or "") or 0 end
    local function newPublisher()       -- fresh on every claim: existing history is skipped, so nothing runs twice
        return DirectChatPoller(function(msg, sender, isLocal)
            local n = seqNow() + 1
            OX.ShSet("OX_CHAT_" .. (n % CHAT_RING), string.format("%d\1%.2f\1%d\1%s\1%s", n, os.clock(), isLocal and 1 or 0, sender, msg))
            OX.ShSet("OX_CHAT_SEQ", tostring(n))
        end)
    end
    return function()
        if not OX.HasShared() then
            direct = direct or DirectChatPoller(handler)
            return direct()
        end
        local now = os.clock()
        local owner, beat = (OX.ShGet("OX_CHAT_OWNER") or ""):match("^(.-)|([%d%.]+)$")
        local stale = not owner or now - (tonumber(beat) or 0) > CHAT_OWNER_S
        if owner ~= me or not publish then
            publish = nil
            if stale or me == "HostTools" then
                publish = newPublisher()
                print("[OXCommon] chat: " .. me .. " reads chat for all OX mods" .. string.char(10))
            end
        end
        if lastSeq == nil then lastSeq = seqNow() end
        if publish then
            OX.ShSet("OX_CHAT_OWNER", string.format("%s|%.2f", me, now))
            publish()
        end
        local n = seqNow()
        if n == lastSeq then return end
        local from = math.max(lastSeq + 1, n - CHAT_RING + 1)
        lastSeq = n
        for i = from, n do
            local id, at, isLocal, sender, msg = (OX.ShGet("OX_CHAT_" .. (i % CHAT_RING)) or ""):match("^(%d+)\1([%d%.]+)\1(%d)\1(.-)\1(.*)$")
            if tonumber(id) == i and now - tonumber(at) < CHAT_OLD_S then
                local ok, err = pcall(handler, msg, sender, isLocal == "1")
                if not ok then print("[OXCommon] command error '" .. msg .. "': " .. tostring(err) .. string.char(10)) end
            end
        end
    end
end

-- One-shot diagnostic of what the mods can see. Returns lines.
function OX.Diagnose()
    local L = {}
    local function add(s) table.insert(L, s) end
    local gs = OX.GetGameState()
    add("gamestate=" .. (gs and OX.ClassName(gs) or "none") .. " inMatch=" .. tostring(OX.InMatch(gs)) ..
        " host=" .. tostring(OX.IsHost(gs)) .. " players=" .. #OX.PlayerStates(gs))
    local lps = OX.LocalPS()
    add("localPS=" .. (lps and OX.PSName(lps) or "none"))
    local vms = OX.ChatVMs()
    add("chatVMs=" .. #vms)
    for i, vm in ipairs(vms) do
        local entries = OX.Prop(vm, "ChatEntries")
        local n = 0
        pcall(function() n = entries:GetArrayNum() end)
        local lastMsg, lastLocal = "", nil
        pcall(function()
            entries:ForEach(function(_, elem)
                local e = elem:get()
                lastMsg = OX.Str(OX.Prop(e, "Message"))
                lastLocal = OX.Prop(e, "bSenderIsLocalPlayer")
            end)
        end)
        add(string.format("  chat[%d] %s entries=%d last='%s' lastIsLocal=%s", i, OX.Str(OX.Call(vm, "GetFName")), n,
            lastMsg, tostring(lastLocal)))
    end
    local pds = OX.PDS()
    add("  pds=" .. tostring(pds ~= nil) .. " localPC=" .. OX.ClassName(OX.LocalPC()))
    for _, vm in ipairs({ pds and OX.Prop(pds, "GameLobbyVM") }) do
        add("  lobbyvm " .. OX.Str(OX.Call(vm, "GetFName")) .. " PlayerCount=" .. tostring(OX.Prop(vm, "PlayerCount")) ..
            " hasLocal=" .. tostring(OX.Valid(OX.Prop(vm, "LocalLobbyPlayer"))))
    end
    return L
end

-- Resolve a typed name against a list of {name=...}: exact, then unique substring.
function OX.Resolve(list, query)
    local q = OX.Lower(OX.Trim(query))
    if q == "" then return nil, "no name given" end
    for _, p in ipairs(list) do if OX.Lower(p.name) == q then return p end end
    local hits = {}
    for _, p in ipairs(list) do
        if OX.Lower(p.name):find(q, 1, true) then table.insert(hits, p) end
    end
    if #hits == 1 then return hits[1] end
    if #hits == 0 then return nil, "no player matches '" .. query .. "'" end
    local names = {}
    for _, p in ipairs(hits) do table.insert(names, p.name) end
    return nil, "'" .. query .. "' matches: " .. table.concat(names, ", ")
end

-- "!cmd a b c" where a may be a multi-word name: tries the longest prefix that resolves.
function OX.ResolveArgs(list, rest)
    local words = {}
    for w in (rest or ""):gmatch("%S+") do table.insert(words, w) end
    local firstErr
    for n = #words, 1, -1 do
        local p, err = OX.Resolve(list, table.concat(words, " ", 1, n))
        if p then return p, table.concat(words, " ", n + 1) end
        firstErr = firstErr or err
    end
    return nil, nil, firstErr or "no name given"
end

--------------------------------------------------------------------------------
-- JSON encode (for match files)
--------------------------------------------------------------------------------
function OX.Json(v, ind)
    ind = ind or ""
    local t = type(v)
    if t == "string" then
        return '"' .. v:gsub('[%c"\\]', function(c)
            local m = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
            return m[c] or string.format("\\u%04x", c:byte())
        end) .. '"'
    elseif t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        if v == math.floor(v) and math.abs(v) < 2^53 then return string.format("%d", v) end
        return string.format("%.4f", v)
    elseif t == "boolean" then return tostring(v)
    elseif t == "table" then
        local n2 = ind .. "  "
        if #v > 0 then
            local out = {}
            for _, x in ipairs(v) do table.insert(out, n2 .. OX.Json(x, n2)) end
            return "[\n" .. table.concat(out, ",\n") .. "\n" .. ind .. "]"
        end
        local keys = {}
        for k in pairs(v) do table.insert(keys, tostring(k)) end
        if #keys == 0 then return "{}" end
        table.sort(keys)
        local out = {}
        for _, k in ipairs(keys) do table.insert(out, n2 .. OX.Json(k) .. ": " .. OX.Json(v[k], n2)) end
        return "{\n" .. table.concat(out, ",\n") .. "\n" .. ind .. "}"
    end
    return "null"
end

--------------------------------------------------------------------------------
-- PERF METER (2026-11-29): times every game-thread callback this mod runs (loops,
-- keybinds) by wrapping ExecuteInGameThread for the mod that required OXCommon.
-- Every 60 s: one log line per mod if it cost anything noticeable. Single runs
-- over 8 ms are logged at once (max 1 per 10 s) so spikes show up with a name.
--------------------------------------------------------------------------------
do
    local mod = "?"
    for lvl = 2, 8 do
        local info = debug.getinfo(lvl, "S")
        local src = info and info.source or ""
        local name = src:gsub(string.char(92), "/"):match("/Mods/([^/]+)/[Ss]cripts/")
        if name then mod = name break end
    end
    OX.PerfMod = mod
    local P = { n = 0, total = 0, max = 0, since = os.clock(), spikeAt = -100, spikes = 0, where = {} }
    OX.Perf = P
    -- 2026-12-09: spikes name the loop (the line it is defined on) and are counted per minute,
    -- so a stutter can be traced to one loop instead of a whole mod
    local function record(dt, fn)
        P.n = P.n + 1; P.total = P.total + dt
        if dt > P.max then P.max = dt end
        local now = os.clock()
        if dt > 0.008 then
            P.spikes = P.spikes + 1
            local at = "?"
            if type(fn) == "function" then
                local i = debug.getinfo(fn, "S")
                if i then at = "line " .. tostring(i.linedefined) end
            end
            P.where[at] = (P.where[at] or 0) + 1
            if now - P.spikeAt > 10 then
                P.spikeAt = now
                print(string.format("[OXPerf] %s spike: %.1f ms on the game thread (%s)\n", mod, dt * 1000, at))
            end
        end
        if now - P.since >= 60 then
            local secs = now - P.since
            local busy = P.total / secs * 100
            local F = OX.Finds
            if F.ms > 20 then
                print(string.format("[OXPerf] %s: %d object searches, %.0f ms, worst %.0f ms (%s)\n", mod, F.n, F.ms, F.worst, F.path))
            end
            OX.Finds = { n = 0, ms = 0, worst = 0, path = "" }
            if P.max > 0.002 or busy > 0.2 then
                local w = {}
                for k, v in pairs(P.where) do w[#w + 1] = k .. " x" .. v end
                print(string.format("[OXPerf] %s: %d runs, avg %.2f ms, max %.1f ms, %.2f%% of the game thread, %d spikes over 8 ms (%s), memory %.1f MB\n",
                    mod, P.n, P.total / math.max(1, P.n) * 1000, P.max * 1000, busy, P.spikes, table.concat(w, ", "), collectgarbage("count") / 1024))
            end
            P.n, P.total, P.max, P.since, P.spikes, P.where = 0, 0, 0, now, 0, {}
        end
    end
    -- times one game-thread run and leaves a menu breadcrumb first. MENU CRASH BREADCRUMBS
    -- (2026-11-30, cheap): in the menu the mod is named before each callback so a crash
    -- leaves "[OXCrumb] <mod>" last in UE4SS.log; the in-match check runs at most once a second.
    function OX._Timed(fn, ...)
        if mod ~= "?" then
            local cnow = os.clock()
            if cnow - (OX._crumbAt or -10) >= 1 then
                OX._crumbAt = cnow
                local okm, inm = pcall(OX.InMatch)
                -- 2026-12-16: this ran all the time in the menu, ~100 lines a second from all mods together. The crashes it was
                -- made for happen while a map changes, so only the first 20 s of a new world are marked.
                local okw, w = pcall(function() return OX.Addr(OX.GetGameState()) end)
                if okw and w ~= OX._crumbWorld then OX._crumbWorld, OX._crumbTill = w, cnow + 20 end
                OX._crumbOn = okm and inm == false and cnow < (OX._crumbTill or 0)
            end
            -- 2026-12-20 (Dubl's Send log: 2749 of these in 10 s pushed the whole match out of the log): at most 4 a second per mod
            if OX._crumbOn and os.clock() - (OX._crumbPrinted or -1) >= 0.25 then
                OX._crumbPrinted = os.clock()
                print("[OXCrumb] " .. mod .. string.char(10))
            end
        end
        local t0 = os.clock()
        local ok, err = pcall(fn, ...)
        record(os.clock() - t0, fn)
        if not ok then error(err, 0) end
    end
    local raw = ExecuteInGameThread
    if type(raw) == "function" and mod ~= "?" then
        ExecuteInGameThread = function(fn, ...)
            return raw(function(...) OX._Timed(fn, ...) end, ...)
        end
    end
end


--------------------------------------------------------------------------------
-- GAME LOOP (2026-11-30). Every OX mod loop goes through here.
-- v2 - THREAD SAFETY. UE4SS v4.0.0 runs LoopAsync callbacks on a separate OS thread
-- inside the SAME Lua state as the game thread (LuaMod.cpp: m_async_lua = lua.new_thread(),
-- "until we switch to lua_newstate"). Lua is not thread-safe: an async tick running while a
-- game-thread job runs corrupts the Lua heap. Symbolized dumps (UE4SS v4.0.0 PDB) showed
-- exactly that: a NULL userdata in the AActor __gc (02:39, 03:13) and a broken userdata in
-- __index (03:26), plus the "Ref was not function" errors. LoopInGameThreadWithDelay runs
-- the callback ON the game thread from the engine tick, so no Lua ever runs on two threads.
-- v1 (kept as fallback only): LoopAsync + at most one waiting ExecuteInGameThread job.
--------------------------------------------------------------------------------
-- WORLD GATE (2026-12-12, two crashes on map changes: leaving a hosted match, then loading into the next pregame;
-- LeaderboardUI's menu loop was the last mod running). While there is no game state, and for 4 s after it changes
-- (a new world), mod loops skip their tick so nothing touches a world that is being torn down or built.
-- 2026-12-15: ONE answer for all mods ("address|last confirmed|closed until"). Whoever finds it older than 0.25 s checks
-- again. A mod that can't see the game state never closes the gate for the others unless nobody has seen it for 1 s.
local WORLD_SETTLE_S = 4
local World = { raw = nil, addr = 0, at = -10, untl = 0, mine = 0, try = -10 }
local function WorldRead()
    if not OX.HasShared() then return end
    local raw = OX.ShGet("OX_WORLD")
    if not raw or raw == World.raw then return end
    local a, at, untl = raw:match("^(%d+)|([%-%d%.]+)|([%-%d%.]+)$")
    if a then World.raw, World.addr, World.at, World.untl = raw, math.tointeger(tonumber(a)) or 0, tonumber(at), tonumber(untl) end
end
local function WorldWrite(addr, at, untl)
    World.addr, World.at, World.untl = addr, at, untl
    if OX.HasShared() then
        World.raw = string.format("%d|%.3f|%.3f", addr, at, untl)
        OX.ShSet("OX_WORLD", World.raw)
    end
end
-- forget objects that belong to the old world WITHOUT touching them (even IsValid on a freed object can crash)
local function ForgetWorld()
    MemoPC, MemoPCAt, MemoGS, MemoGSAt = nil, -1, nil, -1
    OX._pcFallback, OX._gsFallback = nil, nil
end
function OX.WorldReady()
    local now = os.clock()
    WorldRead()
    if World.addr == 0 or now - World.at >= 0.25 then
        if now - World.try >= 0.25 then
            World.try = now
            local gs = nil
            pcall(function() gs = OX.GetGameState() end)
            local a = gs and OX.Addr(gs) or 0
            if a ~= 0 then WorldWrite(a, now, a ~= World.addr and now + WORLD_SETTLE_S or World.untl)
            elseif World.addr ~= 0 and now - World.at > 1 then WorldWrite(0, now, 0) end
        end
    end
    if World.addr ~= World.mine then World.mine = World.addr; ForgetWorld() end
    return World.addr ~= 0 and now >= World.untl
end

function OX.GameLoop(ms, fn)
    if type(LoopInGameThreadWithDelay) == "function" then
        local ok, err = pcall(LoopInGameThreadWithDelay, math.max(1, math.floor(ms)), function()
            if not OX.WorldReady() then return end
            local okr, e = pcall(OX._Timed or pcall, fn)
            if not okr then print("[OXCommon] loop error: " .. tostring(e) .. string.char(10)) end
        end)
        if ok then
            if not OX._loopModeLogged then
                OX._loopModeLogged = true
                print("[OXCommon] " .. tostring(OX.PerfMod) .. ": loops run on the game thread (LoopInGameThreadWithDelay)" .. string.char(10))
            end
            return
        end
        print("[OXCommon] LoopInGameThreadWithDelay failed (" .. tostring(err) .. "), using LoopAsync" .. string.char(10))
    end
    local pending, since = false, 0
    local function run()
        pending = false
        if not OX.WorldReady() then return end
        fn()
    end
    LoopAsync(ms, function()
        if pending and os.time() - since < 60 then return false end
        pending, since = true, os.time()
        ExecuteInGameThread(run)
        return false
    end)
end

-- One-shot delayed job on the game thread (replaces ExecuteWithDelay, which runs its
-- callback on the async thread - same thread-safety problem as LoopAsync).
function OX.Later(ms, fn)
    if type(ExecuteInGameThreadWithDelay) == "function" then
        local ok = pcall(ExecuteInGameThreadWithDelay, math.max(1, math.floor(ms)), function()
            pcall(OX._Timed or pcall, fn)
        end)
        if ok then return end
    end
    ExecuteWithDelay(ms, function() ExecuteInGameThread(fn) end)
end

return OX
