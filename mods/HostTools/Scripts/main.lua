--[[
    HostTools - ban / kick for Splitgate: Arena Reloaded (P2P) hosts. Part of OX.

    Pre-game lobby (you are lobby leader):
      UPortalWarsUIGameLobbyViewModel.KickPlayer(LobbyPlayerVM)
    In a match (you are host / server):
      bots   -> destroy the bot's AIController + pawn (removes its PlayerState)
      humans -> ClientWasKicked + ClientReturnToMainMenuWithTextReason, then destroy
                their PlayerController on the server (same as AGameSession::KickPlayer)

    Commands (type in chat; only YOUR messages are obeyed):
      !players  !kick <name>  !ban <name> [reason]  !unban <name|id>  !banlist
    Ctrl+F6 reloads banlist.txt.
]]

local OX = require("OXCommon")
local Log = OX.Logger("HostTools")
local MOD_DIR = OX.ModDir()
local BANLIST_PATH = MOD_DIR .. "banlist.txt"
-- 2026-12-10: the shared OX ban list, downloaded from the OX brain by OXBrain's helper (name | reason | expires).
-- Read-only here: never written to banlist.txt, never removed with !unban.
local SHARED_BANS_PATH = (MOD_DIR:gsub("HostTools\\?$", "")) .. "OXBrain\\bans.txt"
local SharedText = nil
local POLL_MS = 1000
local KICK_RETRY_S = 5

local function Say(msg) OX.Say(msg, Log) end

--------------------------------------------------------------------------------
-- Ban list: id | name | reason | date
--------------------------------------------------------------------------------
local Bans = {}

local function LoadBans()
    Bans = {}
    local f = io.open(BANLIST_PATH, "r")
    if not f then return end
    for line in f:lines() do
        local l = OX.Trim(line)
        if l ~= "" and l:sub(1, 1) ~= "#" then
            local cols = {}
            for c in (l .. "|"):gmatch("([^|]*)|") do table.insert(cols, OX.Trim(c)) end
            if #cols >= 2 then
                table.insert(Bans, { id = cols[1], name = cols[2], reason = cols[3] or "", date = cols[4] or "" })
            end
        end
    end
    f:close()
    local sf = io.open(SHARED_BANS_PATH, "r")
    SharedText = sf and (sf:read("*a") or "") or ""
    if sf then sf:close() end
    local shared = 0
    for line in (SharedText .. "\n"):gmatch("([^\n]*)\n") do
        local l = OX.Trim(line)
        if l ~= "" and l:sub(1, 1) ~= "#" then
            local cols = {}
            for c in (l .. "|"):gmatch("([^|]*)|") do table.insert(cols, OX.Trim(c)) end
            local dup = false
            for _, b in ipairs(Bans) do if OX.Lower(b.name) == OX.Lower(cols[1]) then dup = true end end
            if cols[1] ~= "" and not dup then
                table.insert(Bans, { id = "", name = cols[1], reason = cols[2] or "", date = cols[3] or "", shared = true })
                shared = shared + 1
            end
        end
    end
    Log("Loaded " .. #Bans .. " ban(s)" .. (shared > 0 and (" (" .. shared .. " from the shared OX list)") or "") .. ".")
end

-- re-read only when OXBrain's helper changed the shared list (one small file, once a minute)
local function RefreshSharedBans()
    local sf = io.open(SHARED_BANS_PATH, "r")
    local text = sf and (sf:read("*a") or "") or ""
    if sf then sf:close() end
    if text ~= SharedText then LoadBans() end
end

local function SaveBans()
    local f = io.open(BANLIST_PATH, "w")
    if not f then Log("ERROR: cannot write " .. BANLIST_PATH); return end
    f:write("# HostTools ban list. One ban per line:  id | name | reason | date\n")
    f:write("# id blank = name-only ban (bots, or players whose id wasn't readable).\n")
    f:write("# Edit while the game is closed, or press Ctrl+F6 in game to reload after editing.\n")
    for _, b in ipairs(Bans) do
        if not b.shared then f:write(string.format("%s | %s | %s | %s\n", b.id, b.name, b.reason, b.date)) end
    end
    f:close()
end

local function FindBan(id, name)
    for i, b in ipairs(Bans) do
        if b.id ~= "" and id ~= "" and b.id == id then return b, i end
        if b.name ~= "" and OX.Lower(b.name) == OX.Lower(name) and (b.id == "" or id == "") then return b, i end
    end
    return nil
end

local function KeyOf(p) return (p.id ~= "" and p.id) or ("name:" .. OX.Lower(p.name)) end

--------------------------------------------------------------------------------
-- Lobby side
--------------------------------------------------------------------------------
local function GetLobbyVM()
    local pds = OX.PDS()
    local vm = pds and OX.Prop(pds, "GameLobbyVM")
    if OX.Valid(vm) and not OX.IsCDO(vm) then return vm end
    return nil
end

local function IsLobbyLeader(vm)
    return OX.Bool(OX.Prop(OX.Prop(vm, "LocalLobbyPlayer"), "bIsLobbyLeader"))
end

local function LobbyPlayers(vm)
    local seen, out = {}, {}
    local function addTeam(team)
        if not OX.Valid(team) then return end
        OX.EachObj(OX.Prop(team, "Players"), function(lp)
            local a = OX.Addr(lp)
            if seen[a] then return end
            seen[a] = true
            local pvm = OX.Prop(lp, "PlayerVM")
            local name = OX.Str(OX.Prop(pvm, "UserName"))
            if name == "" then name = OX.Str(OX.Prop(pvm, "PlatformUserName")) end
            local id = OX.IdHex(OX.Prop(lp, "AccountId"))
            if id == "" then id = OX.IdHex(OX.Prop(pvm, "AccountId")) end
            if id == "" and not OX.Bool(OX.Prop(pvm, "bIsABot")) then id = OX.IdFromLog(name) end
            table.insert(out, {
                where = "lobby", vm = lp, name = name, id = id,
                bot = OX.Bool(OX.Prop(pvm, "bIsABot")),
                is_local = OX.Bool(OX.Prop(pvm, "bIsLocalPlayer")),
                leader = OX.Bool(OX.Prop(lp, "bIsLobbyLeader")),
            })
        end)
    end
    OX.EachObj(OX.Prop(vm, "Teams"), addTeam)
    addTeam(OX.Prop(vm, "Spectators"))
    addTeam(OX.Prop(vm, "FFATeam"))
    return out
end

--------------------------------------------------------------------------------
-- Match side
--------------------------------------------------------------------------------
-- PERF (2026-11-30): name / account id / bot flag don't change during a match, but were
-- re-read for all 24 players every second (6-8 ms per tick with a ban list, log 04:16-04:18).
-- Cached per player-state address for the match; new players are read when they appear,
-- humans without an id yet are retried every 10 s.
local PInfo, PInfoWorld = {}, 0
local function MatchPlayers(gs)
    local ga = OX.Addr(gs)
    if ga ~= PInfoWorld then PInfo, PInfoWorld = {}, ga end
    local localAddr = OX.Addr(OX.LocalPS())
    local now = os.clock()
    local out = {}
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local a = OX.Addr(ps)
        local info = PInfo[a]
        -- 2026-12-10: players with no account id were re-read every 10 s for the whole match (a 10-14 ms hitch
        -- every 10 s in BR). Now at most 3 re-reads, 10 s apart; most of them simply never have an id.
        local retry = info and (info.tries or 0) < 3 and ((info.id == "" and not info.bot and now - info.at > 10) or info.name == "")
        if not info or retry then
            info = { name = OX.PSName(ps), id = OX.PSId(ps), bot = OX.PSIsBot(ps), at = now, tries = info and (info.tries or 0) + 1 or 0 }
            PInfo[a] = info
        end
        table.insert(out, {
            where = "match", ps = ps, name = info.name, id = info.id,
            bot = info.bot, is_local = a == localAddr, leader = a == localAddr,
        })
    end
    return out
end

local MadeSpawner = { world = 0, comp = nil }     -- see CreateBotSpawner
local function BotSpawner()
    local gs = OX.GetGameState()
    if not gs then return nil end
    local comp = nil
    pcall(function()
        local cdo = StaticFindObject("/Script/AIFramework1047.Default__AIF1047BotSpawningComponent")
        comp = cdo:FindBotSpawningComponent(gs, false)
    end)
    if OX.Valid(comp) then return comp end
    if MadeSpawner.comp and MadeSpawner.world == OX.Addr(gs) and OX.Valid(MadeSpawner.comp) then return MadeSpawner.comp end
    return nil
end

-- BOTS IN A MATCH THAT STARTED WITHOUT THEM (2026-12-15): there is no bot spawner then, so !addbot couldn't work.
-- Creates the game's own spawner on the game state. Steps and checks follow host_state.lua / host_controls.lua in SGL
-- (github.com/SGLifers/SGL, MIT, (c) 2026 SGLifers). Only on an explicit !addbot by the host, never retried by itself.
local function CreateBotSpawner(count)
    local gs = OX.GetGameState()
    if not gs then return nil, "no match" end
    local phase = OX.Lower(OX.Str(OX.Prop(OX.Prop(gs, "CurrentExperienceBlock"), "TagName")))
    if phase:find("postgame", 1, true) then return nil, "the match is over" end
    local options = {}
    OX.EachObj(OX.Prop(OX.Prop(gs, "OptionContainer"), "Options"), function(o)
        if OX.ClassName(o):find("GameOptions_BotSpawning", 1, true) then table.insert(options, o) end
    end)
    if #options == 0 then return nil, "this mode has no bot settings" end
    local cls = StaticFindObject("/Game/GameModes/Components/BP_BotSpawner.BP_BotSpawner_C")
    if not OX.Valid(cls) then return nil, "the game hasn't loaded its bot spawner in this mode" end
    local at = OX.Call(gs, "GetTransform")
    if at == nil then return nil, "no transform" end
    for _, o in ipairs(options) do
        pcall(function() o.bEnabled = 1 end)
        pcall(function() o.bSpawnCustomAmountOfBots = 1 end)
        pcall(function() o.MaxBots = count end)
    end
    local comp = OX.Call(gs, "AddComponentByClass", cls, true, at, false)
    if not OX.Valid(comp) then return nil, "the game refused" end
    MadeSpawner.world, MadeSpawner.comp = OX.Addr(gs), comp
    pcall(function() comp.bEnableAI = true end)
    Log("bots: created a bot spawner for this match (" .. #options .. " option set(s))")
    return comp
end

local function FindBotController(ps)
    local target = OX.Addr(ps)
    -- 1. Pawn -> Controller (bot is alive)
    local pawn = OX.Prop(ps, "PawnPrivate")
    local c = OX.Valid(pawn) and OX.Prop(pawn, "Controller") or nil
    if OX.Valid(c) and OX.Addr(OX.Prop(c, "PlayerState")) == target then return c, "pawn" end
    -- 2. Owner
    local owner = OX.Call(ps, "GetOwner")
    if OX.Valid(owner) and OX.Addr(OX.Prop(owner, "PlayerState")) == target then return owner, "owner" end
    -- 3. Bot spawner's list
    local comp = BotSpawner()
    if comp then
        local found = nil
        OX.EachObj(OX.Prop(comp, "SpawnedBotList"), function(bc)
            if not found and OX.Addr(OX.Prop(bc, "PlayerState")) == target then found = bc end
        end)
        if found then return found, "spawner" end
    end
    Log("FindBotController: pawn=" .. tostring(OX.Valid(pawn)) .. " owner=" .. OX.ClassName(owner) ..
        " spawner=" .. tostring(comp ~= nil))
    return nil
end

local function FindHumanController(ps)
    local pc = OX.Call(ps, "GetPlayerController")
    if OX.Valid(pc) then return pc end
    local target = OX.Addr(ps)
    local list = OX.Get("pc")
    for _, o in ipairs(OX.FindAll(OX.PC_CLASSES)) do table.insert(list, o) end
    for _, c in ipairs(list) do
        if OX.Addr(OX.Prop(c, "PlayerState")) == target then return c end
    end
    return nil
end

local function DestroyActor(a)
    if OX.Valid(a) then pcall(function() a:K2_DestroyActor() end) end
end

-- Kill the pawn through the game's own death path (AGF1047Character::Kill) so
-- modes count the elimination (BR can end, team wipes register).
local function KillPawn(pawn)
    if not OX.Valid(pawn) then return false end
    local ok = pcall(function() pawn:Kill(nil) end)
    return ok
end

local function Later(ms, fn)
    OX.Later(ms, fn)   -- game thread only (ExecuteWithDelay runs on the async thread)
end

--------------------------------------------------------------------------------
-- Kick (either side)
--------------------------------------------------------------------------------
local LastKick = {}
local Pending = {}   -- lowercase bot name -> reason; kicked once the match leaves pre-game

-- Respawn phases: the pre-game AND the BR map selector (choosing where to land). The
-- selector is not tagged "PreGame" (2026-11-30: a banned bot was killed every 5 s there
-- and respawned every time), so for a BR also wait for the drop sequence to start -
-- the same signal OXComp uses (PortalWarsHangmanSequenceComponent.SequenceIndex >= 1).
local SEQ_CLASS = nil
local function InPreGame()
    local gs = OX.GetGameState()
    local tag = OX.Str(OX.Prop(OX.Prop(gs, "CurrentExperienceBlock"), "TagName"))
    if OX.Lower(tag):find("pregame", 1, true) ~= nil then return true end
    if not OX.Valid(gs) then return false end
    SEQ_CLASS = OX.Valid(SEQ_CLASS) and SEQ_CLASS or StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
    if not OX.Valid(SEQ_CLASS) then return false end
    local comp = nil
    pcall(function() comp = gs:GetComponentByClass(SEQ_CLASS) end)
    if not OX.Valid(comp) then return false end        -- not a BR: the tag check above decides
    local idx = tonumber(OX.Prop(comp, "SequenceIndex")) or -1
    return idx < 1
end

local function Kick(p, reason, force)
    if p.is_local then Log("Refusing to kick yourself."); return false end
    local key = KeyOf(p)
    local now = os.time()
    if not force and LastKick[key] and now - LastKick[key] < KICK_RETRY_S then return false end
    LastKick[key] = now

    if p.where == "lobby" then
        local vm = GetLobbyVM()
        if not vm then return false end
        local ok, err = pcall(function() vm:KickPlayer(p.vm) end)
        if ok then Say("Kicked " .. p.name .. " (" .. reason .. ")") else Log("Lobby kick failed: " .. tostring(err)) end
        return ok
    end

    -- match
    if not OX.IsHost() then Log("Can't kick in match: you are not the host."); return false end
    if p.bot then
        -- Bots are only KILLED, never destroyed: destroying the controller makes the
        -- bot spawner refill the slot with a new bot of the same name. In BR a kill
        -- is an elimination. During pre-game everyone respawns, so queue it.
        if InPreGame() then
            if not Pending[OX.Lower(p.name)] then Say(p.name .. " will be removed when the match starts") end
            Pending[OX.Lower(p.name)] = reason
            return true
        end
        local c, how = FindBotController(p.ps)
        local pawn = c and OX.Prop(c, "Pawn") or OX.Prop(p.ps, "PawnPrivate")
        if not OX.Valid(pawn) then
            Log("Bot " .. p.name .. " has no body right now (already dead?)")
            return false
        end
        if KillPawn(pawn) then
            Pending[OX.Lower(p.name)] = nil
            Say("Removed bot " .. p.name .. " (" .. reason .. ")")
            return true
        end
        Log("Kill failed for bot " .. p.name)
        return false
    end

    local pc = FindHumanController(p.ps)
    if not pc then Log("No controller found for " .. p.name); return false end
    -- KICK v2 (2026-11-30). v1 only killed the pawn, sent client "you were kicked" RPCs
    -- (ignored) and destroyed the controller (refused while the connection is open), so the
    -- player just respawned (user report). The game's own AFK kick,
    -- APortalWarsPlayerController::ServerKickForInactivity, is a server RPC; on the host
    -- (we ARE the server) it runs the real server-side kick and closes their connection.
    local afk = pcall(function() pc:ServerKickForInactivity() end)
    Log("kick " .. p.name .. ": ServerKickForInactivity " .. (afk and "called" or "FAILED"))
    if not afk then
        KillPawn(OX.Prop(pc, "Pawn"))
        local text = FText("Removed by host: " .. reason)
        pcall(function() pc:ClientWasKicked(text) end)
        pcall(function() pc:ClientReturnToMainMenuWithTextReason(text) end)
    end
    Say("Kicking " .. p.name .. " (" .. reason .. ")")
    -- verify: still in the player list 3 s later = the kick did not work
    local target, name = OX.Addr(p.ps), p.name
    OX.Later(3000, function()
        local still = false
        for _, ps in ipairs(OX.PlayerStates()) do if OX.Addr(ps) == target then still = true end end
        if still then
            Say("Kick of " .. name .. " did NOT disconnect them - tell the OX dev")
            Log("kick verify: " .. name .. " is still connected after 3 s")
        else
            Say(name .. " is gone")
            Log("kick verify: " .. name .. " disconnected")
        end
    end)
    return true
end

--------------------------------------------------------------------------------
-- Context: match if a match world is up, else lobby
--------------------------------------------------------------------------------
local function Context()
    local gs = OX.GetGameState()
    if OX.InMatch(gs) then return "match", MatchPlayers(gs), OX.IsHost(gs) end
    local vm = GetLobbyVM()
    if vm then return "lobby", LobbyPlayers(vm), IsLobbyLeader(vm) end
    return nil, {}, false
end

-- PERF (2026-11-29): the player list costs ~4 reflection reads per player; with 24 players
-- it was built twice a second for nothing. Only build it when there is something to enforce.
-- 2026-12-11: as a client (not the host) this read every player's details once a second just to find out it
-- isn't the host (10-87 ms hitches). Authority doesn't change within a match: remember "not host" until the
-- match/lobby changes.
local NotHostIn = nil
-- 2026-12-16: a banned BOT (Ace 10, Ace 17 on the owner's list) respawns, so it was killed or searched for every 5 s all match,
-- with a chat line each time. Bots are now removed once per match.
local BotDone = { world = 0 }
local function Enforce(where, authority)
    if where ~= "match" then Pending = {} end
    if where ~= NotHostIn then NotHostIn = nil end
    if not next(Pending) and #Bans == 0 then return end
    if where and where == NotHostIn then return end
    local _, players
    _, players, authority = Context()
    if where and not authority then NotHostIn = where; return end
    if where == "match" and authority and next(Pending) and not InPreGame() then
        for _, p in ipairs(players) do
            local r = Pending[OX.Lower(p.name)]
            if r and p.bot then Kick(p, r, true) end
        end
    end
    if #Bans == 0 then return end
    if not where or not authority then return end
    for _, p in ipairs(players) do
        if not p.is_local then
            local b = FindBan(p.id, p.name)
            if b then
                if b.id == "" and p.id ~= "" and not p.bot and not b.shared then
                    b.id = p.id; SaveBans()
                    Log("Ban for " .. b.name .. " now tied to account id " .. p.id)
                end
                local world, key = OX.Addr(OX.GetGameState()), OX.Lower(p.name)
                if BotDone.world ~= world then BotDone = { world = world } end
                if not (p.bot and where == "match" and BotDone[key]) then
                    local done = Kick(p, "banned" .. (b.reason ~= "" and (": " .. b.reason) or ""))
                    if done and p.bot and where == "match" and not InPreGame() then BotDone[key] = true end
                end
            end
        end
    end
end

--------------------------------------------------------------------------------
-- Commands
--------------------------------------------------------------------------------
local Commands = { players = true, kick = true, ban = true, unban = true, banlist = true, start = true,
                   restart = true, endmatch = true, timeleft = true, zonelook = true, zonespeed = true, time = true,
                   addbot = true, removebot = true, shuffle = true, mute = true, unmute = true, help = true }

-- Match timers store their end as SERVER time. The BR timer's GetCurrentTime() returns the time LEFT, not "now" (live test
-- 2026-12-15: end 188, GetCurrentTime 68-120), so "now" must come from the game state.
local function ServerTime(gs)
    local t = tonumber(OX.Call(gs or OX.GetGameState(), "GetServerWorldTimeSeconds"))
    return t and t > 0 and t or nil
end

-- !start: skip pre-match waiting. Waiting is done by game-phase abilities:
-- UGF1047GamePhase_WaitForTimer (SetTimer) and UGF1047GamePhase_WaitForPlayers (EndPhase).
-- NO object scan here: ForEachUObject during a live BR crashed UE4SS (objects being
-- destroyed mid-walk, 2026-11-28 17:46). Ask the GameState for its component instead.
local function SkipWaiting()
    local found = {}
    local gs = OX.GetGameState()
    local seqCls = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
    if gs and OX.Valid(seqCls) then
        local comp = nil
        pcall(function() comp = gs:GetComponentByClass(seqCls) end)
        if OX.Valid(comp) then table.insert(found, { obj = comp, class = "HangmanSequenceComponent" }) end
    end
    -- 2026-12-11 (Onslaught on Fracture: !start shortened the Hangman timer, which isn't the on-screen wait there,
    -- and nothing happened). Also look for the live game-phase abilities that do the waiting. One search per
    -- command, never polled; class-default objects are skipped.
    -- 2026-12-11 second try (Onslaught on Drought: none of those existed). Log EVERY live game phase so the
    -- holder is visible, and end only pre-round / waiting phases (never Gameplay, LoadSublevels, PlayerJoin...).
    local seenPhase = {}
    for _, cn in ipairs({ "GF1047GamePhaseAbility", "GF1047GamePhase_RunClientAction", "GF1047GamePhase_PreRound",
                          "GF1047GamePhase_WaitForTimer", "GF1047GamePhase_WaitForPlayers", "GF1047GamePhase_PlayerJoin",
                          "GF1047GamePhase_Gameplay", "GF1047GamePhase_WaitForMatchInitialization" }) do
        local all = nil
        pcall(function() all = FindAllOf(cn) end)
        for _, o in ipairs(all or {}) do
            local full, addr = "", OX.Addr(o)
            pcall(function() full = o:GetFullName() end)
            if OX.Valid(o) and not seenPhase[addr] and not full:find("Default__", 1, true) then
                seenPhase[addr] = true
                local cls, tag, active = OX.ClassName(o), "?", "?"
                pcall(function() tag = o.GamePhaseTag.TagName:ToString() end)
                pcall(function() active = tostring(o:IsActive()) end)
                Log(string.format("  game phase: %s tag=%s active=%s", cls, tag, active))
                if active == "?" then pcall(function() active = tostring(o.bIsActive) end) end
                local low = OX.Lower(cls .. " " .. tag)
                if active == "false" then low = "" end          -- only end a phase that is running now
                if low:find("waitfortimer", 1, true) then table.insert(found, { obj = o, class = cls .. " waitfortimer" })
                elseif low:find("waitforplayers", 1, true) or low:find("preround", 1, true) or low:find("pregame", 1, true) then
                    table.insert(found, { obj = o, class = cls .. " waitforplayers" })
                end
            end
        end
    end
    if next(seenPhase) == nil then Log("  game phase: none found") end
    local timers, waits, already = 0, 0, false
    -- Diagnostic (no scan): every timer component on the GameState with seconds left, to
    -- find which one is the on-screen countdown (map select / drop) - 11-29 user report.
    pcall(function()
        local tcls = StaticFindObject("/Script/GameFramework1047.GF1047TimerComponentBase")
        local comps = gs and OX.Call(gs, "K2_GetComponentsByClass", tcls)
        local list = {}
        if type(comps) == "table" then
            for _, x in ipairs(comps) do table.insert(list, (type(x) == "userdata" and x.get) and x:get() or x) end
        else OX.EachObj(comps, function(o) table.insert(list, o) end) end
        for _, c in ipairs(list) do
            local now, endT = nil, nil
            pcall(function() now = c:GetCurrentTime() end)
            pcall(function() endT = c.TimerData.EndTime end)
            Log(string.format("  timer %s: end=%s now=%s left=%s", OX.ClassName(c), tostring(endT), tostring(now),
                (type(now) == "number" and type(endT) == "number") and string.format("%.0fs", endT - now) or "?"))
        end
    end)
    for _, f in ipairs(found) do
        local low = OX.Lower(f.class)
        Log("  phase object: " .. f.class)
        if low:find("waitfortimer", 1, true) then
            if pcall(function() f.obj:SetTimer(1) end) then timers = timers + 1 end
        elseif low:find("waitforplayers", 1, true) then
            if pcall(function() f.obj:EndPhase() end) then waits = waits + 1 end
        elseif low:find("hangmansequencecomponent", 1, true) then
            -- 2026-11-29 bug: StartNextSequence() JUMPED the BR's phase list (loot waves,
            -- zone rings), so loot spawned instantly, the zone raced, and HUD/announcer audio
            -- desynced. Now: only before the match is underway, and only by shortening the
            -- CURRENT countdown (TimerData.EndTime) so the game advances on its own.
            local idx = tonumber(OX.Prop(f.obj, "SequenceIndex")) or -1
            if idx > 0 then
                Log("  BR already at sequence " .. idx .. " - not skipping (would break zone/loot timing)")
                already = true
            else
                local now = nil
                now = ServerTime(gs)
                local endT = nil
                pcall(function() endT = f.obj.TimerData.EndTime end)
                Log(string.format("  BR sequence %d, now=%s end=%s", idx, tostring(now), tostring(endT)))
                if type(now) == "number" and type(endT) == "number" and endT > now + 3 then
                    local ok = pcall(function() f.obj.TimerData.EndTime = math.floor(now) + 3 end)
                    pcall(function() f.obj:OnRep_TimerData() end)
                    if ok then timers = timers + 1 end
                    Log("  countdown shortened to 3s ok=" .. tostring(ok))
                else
                    Log("  no countdown to shorten")
                end
            end
        end
    end
    return #found, timers, waits, already
end

--------------------------------------------------------------------------------
-- MATCH FLOW (2026-12-15): !restart !endmatch !timeleft !time and "!start force". Engine calls and their safety rules
-- follow LobbyHost in Splitgate Reborn (github.com/Splitgate-Architects/Splitgate-Mods, MIT, (c) 2026 Daniel Klingel).
--------------------------------------------------------------------------------
local function GameMode()
    local gm = OX.Prop(OX.GetGameState(), "AuthorityGameMode")
    return OX.Valid(gm) and gm or nil
end
local function PhaseTag()
    return OX.Str(OX.Prop(OX.Prop(OX.GetGameState(), "CurrentExperienceBlock"), "TagName"))
end
-- Move on to the next phase. Never also call GameFlowComponent:RunNextPhase in the same frame (Reborn: it collides).
local function NextPhase()
    local gm = GameMode()
    local esm = gm and OX.Prop(gm, "ExperienceStateMachine")
    if not OX.Valid(esm) then return false end
    local ok, err = pcall(function() esm:TransitionToNextExperience() end)
    Log("next phase from '" .. PhaseTag() .. "': " .. (ok and "called" or tostring(err)))
    return ok
end
local function MatchTimer()
    local gs = OX.GetGameState()
    local cls = StaticFindObject("/Script/GameFramework1047.GF1047RoundTimerComponent")
    if not gs or not OX.Valid(cls) then return nil end
    local comp = nil
    pcall(function() comp = gs:GetComponentByClass(cls) end)
    if not OX.Valid(comp) then return nil end
    local now, endT, ended = nil, nil, false
    now = ServerTime(gs)
    pcall(function() endT = comp.TimerData.EndTime end)
    pcall(function() ended = OX.Bool(comp.TimerData.bHasEnded) end)
    if type(now) ~= "number" or type(endT) ~= "number" or endT <= 0 or ended then return nil end
    return comp, now, endT
end
local function Clock(secs)
    secs = math.max(0, math.floor(secs))
    return string.format("%d:%02d", math.floor(secs / 60), secs % 60)
end
-- "5" = 5 minutes, "1:30", "90s"
local function ParseTime(t)
    local m, sec = t:match("^(%d+):(%d%d)$")
    if m then return tonumber(m) * 60 + tonumber(sec) end
    local only = t:match("^(%d+)s$")
    if only then return tonumber(only) end
    local mins = t:match("^(%d+)m?$")
    return mins and tonumber(mins) * 60 or nil
end
local ConfirmEnd, ConfirmCmd = -100, ""      -- same command twice within 15 s

--------------------------------------------------------------------------------
-- BATTLE ROYALE ON OTHER MAPS (2026-12-15). On Onslaught maps (MultiTeam_*) the match hung after the warm-up. The game log says
-- why: "number of zones in the world (0)" and "Failed to find any valid spawn" - BR only spawns players inside BR zones and
-- those maps have none, so nobody got a body while the match timer ran. The host now spawns everyone once at the map's own
-- start points (AGameModeBase::RestartPlayerAtPlayerStart), squads together and as far apart as possible.
-- Not touched: the real BR map (world name contains "Hangman"). A player is spawned once; dying still means eliminated.
--------------------------------------------------------------------------------
local START_CLASSES = { "GF1047PlayerStart", "BP_Creative_PlayerStart_C", "CF1047PlayerStart", "PlayerStart" }
local LootTick
local BRMap = { world = 0, isCase = false, since = nil, starts = nil, anchor = {}, used = {}, done = {}, tries = {}, diedAt = {}, said = false }

-- pure: pick the start farthest from every chosen one (first: the one farthest from the middle)
local function FarthestStart(starts, chosen, used)
    local best, bestD = nil, -1
    local cx, cy, cz = 0, 0, 0
    for _, p in ipairs(starts) do cx, cy, cz = cx + p.x / #starts, cy + p.y / #starts, cz + p.z / #starts end
    for i, p in ipairs(starts) do
        if not used[i] and not p.loot then
            local d = math.huge
            for _, c in ipairs(chosen) do d = math.min(d, (p.x - c.x) ^ 2 + (p.y - c.y) ^ 2 + (p.z - c.z) ^ 2) end
            if #chosen == 0 then d = (p.x - cx) ^ 2 + (p.y - cy) ^ 2 + (p.z - cz) ^ 2 end
            if d > bestD then best, bestD = i, d end
        end
    end
    return best
end
local function NearestStart(starts, to, used)
    local best, bestD = nil, math.huge
    for i, p in ipairs(starts) do
        local d = (p.x - to.x) ^ 2 + (p.y - to.y) ^ 2 + (p.z - to.z) ^ 2
        if not used[i] and not p.loot and d < bestD then best, bestD = i, d end
    end
    return best
end

-- SKY DROP (2026-12-15, owner: "we're supposed to fly in and land"). Players start high above a start point that has open sky,
-- with the game's own falling effect (GE_FallingFromShip) until they touch the ground.
local DROP_HEIGHT = 7000
local FALL_GE = "/MOD_Hangman/Ship/GE_FallingFromShip.GE_FallingFromShip_C"
local Falling = {}                                        -- player state address -> { ps, at }

local function AscOf(pawn)
    local asl = StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    local asc = OX.Valid(asl) and OX.Call(asl, "GetAbilitySystemComponent", pawn) or nil
    return OX.Valid(asc) and asc or nil
end
local function FindOrLoad(path)
    local o = StaticFindObject(path)
    if not OX.Valid(o) then pcall(function() LoadAsset(path) end); o = StaticFindObject(path) end
    return OX.Valid(o) and o or nil
end
-- is there free air above this start point? (one line check per point, remembered)
local function OpenSky(gs, s)
    if s.open ~= nil then return s.open end
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local hit = nil
    local ok = pcall(function()
        local c = { R = 0, G = 0, B = 0, A = 0 }
        hit = ksl:LineTraceSingle(gs, { X = s.x, Y = s.y, Z = s.z + 120 }, { X = s.x, Y = s.y, Z = s.z + DROP_HEIGHT + 300 }, 0, false, {}, 0, {}, true, c, c, 0.0)
    end)
    s.open = ok and hit ~= true
    if not ok and not BRMap.traceErr then BRMap.traceErr = true; Log("br map: sky check not available, dropping anyway"); s.open = true end
    return s.open
end
-- 2026-12-16 (Sanctum: "we're all spawning side by side"): the map has 46 start points and crates + buy stations stood on 45 of
-- them, so everyone was sent to the few left. Each start point now also gives up to 12 landing spots around it: nothing in the way
-- from the start point, floor below, free sky above. Worked out once per start point, when it is first needed.
local function Blocked(gs, x1, y1, z1, x2, y2, z2)
    local ksl, c, hit = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"), { R = 0, G = 0, B = 0, A = 0 }, nil
    local ok = pcall(function()
        hit = ksl:LineTraceSingle(gs, { X = x1, Y = y1, Z = z1 }, { X = x2, Y = y2, Z = z2 }, 0, false, {}, 0, {}, true, c, c, 0.0)
    end)
    if not ok then return nil end
    return hit == true
end
local function LandSpots(gs, s)
    if s.lands then return s.lands end
    s.lands = {}
    if OpenSky(gs, s) then table.insert(s.lands, { x = s.x, y = s.y, z = s.z, of = s }) end
    for _, d in ipairs({ 600, 1100 }) do
        for i = 0, 5 do
            local a = math.rad(i * 60 + (d == 1100 and 30 or 0))
            local x, y = s.x + math.cos(a) * d, s.y + math.sin(a) * d
            if Blocked(gs, s.x, s.y, s.z + 40, x, y, s.z + 40) == false and Blocked(gs, x, y, s.z + 40, x, y, s.z - 400) == true
                and Blocked(gs, x, y, s.z + 120, x, y, s.z + DROP_HEIGHT + 300) == false then
                table.insert(s.lands, { x = x, y = y, z = s.z })
            end
        end
    end
    return s.lands
end
-- pure: cost of landing on p. Lower is better: inside the circle > not on a crate > away from other squads and taken spots > close by
local function LandCost(p, near, safe, recent, team, now)
    local d = (p.x - near.x) ^ 2 + (p.y - near.y) ^ 2
    if safe then
        local out = math.sqrt((p.x - safe.x) ^ 2 + (p.y - safe.y) ^ 2) - safe.r * 0.6
        if out > 0 then d = d + 1e14 + out * 1e8 end
    end
    if p.of and p.of.loot then d = d + 1e13 end
    for _, o in ipairs(recent) do
        if now - o.at < 20 then
            local gap = math.sqrt((p.x - o.x) ^ 2 + (p.y - o.y) ^ 2)
            if gap < 300 then d = d + 2e12                                  -- exactly where someone is landing right now
            elseif o.team ~= team and gap < 3500 then d = d + (3500 - gap) * 1e8 end
        end
    end
    return d
end
local function DropPoint(gs, near, team)
    local best, bestD, safe, now = nil, math.huge, BRMap.safe, os.clock()
    BRMap.landed = BRMap.landed or {}
    for i = #BRMap.landed, 1, -1 do if now - BRMap.landed[i].at > 20 then table.remove(BRMap.landed, i) end end
    -- nearest start points first; stop when a good spot turned up among the closest ones
    local order = {}
    for _, s in ipairs(BRMap.starts) do table.insert(order, { s = s, d = LandCost({ x = s.x, y = s.y }, near, safe, BRMap.landed, team, now) }) end
    table.sort(order, function(a, b) return a.d < b.d end)
    for n, o in ipairs(order) do
        for _, p in ipairs(LandSpots(gs, o.s)) do
            local d = LandCost(p, near, safe, BRMap.landed, team, now)
            if d < bestD then best, bestD = p, d end
        end
        if best and (n >= 6 and bestD < 1e11 or n >= 14) then break end      -- a spot outside the circle etc.: 14 start points are enough
    end
    -- small circle: no start point inside it any more -> drop into the circle itself (owner 2026-12-15: "make sure the game spawns
    -- us in zone"). The spot it ends on is a real start point, so take that one when it is already inside.
    if safe then
        local function far(x, y) return math.sqrt((x - safe.x) ^ 2 + (y - safe.y) ^ 2) end
        if not best or far(best.x, best.y) > safe.r * 0.6 then
            local x, y, z = safe.x, safe.y, safe.z
            if safe.fx and far(safe.fx, safe.fy) <= safe.r * 0.6 then x, y = safe.fx, safe.fy end
            local j = math.floor(math.min(250, safe.r * 0.2))
            return { X = x + math.random(-j, j), Y = y + math.random(-j, j), Z = (z or near.z) + DROP_HEIGHT }
        end
    end
    if not best then return nil end
    table.insert(BRMap.landed, { x = best.x, y = best.y, team = team, at = now })
    return { X = best.x + math.random(-60, 60), Y = best.y + math.random(-60, 60), Z = best.z + DROP_HEIGHT }
end
local function StartFalling(ps)
    Falling[OX.Addr(ps)] = { ps = ps, at = os.clock() }
    local pawn, ge = OX.Prop(ps, "PawnPrivate"), FindOrLoad(FALL_GE)
    local asc = OX.Valid(pawn) and AscOf(pawn)
    if not ge or not asc then return false end
    return (pcall(function() asc:BP_ApplyGameplayEffectToSelf(ge, 1.0, asc:MakeEffectContext()) end))
end
local function FallingTick()
    for k, f in pairs(Falling) do
        local pawn = OX.Valid(f.ps) and OX.Prop(f.ps, "PawnPrivate") or nil
        local move = OX.Valid(pawn) and OX.Prop(pawn, "CharacterMovement") or nil
        local t = os.clock() - f.at
        if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then Falling[k] = nil
        elseif t > 2 and (OX.Call(move, "IsMovingOnGround") == true or t > 40) then
            local ge, asc = FindOrLoad(FALL_GE), AscOf(pawn)
            if ge and asc then pcall(function() asc:RemoveActiveGameplayEffectBySourceEffect(ge, nil, -1) end) end
            Falling[k] = nil
        end
    end
end
-- round 0 = the real BR's jump: lift everyone who is alive and let them drop in, squads together
-- 2026-12-16: moving 24 players in one frame froze the host for 672 ms (about 28 ms each). Now one per pass (10 a second), people first.
local function PeopleFirst(list)
    local out, bots = {}, {}
    for _, ps in ipairs(list) do table.insert(OX.PSIsBot(ps) and bots or out, ps) end
    for _, ps in ipairs(bots) do table.insert(out, ps) end
    return out
end
local function DropEveryone(gs)
    BRMap.dropQ, BRMap.dropN, BRMap.dropFail = {}, 0, 0
    for _, ps in ipairs(PeopleFirst(OX.PlayerStates(gs))) do
        local pawn = OX.Prop(ps, "PawnPrivate")
        if OX.Valid(pawn) then table.insert(BRMap.dropQ, { ps = ps, pawn = OX.Addr(pawn) }) end
    end
end
local function DropNext(gs)
    local q = BRMap.dropQ
    if not q then return false end
    local e = table.remove(q, 1)
    if not e then
        Log(string.format("br map: dropped %d player(s) from the sky, %d could not", BRMap.dropN, BRMap.dropFail))
        BRMap.dropQ = nil
        return false
    end
    local pawn = OX.Valid(e.ps) and OX.Prop(e.ps, "PawnPrivate") or nil
    local a = OX.Valid(e.ps) and BRMap.anchor[tostring(OX.PSTeam(e.ps))] or nil
    -- same body as when the list was made (a new one already came in from the sky), alive, not falling already
    if OX.Valid(pawn) and OX.Addr(pawn) == e.pawn and a and not OX.Bool(OX.Prop(pawn, "bTearOff")) and not Falling[OX.Addr(e.ps)] then
        local at = DropPoint(gs, a, OX.PSTeam(e.ps))
        local ok = at and pcall(function() return pawn:K2_SetActorLocation(at, false, {}, true) end)
        if ok then BRMap.dropN = BRMap.dropN + 1; StartFalling(e.ps) else BRMap.dropFail = BRMap.dropFail + 1 end
    end
    return true
end
-- the game's own respawn clock says when a dead player may come back; it only lacks a place to put them
-- From round 4 on nobody comes back: the last team standing has to be able to win, and people who are out must be able to
-- spectate someone who stays dead when they die (2026-12-15: OX kept reviving bots and the match could not end).
local LAST_RESPAWN_ROUND = 3
local function MayRespawn(ps)
    if (BRMap.idx or -1) > LAST_RESPAWN_ROUND then
        if not BRMap.finalSaid then BRMap.finalSaid = true; Log("br map: final rounds, no more respawns") end
        return false
    end
    local cls = StaticFindObject("/Script/GameFramework1047.GF1047TimedRespawnComponent")
    local c = OX.Valid(cls) and OX.Call(ps, "GetComponentByClass", cls) or nil
    if not OX.Valid(c) then return false end
    if OX.Call(c, "IsRespawningBlocked") == true then return false end
    local left = tonumber(OX.Call(c, "GetRespawnTimeRemaining"))
    return left ~= nil and left <= 0
end

-- 2026-12-16 owner: "when they respawn they do it with their teammates". Where is a living squad mate right now? Prefers one who
-- has landed and is inside the circle. nil = nobody of the squad is up (then: the squad's own start point, as before).
local function MateSpot(gs, me, team)
    local best, bestScore = nil, -1
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        if OX.Addr(ps) ~= OX.Addr(me) and OX.PSTeam(ps) == team then
            local pawn = OX.Prop(ps, "PawnPrivate")
            if OX.Valid(pawn) and not OX.Bool(OX.Prop(pawn, "bTearOff")) then
                local l, x, y, z = OX.Call(pawn, "K2_GetActorLocation"), nil, nil, nil
                pcall(function() x, y, z = l.X, l.Y, l.Z end)
                if x and y and z then
                    local sf = BRMap.safe
                    local score = (Falling[OX.Addr(ps)] and 0 or 1)
                        + ((not sf or math.sqrt((x - sf.x) ^ 2 + (y - sf.y) ^ 2) < sf.r) and 2 or 0)
                    if score > bestScore then best, bestScore = { x = x, y = y, z = z }, score end
                end
            end
        end
    end
    return best
end

local function SpawnSquads(force)
    local gm = GameMode()
    local gs = OX.GetGameState()
    if not gm or not gs then return 0, "you are not the host" end
    if not BRMap.starts then
        BRMap.starts = {}
        for _, o in ipairs(OX.FindAll(START_CLASSES)) do          -- one search per match
            local l = OX.Call(o, "K2_GetActorLocation")
            local x, y, z = nil, nil, nil
            pcall(function() x, y, z = l.X, l.Y, l.Z end)
            if x and z then table.insert(BRMap.starts, { x = x, y = y, z = z, obj = o }) end
        end
        Log("br map: " .. #BRMap.starts .. " start points on this map")
    end
    local starts = BRMap.starts
    if #starts == 0 then return 0, "this map has no start points" end
    local n, failed = 0, 0
    BRMap.more = false
    for _, ps in ipairs(PeopleFirst(OX.PlayerStates(gs))) do
        if not force and n + failed >= 1 then BRMap.more = true break end        -- one body per pass, the fast loop does the rest
        local key, team = OX.Addr(ps), OX.PSTeam(ps)
        local pawn = OX.Prop(ps, "PawnPrivate")
        if OX.Valid(pawn) then BRMap.done[key], BRMap.tries[key], BRMap.diedAt[key] = true, 0, nil
        elseif team ~= 254 and team ~= 255 and BRMap.done[key] and not force and not BRMap.diedAt[key] then BRMap.diedAt[key] = os.clock()
        elseif not force and os.clock() - ((BRMap.tryAt or {})[key] or -9) < 1 then      -- still loading: once a second, and never in the others' way
        elseif team ~= 254 and team ~= 255 and (BRMap.tries[key] or 0) < 60      -- slow loaders get no body until their map is in
            and (force or not BRMap.done[key] or os.clock() < (BRMap.freshUntil or 0)
                or (os.clock() - (BRMap.diedAt[key] or 0) > 3 and MayRespawn(ps))) then
            local c = OX.PSIsBot(ps) and FindBotController(ps) or (not OX.PSIsBot(ps) and FindHumanController(ps)) or nil
            if OX.Valid(c) then
                BRMap.tries[key] = (BRMap.tries[key] or 0) + 1
                BRMap.tryAt = BRMap.tryAt or {}; BRMap.tryAt[key] = os.clock()
                local t = tostring(team)
                local a = BRMap.anchor[t]
                local free = false
                for i = 1, #starts do if not BRMap.used[i] and not starts[i].loot then free = true end end
                if not free then BRMap.used = {} end                         -- more players than starts: use them again
                local i
                if a then i = NearestStart(starts, a, BRMap.used)
                else
                    local chosen = {}
                    for _, v in pairs(BRMap.anchor) do table.insert(chosen, v) end
                    i = FarthestStart(starts, chosen, BRMap.used)
                    BRMap.anchor[t] = i and starts[i] or nil
                end
                if not i then i = 1; for k = 2, #starts do if OX.Valid(starts[k].obj) and math.random(k) == 1 then i = k end end end    -- never leave anyone without a body
                local s = i and starts[i]
                if s and OX.Valid(s.obj) then
                    BRMap.used[i] = true
                    -- everybody always comes in from the sky (2026-12-16, warm-up too), next to a living squad mate if there is one
                    local mate = MateSpot(gs, ps, team)
                    local at = DropPoint(gs, mate or a or s, team)
                    local ok, err = pcall(function()
                        if at then gm:RestartPlayerAtTransform(c, { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = at, Scale3D = { X = 1, Y = 1, Z = 1 } })
                        else gm:RestartPlayerAtPlayerStart(c, s.obj) end
                    end)
                    local got = OX.Valid(OX.Prop(ps, "PawnPrivate"))
                    if got then
                        n = n + 1
                        if BRMap.diedAt[key] then Log("br map: respawned " .. OX.PSName(ps) .. (mate and " next to a squad mate" or " at the squad's own spot")) end
                        BRMap.done[key], BRMap.diedAt[key] = true, nil
                        if at then StartFalling(ps) end
                    else failed = failed + 1 end
                    if not got and (BRMap.tries[key] == 1 or BRMap.tries[key] % 15 == 0) then Log(string.format("br map: no body for %s at start %d (%s)", OX.PSName(ps), i, ok and "game gave none" or tostring(err))) end
                end
            end
        end
    end
    BRMap.sumN, BRMap.sumF = (BRMap.sumN or 0) + n, (BRMap.sumF or 0) + failed
    if not BRMap.more and BRMap.sumN > 0 then
        Log(string.format("br map: spawned %d player(s), %d failed", BRMap.sumN, BRMap.sumF))
        BRMap.sumN, BRMap.sumF = 0, 0
    end
    return n, failed > 0 and (failed .. " failed") or nil
end

--------------------------------------------------------------------------------
-- CLOSING ZONE on those maps (2026-12-15). They have no BR zones, so the game never makes its circle. The host runs one:
--   timing  = the game's own BR rounds (UPortalWarsHangmanSequenceComponent), which run fine there
--   damage  = the game's own storm effect, GE_Damage_ZoneHazard, on everyone outside (works for players without mods too)
--   wall    = the game's ring model as a replicated StaticMeshActor, resized by the host. NOT the game's own ring actor: that
--             one expects a zone behind it and could crash every client. Players with OX give it the real storm look;
--             without OX it shows the model's plain material.
-- Spawn steps follow LobbyHost/spawner.lua in Splitgate Reborn (MIT, (c) 2026 Daniel Klingel).
-- Off: create HostTools\\brzone_off.txt.
--------------------------------------------------------------------------------
local RING_MESH = "/MOD_Hangman/Hazards/Common/SM_Hangman_Ring_HP.SM_Hangman_Ring_HP"
local RING_MAT = "/MOD_Hangman/Hazards/Common/M_HangmanRing_NonRounded.M_HangmanRing_NonRounded"
local STORM_GE = "/MOD_Hangman/GameplayAbilities/GameplayEffects/Hazards/GE_Damage_ZoneHazard.GE_Damage_ZoneHazard_C"
local RING_UNIT, RING_TALL = 50, 60                       -- the model is 50 wide (radius) and 100 high each way
-- 2026-12-16: the game runs 4 rounds on these maps (every log: 120, 105, 120, 60 s). The old list had 6 steps, so the circle
-- stopped at 18% and never closed. FAST (owner: "make it fast paced") = about 3:40 from landing to closed instead of 6:45.
-- The steps keep the far side of the wall near 450 units/s at most in fast mode.
local ZONE_STEPS = { 1, 0.68, 0.43, 0.20, 0 }             -- share of the full circle at the start of round 1, 2, 3, 4, and the end
local ZONE_WAIT = 0.2                                     -- first part of a round: the circle stands still
local ZONE_LAST = 4
local FAST_LEN = { 70, 55, 50, 45 }                       -- seconds per round in fast mode (only ever shortens a round)
local ZoneFast = true                                     -- !zonespeed fast | normal, saved in zonespeed.txt
do
    local f = io.open(MOD_DIR .. "zonespeed.txt", "r")
    if f then ZoneFast = not (f:read("*l") or ""):lower():find("normal", 1, true); f:close() end
end
local Zone = { world = 0 }

-- pure: radius and centre at round idx (1..), p = how much of the round is over (0..1)
local function ZoneAt(z, idx, p)
    local a, b = ZONE_STEPS[math.min(idx, #ZONE_STEPS)], ZONE_STEPS[math.min(idx + 1, #ZONE_STEPS)]
    local k = math.max(0, math.min(1, (p - ZONE_WAIT) / (1 - ZONE_WAIT)))
    local f = a + (b - a) * k
    -- the centre slides towards the final spot exactly as much as the circle shrinks: each circle lies inside the last one
    return z.r0 * f, z.cx + (z.fx - z.cx) * (1 - f), z.cy + (z.fy - z.cy) * (1 - f)
end

local function LoadObj(path)
    local o = StaticFindObject(path)
    if not OX.Valid(o) then pcall(function() o = LoadAsset(path) end) end
    if not OX.Valid(o) then o = StaticFindObject(path) end
    return OX.Valid(o) and o or nil
end
-- The real wall (BP_Hangman_SafeZone_Base) sets these from code; without them it is drawn invisible (live test 2026-12-15).
-- The older, simpler storm material goes on top as an overlay: it needs no settings, so the wall shows even if the first doesn't.
local RING_MAT2 = "/MOD_Hangman/Hazards/Common/MI_HangmanZone.MI_HangmanZone"
local Look = { mid = nil, n = 3 }
-- !zonelook 1-4 (2026-12-15: the two looks on top of each other gave a solid brown wall with a blue foot). Saved in zonelook.txt.
--   1 storm only (as the real BR)   2 storm, taller   3 purple (default)   4 both, as first tested
-- The blue/brown seen in that test are MI_HangmanZone's own colours (00ADFF and black), so the storm material itself probably
-- doesn't show on these maps. The real zone is purple (owner), so look 3 = that material, coloured purple.
local LOOK_NAME = { "storm", "storm, taller", "purple", "both" }
do
    local f = io.open(MOD_DIR .. "zonelook.txt", "r")
    if f then Look.n = math.max(1, math.min(4, tonumber(f:read("*l") or "") or 3)); f:close() end
end
local function RingParams(x, y, z, r)
    local m = Look.mid
    if not OX.Valid(m) then return end
    pcall(function() m:SetVectorParameterValue(FName("Object Position BP"), { R = x, G = y, B = z, A = 0 }) end)
    -- the game only sets this in a test function, never in a real match: kept for look 4 alone
    if Look.n == 4 then pcall(function() m:SetScalarParameterValue(FName("HeightOffset"), (r / 100 - 40) * 100) end) end
end
local function StyleRing(comp)
    Look.comp = comp
    local base, old = LoadObj(RING_MAT), LoadObj(RING_MAT2)
    local mid = base and OX.Call(comp, "CreateDynamicMaterialInstance", 0, base, FName("OX_Ring"))
    Look.mid = OX.Valid(mid) and mid or nil
    if Look.mid then
        pcall(function()
            local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            mid:SetScalarParameterValue(FName("CreationTime"), gps:GetTimeSeconds(comp) - 10)      -- already faded in
        end)
        pcall(function() mid:SetScalarParameterValue(FName("WallHeight"), Look.n == 2 and 20000.0 or 7500.0) end)
        pcall(function() mid:SetScalarParameterValue(FName("WallOffset"), 0.0) end)
    end
    local over = false
    if Look.n == 3 and old then
        local pm = OX.Call(comp, "CreateDynamicMaterialInstance", 0, old, FName("OX_Purple"))
        if OX.Valid(pm) then
            local ok = pcall(function()
                pm:SetVectorParameterValue(FName("Primary Color"), { R = 0.45, G = 0.04, B = 1.0, A = 1.0 })
                pm:SetVectorParameterValue(FName("Secondary Color"), { R = 0.12, G = 0.0, B = 0.35, A = 1.0 })
            end)
            Log("zone: purple wall " .. (ok and "ON" or "FAILED (colours not set)"))
        else pcall(function() comp:SetMaterial(0, old) end); Log("zone: purple wall FAILED, plain colours") end
        pcall(function() comp:SetOverlayMaterial(nil) end)
        Look.mid = nil
    elseif Look.n == 4 then over = old and pcall(function() comp:SetOverlayMaterial(old) end) or false
    else pcall(function() comp:SetOverlayMaterial(nil) end) end
    Log("zone: wall look " .. Look.n .. " (" .. LOOK_NAME[Look.n] .. "): storm=" .. tostring(Look.mid ~= nil) .. " overlay=" .. tostring(over))
    return Look.mid ~= nil or over or Look.n == 3
end
local function SetLook(n)
    Look.n = n
    local f = io.open(MOD_DIR .. "zonelook.txt", "w")
    if f then f:write(tostring(n)); f:close() end
    if OX.Valid(Look.comp) then pcall(StyleRing, Look.comp) end
    return LOOK_NAME[n]
end

local function SpawnRing(gs, z)
    local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local cls = StaticFindObject("/Script/Engine.StaticMeshActor")
    local mesh = LoadObj(RING_MESH)
    if not OX.Valid(gps) or not OX.Valid(cls) or not mesh then return nil, "ring model not found" end
    local at = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = z.cx, Y = z.cy, Z = z.cz },
                 Scale3D = { X = z.r0 / RING_UNIT, Y = z.r0 / RING_UNIT, Z = RING_TALL } }
    local ok, a = pcall(function() return gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0) end)
    if not ok or not OX.Valid(a) then return nil, "spawn refused: " .. tostring(a) end
    local comp = OX.Prop(a, "StaticMeshComponent")
    pcall(function() a:SetReplicates(true) end)
    pcall(function() a.bAlwaysRelevant = true end)
    pcall(function() a.NetUpdateFrequency = 10.0 end)
    pcall(function() comp:SetIsReplicated(true) end)
    pcall(function() comp:SetMobility(2) end)
    pcall(function() comp:SetStaticMesh(mesh) end)
    pcall(function() comp:SetCollisionEnabled(0) end)         -- a wall you can walk and shoot through
    pcall(function() comp:SetCastShadow(false) end)
    pcall(function() gps:FinishSpawningActor(a, at, 0) end)
    pcall(StyleRing, comp)
    return a, comp
end

local function StormOn(ps, on, level)
    local pawn = OX.Prop(ps, "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return false end       -- never touch a dying character
    local asl = StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    local ge = LoadObj(STORM_GE)
    local asc = OX.Valid(asl) and OX.Call(asl, "GetAbilitySystemComponent", pawn) or nil
    if not ge or not OX.Valid(asc) then return false, "storm effect not found" end
    local ok, err = pcall(function()
        if on then asc:BP_ApplyGameplayEffectToSelf(ge, level, asc:MakeEffectContext())
        else asc:RemoveActiveGameplayEffectBySourceEffect(ge, nil, -1) end
    end)
    return ok, err
end
local function HealthOf(ps)
    local h = nil
    pcall(function() h = ps.PawnPrivate.HealthComponent.HealthAttributeSet.Health.CurrentValue end)
    return tonumber(h)
end

local function ZoneEnd(gs)
    if Zone.hurt then for _, ps in ipairs(OX.PlayerStates(gs)) do if Zone.hurt[OX.Addr(ps)] then pcall(StormOn, ps, false, 1) end end end
    if Zone.ring and OX.Valid(Zone.ring) then pcall(function() Zone.ring:K2_DestroyActor() end) end
    Zone.ring, Zone.hurt = nil, {}
end

local function ZoneTick(gs, comp)
    local a = OX.Addr(gs)
    if Zone.world ~= a then
        Zone = { world = a, hurt = {}, hp = {}, off = false }
        local f = io.open(MOD_DIR .. "brzone_off.txt", "r")
        if f then f:close(); Zone.off = true; Log("zone: off (brzone_off.txt)") end
    end
    if Zone.off or not BRMap.starts or #BRMap.starts < 2 then return end
    if not tostring(PhaseTag()):find("Primary", 1, true) then if Zone.ring then ZoneEnd(gs); Zone.off = true end return end
    local idx = tonumber(OX.Prop(comp, "SequenceIndex")) or -1
    if idx < 1 then return end
    local now, endT = ServerTime(gs), nil
    pcall(function() endT = tonumber(comp.TimerData.EndTime) end)
    if not now or not endT then return end
    if not Zone.r0 then
        local st = BRMap.starts
        local x, y, zz, r = 0, 0, 0, 0
        for _, p in ipairs(st) do x, y, zz = x + p.x / #st, y + p.y / #st, zz + p.z / #st end
        for _, p in ipairs(st) do r = math.max(r, math.sqrt((p.x - x) ^ 2 + (p.y - y) ^ 2)) end
        local last = st[math.random(1, #st)]
        Zone.cx, Zone.cy, Zone.cz, Zone.r0, Zone.fx, Zone.fy = x, y, zz, r * 1.2 + 1500, last.x, last.y
        local ring, c = SpawnRing(gs, Zone)
        if ring then Zone.ring, Zone.comp = ring, c else Log("zone: no wall (" .. tostring(c) .. "), damage still works") end
        Log(string.format("zone: centre %.0f,%.0f radius %.0f, ends near %.0f,%.0f", x, y, Zone.r0, last.x, last.y))
        OX.SayRaw("!oxzone ring")                             -- OX players: give the wall the storm look
        Say("The zone will close on this map - stay inside the wall!")
    end
    if idx ~= Zone.idx then
        local game, want = endT - now, ZoneFast and FAST_LEN[idx] or nil
        Zone.cut = false
        if want and game > want + 2 then                      -- same steps as !time set
            local new = math.floor(now + want)
            if pcall(function() comp.TimerData.EndTime = new end) then
                pcall(function() comp:OnRep_TimerData() end)
                pcall(function() gs:ForceNetUpdate() end)
                endT, Zone.cut = new, true
            end
        end
        Zone.idx, Zone.len = idx, math.max(1, endT - now)
        Log(string.format("zone: round %d, %.0f s (game wanted %.0f, %s)", idx, Zone.len, game, ZoneFast and "fast" or "normal"))
        if idx >= ZONE_LAST then Say("FINAL CIRCLE - no more respawns!")
        else Say(string.format("The zone closes in %d seconds", math.floor(Zone.len * ZONE_WAIT + 0.5))) end
    end
    -- we shortened this round and the game didn't move on by itself: start the next one (never after the last round)
    if Zone.cut and idx < ZONE_LAST and now > endT + 4 and Zone.pushed ~= idx then
        Zone.pushed = idx
        local ok, err = pcall(function() comp:StartNextSequence() end)
        Log("zone: round " .. idx .. " ran out and the game kept waiting, next round: " .. (ok and "ok" or tostring(err)))
    end
    local r, cx, cy = ZoneAt(Zone, idx, 1 - math.max(0, endT - now) / Zone.len)
    if Zone.ring and OX.Valid(Zone.ring) then
        local k = math.max(r, 1) / RING_UNIT
        pcall(function() Zone.ring:K2_SetActorLocation({ X = cx, Y = cy, Z = Zone.cz }, false, {}, true) end)
        pcall(function() Zone.ring:SetActorScale3D({ X = k, Y = k, Z = RING_TALL }) end)
        RingParams(cx, cy, Zone.cz, r)
    end
    BRMap.safe = { x = cx, y = cy, r = r, z = Zone.cz, fx = Zone.fx, fy = Zone.fy }                    -- respawns use this
    local level = math.max(1, math.min(6, ZoneFast and idx + 1 or idx))
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local key = OX.Addr(ps)
        local pawn = OX.Prop(ps, "PawnPrivate")
        if not OX.Valid(pawn) then Zone.hurt[key] = nil
        elseif not OX.Bool(OX.Prop(pawn, "bTearOff")) then
            local l, px, py = OX.Call(pawn, "K2_GetActorLocation"), nil, nil
            pcall(function() px, py = l.X, l.Y end)
            if px and py then
                local out = (px - cx) ^ 2 + (py - cy) ^ 2 > r * r
                local had = Zone.hurt[key]
                if out and (not had or had.level ~= level or had.pawn ~= OX.Addr(pawn)) then
                    if had then StormOn(ps, false, level) end
                    local ok, err = StormOn(ps, true, level)
                    Zone.hurt[key] = { level = level, pawn = OX.Addr(pawn), at = os.clock(), hp = HealthOf(ps) }
                    if not ok and not Zone.err then Zone.err = true; Log("zone: damage FAILED: " .. tostring(err)) end
                elseif not out and had then
                    StormOn(ps, false, level)
                    Zone.hurt[key] = nil
                elseif had and not had.checked and os.clock() - had.at > 3 then
                    had.checked = true
                    Log(string.format("zone: %s outside for 3 s, health %s -> %s", OX.PSName(ps), tostring(had.hp), tostring(HealthOf(ps))))
                end
            end
        end
    end
end

-- an OX player (not the host): the wall arrives as a plain model, dress it once
local function StyleHostsRing()
    local ok, list = pcall(FindAllOf, "StaticMeshActor")
    for _, a in ipairs(ok and list or {}) do
        local c = OX.Valid(a) and OX.Prop(a, "StaticMeshComponent") or nil
        local m = OX.Valid(c) and OX.Prop(c, "StaticMesh") or nil
        local n = ""
        if OX.Valid(m) then pcall(function() n = m:GetFullName() end) end
        if n:find("SM_Hangman_Ring_HP", 1, true) then Log("zone: dressed the host's wall: " .. tostring(StyleRing(c))) return end
    end
    Log("zone: the host's wall isn't here yet")
end

--------------------------------------------------------------------------------
-- LOOT on those maps (2026-12-15): the real BR loot crates and armor / upgrade stations, placed by the host at the map's start
-- points (players drop from the sky, so those spots are free). Both are the game's own replicated actors.
--------------------------------------------------------------------------------
local CRATE = "/MOD_Hangman/Loot/Chests/BP_Chest_Default.BP_Chest_Default_C"
local STATION = "/MOD_Hangman/PurchaseStation/BP_PurchaseStation_Generic.BP_PurchaseStation_Generic_C"
local CRATES, STATIONS = 40, 8
local SHOP = "/MOD_Hangman/PurchaseStation/PPL_Generic.PPL_Generic"     -- what the normal BR buy station sells

-- Which way to turn a crate so players can reach its front (owner 2026-12-15: "some crates are facing the walls").
-- 8 short line checks at chest height; the direction with the most free room around it wins.
local function StartYaw(s)
    local y = nil
    pcall(function() y = s.obj:K2_GetActorRotation().Yaw end)
    return tonumber(y)
end
local function OpenYaw(gs, s)
    -- 2026-12-15: crates still faced walls. A start point already looks at the open play area (the map makers turned it for
    -- players), so that is the first choice; the line checks only overrule it when they work and say that way is blocked.
    local own = StartYaw(s)
    if BRMap.traceOk == nil then
        local k, c0, h = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"), { R = 0, G = 0, B = 0, A = 0 }, nil
        pcall(function() h = k:LineTraceSingle(gs, { X = s.x, Y = s.y, Z = s.z + 50 }, { X = s.x, Y = s.y, Z = s.z - 2000 }, 0, false, {}, 0, {}, true, c0, c0, 0.0) end)
        BRMap.traceOk = h == true
        Log("br loot: line check " .. (BRMap.traceOk and "works" or "does NOT see the floor (" .. tostring(h) .. "), using the start points' own direction") .. ", start faces " .. tostring(own))
    end
    if not BRMap.traceOk then return own end
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local free, c = {}, { R = 0, G = 0, B = 0, A = 0 }
    for i = 0, 7 do
        local a, room = math.rad(i * 45), 0
        for _, d in ipairs({ 200, 450, 900 }) do
            local hit = nil
            local ok = pcall(function()
                hit = ksl:LineTraceSingle(gs, { X = s.x, Y = s.y, Z = s.z }, { X = s.x + math.cos(a) * d, Y = s.y + math.sin(a) * d, Z = s.z },
                    0, false, {}, 0, {}, true, c, c, 0.0)
            end)
            if not ok then return nil end
            if hit == true then break end
            room = room + 1
        end
        free[i] = room
    end
    if own and free[math.floor(own / 45 + 0.5) % 8] >= 2 then return own end
    local best, score = 0, -1
    for i = 0, 7 do
        local v = free[i] * 2 + free[(i + 1) % 8] + free[(i + 7) % 8]
        if v > score then best, score = i, v end
    end
    return best * 45
end
-- the side of the model that is its front, in degrees from the actor's own forward (measured once on a real one)
local Front = {}
local function MeasureFront(a, path)
    local yaw, from = nil, "guess"
    pcall(function()
        local arrow = a.Arrow
        if OX.Valid(arrow) then yaw, from = arrow:K2_GetComponentRotation().Yaw - a:K2_GetActorRotation().Yaw, "arrow" end
    end)
    -- the crate has no arrow in game; its parts say where the front is: direction from the middle to Collision_Front
    if not yaw then
        local base, turn = OX.Call(a, "K2_GetActorLocation"), 0
        pcall(function() turn = a:K2_GetActorRotation().Yaw end)
        for _, name in ipairs({ "Collision_Front", "MainSpawner", "CurrencySpawner" }) do
            pcall(function()
                local l = a[name]:K2_GetComponentLocation()
                local x, y = l.X - base.X, l.Y - base.Y
                local len = math.sqrt(x * x + y * y)
                local deg = len > 0 and math.deg(math.acos(x / len)) * (y < 0 and -1 or 1) - turn or 0
                Log(string.format("br loot: %s sits %.0f units out, at %.0f degrees", name, len, deg))
                if len > 5 and not yaw then yaw, from = deg, name end
            end)
        end
    end
    if not yaw then
        pcall(function()
            local o = a.InteractionOrigin
            local len = math.sqrt(o.X * o.X + o.Y * o.Y)
            if len > 20 then yaw, from = math.deg(math.acos(o.X / len)) * (o.Y < 0 and -1 or 1), "use point" end
        end)
    end
    Front[path] = yaw or 0
    Log(string.format("br loot: front of %s is at %.0f degrees (%s)", path:match("([%w_]+)$"), Front[path], from))
end

local function PlaceActor(gs, path, s)
    local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local cls = FindOrLoad(path)
    if not cls then return nil, "class not found" end
    local want = OpenYaw(gs, s) or math.random(0, 359)
    local yaw = math.rad(want - (Front[path] or 0)) / 2     -- half angle, for the quaternion
    local at = { Rotation = { X = 0, Y = 0, Z = math.sin(yaw), W = math.cos(yaw) }, Translation = { X = s.x, Y = s.y, Z = s.z - 90 },
                 Scale3D = { X = 1, Y = 1, Z = 1 } }
    local ok, a = pcall(function() return gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0) end)
    if not ok or not OX.Valid(a) then return nil, tostring(a) end
    local shop = nil
    if path == STATION then
        shop = OX.Valid(OX.Prop(a, "DefaultProviderList")) and "own list" or nil
        if not shop then
            local l = FindOrLoad(SHOP)
            if l and pcall(function() a.DefaultProviderList = l end) then shop = "filled in by OX" end
        end
    end
    pcall(function() gps:FinishSpawningActor(a, at, 0) end)
    if not Front[path] then                                 -- first one: measure it, then turn it the right way
        MeasureFront(a, path)
        if Front[path] ~= 0 then pcall(function() a:K2_SetActorRotation({ Pitch = 0, Yaw = want - Front[path], Roll = 0 }, true) end) end
    end
    pcall(function() a:Activate() end)
    if path == STATION and not BRMap.shopSaid then
        BRMap.shopSaid = true
        local n = nil
        pcall(function() n = #a.PurchaseProviders end)
        Log("br loot: buy station shop = " .. (shop or "NONE") .. ", " .. tostring(n) .. " kinds of item")
    end
    return a
end

-- 2026-12-15: the buy stations had markers before the drop and were gone after it. The game switches stations per BR zone, and
-- these maps have none, so nothing ever switches ours back on. Look every 5 s and turn on what is off.
local function KeepShopsOpen()
    if not BRMap.shops or os.clock() < (BRMap.shopAt or 0) then return end
    BRMap.shopAt = os.clock() + 5
    local on, off, gone = 0, 0, 0
    for _, a in ipairs(BRMap.shops) do
        if not OX.Valid(a) then gone = gone + 1
        elseif OX.Call(a, "IsActive") == true then on = on + 1
        else off = off + 1; pcall(function() a:Activate() end) end
    end
    local now = on .. " on, " .. off .. " were off, " .. gone .. " gone"
    if now ~= BRMap.shopNow then BRMap.shopNow = now; Log("br loot: buy stations " .. now .. " (round " .. tostring(BRMap.idx) .. ")") end
end

LootTick = function(gs, t)
    KeepShopsOpen()
    if t < 4 or not BRMap.starts or BRMap.lootDone then return end
    if not BRMap.loot then
        -- stations first (spread widest), then crates
        BRMap.loot = {}
        -- 2026-12-15 (Glacier): a buy station was built around the host, who was standing on its spot
        local used, chosen, people = {}, {}, {}
        for _, ps in ipairs(OX.PlayerStates(gs)) do
            local pawn = OX.Prop(ps, "PawnPrivate")
            local l = OX.Valid(pawn) and OX.Call(pawn, "K2_GetActorLocation") or nil
            pcall(function() people[#people + 1] = { x = l.X, y = l.Y } end)
        end
        for i, st in ipairs(BRMap.starts) do
            for _, w in ipairs(people) do if (st.x - w.x) ^ 2 + (st.y - w.y) ^ 2 < 800 ^ 2 then used[i] = true end end
        end
        for i = 1, math.min(CRATES + STATIONS, math.floor(#BRMap.starts * 0.8)) do      -- always leave some start points free
            local k = FarthestStart(BRMap.starts, chosen, used)
            if not k then break end
            used[k] = true
            BRMap.starts[k].loot = true
            table.insert(chosen, BRMap.starts[k])
            table.insert(BRMap.loot, { s = BRMap.starts[k], path = i <= STATIONS and STATION or CRATE })
        end
        BRMap.placed, BRMap.lootAt, BRMap.lootFail = { 0, 0 }, 1, 0
    end
    for _ = 1, 3 do                                        -- 3 a second: no hitch
        local l = BRMap.loot[BRMap.lootAt]
        if not l or BRMap.lootFail >= 4 then
            BRMap.lootDone = true
            Log(string.format("br loot: %d crates and %d buy stations placed, %d failed", BRMap.placed[1], BRMap.placed[2], BRMap.lootFail))
            return
        end
        BRMap.lootAt = BRMap.lootAt + 1
        local a, why = PlaceActor(gs, l.path, l.s)
        if a then
            local k = l.path == CRATE and 1 or 2
            if k == 2 then BRMap.shops = BRMap.shops or {}; table.insert(BRMap.shops, a) end
            BRMap.placed[k] = BRMap.placed[k] + 1
            if BRMap.placed[k] == 1 then Log("br loot: first " .. (k == 1 and "crate" or "station") .. " placed, active=" .. tostring(OX.Call(a, "IsActive"))) end
        else BRMap.lootFail = BRMap.lootFail + 1; Log("br loot: could not place " .. l.path:match("([%w_]+)$") .. ": " .. tostring(why)) end
    end
end

-- MINIMAP CHECK (2026-12-16): the minimap is blank on these maps. Reads once per match what the game has there (camera, picture,
-- bounds), changes nothing. Only with the file HostTools\\mapcheck.on (the owner's PC): the search costs one short hitch.
local function SoftPath(v)
    if v == nil then return "nil" end
    for _, f in ipairs({ function() return v:ToString() end, function() return v.AssetPath.PackageName:ToString() end,
                         function() return v:get():GetFullName() end }) do
        local ok, t = pcall(f)
        if ok and type(t) == "string" then return t == "" and "(empty)" or t end
    end
    return "(" .. type(v) .. ")"
end
local function Vec(v)
    local t = "?"
    pcall(function() t = string.format("%.0f,%.0f", v.X, v.Y) end)
    pcall(function() t = string.format("%.0f,%.0f,%.0f", v.X, v.Y, v.Z) end)
    return t
end
-- 1047's own overhead pictures of these maps ship with the game (found 2026-12-16); Drought's files are called Erosion
local MAP_PIC = { erosion = "/MAP_Erosion/T_UI_WorldMap_Drought", fracture = "/MAP_Fracture/T_UI_WorldMap_Fracture", glacier = "/MAP_Glacier/T_UI_WorldMap_Glacier",
                  inferno = "/MAP_Inferno/T_UI_WorldMap_Inferno", sanctum = "/MAP_Sanctum/T_UI_WorldMap_Sanctum" }
local function MapPicture()
    local full = ""
    pcall(function() full = OX.Lower(OX.GetGameState():GetFullName()) end)
    for k, path in pairs(MAP_PIC) do
        if full:find("multiteam_" .. k, 1, true) then return FindOrLoad(path .. "." .. path:match("([%w_]+)$")), path end
    end
end
-- the BR map widgets: what is in them, and (test, owner's PC) the overhead picture put in the empty image
local function MinimapWidgets()
    local pic, path = MapPicture()
    Log("minimap picture: " .. tostring(path) .. " loaded=" .. tostring(pic ~= nil))
    for _, w in ipairs(OX.FindAll({ "PortalWarsHangmanUIMinimapWidget" })) do
        local img, box = OX.Prop(w, "MapImage"), OX.Prop(w, "MinimapContainer")
        local has = "?"
        pcall(function() local t = img.Brush.ResourceObject; has = OX.Valid(t) and t:GetFullName() or "nothing" end)
        Log(string.format("minimap widget %s: visible %s, image %s holds %s, container %s, camera %s", OX.ClassName(w), tostring(OX.Call(w, "IsVisible")),
            tostring(OX.Valid(img)), has, tostring(OX.Valid(box)), tostring(OX.Valid(OX.Prop(w, "CachedMinimapCameraActor")))))
        if pic and OX.Valid(img) then
            local ok, err = pcall(function() img:SetBrushFromTexture(pic, false) end)
            Log("minimap widget: picture put in: " .. (ok and "ok" or tostring(err)) .. ", image visible " .. tostring(OX.Call(img, "IsVisible")))
        end
    end
end
local function MinimapCheck()
    for _, o in ipairs(OX.FindAll({ "PortalWarsUIMinimapCameraActor" })) do
        Log(string.format("minimap camera: at %s min %s max %s tex %sx%s extent %s ratio %s picture %s", Vec(OX.Call(o, "K2_GetActorLocation")),
            Vec(OX.Prop(o, "MinWorldCoordOffset")), Vec(OX.Prop(o, "MaxWorldCoordOffset")), tostring(OX.Prop(o, "TextureWidth")),
            tostring(OX.Prop(o, "TextureHeight")), tostring(OX.Prop(o, "MinimapViewFrustumExtent")), tostring(OX.Prop(o, "MinimapViewFrustumRatio")),
            SoftPath(OX.Prop(o, "MiniMapTexture"))))
    end
    for _, o in ipairs(OX.FindAll({ "GF1047MinimapVolume" })) do
        pcall(function()
            local c, e = {}, {}
            o:GetActorBounds(false, c, e, false)
            Log("minimap volume bounds: centre " .. Vec(c) .. " reach " .. Vec(e))
        end)
        pcall(function()
            local b = o:K2_GetRootComponent()
            Log("minimap volume scale " .. Vec(b:K2_GetComponentScale()) .. " yaw " .. tostring(b:K2_GetComponentRotation().Yaw))
        end)
        Log(string.format("minimap volume: at %s camera %s picture %s", Vec(OX.Call(o, "K2_GetActorLocation")),
            tostring(OX.Valid(OX.Prop(o, "MinimapCamera"))), SoftPath(OX.Prop(o, "MiniMapTexture"))))
    end
    for _, o in ipairs(OX.FindAll({ "PortalWarsUIMinimapViewModel" })) do
        local b = OX.Prop(o, "MinimapBounds")
        Log(string.format("minimap model: camera %s origin %s size %s scale %s bounds %s / %s picture %s", tostring(OX.Valid(OX.Prop(o, "ActiveMinimapCamera"))),
            Vec(OX.Prop(o, "MinimapOriginLocation")), Vec(OX.Prop(o, "MinimapImageSize")), tostring(OX.Prop(o, "MinimapViewScale")),
            Vec(OX.Prop(b, "Min")), Vec(OX.Prop(b, "Max")), SoftPath(OX.Prop(o, "MinimapImage"))))
    end
    local x0, x1, y0, y1 = math.huge, -math.huge, math.huge, -math.huge
    for _, p in ipairs(BRMap.starts or {}) do x0, x1, y0, y1 = math.min(x0, p.x), math.max(x1, p.x), math.min(y0, p.y), math.max(y1, p.y) end
    Log(string.format("minimap check done: start points reach x %.0f..%.0f y %.0f..%.0f", x0, x1, y0, y1))
end

local function BRMapTick(gs)
    local a = gs and OX.Addr(gs) or 0
    if a ~= BRMap.world then
        BRMap = { world = a, isCase = false, since = nil, starts = nil, anchor = {}, used = {}, done = {}, tries = {}, diedAt = {}, said = false }
        if a == 0 or not OX.InMatch(gs) or not OX.IsHost(gs) then return end
        local full = ""
        pcall(function() full = OX.Lower(gs:GetFullName()) end)
        BRMap.isCase = not full:find("hangman", 1, true)
    end
    if not BRMap.isCase then return end
    local seq = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
    local comp = nil
    if OX.Valid(seq) then pcall(function() comp = gs:GetComponentByClass(seq) end) end
    -- 2026-12-15 live test on Drought: this waited for round 0, but the game sits ~60 s in its "free roam" phase first (and
    -- !start had ended that phase, so round 0 never came). Now: go as soon as the BR mode itself (Primary) is running.
    if not OX.Valid(comp) or not tostring(PhaseTag()):find("Primary", 1, true) then BRMap.since = nil return end
    if not BRMap.since then BRMap.since = os.clock(); Log("br map: Battle Royale is running on a map without BR zones") end
    local idx = tonumber(OX.Prop(comp, "SequenceIndex")) or -1
    if idx ~= BRMap.idx then
        -- the game removes every body when round 0 starts: bring everyone straight back (from the sky), no respawn wait
        if idx == 0 then BRMap.freshUntil = os.clock() + 10 end
        BRMap.idx = idx; Log(string.format("br map: round index %d at %.0f s", idx, os.clock() - BRMap.since))
    end
    -- the game starts round 0 by itself. 2026-12-16 logs: 82-87 s after the mode begins; our push at 80 s came just before it, so the
    -- rounds were started twice: a round was skipped and the game took everybody's body away. Only step in long after that.
    if idx < 0 and not BRMap.kicked and os.clock() - BRMap.since > 150 then
        BRMap.kicked = true
        local ok, err = pcall(function() comp:StartNextSequence() end)
        Log("br map: rounds never started, starting them: " .. (ok and "ok" or tostring(err)))
    end
    local okz, ez = pcall(ZoneTick, gs, comp)
    if not okz and not Zone.err then Zone.err = true; Log("zone ERROR: " .. tostring(ez)) end
    local t = os.clock() - BRMap.since
    if idx >= 0 and not BRMap.dropped and t > 3 and BRMap.starts then BRMap.dropped = true; DropEveryone(gs) end
    FallingTick()
    if t > 25 and BRMap.starts and not BRMap.mapChecked then
        BRMap.mapChecked = true
        local f = io.open(MOD_DIR .. "mapcheck.on", "r")
        if f then
            f:close()
            local okm, em = pcall(MinimapCheck)
            if not okm then Log("minimap check ERROR: " .. tostring(em)) end
            local okw, ew = pcall(MinimapWidgets)
            if not okw then Log("minimap widgets ERROR: " .. tostring(ew)) end
        end
    end
    local okl, el = pcall(LootTick, gs, t)
    if not okl and not BRMap.lootErr then BRMap.lootErr = true; Log("br loot ERROR: " .. tostring(el)) end
    if t < 3 then return end                     -- 90 s: late loaders still get in, nobody joins mid-fight
    local n = SpawnSquads(false)
    if n > 0 and not BRMap.said then BRMap.said = true; Say("Battle Royale on this map: everyone gets a start point") end
end

local function OnCommand(text, sender, isLocal)
    local cmd, rest = text:match("^!(%a+)%s*(.*)$")
    if not cmd then return end
    cmd = OX.Lower(cmd)
    if cmd == "oxzone" then
        if not isLocal and not OX.IsHost() then OX.Later(1500, function() pcall(StyleHostsRing) end) end
        return
    end
    if not Commands[cmd] or not isLocal then return end

    if cmd == "banlist" then
        if #Bans == 0 then Say("Ban list is empty.") return end
        for i, b in ipairs(Bans) do
            if i > 8 then Say("... " .. (#Bans - 8) .. " more in banlist.txt") break end
            Say(string.format("%d. %s%s", i, b.name, b.reason ~= "" and (" - " .. b.reason) or ""))
        end
        return
    end

    if cmd == "unban" then
        local q = OX.Lower(OX.Trim(rest))
        for i, b in ipairs(Bans) do
            if (b.id ~= "" and b.id == q) or OX.Lower(b.name) == q then
                if b.shared then Say(b.name .. " is on the shared OX ban list - only OX staff can lift it") return end
                table.remove(Bans, i); SaveBans()
                Say("Unbanned " .. b.name)
                return
            end
        end
        Say("No ban found for '" .. rest .. "'")
        return
    end

    local where, players, authority = Context()
    if not where then Say("Not in a lobby or match.") return end

    if cmd == "help" then
        Say("Match: !start [force] !restart !endmatch !timeleft !time <set|add|remove> <m:ss> !zonelook <1-4> !zonespeed <fast|normal>")
        Say("!players !kick !ban !unban !banlist !addbot [n] !removebot [n] !shuffle !mute !unmute")
        Say("Ranked: !top !rank !last | Pass: !pass !passtop !rewards | Perf: !perf !fps !perfbench")
        Say("Comp: !comp !ready !forcestart !series bo3 A B !poi add <name> !claim <poi> !compinfo")
        return
    end

    if cmd == "addbot" or cmd == "removebot" then
        if where ~= "match" then Say("!" .. cmd .. " works in a match (set lobby bots in game settings).") return end
        if not authority then Say("Only the host can change bots.") return end
        local n = math.max(1, math.min(10, tonumber(OX.Trim(rest)) or 1))
        local comp = BotSpawner()
        if not comp and cmd == "addbot" then
            local why
            comp, why = CreateBotSpawner(n)
            if not comp then Say("Can't add bots here: " .. why .. ".") return end
        end
        if not comp then Say("There are no bots in this match.") return end
        local done = 0
        for _ = 1, n do
            local ok = pcall(function()
                if cmd == "addbot" then comp:SpawnOneBot() else comp:RemoveOneBot() end
            end)
            if ok then done = done + 1 end
        end
        Say((cmd == "addbot" and "Added " or "Removed ") .. done .. " bot(s)")
        return
    end

    if cmd == "shuffle" then
        if where ~= "lobby" then Say("!shuffle works in the lobby before the match.") return end
        if not authority then Say("Only the lobby leader can shuffle.") return end
        local vm = GetLobbyVM()
        local ok = vm and pcall(function() vm:RandomizeTeamsAsync() end)
        Say(ok and "Teams shuffled" or "Shuffle failed")
        return
    end

    if cmd == "mute" or cmd == "unmute" then
        if where ~= "lobby" then Say("!" .. cmd .. " works in the lobby.") return end
        local target, _, err = OX.ResolveArgs(players, rest)
        if not target then Say(err) return end
        local vm = GetLobbyVM()
        local ok = vm and pcall(function() vm:MutePlayer(target.vm, cmd == "mute") end)
        Say((ok and "" or "Failed to ") .. (cmd == "mute" and "Muted " or "Unmuted ") .. target.name)
        return
    end

    if cmd == "zonespeed" then
        local w = OX.Lower(OX.Trim(rest))
        if not authority then Say("Only the host can !zonespeed.")
        elseif w ~= "fast" and w ~= "normal" then Say("!zonespeed fast | normal (now " .. (ZoneFast and "fast" or "normal") .. ")")
        else
            ZoneFast = w == "fast"
            local f = io.open(MOD_DIR .. "zonespeed.txt", "w")
            if f then f:write(w); f:close() end
            Say("Zone speed: " .. w .. " (from the next round)")
        end
        return
    end

    if cmd == "zonelook" then
        local n = tonumber((rest:match("%d+")))
        if not authority then Say("Only the host can !zonelook.")
        elseif not n or n < 1 or n > 4 then Say("Zone wall: !zonelook 1 storm, 2 taller storm, 3 purple, 4 both (now " .. Look.n .. ")")
        else Say("Zone wall look " .. math.floor(n) .. ": " .. SetLook(math.floor(n))) end
        return
    end

    if cmd == "timeleft" then
        local comp, now, endT = MatchTimer()
        Say(comp and ("Time left: " .. Clock(endT - now)) or "No match timer running.")
        return
    end

    if cmd == "restart" or cmd == "endmatch" or cmd == "time" then
        if where ~= "match" then Say("!" .. cmd .. " works in a match.") return end
        if not authority then Say("Only the host can !" .. cmd .. ".") return end
        if cmd == "time" then
            local op, val = OX.Lower(rest):match("^(%a+)%s+(%S+)$")
            local secs = val and ParseTime(val)
            if not secs or not (op == "set" or op == "add" or op == "remove") then
                Say("Usage: !time set 10:00 | !time add 2:00 | !time remove 1:00") return
            end
            if InPreGame() then Say("Wait until the match has started.") return end
            local comp, now, endT = MatchTimer()
            if not comp then Say("No match timer running in this mode.") return end
            local new = op == "set" and now + secs or (op == "add" and endT + secs or endT - secs)
            new = math.floor(math.max(now + 5, new))
            local ok = pcall(function() comp.TimerData.EndTime = new end)
            pcall(function() comp:OnRep_TimerData() end)
            pcall(function() OX.GetGameState():ForceNetUpdate() end)
            Say(ok and ("Time left is now " .. Clock(new - now)) or "Couldn't change the timer.")
            return
        end
        -- both throw away a running match for everybody: ask twice
        if ConfirmCmd ~= cmd or os.clock() - ConfirmEnd > 15 then
            ConfirmEnd, ConfirmCmd = os.clock(), cmd
            Say("This stops the match for everyone. Type !" .. cmd .. " again within 15 s to confirm.")
            return
        end
        ConfirmCmd = ""
        if cmd == "restart" then
            local gm = GameMode()
            local ok = gm and pcall(function() gm:RestartGame() end)
            Log("restart: " .. tostring(ok))
            Say(ok and "Restarting the match" or "Restart failed")
        else
            Say(NextPhase() and "Ending the match" or "Couldn't end the match")
        end
        return
    end

    if cmd == "start" then
        if where ~= "match" then Say("In the lobby, press Play to start. !start skips the in-match wait.") return end
        if not authority then Say("Only the host can !start.") return end
        if BRMap.isCase and BRMap.since then
            -- never end phases or touch the timer here: that stopped the BR rounds for good (2026-12-15)
            BRMap.tries = {}
            local n, why = SpawnSquads(true)
            Say(n > 0 and ("Spawned " .. n .. " player(s)") or ("Nobody to spawn" .. (why and (": " .. why) or "") .. ". Rounds start by themselves after about a minute."))
            return
        end
        if OX.Lower(OX.Trim(rest)) == "force" then
            -- for a match stuck before the start with no countdown (Onslaught). Only from a pre-game phase.
            local tag = OX.Lower(PhaseTag())
            if not (tag:find("pregame", 1, true) or tag:find("prematch", 1, true) or tag:find("warmup", 1, true)) then
                Say("The match isn't in pre-game (phase: " .. PhaseTag() .. ").") return
            end
            local loaded = OX.Call(OX.Prop(OX.GetGameState(), "ExperienceManagerComponent"), "IsExperienceLoaded")
            if loaded == false then Say("The map is still loading - try again in a few seconds.") return end
            Say(NextPhase() and "Forcing the match to start" or "Couldn't force the start")
            return
        end
        local n, timers, waits, already = SkipWaiting()
        Log("start: phase '" .. PhaseTag() .. "'")
        if already then
            Say("The match is already underway - !start only shortens the pre-game countdown.")
        elseif timers + waits == 0 then
            Say("No countdown to shorten. If everyone has loaded in and it's stuck, type !start force")
        else
            Say("Starting in 3 seconds!")
        end
        return
    end

    if cmd == "players" then
        Log(where .. " players (" .. #players .. "), authority=" .. tostring(authority) .. ":")
        local names = {}
        for _, p in ipairs(players) do
            Log(string.format("  %s [%s]%s%s", p.name, p.id ~= "" and p.id or "no id",
                p.bot and " bot" or "", p.is_local and " you" or ""))
            table.insert(names, p.name .. (p.bot and "(bot)" or ""))
        end
        Say(#players .. " players: " .. table.concat(names, ", "))
        return
    end

    if not authority then Say("Only the host / lobby leader can " .. cmd .. ".") return end

    local target, reason, err = OX.ResolveArgs(players, rest)
    if not target then Say(err) return end
    reason = OX.Trim(reason or "")

    if cmd == "kick" then
        Kick(target, reason ~= "" and reason or "kicked by host", true)
        return
    end

    -- ban
    if target.is_local then Say("You can't ban yourself.") return end
    if not FindBan(target.id, target.name) then
        table.insert(Bans, {
            id = target.bot and "" or target.id, name = target.name,
            reason = reason, date = os.date("%Y-%m-%d"),
        })
        SaveBans()
    end
    Kick(target, reason ~= "" and ("banned: " .. reason) or "banned", true)
    Say("Banned " .. target.name .. (target.id ~= "" and not target.bot and " (by account)" or " (by name)"))
end

local PollChat = OX.ChatPoller(OnCommand)

--------------------------------------------------------------------------------
-- Loop
--------------------------------------------------------------------------------
local LastWhere = nil

LoadBans()

-- HostTools reads chat for every OX mod (see CHAT BUS in OXCommon), so it polls faster than its own work needs
OX.GameLoop(400, function()
    local ok, err = pcall(PollChat)
    if not ok then Log("chat ERROR: " .. tostring(err)) end
end)
if OX.WatchLogins then OX.WatchLogins() end

-- the rest of a drop or a group spawn: one player every 100 ms, only while there is work
OX.GameLoop(100, function()
    if not BRMap.isCase or not (BRMap.dropQ or BRMap.more) then return end
    local gs = OX.GetGameState()
    if not gs or OX.Addr(gs) ~= BRMap.world or not tostring(PhaseTag()):find("Primary", 1, true) then BRMap.dropQ, BRMap.more = nil, false return end
    local ok, err = pcall(function() if not DropNext(gs) and BRMap.more then SpawnSquads(false) end end)
    if not ok then
        BRMap.dropQ, BRMap.more = nil, false
        if not BRMap.err then BRMap.err = true; Log("br map ERROR: " .. tostring(err)) end
    end
end)

local Ticks = 0
OX.GameLoop(POLL_MS, function()
    Ticks = Ticks + 1
    if Ticks == 1 then Log("Poll loop running.") end
    if Ticks % 60 == 0 then pcall(RefreshSharedBans) end
    local ok, err = pcall(function()
        local gs = OX.GetGameState()
        local where = OX.InMatch(gs) and "match" or (GetLobbyVM() and "lobby") or nil
        local authority = false
        if where ~= LastWhere then
            LastWhere = where
            if where then
                local _, players, auth = Context()
                authority = auth
                Log("Now in " .. where .. " (" .. #players .. " players, authority=" .. tostring(authority) ..
                    ", gamestate=" .. OX.ClassName(gs) .. ")")
            end
        end
        Enforce(where, authority)
        local okb, eb = pcall(BRMapTick, gs)
        if not okb and not BRMap.err then BRMap.err = true; Log("br map ERROR: " .. tostring(eb)) end
    end)
    if not ok then Log("ERROR: " .. tostring(err)) end
end)

RegisterKeyBind(Key.F5, function()
    ExecuteInGameThread(function()
        Log("F5 diagnostic (loop ticks=" .. Ticks .. ", bans=" .. #Bans .. "):")
        for _, l in ipairs(OX.Diagnose()) do Log("  " .. l) end
        local where, players, authority = Context()
        Log("  context=" .. tostring(where) .. " players=" .. #players .. " authority=" .. tostring(authority))
        for _, p in ipairs(players) do
            Log(string.format("    %s [%s]%s%s", p.name, p.id ~= "" and p.id or "no id", p.bot and " bot" or "", p.is_local and " you" or ""))
        end
    end)
end)

-- 2026-12-10: was plain F6, which OXSkins uses for third person - every press spammed "Ban list reloaded" in chat
RegisterKeyBind(Key.F6, { ModifierKey.CONTROL }, function()
    ExecuteInGameThread(function() LoadBans(); Log("Ban list reloaded (" .. #Bans .. ")") end)
end)

-- NATIVE ENGINE FIXES (2026-12-15, source in native/oxnative.cpp): the host crashed when leaving a match if a player had
-- already dropped (engine bug in UIpConnection::LowLevelSend). The dll checks the game's bytes first and does nothing on
-- another version. Delete oxnative.dll to turn it off.
do
    local dll = MOD_DIR .. "oxnative.dll"
    local f = io.open(dll, "rb")
    if f then
        f:close()
        local ok, fn, err = pcall(package.loadlib, dll, "ox_apply_fixes")
        if ok and type(fn) == "function" then ok, err = pcall(fn) else ok = false end
        local st = io.open(MOD_DIR .. "oxnative_status.txt", "r")
        Log("native fixes: " .. (ok and st and OX.Trim(st:read("*a") or "") or ("not loaded: " .. tostring(err))))
        if st then st:close() end
    end
end

Log("Loaded. !help for commands | F5 diagnostic | Ctrl+F6 reload banlist.txt")
