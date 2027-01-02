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
-- 2026-12-26 BUG: names like "Name | clan tag" are real, and "|" separates the columns of our files. They are saved with "/", so they
-- have to be looked up that way too.
-- (a shared ban on such a name never matched, a saved one banned "Name")
local Bans = {}
function OX_BanName(n) return OX.Lower((tostring(n or ""):gsub("|", "/"))) end

local function LoadBans()
    Bans = {}
    local f = io.open(BANLIST_PATH, "r")                  -- 2026-12-26 BUG: without an own file the shared bans weren't read either
    for line in (f and f:lines() or function() end) do
        local l = OX.Trim(line)
        if l ~= "" and l:sub(1, 1) ~= "#" then
            local cols = {}
            for c in (l .. "|"):gmatch("([^|]*)|") do table.insert(cols, OX.Trim(c)) end
            if #cols >= 2 then
                table.insert(Bans, { id = cols[1], name = cols[2], reason = cols[3] or "", date = cols[4] or "" })
            end
        end
    end
    if f then f:close() end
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
            for _, b in ipairs(Bans) do if OX_BanName(b.name) == OX_BanName(cols[1]) then dup = true end end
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
        if not b.shared then f:write(string.format("%s | %s | %s | %s\n", b.id, (b.name:gsub("[|%c]", "/")), (b.reason:gsub("[|%c]", "/")), b.date)) end
    end
    f:close()
end

local function FindBan(id, name)
    for i, b in ipairs(Bans) do
        if b.id ~= "" and id ~= "" and b.id == id then return b, i end
        if b.name ~= "" and OX_BanName(b.name) == OX_BanName(name) and (b.id == "" or id == "") then return b, i end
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
    for _, c in ipairs(OX.FindAll(OX.PC_CLASSES)) do
        if OX.Addr(OX.Prop(c, "PlayerState")) == target then return c end
    end
    return nil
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
-- 2026-12-20 (owner: "loop the SGL / Reborn commands into ours"): lobby gates, after Splitgate Reborn's LobbyHost
-- moderation (/lock /unlock /whitelist /trust /limit; Splitgate-Architects/Splitgate-Mods, MIT). They reuse the ban kick.
-- Gate.locked: only players already here when it was locked may stay. Gate.wl: only trusted names (trusted.txt).
-- Gate.limit: at most N real players; the newest ones over the limit are removed.
Gate = { locked = false, seen = {}, wl = false, limit = 0, first = {}, trusted = {} }
do
    local f = io.open(MOD_DIR .. "trusted.txt", "r")
    if f then for l in f:lines() do l = OX.Lower(OX.Trim(l)); if l ~= "" and l:sub(1, 1) ~= "#" then Gate.trusted[l] = true end end f:close() end
end
function Gate.Save()
    local f = io.open(MOD_DIR .. "trusted.txt", "w")
    if not f then return end
    f:write("# names allowed in when !whitelist on (one per line); add with !trust <name>\n")
    for n in pairs(Gate.trusted) do f:write(n .. "\n") end
    f:close()
end
function Gate.On() return Gate.locked or Gate.wl or (Gate.limit or 0) > 0 end
function Gate.Check(players)
    local now, humans = os.clock(), {}
    for _, p in ipairs(players) do
        if not p.bot then
            local k = OX.Lower(p.name)
            Gate.first[k] = Gate.first[k] or now
            if not p.is_local then humans[#humans + 1] = p end
        end
    end
    for _, p in ipairs(humans) do
        local k = OX.Lower(p.name)
        -- 2026-12-26: a player who is still loading has no name yet (or "Player") and was thrown out, trusted or not. 15 s to get one.
        local unnamed = k == "" or k == "player"
        if unnamed then Gate.noname = Gate.noname or {}; local a = tostring(OX.Addr(p.ps or p.vm)); Gate.noname[a] = Gate.noname[a] or now; unnamed = now - Gate.noname[a] < 15 end
        if unnamed then                                    -- looked at again next second
        elseif Gate.wl and not Gate.trusted[k] then Kick(p, "this lobby is whitelist only")
        elseif Gate.locked and not Gate.seen[k] and not Gate.trusted[k] then Kick(p, "the lobby is locked")
        end
    end
    if (Gate.limit or 0) > 0 and #humans + 1 > Gate.limit then
        table.sort(humans, function(a, b) return (Gate.first[OX.Lower(a.name)] or 0) < (Gate.first[OX.Lower(b.name)] or 0) end)
        for i = Gate.limit, #humans do
            local p = humans[i]
            if p and not Gate.trusted[OX.Lower(p.name)] then Kick(p, "the lobby is full (limit " .. Gate.limit .. ")") end
        end
    end
end

local function Enforce(where, authority)
    if where ~= "match" then Pending = {} end
    if where ~= NotHostIn then NotHostIn = nil end
    if not next(Pending) and #Bans == 0 and not Gate.On() then return end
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
    if where and authority and Gate.On() then pcall(Gate.Check, players) end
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
                   restart = true, endmatch = true, timeleft = true, zonelook = true, effects = true, giveitem = true, itemtest = true, zonespeed = true, time = true,
                   pause = true, unpause = true, resume = true, continue = true, team = true, swap = true, spec = true, unspec = true,       -- spec: missing here until 2026-12-25, so it never ran
                   addbot = true, removebot = true, r = true, shuffle = true, mute = true, unmute = true, help = true,
                   lock = true, unlock = true, whitelist = true, trust = true, untrust = true, limit = true }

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
    -- 2026-12-25 (dubl hosting: !start froze everybody 507 ms): eight searches through all objects. Every phase class is a child of
    -- this one, and a search finds the children too, so one is enough.
    for _, cn in ipairs({ "GF1047GamePhaseAbility" }) do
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
local START_CLASSES = { "PlayerStart", "BP_Creative_PlayerStart_C" }      -- GF1047PlayerStart and CF1047PlayerStart are children of the first: found with it
local LootTick
local BRX = { set = {}, world = nil }
-- WHAT IS SLOW (2026-12-16): times a named part like pcall. Once a minute the log names the parts that took over 8 ms.
BRX.parts = {}
function BRX.Where(err)                                    -- the error plus the lines it came through (2026-12-28: an error out of a
    local t = {}                                           -- UE4SS call names no line, "items ERROR" could not be found)
    pcall(function()
        for l in debug.traceback("", 2):gmatch("main%.lua:(%d+)") do if #t < 5 then t[#t + 1] = l end end
    end)
    if type(err) == "table" then                           -- 2026-12-30 live: "items ERROR 1 of 10: table: 000...": say what is in it
        local w = {}
        pcall(function() for k, v in pairs(err) do if #w < 6 then w[#w + 1] = tostring(k) .. "=" .. tostring(v) end end end)
        err = "table {" .. table.concat(w, ", ") .. "}"
    end
    return tostring(err) .. (#t > 0 and " (lines " .. table.concat(t, " < ") .. ")" or "")
end
function BRX.Part(name, fn, ...)
    local t0 = os.clock()
    local ok, a, b = xpcall(fn, BRX.Where, ...)
    local d, p = os.clock() - t0, BRX.parts[name]
    if not p then p = { n = 0, sum = 0, max = 0, over = 0 }; BRX.parts[name] = p end
    p.n, p.sum, p.max = p.n + 1, p.sum + d, math.max(p.max, d)
    if d > 0.008 then p.over = p.over + 1 end
    return ok, a, b
end
function BRX.PartReport()
    local out = {}
    for name, p in pairs(BRX.parts) do
        if p.over > 0 or p.sum > 0.3 then out[#out + 1] = string.format("%s %dx, avg %.1f, max %.0f ms, %d slow", name, p.n, p.sum / p.n * 1000, p.max * 1000, p.over) end
    end
    BRX.parts = {}
    if #out > 0 then table.sort(out); Log("parts: " .. table.concat(out, " | ")) end
end
local BRMap = { world = 0, isCase = false, since = nil, starts = nil, anchor = {}, used = {}, done = {}, tries = {}, diedAt = {}, said = false }

-- pure: pick the start farthest from every chosen one (first: the one farthest from the middle)
local function FarthestStart(starts, chosen, used, inner)
    local best, bestD = nil, -1
    local cx, cy, cz = 0, 0, 0
    for _, p in ipairs(starts) do cx, cy, cz = cx + p.x / #starts, cy + p.y / #starts, cz + p.z / #starts end
    for i, p in ipairs(starts) do
        if not used[i] and not p.loot and (not inner or p.inner) then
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
local FALL_GE = "/MOD_Hangman/Ship/GE_FallingFromShip.GE_FallingFromShip_C"
local Falling = {}                                        -- player state address -> { ps, at }

local function AscOf(pawn)
    local asl = StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    local asc = OX.Valid(asl) and OX.Call(asl, "GetAbilitySystemComponent", pawn) or nil
    return OX.Valid(asc) and asc or nil
end
local Loaded = {}                                          -- path -> asset found (LoadObj, FindOrLoad)
local function FindOrLoad(path)
    local o = Loaded[path]
    if OX.Valid(o) then return o end
    o = StaticFindObject(path)
    if not OX.Valid(o) then pcall(function() LoadAsset(path) end); o = StaticFindObject(path) end
    Loaded[path] = OX.Valid(o) and o or nil
    return Loaded[path]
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
-- MAP BORDERS (2026-12-16, Drought: "it is spawning me outside the map"): the sky drop only looked for floor and free sky, and the
-- game's out-of-bounds areas also reach high up. Ask the game's own volumes, on the ground and all the way up the drop.
-- 2026-12-16 owner: "increase the height we spawn in so we can fly down and decide where to land". Units are cm: 200 m down to 18 m.
-- The highest one that stays inside the map's borders with free sky is used.
local HEIGHTS = { 20000, 16000, 13000, 10000, 8000, 6000, 4500, 3000, 1800 }
local RESPAWN_HEIGHT = 10000                              -- coming back in the middle of a round: less time in the air
local function Inside(v, x, y, z) return OX.Valid(v) and OX.Call(v, "IsPointInsideVolume", { X = x, Y = y, Z = z }) == true end
--------------------------------------------------------------------------------
-- SPAWN RULE (owner, 2026-12-16): a player must NEVER be put outside the map, or inside a box, crate, buy station or wall.
-- Every spot OX picks goes through LandSpot / DropHeight: inside the game's borders, floor below, and a free column as wide as a
-- body from knee height to the drop height. No spot passes = the player uses one of the map's own start points instead.
--------------------------------------------------------------------------------
local BODY = 85                                           -- a player is about 40; the rest is room for the small random offset
local function BodyBlocked(gs, x, y, z1, z2)
    local ksl, c, hit = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"), { R = 0, G = 0, B = 0, A = 0 }, nil
    local ok = pcall(function()
        hit = ksl:SphereTraceSingle(gs, { X = x, Y = y, Z = z1 }, { X = x, Y = y, Z = z2 }, BODY, 0, false, {}, 0, {}, true, c, c, 0.0)
    end)
    if not ok then return nil end                          -- unknown counts as "not free"
    return hit == true
end
local function NearLoot(x, y, room)
    for _, l in ipairs(BRMap.loot or {}) do
        if (l.s.x - x) ^ 2 + (l.s.y - y) ^ 2 < room * room then return true end
    end
    return false
end
-- 2026-12-26 (dubl hosting: 213 and 262 ms freeze 3 s into a match): six searches through all objects in one frame. Now one per pass
-- (10 a second), kept for this match. force = the host typed !spawn: whatever is missing is searched for at once.
BRX.STARTVOL = { "GF1047PlayableAreaVolume", "GF1047OutOfBoundsVolume" }
function BRX.Found(classes)
    local out, seen = {}, {}
    BRMap.found = BRMap.found or {}
    for _, cn in ipairs(classes) do
        BRMap.found[cn] = BRMap.found[cn] or OX.FindAll({ cn })
        for _, o in ipairs(BRMap.found[cn]) do
            local a = OX.Valid(o) and OX.Addr(o) or 0
            if a ~= 0 and not seen[a] then seen[a] = true; out[#out + 1] = o end
        end
    end
    return out
end
function BRX.FindStep()                                    -- one search; true = there was still one to do
    BRMap.found = BRMap.found or {}
    for _, list in ipairs({ START_CLASSES, BRX.STARTVOL }) do
        for _, cn in ipairs(list) do
            if not BRMap.found[cn] then BRMap.found[cn] = OX.FindAll({ cn }) return true end
        end
    end
    return false
end
local function LoadBorders()
    local B = { play = {}, out = {} }
    BRMap.borders = B
    local function share(v)                                 -- how many of the map's own start points lie in it
        local n = 0
        for _, s in ipairs(BRMap.starts) do if Inside(v, s.x, s.y, s.z) then n = n + 1 end end
        return n / math.max(1, #BRMap.starts)
    end
    -- 2026-12-16: asking the game 17 times per height for 25 heights cost 8-30 ms per spot. A box around each volume answers most of
    -- it here. The box is only trusted when every start point the game calls "inside" also lies in it.
    B.pbox, B.obox = {}, {}
    local boxes = 0
    local function boxOf(v)
        local c, e, box = {}, {}, nil
        pcall(function()
            v:GetActorBounds(false, c, e, false)
            if c.X and e.X and e.X > 1 and e.Y > 1 and e.Z > 1 then
                box = { c.X - e.X - 50, c.X + e.X + 50, c.Y - e.Y - 50, c.Y + e.Y + 50, c.Z - e.Z - 50, c.Z + e.Z + 50 }
            end
        end)
        if not box then return nil end
        for _, s in ipairs(BRMap.starts) do
            if (s.x < box[1] or s.x > box[2] or s.y < box[3] or s.y > box[4] or s.z < box[5] or s.z > box[6]) and Inside(v, s.x, s.y, s.z) then return nil end
        end
        boxes = boxes + 1
        return box
    end
    local seen = { 0, 0 }
    for _, v in ipairs(BRX.Found(BRX.STARTVOL)) do
        if OX.Call(v, "IsVolumeEnabled") ~= false then
            local play = OX.ClassName(v):find("PlayableArea", 1, true) ~= nil
            local part = share(v)
            seen[play and 1 or 2] = seen[play and 1 or 2] + 1
            -- a "playable area" no start point is in, or an "out of bounds" holding most of them, can't mean what its name says
            if play and part > 0 then table.insert(B.play, v); B.pbox[#B.play] = boxOf(v)
            elseif not play and part < 0.5 then table.insert(B.out, v); B.obox[#B.out] = boxOf(v) end
        end
    end
    Log(string.format("br map: borders: %d of %d playable areas and %d of %d out-of-bounds areas used, %d with a box", #B.play, seen[1], #B.out, seen[2], boxes))
end
local function InBounds(x, y, z)
    local B = BRMap.borders
    if not B then return true end
    local function may(box) return not box or (x >= box[1] and x <= box[2] and y >= box[3] and y <= box[4] and z >= box[5] and z <= box[6]) end
    for i, v in ipairs(B.out) do if may(B.obox and B.obox[i]) and Inside(v, x, y, z) then return false end end
    if #B.play == 0 then return true end
    for i, v in ipairs(B.play) do if may(B.pbox and B.pbox[i]) and Inside(v, x, y, z) then return true end end
    return false
end
-- how high above this ground spot may a player start? nil = not at all
local function DropHeight(gs, x, y, z)
    if not InBounds(x, y, z) then return nil end
    -- 2026-12-16 (a 24 player drop froze the host up to 225 ms): this ran up to 9 traces per spot. A higher column holds every
    -- lower one, so halving the list finds the same height in at most 4.
    local function Free(h) return BodyBlocked(gs, x, y, z + 60, z + h + 300) == false end
    local lo, hi, at = 1, #HEIGHTS, nil
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if Free(HEIGHTS[mid]) then at, hi = mid, mid - 1 else lo = mid + 1 end
    end
    if not at then return nil end                          -- no free sky: the borders don't matter
    local top, want = 0, HEIGHTS[at] + 200                 -- how far up the map's borders reach here
    while top < want and InBounds(x, y, z + top + 800) do top = top + 800 end
    for i = at, #HEIGHTS do if HEIGHTS[i] + 200 <= top then return HEIGHTS[i] end end
    return nil
end
-- spot i of a start point: 0 = the point itself, 1-12 = around it. Worked out when first needed (a line check costs up to 1 ms).
-- is there ground at about the same height all around this start point? No = a ledge, a cliff or the foot of one.
local function OpenGround(gs, s)
    if s.open == nil then
        local good = 0
        for k = 0, 7 do
            local x, y = s.x + math.cos(math.rad(k * 45)) * 900, s.y + math.sin(math.rad(k * 45)) * 900
            if InBounds(x, y, s.z) and Blocked(gs, x, y, s.z + 350, x, y, s.z - 450) == true then good = good + 1 end
        end
        s.open = good >= 6
    end
    return s.open
end
local function LandSpot(gs, s, i)
    s.lands = s.lands or {}
    if s.lands[i] ~= nil then return s.lands[i] or nil end
    local x, y = s.x, s.y
    if i > 0 then
        local far = i > 6
        local a = math.rad(i * 60 + (far and 30 or 0))
        x, y = s.x + math.cos(a) * (far and 1100 or 600), s.y + math.sin(a) * (far and 1100 or 600)
    end
    local ok = i == 0 or (InBounds(x, y, s.z) and Blocked(gs, s.x, s.y, s.z + 40, x, y, s.z + 40) == false
        and Blocked(gs, x, y, s.z + 40, x, y, s.z - 400) == true)
    local h = ok and DropHeight(gs, x, y, s.z) or nil
    s.lands[i] = h and { x = x, y = y, z = s.z, h = h, of = i == 0 and s or nil } or false
    return s.lands[i] or nil
end
local function SpotNearLoot(p)                              -- crates are placed after the first spots were worked out: asked again when there are more
    local n = #(BRMap.loot or {})
    if p.lootN ~= n then p.lootN, p.lootNear = n, NearLoot(p.x, p.y, 300) end
    return p.lootNear
end
-- works out landing spots ahead of time, SLICE seconds per call. true = there is more to do
local SLICE = 0.004
local function WarmSpots(gs)
    local starts, t0 = BRMap.starts, os.clock()
    if not starts or BRMap.warm == true or t0 < (BRMap.warmAt or 0) then return false end
    local w = BRMap.warm or { i = 0, s = 1 }
    BRMap.warm = w
    while os.clock() - t0 < SLICE do
        local s = starts[w.s]
        if not s then w.s, w.i = 1, w.i + 1; s = starts[1] end     -- the points themselves first, then the spots around them
        if not s or w.i > 12 then
            BRMap.warm = true
            local good, all = 0, 0
            for _, q in ipairs(starts) do for _, p in pairs(q.lands or {}) do all = all + 1; if p then good = good + 1 end end end
            Log(string.format("br map: landing spots ready: %d of %d usable", good, all))
            return false
        end
        if w.i == 0 and s.open == nil then OpenGround(gs, s) else LandSpot(gs, s, w.i); w.s = w.s + 1 end
    end
    BRMap.warmAt = os.clock() + math.min(0.25, (os.clock() - t0) * 10)      -- a slow map gets longer breaks, never more than about 10%
    return true
end
-- pure: cost of landing on p. Lower is better: inside the circle > not on a crate > away from other squads and taken spots > close by
local function LandCost(p, near, safe, recent, team, now)
    local d = (p.x - near.x) ^ 2 + (p.y - near.y) ^ 2
    if safe then
        local out = math.sqrt((p.x - safe.x) ^ 2 + (p.y - safe.y) ^ 2) - safe.r * 0.6
        if out > 0 then d = d + 1e14 + out * 1e8 end
    end
    if p.nearLoot then d = d + 1e13 end
    for _, o in ipairs(recent) do
        if now - o.at < 20 then
            local gap = math.sqrt((p.x - o.x) ^ 2 + (p.y - o.y) ^ 2)
            if gap < 300 then d = d + 2e12                                  -- exactly where someone is landing right now
            elseif o.team ~= team and gap < 3500 then d = d + (3500 - gap) * 1e8 end
        end
    end
    return d
end
-- picky: nil instead of a bad spot (low ceiling, ledge, taken) while there are places left to check; the caller asks again next pass
local function DropPoint(gs, near, team, picky)
    local cut = false
    local best, bestD, safe, now = nil, math.huge, BRMap.safe, os.clock()
    BRMap.landed = BRMap.landed or {}
    for i = #BRMap.landed, 1, -1 do if now - BRMap.landed[i].at > 20 then table.remove(BRMap.landed, i) end end
    -- nearest start points first; stop when a good spot turned up among the closest ones
    local order = {}
    for _, s in ipairs(BRMap.starts) do table.insert(order, { s = s, d = LandCost({ x = s.x, y = s.y }, near, safe, BRMap.landed, team, now) }) end
    table.sort(order, function(a, b) return a.d < b.d end)
    -- the first good spot wins. New spots are only worked out for a few ms per pass (picky: come back next pass; the rest of the
    -- list is being worked out by WarmSpots meanwhile)
    local room = picky and 0.006 or 0.015
    for _, o in ipairs(order) do
        for i = 0, 12 do
            if os.clock() - now > room and (picky or best) and (not o.s.lands or o.s.lands[i] == nil or o.s.open == nil) then cut = true break end
            local p = LandSpot(gs, o.s, i)
            if p and SpotNearLoot(p) then p = nil end
            local d = p and LandCost(p, near, safe, BRMap.landed, team, now) + (OpenGround(gs, o.s) and 0 or 2e12)
                + (p.h < 4500 and 3e12 or p.h < 8000 and 1.2e12 or 0) or math.huge       -- low ceiling: no time to steer (2 s fall, owner 2026-12-16)
            if d < bestD then best, bestD = p, d end
            if bestD < 1e12 then break end
        end
        if bestD < 1e12 or cut then break end
    end
    if picky and cut and bestD < 1e14 then return nil end                   -- 1e14 = outside the circle, handled below
    -- small circle: no start point inside it any more -> drop into the circle itself (owner 2026-12-15: "make sure the game spawns
    -- us in zone"). The spot it ends on is a real start point, so take that one when it is already inside.
    if safe then
        local function far(x, y) return math.sqrt((x - safe.x) ^ 2 + (y - safe.y) ^ 2) end
        if not best or far(best.x, best.y) > safe.r * 0.6 then
            local x, y, z = safe.x, safe.y, safe.z
            if safe.fx and far(safe.fx, safe.fy) <= safe.r * 0.6 then x, y = safe.fx, safe.fy end
            local j = math.floor(math.min(250, safe.r * 0.2))
            x, y, z = x + math.random(-j, j), y + math.random(-j, j), z or near.z
            local h = DropHeight(gs, x, y, z)
            if h and not NearLoot(x, y, 300) and Blocked(gs, x, y, z + 400, x, y, z - 1500) == true then return { X = x, Y = y, Z = z + math.min(h, RESPAWN_HEIGHT) } end      -- needs floor and border too
        end
    end
    if not best then return nil end
    table.insert(BRMap.landed, { x = best.x, y = best.y, team = team, at = now })
    local h = (BRMap.idx or -1) >= 1 and math.min(best.h, RESPAWN_HEIGHT) or best.h
    return { X = best.x + math.random(-30, 30), Y = best.y + math.random(-30, 30), Z = best.z + h }
end
-- 2026-12-16 (owner: "it just spawns me really high and I can't fly down"): GE_FallingFromShip only BLOCKS jump, jetpack and weapons
-- and brings the landing move. The steering is a movement mode of the game's own character movement, "controlled falling" = custom
-- mode 2 (BP_CharacterSkin_TP_Base treats 2 and 3 as controlled falling). The host sets it.
local DIVE = 2
local function MoveOf(ps)
    local pawn = OX.Valid(ps) and OX.Prop(ps, "PawnPrivate") or nil
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return nil end
    local m = OX.Prop(pawn, "CharacterMovement")
    return OX.Valid(m) and m or nil, pawn
end
local function Diving(m) return tonumber(OX.Prop(m, "MovementMode")) == 6 and tonumber(OX.Prop(m, "CustomMovementMode")) == DIVE end
local function StopDive(ps)                                  -- back to a normal fall with every ability free
    local m, pawn = MoveOf(ps)
    if not m then return end
    if Diving(m) then pcall(function() m:SetMovementMode(3, 0) end) end
    local ge, asc = FindOrLoad(FALL_GE), AscOf(pawn)
    if ge and asc then pcall(function() asc:RemoveActiveGameplayEffectBySourceEffect(ge, nil, -1) end) end
end
-- called every pass while someone is in the air: a new body can fall back to the normal mode in its first moments
local function KeepDive(f, t, x, y, z)
    if f.dive == false then return end
    local m = MoveOf(f.ps)
    if not m then return end
    if Diving(m) then
        if not f.dive then
            f.dive, f.x, f.y, f.z = true, x, y, z
            if not BRMap.diveSaid then
                BRMap.diveSaid = true
                local i = OX.Prop(m, "ControlledFallingInfo")
                Log(string.format("skydive: ON (speed %s to %s, steering %s)", tostring(OX.Prop(i, "MinSpeed")), tostring(OX.Prop(i, "TerminalSpeed")), tostring(OX.Prop(i, "MaxAcceleration"))))
            end
        end
        if t > 60 then f.dive = false; StopDive(f.ps); Log("skydive: over a minute in the air, switched off") end
        return
    end
    if f.dive or OX.Call(m, "IsMovingOnGround") == true then return end      -- it was on: the game ended it itself (landing)
    f.try = (f.try or 0) + 1
    if f.try > 8 then
        f.dive = false; StopDive(f.ps)
        Log(string.format("skydive: the game refused it for %s (mode %s/%s), abilities unlocked instead", OX.PSName(f.ps), tostring(OX.Prop(m, "MovementMode")), tostring(OX.Prop(m, "CustomMovementMode"))))
        return
    end
    pcall(function() m:SetMovementMode(6, DIVE) end)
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
        local px, py, pz = nil, nil, nil
        if OX.Valid(pawn) then pcall(function() local l = pawn:K2_GetActorLocation(); px, py, pz = l.X, l.Y, l.Z end) end
        if px then KeepDive(f, t, px, py, pz) end
        local off = px and BRMap.starts and not InBounds(px, py, pz)
        if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then Falling[k] = nil
        elseif off and (t < 2 or (f.out and os.clock() - f.out > 2.5)) then
            -- started outside, or steered out and stayed there: straight onto the nearest start point
            f.out = nil
            local i = NearestStart(BRMap.starts, { x = px, y = py, z = pz }, {})
            local s = i and BRMap.starts[i]
            if s then pcall(function() pawn:K2_SetActorLocation({ X = s.x, Y = s.y, Z = s.z + 30 }, false, {}, true) end) end
            Log(string.format("br map: %s was outside the map at %.0f,%.0f,%.0f, put back on a start point", OX.PSName(f.ps), px, py, pz))
        elseif off then f.out = f.out or os.clock()
        elseif t > 2 and (OX.Call(move, "IsMovingOnGround") == true or t > 120) then
            local ge, asc = FindOrLoad(FALL_GE), AscOf(pawn)
            if ge and asc then pcall(function() asc:RemoveActiveGameplayEffectBySourceEffect(ge, nil, -1) end) end
            if f.dive and t > 60 then StopDive(f.ps) end
            Log(string.format("br map: %s landed after %.0f s%s", OX.PSName(f.ps), t, f.dive and f.x and px
                and string.format(", skydive: flew %.0f sideways, %.0f down", math.sqrt((px - f.x) ^ 2 + (py - f.y) ^ 2), f.z - pz) or ", no skydive"))
            Falling[k] = nil
            BRX.landAt[k] = os.clock()
        else f.out = nil end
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
        local at = DropPoint(gs, a, OX.PSTeam(e.ps), (e.again or 0) < 60)
        if not at and (e.again or 0) < 65 then e.again = (e.again or 0) + 1; table.insert(q, 1, e); return true end      -- keep looking next pass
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
        if not force and BRX.FindStep() then BRMap.more = true return 0 end
        BRMap.starts = {}
        for _, o in ipairs(BRX.Found(START_CLASSES)) do           -- searched once per match
            local l = OX.Call(o, "K2_GetActorLocation")
            local x, y, z = nil, nil, nil
            pcall(function() x, y, z = l.X, l.Y, l.Z end)
            if x and z then table.insert(BRMap.starts, { x = x, y = y, z = z, obj = o }) end
        end
        LoadBorders()
        local all = BRMap.starts
        BRMap.starts = {}
        for _, q in ipairs(all) do if InBounds(q.x, q.y, q.z) then table.insert(BRMap.starts, q) end end
        Log(string.format("br map: %d start points on this map, %d of them outside the borders (not used)", #BRMap.starts, #all - #BRMap.starts))
        if #BRMap.starts == 0 then BRMap.starts, BRMap.borders = all, nil; Log("br map: borders made no sense here, ignored") end
        local mx, my, far, inner = 0, 0, 0, 0
        for _, q in ipairs(BRMap.starts) do mx, my = mx + q.x / #BRMap.starts, my + q.y / #BRMap.starts end
        for _, q in ipairs(BRMap.starts) do far = math.max(far, math.sqrt((q.x - mx) ^ 2 + (q.y - my) ^ 2)) end
        for _, q in ipairs(BRMap.starts) do
            q.inner = math.sqrt((q.x - mx) ^ 2 + (q.y - my) ^ 2) <= far * 0.6
            if q.inner then inner = inner + 1 end
        end
        Log(string.format("br map: %d start points in the inner part of the map (within %.0f of %.0f,%.0f)", inner, far * 0.6, mx, my))
    end
    local starts = BRMap.starts
    if #starts == 0 then return 0, "this map has no start points" end
    local n, failed, waiting = 0, 0, 0
    BRMap.more = false
    for _, ps in ipairs(PeopleFirst(OX.PlayerStates(gs))) do
        if not force and n + failed + waiting >= 1 then BRMap.more = true break end        -- one body per pass, the fast loop does the rest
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
                    -- 2026-12-16 (owner landed on the cliffs at the map's corner and slid down): "farthest apart" alone picks the edge of the
                    -- map first. Squads now come in over its inner part; they can still steer outwards.
                    i = FarthestStart(starts, chosen, BRMap.used, true) or FarthestStart(starts, chosen, BRMap.used)
                    BRMap.anchor[t] = i and starts[i] or nil
                end
                if not i then i = 1; for k = 2, #starts do if OX.Valid(starts[k].obj) and (starts[i].loot or not starts[k].loot and math.random(k) == 1) then i = k end end end    -- never leave anyone without a body
                local s = i and starts[i]
                -- 2026-12-16 (owner: "I spawned on the ground"): the search for open sky has a time limit per pass and came back with
                -- nothing. What it checked is remembered, so go on next pass (10 a second) instead of using the ground right away.
                local mate = s and MateSpot(gs, ps, team)
                local at = s and DropPoint(gs, mate or a or s, team, not force and (BRMap.noAir and BRMap.noAir[key] or 0) < 60)
                BRMap.noAir = BRMap.noAir or {}
                if s and not at and not force and (BRMap.noAir[key] or 0) < 65 then
                    BRMap.noAir[key] = (BRMap.noAir[key] or 0) + 1
                    BRMap.tries[key], BRMap.tryAt[key] = BRMap.tries[key] - 1, nil
                    waiting, BRMap.more = waiting + 1, true
                elseif s and OX.Valid(s.obj) then
                    if (BRMap.noAir[key] or 0) > 0 then Log(string.format("br map: open sky for %s %s after %d more tries", OX.PSName(ps), at and "found" or "NOT found", BRMap.noAir[key])) end
                    BRMap.noAir[key] = nil
                    BRMap.used[i] = true
                    -- everybody always comes in from the sky (2026-12-16, warm-up too), next to a living squad mate if there is one
                    local ok, err = BRX.Part("new body", function()
                        if at then gm:RestartPlayerAtTransform(c, { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = at, Scale3D = { X = 1, Y = 1, Z = 1 } })
                        else gm:RestartPlayerAtPlayerStart(c, s.obj) end
                    end)
                    local got = OX.Valid(OX.Prop(ps, "PawnPrivate"))
                    if got then
                        n = n + 1
                        if not OX.PSIsBot(ps) then Log(string.format("br map: %s comes in at %s", OX.PSName(ps), at and string.format("%.0f,%.0f,%.0f", at.X, at.Y, at.Z) or "a start point")) end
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
-- 2026-12-17 (owner: "the zone distance and the white wall don't match up"): the 50 was never measured. The damage and the map ring
-- use the true radius, the wall is drawn at radius * model size / RING_UNIT. Now the game measures the model once per session
-- (host and friends alike, so both read the same radius off the wall) and RING_UNIT becomes that.
function BRX.MeasureRing(a)
    if BRX.ringMeasured or not OX.Valid(a) then return end
    local c, e, l, sc = {}, {}, nil, nil
    local ok = pcall(function() a:GetActorBounds(false, c, e, false); l, sc = a:K2_GetActorLocation(), a:GetActorScale3D() end)
    if not ok or not e.X or not sc or not sc.X or math.abs(sc.X) < 0.01 or e.X < 1 then return end
    BRX.ringMeasured = true
    local unit = e.X / math.abs(sc.X)
    local off = math.sqrt((c.X - l.X) ^ 2 + (c.Y - l.Y) ^ 2)
    -- 2026-12-20 (owner: outside the wall he could see, no damage; logs measured 50.4, 55.2, 68.5, 70.3): the actor's bounds
    -- also hold the other parts on it, so the wall was drawn up to 29 % smaller than the damage circle. Measure the wall model
    -- alone (its mesh's own box); without that, keep 50.
    local own = nil
    pcall(function()
        local comp = a.StaticMeshComponent
        local mn, mx = {}, {}
        comp:GetLocalBounds(mn, mx)
        if mx.X and mn.X then own = (mx.X - mn.X) / 2 end
    end)
    Log(string.format("zone: ring model radius %s alone, %.1f with everything on it (was taken as %.0f), centre %.0f units off the actor",
        own and string.format("%.1f", own) or "?", unit, RING_UNIT, off))
    if own and own > 5 and own < 5000 and math.abs(own - RING_UNIT) / RING_UNIT > 0.02 then RING_UNIT = own end
end
-- 2026-12-16: the game runs 4 rounds on these maps (every log: 120, 105, 120, 60 s). The old list had 6 steps, so the circle
-- stopped at 18% and never closed. FAST (owner: "make it fast paced") = about 3:40 from landing to closed instead of 6:45.
-- The steps keep the far side of the wall near 450 units/s at most in fast mode.
-- 2026-12-25 (owner: "make a zone 5 where it fully closes, like in the endgame"): round 4 stops at a small circle now, round 5 closes it
-- completely. The game has that round itself (dubl's logs: index 5 comes 60 s after 4 and lasts 30 s, then 6).
local ZONE_STEPS = { 1, 0.66, 0.38, 0.15, 0.07, 0 }       -- share of the full circle at the start of round 1, 2, 3, 4, 5, and the end
local ZONE_WAIT = 0.3                                     -- first part of a round: the circle stands still
local ZONE_LAST = 4
-- 2026-12-16 (owner: "the zone is moving hella fast"): was 70/55/50/45 = 3:40 in all, now 6 minutes
local FAST_LEN = { 110, 95, 95, 60 }                       -- seconds per round in fast mode (only ever shortens a round)
local ZoneFast = true                                     -- !zonespeed fast | normal, saved in zonespeed.txt
do
    local f = io.open(MOD_DIR .. "zonespeed.txt", "r")
    if f then ZoneFast = not (f:read("*l") or ""):lower():find("normal", 1, true); f:close() end
end
local Zone = { world = 0 }

-- pure: radius and centre when the circle has the share f (0..1) of its full size.
-- The centre slides towards the final spot exactly as much as the circle shrinks: each circle lies inside the last one.
local function ZoneSize(z, f) return z.r0 * f, z.cx + (z.fx - z.cx) * (1 - f), z.cy + (z.fy - z.cy) * (1 - f) end
-- pure: share of the circle p (0..1) into a round that began at share from and ends at share to
local function ZoneShare(from, to, p)
    local k = math.max(0, math.min(1, (p - ZONE_WAIT) / (1 - ZONE_WAIT)))
    return from + (to - from) * k
end

-- 2026-12-17 (25-player match: 38 searches by name in a minute, 678 ms, worst 38 ms for an event's effect): what was found is kept.
-- Assets loaded once stay loaded for the session; Valid() is checked on every use, so a gone one is looked up again.
local function LoadObj(path)
    local o = Loaded[path]
    if OX.Valid(o) then return o end
    o = StaticFindObject(path)
    if not OX.Valid(o) then pcall(function() o = LoadAsset(path) end) end
    if not OX.Valid(o) then o = StaticFindObject(path) end
    Loaded[path] = OX.Valid(o) and o or nil
    return Loaded[path]
end
-- The real wall (BP_Hangman_SafeZone_Base) sets these from code; without them it is drawn invisible (live test 2026-12-15).
-- The older, simpler storm material goes on top as an overlay: it needs no settings, so the wall shows even if the first doesn't.
local RING_MAT2 = "/MOD_Hangman/Hazards/Common/MI_HangmanZone.MI_HangmanZone"
local Look = { mid = nil, n = 3, s = 8, real = true, mix = true }                  -- s = how strong the purple is, 1 (barely there) to 10 (solid)
-- 1047's own storm settings for these maps (BP_<map>_SafeZone_Circle in the 2025 files). The storm material follows the ground with
-- this height picture; without it the wall was drawn nowhere (2026-12-15 "I can't see the zone").
local STORM_MAP = {
    erosion = { rvt = "/MAP_Erosion/Desert_Materials/Landscape/Desert_BRN.Desert_BRN", height = 5500, offset = -5000 },
    sanctum = { rvt = "/MAP_Sanctum/RVT_Sanctum_BRN.RVT_Sanctum_BRN", height = 7500, offset = 0 },
    glacier = { rvt = "/MAP_Glacier/Glacier_Materials/Landscape/RVT_Glacier_BRN.RVT_Glacier_BRN", height = 7500, offset = 0 },
    fracture = { rvt = "/MAP_Fracture/RVT_Floating_Island.RVT_Floating_Island", height = 12000, offset = 0 },
    inferno = { rvt = "/MAP_Inferno/RVT_Inferno.RVT_Inferno", height = 9000, offset = 0 },
}
local function StormMap()
    local full = ""
    pcall(function() full = OX.Lower(OX.GetGameState():GetFullName()) end)
    for k, v in pairs(STORM_MAP) do if full:find("multiteam_" .. k, 1, true) then return v end end
end
-- !zonelook 1-4 (2026-12-15: the two looks on top of each other gave a solid brown wall with a blue foot). Saved in zonelook.txt.
--   1 storm only (as the real BR)   2 storm, taller   3 purple (default)   4 both, as first tested
-- The blue/brown seen in that test are MI_HangmanZone's own colours (00ADFF and black), so the storm material itself probably
-- doesn't show on these maps. The real zone is purple (owner), so look 3 = that material, coloured purple.
local LOOK_NAME = { "storm", "storm, taller", "see-through purple", "both", "old purple (solid from inside)" }
do
    local f = io.open(MOD_DIR .. "zonelook.txt", "r")
    if f then
        Look.n = math.max(1, math.min(5, tonumber(f:read("*l") or "") or 3))
        Look.s = math.max(1, math.min(10, tonumber(f:read("*l") or "") or 8))
        local which = f:read("*l")
        Look.real, Look.mix = which ~= "ours", which ~= "ours" and which ~= "real"      -- mix (2027-01-01, owner, screenshot 12-30 16:36): the real zone and a clean wall of the own colour
        Look.see, Look.flow = tonumber(f:read("*l") or ""), tonumber(f:read("*l") or "")
        Look.tint = math.max(1, math.min(10, tonumber(f:read("*l") or "") or 5))      -- 2026-12-29: 3 (17 %) could not be seen on Simulation; 8 is what the owner hosts with
        f:close()
    end
end
local function RingParams(x, y, z, r)
    local m = Look.mid
    if not OX.Valid(m) then return end
    pcall(function() m:SetVectorParameterValue(FName("Object Position BP"), { R = x, G = y, B = z, A = 0 }) end)
    -- the game only sets this in a test function, never in a real match: kept for look 4 alone
    if Look.n == 4 then pcall(function() m:SetScalarParameterValue(FName("HeightOffset"), (r / 100 - 40) * 100) end) end
end
-- 2026-12-16 (owner: "an option to change the colour of the zone in the client to whatever the person wants"): the launcher writes
-- zonecolor.txt, e.g. "#33CCFF". Only this player's own wall and map ring change. No file = purple.
local function ZoneColor()
    local f = io.open(MOD_DIR .. "zonecolor.txt", "r")
    local text = f and f:read("*l") or ""
    if f then f:close() end
    local hex = (text or ""):match("^%s*#?(%x%x%x%x%x%x)%s*$")
    Look.hex = hex or ""
    if not hex then return 0.45, 0.05, 1.0 end
    local function part(i) return (tonumber(hex:sub(i, i + 1), 16) / 255) ^ 2.2 end      -- screen colour -> the engine's linear colour
    return part(1), part(3), part(5)
end
function BRX.InnerWall(comp, pm)
    if OX.Valid(Look.inner) then pcall(function() Look.inner:K2_DestroyComponent(Look.inner) end) end
    Look.inner = nil
    local owner, mesh = OX.Call(comp, "GetOwner"), OX.Prop(comp, "StaticMesh")
    local cls = StaticFindObject("/Script/Engine.StaticMeshComponent")
    if not OX.Valid(owner) or not OX.Valid(mesh) or not OX.Valid(cls) then Log("zone: inside wall skipped (no owner/mesh)") return end
    local rel = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = -1, Y = 1, Z = 1 } }
    local c = OX.Call(owner, "AddComponentByClass", cls, false, rel, false)
    if not OX.Valid(c) then Log("zone: inside wall FAILED (component)") return end
    pcall(function() c:SetCollisionEnabled(0) end)
    pcall(function() c:SetCollisionResponseToAllChannels(0) end)
    pcall(function() c:SetCanEverAffectNavigation(false) end)
    pcall(function() c:SetStaticMesh(mesh) end)
    pcall(function() c:K2_AttachToComponent(comp, FName("None"), 0, 0, 0, false) end)
    pcall(function() c:SetRelativeScale3D({ X = -1, Y = 1, Z = 1 }) end)
    pcall(function() c:SetMaterial(0, pm) end)
    pcall(function() c:SetCastShadow(false) end)
    Look.inner = c
    Log("zone: inside wall added (mirrored, no collision)")
end
-- THE STORM IN ANY COLOUR (2026-12-30, owner about a colour laid over the wall: "you can kinda see the real zone, yuk, I want the whole
-- thing red"). The storm material has its purple picture built in, so its picture is drawn once more without colour (the game's own
-- simple material can take the colour out and lets it flow), and our wall shows that grey storm in the player's colour. The purple wall is hidden.
-- Tried live 2026-12-30: the game's moving materials don't work here. Drawn into a picture they are black (DF_Pan, HologramWaterCaustic), and
-- DF_Pan on the wall itself is invisible (16:43, "i can walk inside of it but it isn't showing"). So the wall keeps the engine's plain glass
-- (always seen so far) and WE move the storm inside its picture: two layers of it, drawn 30 times a second, sliding over each other.
BRX.STORM = { pic = "/MOD_Hangman/Hazards/Common/T_Hangman_TheRing.T_Hangman_TheRing", SIZE = 2048, W = 8192, H = 1024, GAIN = 4.2, SEE = 0.8, TURN = 1.2, LAST = 2,
    PLAIN = "/Game/VFX/Materials/Basics/M_BasicTransparentSprite.M_BasicTransparentSprite",
    -- 2027-01-01 (owner: "it's like the first old zone"): 4 pictures around a 470 m wall = one blurred patch on the screen, and two layers
    -- ADDED wash the dark parts out. The wall model shows the picture once around and once over 60 m of height (read from its file), so
    -- now 16 x 2 pictures, and the second layer MULTIPLIES the first: dark streaks stay dark.
    -- { times around (whole numbers, else there is a seam), times up, speed around, speed up (pictures a second), brightness }
    -- 19:04 (owner: "looks there but no flow"): the streaks stand upright, sliding slowly along themselves they seem to stand still. So: shorter,
    -- much faster up, and the two layers drift sideways against each other. !zonelook flow 1-10 (5 = as written here) changes it live.
    LAYERS = { { 16, 3.0, 0.060, 0.24, 6.0 }, { 11, 1.8, -0.085, 0.36, 8.5 } }, FLOW = 5 }
if Look.see then BRX.STORM.SEE = math.max(1, math.min(10, Look.see)) / 10 end
if Look.flow then BRX.STORM.FLOW = math.max(1, math.min(10, Look.flow)) end
function BRX.STORM.Want() return Look.real and not Look.mix and Look.n == 3 and (Look.hex or "") ~= "" and not BRX.STORM.bad end
function BRX.STORM.On() return BRX.STORM.Want() and BRX.STORM.up == true end
function BRX.STORM.Lib() return StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary") end
function BRX.STORM.New(gs, path)                           -- a paint from one of the game's materials
    local base = LoadObj(path)
    if not base then error(path:match("[^%.]+$") .. " not found") end
    local m = OX.Call(StaticFindObject("/Script/Engine.Default__KismetMaterialLibrary"), "CreateDynamicMaterialInstance", gs, base, FName("None"), 0)
    if not OX.Valid(m) then error("no paint") end
    return m
end
function BRX.STORM.Target(gs, w, h)
    local rt = BRX.STORM.Lib():CreateRenderTarget2D(gs, w, h, 2, { R = 0, G = 0, B = 0, A = 1 }, false, false)
    if not OX.Valid(rt) then error("no picture to draw on") end
    pcall(function() rt.AddressX, rt.AddressY = 0, 0 end)  -- repeats at the edges
    return rt
end
-- Live 2026-12-30: every picture drawn in the moment the zone starts was black (16:14, 16:23, 16:36), the ones drawn a second later were
-- fine: the game hasn't loaded the storm yet. So: draw, look, draw again until the storm is on it; the wall has the plain own colour so long.
function BRX.STORM.Grey(gs)                                -- the storm without its colour
    local S = BRX.STORM
    local pic = LoadObj(S.pic)
    if not pic then error("storm picture not found") end
    if not OX.Valid(S.grey) then S.grey = S.Target(gs, S.SIZE, S.SIZE) end
    local m = S.New(gs, S.PLAIN)
    m:SetTextureParameterValue(FName("MainTexture"), pic)
    for k, v in pairs({ TextureColorDesaturation = 1.0, TextureOpacityPower = 1.0, TextureOpacityScalar = 1.0 }) do m:SetScalarParameterValue(FName(k), v) end
    S.Lib():DrawMaterialToRenderTarget(gs, S.grey, m)
    return S.grey
end
function BRX.STORM.Flow(gs)                                -- one moment of the moving storm, in the own colour
    local S = BRX.STORM
    if not OX.Valid(S.grey) then S.Grey(gs) end
    local lib, c, now = S.Lib(), S.rgb, os.clock()
    S.t = (S.t or 0) + math.min(0.25, math.max(0, now - (S.at or now))) * S.FLOW / 5       -- own clock: a new speed doesn't make it jump
    S.at, S.drawn = now, (S.drawn or 0) + 1
    local t = S.t
    local world = gs:GetOuter():GetOuter()                 -- never GetWorld(): it crashes this build
    if not OX.Valid(world) then error("no world") end
    lib:BeginDrawCanvasToRenderTarget(gs, S.flow, {}, {}, {})
    local ok, err = pcall(function()
        local cv = world.CanvasForRenderingToTarget
        if not OX.Valid(cv) then error("no canvas") end
        for i, l in ipairs(S.LAYERS) do                    -- the first (grey) covers the old picture, the second (own colour) multiplies it
            local r, g, b = 1, 1, 1
            if i == 2 then r, g, b = c[1], c[2], c[3] end
            cv:K2_DrawTexture(S.grey, { X = 0, Y = 0 }, { X = S.W, Y = S.H }, { X = t * l[3] % 1, Y = t * l[4] % 1 }, { X = l[1], Y = l[2] },
                { R = r * l[5], G = g * l[5], B = b * l[5], A = 1 }, i == 1 and 0 or 4, 0, { X = 0.5, Y = 0.5 })
        end
    end)
    lib:EndDrawCanvasToRenderTarget(gs, { RenderTarget = S.flow })      -- always, also after an error
    if not ok then error(err) end
end
function BRX.STORM.Get(r, g, b)                            -- the picture for the wall and how much to brighten it, or nil
    local S, gs = BRX.STORM, OX.GetGameState()
    S.up = false
    if not S.Want() or not gs then return nil end
    if S.world ~= OX.Addr(gs) then S.world, S.grey, S.ready, S.waiting = OX.Addr(gs), nil, false, false end
    S.rgb = { r, g, b }
    if not S.ready then
        S.up = true                                        -- the purple wall stays away meanwhile
        if not S.waiting then S.waiting = true; S.Wait(gs, S.world, 1) end
        if not S.ready then return nil end
    end
    while not S.bad do
        local way = S.try or 1                             -- 1 = the moving storm, 2 = a still one and the wall turns
        local ok, err = pcall(function()
            if not OX.Valid(S.grey) then S.Grey(gs) end
            if way == 1 then
                if not OX.Valid(S.flow) then S.flow = S.Target(gs, S.W, S.H) end
                S.Flow(gs)
            end
        end)
        if ok then
            S.up = true
            if S.said ~= S.world .. "/" .. way then
                S.said = S.world .. "/" .. way
                Log("zone: storm in own colour: " .. (way == 1 and "moving picture" or "still picture, the wall turns"))
                if way == 1 then OX.Later(700, function() pcall(S.Check, gs, S.world) end) end
            end
            if way == 1 then return S.flow, 1.0 end
            return S.grey, S.GAIN
        end
        S.Next(err)
    end
end
function BRX.STORM.Next(why)
    local S = BRX.STORM
    Log("zone: storm in own colour, way " .. (S.try or 1) .. " FAILED: " .. tostring(why))
    S.try, S.flow = (S.try or 1) + 1, nil
    S.bad = S.try > S.LAST
end
function BRX.STORM.Check(gs, world, first)                 -- is the moving picture there, and does it move? (two looks, a second apart)
    local S = BRX.STORM
    if S.world ~= world or world ~= OX.Addr(OX.GetGameState()) or not S.On() or (S.try or 1) ~= 1 or not OX.Valid(S.flow) then return end
    local ok, hi, _, all = pcall(S.Look, gs, S.flow, S.W, S.H)
    if not ok then Log("zone: storm in own colour: can't look at the picture: " .. tostring(hi)) return end
    if not first then OX.Later(1000, function() pcall(S.Check, gs, world, all) end) return end
    local moved = 0
    for i, v in ipairs(all) do moved = math.max(moved, math.abs(v - first[i])) end
    Log("zone: storm in own colour: moving picture, brightest " .. hi .. ", changed by " .. moved .. " in a second")
    if hi < 8 then S.Next("black"); if OX.Valid(Look.comp) then pcall(BRX.Restyle) end return end
    local n = S.drawn or 0                                 -- does it go on? (for the log)
    OX.Later(20000, function()
        if S.world == world and S.On() and (S.try or 1) == 1 then Log("zone: storm in own colour: " .. ((S.drawn or 0) - n) .. " drawings in 20 s, flow " .. S.FLOW) end
    end)
end
function BRX.STORM.Look(gs, rt, w, h)                      -- a few points: the brightest, how far from grey, and all of them
    local S, hi, off, all = BRX.STORM, 0, 0, {}
    for i = 1, 6 do
        local c = S.Lib():ReadRenderTargetPixel(gs, rt, math.floor((w or S.SIZE) * (i - 0.5) / 6), math.floor((h or S.SIZE) * (0.15 + 0.1 * i)))
        all[i] = math.max(c.R, c.G, c.B)
        hi, off = math.max(hi, all[i]), math.max(off, math.abs(c.R - c.G))
    end
    return hi, off, all
end
function BRX.STORM.Wait(gs, world, n)                      -- draw and look until the storm is on the picture (10 s at most)
    local S = BRX.STORM
    if S.world ~= world or world ~= OX.Addr(OX.GetGameState()) or S.ready or S.bad then return end
    if not S.Want() then S.waiting = false return end
    local why, hi, off = nil, nil, nil
    if n > 1 and OX.Valid(S.grey) then                     -- looks at the drawing from half a second ago
        local ok, h, o = pcall(S.Look, gs, S.grey)
        if ok then hi, off = h, o else hi, off = 255, 0; Log("zone: storm in own colour: can't look at the picture: " .. tostring(h)) end
    end
    if hi and off > 60 then why = "still purple"
    elseif hi and hi >= 8 then
        S.ready = true
        Log("zone: storm in own colour: picture ready after " .. (n - 1) .. " drawing(s), brightest " .. hi)
        if OX.Valid(Look.comp) then pcall(BRX.Restyle) end
        return
    elseif n > 20 then why = "still black after 10 s"
    else
        local ok, err = pcall(S.Grey, gs)
        if not ok then why = tostring(err) end
    end
    if why then
        S.bad = true
        Log("zone: storm in own colour FAILED: " .. why)
        if n > 1 and OX.Valid(Look.comp) then pcall(BRX.Restyle) end
        S.up = false
        return
    end
    OX.Later(500, function() S.Wait(gs, world, n + 1) end)
end
function BRX.STORM.Order(...)                              -- the see-through parts in a fixed order, after windows and other glass
    for i, c in ipairs({ ... }) do if c and OX.Valid(c) then pcall(function() c:SetTranslucentSortPriority(19 + i) end) end end
end
function BRX.STORM.Tick()                                  -- 30 times a second while a zone in an own colour is up
    local S, F, gs = BRX.STORM, BRX.FENCE, OX.GetGameState()
    if not S.On() or not S.ready or not gs or S.world ~= OX.Addr(gs) or not OX.Valid(Look.comp) then return end
    if (S.try or 1) == 1 then
        if not OX.Valid(S.flow) then return end
        local ok, err = pcall(S.Flow, gs)
        if not ok then S.Next(err); pcall(BRX.Restyle) end
        return
    end
    if S.noTurn or not OX.Valid(F.own) then return end     -- still picture: a round wall that turns only moves its pattern
    local ok, e = pcall(function() F.own:K2_SetWorldRotation({ Pitch = 0, Yaw = (os.clock() * S.TURN) % 360, Roll = 0 }, false, {}, true) end)
    if not ok then S.noTurn = true; Log("zone: the wall can't turn: " .. tostring(e)) end
end
local function StyleRing(comp)
    if OX.Valid(Look.inner) then pcall(function() Look.inner:K2_DestroyComponent(Look.inner) end) end
    Look.inner = nil
    Look.comp = comp
    local zr, zg, zb = ZoneColor()
    local base, old = LoadObj(RING_MAT), LoadObj(RING_MAT2)
    local mid = base and OX.Call(comp, "CreateDynamicMaterialInstance", 0, base, FName("OX_Ring"))
    Look.mid = OX.Valid(mid) and mid or nil
    if Look.mid then
        pcall(function()
            local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            mid:SetScalarParameterValue(FName("CreationTime"), gps:GetTimeSeconds(comp) - 10)      -- already faded in
        end)
        local sm = StormMap()
        local rvt = sm and LoadObj(sm.rvt)
        local okr = rvt and pcall(function() mid:SetRuntimeVirtualTextureParameterValue(FName("Height RVT"), rvt) end) or false
        pcall(function() mid:SetScalarParameterValue(FName("WallHeight"), Look.n == 2 and 20000.0 or (sm and sm.height or 7500.0)) end)
        pcall(function() mid:SetScalarParameterValue(FName("WallOffset"), sm and sm.offset or 0.0) end)
        if Look.n ~= 3 then Log("zone: storm wall ground data " .. (okr and "set" or (rvt and "could not be set" or "not found on this map"))) end
    end
    local over = false
    if Look.n == 3 then
        -- 2026-12-16 screenshots: the game's purple is see-through from outside but solid from inside, whatever its settings. The
        -- engine's plain see-through material has one opacity for both sides, and we choose it: strength 1-10 = 7 % to 52 %.
        local wm = LoadObj("/Engine/EngineMaterials/Widget3DPassThrough_Translucent.Widget3DPassThrough_Translucent")
        local white = LoadObj("/Engine/EngineResources/WhiteSquareTexture.WhiteSquareTexture")
        local pm = wm and white and OX.Call(comp, "CreateDynamicMaterialInstance", 0, wm, FName("OX_Glass"))
        local storm, bright = nil, nil
        if OX.Valid(pm) then storm, bright = BRX.STORM.Get(zr, zg, zb) end
        local ok = OX.Valid(pm) and pcall(function()
            pm:SetTextureParameterValue(FName("SlateUI"), storm or white)
            pm:SetScalarParameterValue(FName("OpacityFromTexture"), storm and 0.0 or 1.0)
            if storm then
                -- the moving picture is in the own colour already, the still one is grey
                local still = (BRX.STORM.try or 1) ~= 1
                pm:SetVectorParameterValue(FName("TintColorAndOpacity"), { R = still and zr * bright or 1, G = still and zg * bright or 1, B = still and zb * bright or 1, A = BRX.STORM.SEE })
                pm:SetTextureParameterValue(FName("OX_Keep"), BRX.STORM.grey)      -- not used by the paint, it only keeps the game from deleting it
                return
            end
            pm:SetVectorParameterValue(FName("TintColorAndOpacity"), { R = zr, G = zg, B = zb, A = 0.02 + 0.05 * (BRX.REAL.On() and (Look.tint or 5) or Look.s) })      -- over the real wall: only a tint
        end)
        -- 2026-12-20 (owner, hosting a BR: "inside the zone we can't see the outside", strength 3 = 17 %): only slot 0 was
        -- see-through; the wall model's other slots kept the game's solid storm. Every slot gets the same glass now.
        local nmat = OX.Call(comp, "GetNumMaterials")
        local slots = tonumber(nmat) or 1
        if ok and slots > 1 then for i = 1, slots - 1 do pcall(function() comp:SetMaterial(i, pm) end) end end
        -- 2026-12-20 (owner, in a BR: "there's no zone there, I'm inside the zone"): the glass is one-sided and the ring's faces
        -- point outward, so from inside nothing is drawn. A mirrored copy (scale X -1 turns the faces inward) shows the inside.
        if ok then pcall(BRX.InnerWall, comp, pm) end
        Log("zone: see-through wall strength " .. Look.s .. " on " .. slots .. " material slot(s) " .. (ok and "ON" or ("FAILED (material " .. tostring(wm ~= nil) .. ", white " .. tostring(white ~= nil) .. ")")))
        if not ok and old then pcall(function() comp:SetMaterial(0, old) end) end
        pcall(function() comp:SetOverlayMaterial(nil) end)
        -- 2026-12-30 (owner's screenshot: no zone behind windows; "a flickering issue inside the zone")
        BRX.STORM.Order(comp, Look.inner)
        Look.mid = nil
    elseif Look.n == 5 and old then
        local pm = OX.Call(comp, "CreateDynamicMaterialInstance", 0, old, FName("OX_Purple"))
        if OX.Valid(pm) then
            local ok = pcall(function()
                pm:SetVectorParameterValue(FName("Primary Color"), { R = zr, G = zg, B = zb, A = 1.0 })
                pm:SetVectorParameterValue(FName("Secondary Color"), { R = zr * 0.3, G = zg * 0.3, B = zb * 0.35, A = 1.0 })
                -- 2026-12-16 "it's still not see-through": the game's values (strength 10 here) give a solid pink foot
                local k = Look.s / 10
                pm:SetScalarParameterValue(FName("General Intensity"), 2.0 * k)
                pm:SetScalarParameterValue(FName("Emissive Intensity"), 2.0 * math.max(k, 0.3))
                pm:SetScalarParameterValue(FName("Depth Fade Opacity"), 1.0 * k)
                pm:SetScalarParameterValue(FName("Topo Intensity"), 50.0 * k)
            end)
            Log("zone: purple wall strength " .. Look.s .. " " .. (ok and "ON" or "FAILED (colours not set)"))
        else pcall(function() comp:SetMaterial(0, old) end); Log("zone: purple wall FAILED, plain colours") end
        pcall(function() comp:SetOverlayMaterial(nil) end)
        Look.mid = nil
    elseif Look.n == 4 then over = old and pcall(function() comp:SetOverlayMaterial(old) end) or false
    else pcall(function() comp:SetOverlayMaterial(nil) end) end
    Log("zone: wall look " .. Look.n .. " (" .. LOOK_NAME[Look.n] .. "): storm=" .. tostring(Look.mid ~= nil) .. " overlay=" .. tostring(over))
    return Look.mid ~= nil or over or Look.n == 3 or Look.n == 5
end
function BRX.Restyle() StyleRing(Look.comp); BRX.FENCE.View() end
-- the colour may change while the match runs (looked at every 2 s)
local function ZoneColorTick()
    if not OX.Valid(Look.comp) then return end
    local was = Look.hex
    ZoneColor()
    if was ~= Look.hex then pcall(StyleRing, Look.comp); pcall(BRX.FENCE.View); Log("zone: colour is now " .. (Look.hex ~= "" and "#" .. Look.hex or "purple")) end
end
local function SaveLook()
    local f = io.open(MOD_DIR .. "zonelook.txt", "w")
    if f then f:write(Look.n .. "\n" .. Look.s .. "\n" .. (Look.mix and "mix" or Look.real and "real" or "ours") .. "\n" .. math.floor(BRX.STORM.SEE * 10 + 0.5) .. "\n" .. BRX.STORM.FLOW .. "\n" .. (Look.tint or 5)); f:close() end
end
function BRX.STORM.Speed(n)                                -- !zonelook flow 1-10
    n = tonumber(n)
    if n then BRX.STORM.FLOW = math.max(1, math.min(10, math.floor(n))); SaveLook() end
    return BRX.STORM.FLOW
end
local function SetLook(n, strength)
    Look.real, Look.mix = n == 6 or n == 7, n == 7
    if Look.real then
        n = 3
        if strength and Look.mix then Look.tint = math.max(1, math.min(10, math.floor(strength)))
        elseif strength then BRX.STORM.SEE = math.max(1, math.min(10, math.floor(strength))) / 10 end      -- how solid the storm in an own colour is
        strength = nil
    end
    Look.n = n
    if strength then Look.s = math.max(1, math.min(10, math.floor(strength))) end
    SaveLook()
    if OX.Valid(Look.comp) then pcall(StyleRing, Look.comp) end
    pcall(BRX.FENCE.View)
    return Look.mix and "the real zone and a clean wall of your colour" or Look.real and "the real Battle Royale zone" or LOOK_NAME[n]
end

-- pure: direction as a turn around the up axis, and the distance as a share of the radius
function BRX.Aim(dx, dy, r0)
    local d = math.sqrt(dx * dx + dy * dy)
    if d < 1 then return 0, 1, 0 end
    local w = math.sqrt(math.max(0, (1 + dx / d) / 2))
    if w < 0.0001 then return 1, 0, d / r0 end
    return dy / d / (2 * w), w, d / r0
end
-- pure: the circle this round ends at, from the wall as it is now. share = distance to the final spot / radius (the same at any size)
function BRX.NextRing(x, y, r, yaw, share, r0, to)
    local a = math.rad(yaw)
    local fx, fy = x + math.cos(a) * share * r, y + math.sin(a) * share * r
    local k = math.max(0, math.min(1, to * r0 / math.max(r, 1)))
    return fx + (x - fx) * k, fy + (y - fy) * k, r * k
end
-- EVENTS ON OTHER PLAYERS' MAPS (2026-12-17): an invisible actor without a model that the game sends to everyone. Where it stands =
-- the event's place, width = its size, height = which event and whether it has started. Depth 7.25 = how OX players recognise it.
BRX.EVLIST = { "damage", "time", "emp", "sale", "loot", "legend" }       -- only ever add at the end: older versions count on the order
BRX.MARK = 7.25
function BRX.MarkCode(name, on)
    for i, n in ipairs(BRX.EVLIST) do if n == name then return 1000 + i * 10 + (on and 5 or 0) end end
    return 1
end
function BRX.MarkRead(z)
    local c = math.floor((tonumber(z) or 0) + 0.5)
    if c < 1010 then return nil, false end
    return BRX.EVLIST[math.floor((c - 1000) / 10)], c % 10 == 5
end
function BRX.Mark(ev)                                      -- host: show this event to the others, nil = none
    local a = BRX.marker
    if not OX.Valid(a) then return end
    pcall(function()
        if ev then a:K2_SetActorLocation({ X = ev.x, Y = ev.y, Z = 0 }, false, {}, true) end
        a:SetActorScale3D({ X = ev and ev.r / RING_UNIT or 1, Y = BRX.MARK, Z = ev and BRX.MarkCode(ev.name, ev.on) or 1 })
        a:ForceNetUpdate()
    end)
end
-- 2026-12-25 (guests' logs of 12-20: every look for the wall costs 83-143 ms, because the engine first lists all 11,396 placed
-- models): the host hangs a hidden point on the wall and one on the event marker. There are only a few TargetPoints in a match, so
-- a guest finds those at once and reads the wall as the point's owner. X = 1 wall, 2 event marker. Older guests ignore them.
BRX.POINT = 970000
-- !shuffle (2027-01-01, a friend as host in a BR lobby: nothing happened, yet it said "Teams shuffled"). The game's own shuffle gives no answer,
-- so the teams are compared 1.5 s later; unchanged = we move the players ourselves, and only say what really happened.
BRX.SHUF = {}
function BRX.SHUF.Read(vm)                                 -- who sits where: { addr = { lp =, team = } }, how many players, how many teams
    local at, n, teams, ids = {}, 0, 0, {}
    OX.EachObj(OX.Prop(vm, "Teams"), function(t)
        local id = nil
        pcall(function() id = t.TeamID.TeamID end)
        if id == nil then return end
        teams = teams + 1; ids[teams] = id
        OX.EachObj(OX.Prop(t, "Players"), function(lp) n = n + 1; at[OX.Addr(lp)] = { lp = lp, team = id, n = n } end)
    end)
    return at, n, teams, ids
end
-- 2027-01-02 (owner: "the shuffle command didn't work"; log: 5 players, 2 moved): it only dealt out the SAME seats again, so 4 + 1 stayed 4 + 1
-- with two people swapped. Now: even teams (sizes differ by 1 at most), everybody on one team = split over two, and other teammates than before.
function BRX.SHUF.Plan(at, ids)                            -- pure: who goes where = { addr = team }, how many change team; nil = can't
    local who, used, has = {}, {}, {}
    for k, p in pairs(at) do who[#who + 1] = { k = k, n = p.n, team = p.team } end
    table.sort(who, function(a, b) return a.n < b.n end)
    for _, w in ipairs(who) do if not has[w.team] then has[w.team] = true; used[#used + 1] = w.team end end
    for _, id in ipairs(ids) do if #used < 2 and not has[id] then has[id] = true; used[#used + 1] = id end end
    if #who < 2 or #used < 2 then return nil end
    local function mix(t) for i = #t, 2, -1 do local j = math.random(i); t[i], t[j] = t[j], t[i] end end
    local best, bestMoved, score = nil, 0, -1
    for _ = 1, 60 do
        local seats, moved, pairs2 = {}, 0, 0
        mix(used)                                          -- which team gets the odd player is random too
        for i = 1, #who do seats[i] = used[(i - 1) % #used + 1] end
        mix(seats)
        for i, w in ipairs(who) do
            if seats[i] ~= w.team then moved = moved + 1 end
            for j = i + 1, #who do if (seats[i] == seats[j]) ~= (w.team == who[j].team) then pairs2 = pairs2 + 1 end end
        end
        local sc = (pairs2 > 0 and 1000 or 0) + math.min(moved, math.ceil(#who / 2))      -- new teammates first, then at least half of them moving
        if moved > 0 and sc > score then
            best, bestMoved, score = {}, moved, sc
            for i, w in ipairs(who) do best[w.k] = seats[i] end
            if sc >= 1000 + math.ceil(#who / 2) then break end
        end
    end
    return best, bestMoved
end
function BRX.SHUF.Moved(a, b)
    local n = 0
    for k, p in pairs(a) do if b[k] and b[k].team ~= p.team then n = n + 1 end end
    return n
end
function BRX.SHUF.Go()
    local S, vm = BRX.SHUF, GetLobbyVM()
    if S.busy and os.clock() - S.busy < 12 then Say("Still shuffling...") return end
    if not vm then Say("Shuffle failed: no lobby found") return end
    local before, n, teams = S.Read(vm)
    if teams < 2 then Say("This mode has no teams to shuffle.") return end
    if n < 2 then Say("Shuffle needs at least 2 players.") return end
    S.busy = os.clock()
    local ok, err = pcall(function() vm:RandomizeTeamsAsync() end)
    local function done(text) S.busy = nil; Say(text) end
    local function still() return OX.Valid(vm) and OX.Addr(GetLobbyVM()) == OX.Addr(vm) end      -- the match may have started meanwhile
    OX.Later(1500, function()
        if not still() then S.busy = nil return end
        local now, _, _, ids = S.Read(vm)
        local moved = S.Moved(before, now)
        Log("shuffle: the game moved " .. moved .. " of " .. n .. " players in " .. teams .. " teams" .. (ok and "" or " (" .. tostring(err) .. ")"))
        if moved > 1 and moved * 2 >= n then done("Teams shuffled: " .. moved .. " of " .. n .. " players changed team") return end
        local plan = S.Plan(now, ids)
        if not plan then done("Shuffle failed: there is nobody to swap. Use !team <player> <number>.") return end
        local pass, last = 0, nil
        local function push()                              -- a full team says no: whoever is still wrong gets another try when seats are free
            pass = pass + 1
            local left, seats, size = 0, S.Read(vm), {}
            local wrong = 0
            for k, p in pairs(seats) do if plan[k] and plan[k] ~= p.team then wrong = wrong + 1 end; size[p.team] = (size[p.team] or 0) + 1 end
            if wrong > 0 and wrong == last then            -- two full teams wait for each other: one player sits in the emptiest team meanwhile
                local free = nil
                OX.EachObj(OX.Prop(vm, "Teams"), function(t) pcall(function() local id = t.TeamID.TeamID; if not free or (size[id] or 0) < (size[free] or 0) then free = id end end) end)
                for k, p in pairs(seats) do
                    if plan[k] and plan[k] ~= p.team and p.team ~= free then pcall(function() vm:AddOrMovePlayerToTeamAsync(p.lp, { TeamID = free }) end) break end
                end
                seats = S.Read(vm)
            end
            last = wrong
            for k, p in pairs(seats) do
                if plan[k] and plan[k] ~= p.team then left = left + 1; pcall(function() vm:AddOrMovePlayerToTeamAsync(p.lp, { TeamID = plan[k] }) end) end
            end
            OX.Later(1000, function()
                if not still() then S.busy = nil return end
                if left > 0 and pass < 7 then push() return end
                local m = S.Moved(before, S.Read(vm))
                Log("shuffle: moved by OX: " .. m .. " of " .. n .. ", tries " .. pass)
                done(m > 0 and ("Teams shuffled: " .. m .. " of " .. n .. " players changed team") or "Shuffle failed: the game didn't let OX move anybody")
            end)
        end
        push()
    end)
end
-- 2027-01-01 (owner as a friend's guest on a 430 m circle: "the zone isn't moving, it's stuck", 0 and then 7 of 20 pieces, no pointers, the
-- middle piece came and went). "Always relevant" on one actor does nothing in this game: its network system (Iris) asks the CLASS, and
-- everything else is only sent to players within 150 m of it. So the class says it, before the first one is made. The game itself never
-- sends any of these but StaticMeshActor; for that one (asked only once per match) the distance goes up to 2 km as well.
BRX.FAR = 200000
function BRX.ForAll(a, path)                               -- host: path = the class, before it is made; a = one actor, before it is sent
    if path then
        pcall(function()
            local d = StaticFindObject((path:gsub("%.([^%.]+)$", ".Default__%1")))
            if OX.Valid(d) and not OX.Bool(d.bAlwaysRelevant) then d.bAlwaysRelevant = true end
        end)
    end
    if not a then return end
    pcall(function() a.bAlwaysRelevant = true end)
    if not pcall(function() a:SetNetCullDistanceSquared(BRX.FAR ^ 2) end) then pcall(function() a.NetCullDistanceSquared = BRX.FAR ^ 2 end) end
end
BRX.points = {}
function BRX.PointAt(gs, target, what, more)               -- more: one number for the friends (!addzone: size of the next circle)
    if OX.Valid(BRX.points[what]) then pcall(function() BRX.points[what]:K2_DestroyActor() end) end
    BRX.points[what] = nil
    if not OX.Valid(target) then return end
    local ok, err = pcall(function()
        local gps, cls = StaticFindObject("/Script/Engine.Default__GameplayStatics"), StaticFindObject("/Script/Engine.TargetPoint")
        local at = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = what, Y = math.floor(more or 0), Z = BRX.POINT }, Scale3D = { X = 1, Y = 1, Z = 1 } }
        BRX.ForAll(nil, "/Script/Engine.TargetPoint")
        local p = gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, target, 0)
        if not OX.Valid(p) then error("the game made none") end
        BRX.ForAll(p)
        p:SetReplicates(true)
        gps:FinishSpawningActor(p, at, 0)
        BRX.points[what] = p
    end)
    if not ok then Log("zone: no pointer for the others: " .. tostring(err)) end
end
function BRX.FindPointed()                                 -- guest: wall, its model part, event marker (nil = not here yet), true = an !addzone wall
    local ring, rcomp, mark, custom, more, last = nil, nil, nil, false, nil, nil
    for _, p in ipairs(BRX.ActorsOf("/Script/Engine.TargetPoint") or {}) do
        local what, num = nil, 0
        pcall(function() local l = p:K2_GetActorLocation(); if math.abs(l.Z - BRX.POINT) < 1 then what, num = math.floor(l.X + 0.5), l.Y end end)
        if what then
            local o = nil
            pcall(function() o = p:GetOwner() end)
            if not OX.Valid(o) then o = OX.Prop(p, "Owner") end
            local c = OX.Valid(o) and OX.Prop(o, "StaticMeshComponent") or nil
            if what == 2 and OX.Valid(o) then mark = o
            elseif what == 4 and OX.Valid(o) then last = o
            elseif (what == 1 or what == 3 or what == 5 or what == 6) and OX.Valid(c) and OX.Valid(OX.Prop(c, "StaticMesh")) then ring, rcomp, custom, more = o, c, what == 5 and "fence" or what == 6 and "br" or what == 3, num end
        end
    end
    return ring, rcomp, mark, custom, more, last
end
function BRX.MarkSpawn(gs)
    if OX.Valid(BRX.marker) then pcall(function() BRX.marker:K2_DestroyActor() end) end
    BRX.marker = nil
    local gps, cls = StaticFindObject("/Script/Engine.Default__GameplayStatics"), StaticFindObject("/Script/Engine.StaticMeshActor")
    local at = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = BRX.MARK, Z = 1 } }
    local ok, a = pcall(function() return gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0) end)
    if not ok or not OX.Valid(a) then Log("zone: no event marker for the others: " .. tostring(a)) return end
    local comp = OX.Prop(a, "StaticMeshComponent")
    pcall(function() a:SetReplicates(true) end)
    BRX.ForAll(a)
    pcall(function() a.NetUpdateFrequency = 4.0 end)
    pcall(function() comp:SetIsReplicated(true) end)
    pcall(function() comp:SetMobility(2) end)
    pcall(function() comp:SetCollisionEnabled(0) end)
    pcall(function() a:SetActorHiddenInGame(true) end)
    pcall(function() gps:FinishSpawningActor(a, at, 0) end)
    BRX.marker = a
    BRX.PointAt(gs, a, 2)
end

local function SpawnRing(gs, z)
    local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local cls = StaticFindObject("/Script/Engine.StaticMeshActor")
    local mesh = LoadObj(RING_MESH)
    if not OX.Valid(gps) or not OX.Valid(cls) or not mesh then return nil, "ring model not found" end
    -- 2026-12-17 (friends saw no rings on the map): the round wall looks the same turned, so its direction and a bit of extra height
    -- tell the other OX players where the circle ends up (BRX.GuestRing reads it)
    local qz, qw, share = BRX.Aim(z.fx - z.cx, z.fy - z.cy, z.r0)
    z.tall = RING_TALL + share
    local at = { Rotation = { X = 0, Y = 0, Z = qz, W = qw }, Translation = { X = z.cx, Y = z.cy, Z = z.cz },
                 Scale3D = { X = z.r0 / RING_UNIT, Y = z.r0 / RING_UNIT, Z = z.tall } }
    local ok, a = pcall(function() return gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0) end)
    if not ok or not OX.Valid(a) then return nil, "spawn refused: " .. tostring(a) end
    local comp = OX.Prop(a, "StaticMeshComponent")
    pcall(function() a:SetReplicates(true) end)
    BRX.ForAll(a)
    pcall(function() a.NetUpdateFrequency = 10.0 end)
    pcall(function() comp:SetIsReplicated(true) end)
    pcall(function() comp:SetMobility(2) end)
    pcall(function() comp:SetStaticMesh(mesh) end)
    pcall(function() comp:SetCollisionEnabled(0) end)         -- a wall you can walk and shoot through
    pcall(function() comp:SetCastShadow(false) end)
    pcall(function() gps:FinishSpawningActor(a, at, 0) end)
    pcall(StyleRing, comp)
    local was = RING_UNIT
    BRX.MeasureRing(a)
    if RING_UNIT ~= was then pcall(function() a:SetActorScale3D({ X = z.r0 / RING_UNIT, Y = z.r0 / RING_UNIT, Z = z.tall }) end) end
    BRX.PointAt(gs, a, z.custom and 3 or 1)               -- 3 = !addzone: its sizes aren't the BR rounds'
    return a, comp
end

-- 2027-01-01 (owner: "I think the zone is ticking 2 times"): the game's storm hits twice a second with half the damage each. Twice the time
-- between hits and twice the damage per hit = one hit a second, the same health lost per second. Both or none.
function BRX.OneHit()
    local G = BRX.OneHit_ or {}
    BRX.OneHit_ = G
    local cdo = StaticFindObject((STORM_GE:gsub("%.(.-)$", ".Default__%1")))
    if not OX.Valid(cdo) or G.at == OX.Addr(cdo) then return end
    G.at = OX.Addr(cdo)
    local per, mag
    local ok, err = pcall(function()
        per = cdo.Period
        mag = cdo.Executions[1].CalculationModifiers[1].ModifierMagnitude.ScalableFloatMagnitude
        if per.Value ~= 1 or mag.Value ~= 1 then error("other numbers than expected: " .. tostring(per.Value) .. ", " .. tostring(mag.Value)) end
        mag.Value = 2.0
        per.Value = 2.0
        if cdo.Period.Value ~= 2 or cdo.Executions[1].CalculationModifiers[1].ModifierMagnitude.ScalableFloatMagnitude.Value ~= 2 then
            per.Value = 1.0; mag.Value = 1.0
            error("the game did not take it")
        end
    end)
    Log("zone: one hit a second: " .. (ok and "on" or "NOT possible, two half hits stay (" .. tostring(err) .. ")"))
end
local function StormOn(ps, on, level)
    local pawn = OX.Prop(ps, "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return false end       -- never touch a dying character
    local asl = StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    -- 2026-12-17 (25-player match, zone step up to 49 ms): this was looked up by name for every player crossing the line
    if not OX.Valid(Zone.ge) then Zone.ge = LoadObj(STORM_GE); pcall(BRX.OneHit) end
    local ge = Zone.ge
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

-- A WALL EVERYBODY SEES (2026-12-25, owner: "make the zone appear for everyone, not only for the users in the client"). The game never
-- sends a wall's paint or its "no collision" to the other players: the BR ring model came out as a solid grey-white grid without OX.
-- So the added zone is built from a model that has both in its own file: the glowing side wall of the tutorial's zones (blue,
-- see-through, seen from both sides, collision off). It is in the base game, so every player has it in every mode. It is square, so
-- 20 flat pieces stand in a circle. The pieces hang on each other (owner = the one before) and a pointer (code 4) names the last one:
-- OX players find them that way, hide them on their own screen and see their own purple wall instead. !zoneview shows the plain one.
-- Not used, checked in the files: SM_FTUESideBounds (round) and SM_UnitCylinder (creator) are solid blocks for players without OX.
BRX.FENCE = { name = "SM_CaptureHillSideBoundsRectv2", mesh = "/Game/VFX/Meshes/CaptureHill/SM_CaptureHillSideBoundsRectv2.SM_CaptureHillSideBoundsRectv2", n = 20, half = 100.69, high = 30, unit = 100, fit = 0.994 }
-- THE REAL BATTLE ROYALE WALL (2026-12-30, owner: "I want the original zone that we have for BR to replace ours"). BP_CircleHazard only draws
-- this object and moves it; which one it draws is set in each BR map, so a hazard made by us would draw nothing for friends. The object
-- itself has model and storm paint in its own file: the host makes it, sends it to everybody and moves it with our circle. Read in the exe:
-- its start and frame code cope without an owner (+0xb12f860, +0xb12f8f0). Never seen on a map without BR ground data before this day.
-- Not its child BP_Hangman_SafeZone_Circle_Base: that one is abstract, the game refuses to make it (live 2026-12-30 15:51).
BRX.REAL = { class = "/MOD_Hangman/Hazards/Common/BP_Hangman_SafeZone_Base.BP_Hangman_SafeZone_Base_C", v = 1, TALL = { 1, 10, 60 } }
function BRX.REAL.On() return Look.real and not BRX.FENCE.plain and OX.Valid(BRX.REAL.a) or false end
-- THE CHOSEN COLOUR (2026-12-30, owner: "the recolouring should also change it"). The storm's purple is baked into its picture; its only
-- setting is a brightness. So with an own colour the storm is dimmed and our glass in that colour lies over it. No colour = untouched.
function BRX.REAL.Paint()
    local R, m = BRX.REAL, nil
    if not OX.Valid(R.a) then return end
    pcall(function() m = R.a.DMI_Ring end)
    if not OX.Valid(m) then return end
    local own = (Look.hex or "") ~= "" and not BRX.STORM.On()
    if not own and not R.dim then return end               -- never touched: leave it as the game made it
    local ok, err = pcall(function()
        local p = FName("BiomeBrightnessCompensation")
        R.bright = R.bright or tonumber(m:K2_GetScalarParameterValue(p)) or 1
        m:SetScalarParameterValue(p, R.bright * (own and 0.35 or 1))
    end)
    if R.dim ~= own then Log("zone: real wall " .. (own and "dimmed for the chosen colour" or "back to its own purple") .. (ok and "" or " FAILED: " .. tostring(err)) .. ", brightness was " .. tostring(R.bright)) end
    R.dim = own
end
-- pure: the game's colour c in the new hue r, g, b, as bright as before; nil = c is grey or white, that is no colour to change
function BRX.REAL.Hue(c, r, g, b)
    local hi, lo, top = math.max(c.R, c.G, c.B), math.min(c.R, c.G, c.B), math.max(r, g, b)
    if hi <= 0 or (hi - lo) / hi < 0.15 or top <= 0 then return nil end
    return { R = r / top * hi, G = g / top * hi, B = b / top * hi, A = c.A or 1 }
end
function BRX.REAL.Drop()
    local R = BRX.REAL
    if R.mine and OX.Valid(R.a) then pcall(function() R.a:K2_DestroyActor() end) end
    R.a, R.mine, R.key, R.dim, R.bright = nil, nil, nil, nil, nil
end
function BRX.REAL.Hit(c, z)                                -- does a line through the wall hit it? from inside and from outside, on two sides
    for _, d in ipairs({ { 1, 0.13 }, { -0.37, 1 } }) do
        local near, far = { X = z.cx, Y = z.cy, Z = z.cz + 7 }, { X = z.cx + d[1] * z.r0 * 2, Y = z.cy + d[2] * z.r0 * 2, Z = z.cz + 7 }
        for _, p in ipairs({ { near, far }, { far, near } }) do
            local hit = c:K2_LineTraceComponent(p[1], p[2], true, false, false, {}, {}, {}, {})
            if type(hit) ~= "boolean" then error("no answer from the game") end
            if hit then return true end
        end
    end
    return false
end
function BRX.REAL.Up(gs, z)                                -- host
    local R = BRX.REAL
    R.Drop()
    if not Look.real then return end
    local ok, err = pcall(function()
        local cls = LoadObj(R.class)
        if not cls then error("not in this mode") end
        BRX.Keep(cls)
        local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        local at = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = z.cx, Y = z.cy, Z = z.cz }, Scale3D = { X = z.r0, Y = z.r0, Z = R.TALL[R.v] } }
        local a = gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0)
        if not OX.Valid(a) then error("the game made none") end
        gps:FinishSpawningActor(a, at, 0)
        R.a, R.mine, R.born = a, true, { z.cx, z.cy }
        local c, root = OX.Prop(a, "SM_Hangman_Ring_NEW1"), a:K2_GetRootComponent()
        local solid = OX.Valid(c) and tonumber(c:GetCollisionEnabled()) or -1
        -- "no collision" is never sent, so what was just built is what every friend gets: a solid wall stays on this PC only
        local pass, why = solid == 0, "off in its own file"
        if solid ~= 0 then
            local okt, hit = pcall(R.Hit, c, z)
            pass, why = okt and hit == false, okt and (hit and "SOLID" or "on, but nothing in it to hit") or ("not known: " .. tostring(hit))
        end
        pcall(function() c:SetCollisionEnabled(0) end)
        if pass then
            BRX.ForAll(a, R.class)
            a.NetUpdateFrequency = 30.0
            a:SetReplicates(true)
            root:SetIsReplicated(true)                     -- place and size travel with this part (see FENCE.Piece: never SetReplicateMovement)
        end
        pcall(function() c:SetTranslucentSortPriority(19) end)      -- under our coloured wall, over windows
        Log("zone: REAL BR wall is up, height " .. R.TALL[R.v] .. ", collision " .. why .. (pass and ", sent to everybody" or ", NOT sent: friends keep the other wall"))
    end)
    if not ok then Log("zone: REAL BR wall FAILED, ours stays: " .. tostring(err)); R.Drop() end
end
function BRX.REAL.Move(x, y, z, r)                         -- host, up to 30 times a second while it closes
    local R = BRX.REAL
    if not R.mine or not OX.Valid(R.a) then return end
    local key = string.format("%.0f %.0f %.0f %d", x, y, r, R.v)
    if key == R.key then return end
    R.key = key
    R.a:K2_SetActorLocation({ X = x, Y = y, Z = z }, false, {}, true)
    R.a:SetActorScale3D({ X = r, Y = r, Z = R.TALL[R.v] })
end
-- 2027-01-01 (owner, a friend playing without OX: "they can see the zone, but from their view the distance is a few metres off"). The wall's paint
-- is told the middle of the zone ONCE, when it is built on each PC ("Object Position BP", its construction script), and our middle wanders
-- while it closes. Without OX nobody can correct that over there, so when the zone stands still the host sends a new wall, built at the
-- right place; the old one goes a moment later, so there is never none.
function BRX.REAL.Again(x, y, z, r)
    local R, gs = BRX.REAL, OX.GetGameState()
    if not R.mine or not OX.Valid(R.a) or not R.born or not gs then return end
    if math.abs(x - R.born[1]) + math.abs(y - R.born[2]) < 50 then return end
    local old, was = R.a, R.born
    R.a, R.mine = nil, nil                                 -- Up must not delete it yet
    R.Up(gs, { cx = x, cy = y, cz = z, r0 = r })
    if not OX.Valid(R.a) then R.a, R.mine, R.born = old, true, { x, y } return end      -- keep the old one, don't try again here
    if Look.mix then                                       -- the host's own two-part look comes from the old middle: it stays as it was
        pcall(function() R.a.DMI_Ring:SetVectorParameterValue(FName("Object Position BP"), { R = was[1], G = was[2], B = z, A = 0 }) end)
    end
    BRX.FENCE.View()
    Log(string.format("zone: real wall sent again, its middle had moved %.1f m", math.sqrt((x - was[1]) ^ 2 + (y - was[2]) ^ 2) / 100))
    OX.Later(1500, function() if OX.Valid(old) then pcall(function() old:K2_DestroyActor() end) end end)
end
function BRX.REAL.Find()                                   -- a friend with OX: the host's real wall, then our own purple one goes
    local R = BRX.REAL
    if OX.Valid(R.a) or os.clock() < (R.at or 0) then return end
    R.at, R.a, R.dim, R.bright = os.clock() + 5, nil, nil, nil
    if not OX.Valid(StaticFindObject(R.class)) then return end      -- it arrives with the host's wall
    for _, a in ipairs(BRX.ActorsOf(R.class) or {}) do
        if tonumber(OX.Prop(a, "Role")) ~= 0 then R.a = a end
    end
    if OX.Valid(R.a) then
        Log("zone: the host's REAL BR wall is here")
        pcall(function() R.a.SM_Hangman_Ring_NEW1:SetTranslucentSortPriority(19) end)
        if OX.Valid(Look.comp) then pcall(StyleRing, Look.comp) end
        BRX.FENCE.View()
    end
end
function BRX.FENCE.At(i, r)                                -- pure: piece i of a circle with radius r: x, y from the middle, its yaw, its length scale
    local n = BRX.FENCE.n
    local a = (i - 1) * 2 * math.pi / n
    r = r * BRX.FENCE.fit                                  -- flat pieces on a round circle: half a percent in here, half a percent out there
    return math.cos(a) * r, math.sin(a) * r, math.deg(a) + 90, r * math.tan(math.pi / n) / BRX.FENCE.half
end
-- 2026-12-28 (dubl's match: players without OX rubberbanded at the wall and lost health outside it): the model has a solid shape inside and
-- "no collision" is never sent, so a StaticMeshActor is solid on every PC without OX. The engine's LODActor is the same thing (one mesh,
-- "StaticMeshComponent") but its part is made with "no collision" in the engine's own constructor (LODActor.cpp SetupComponent), so it is
-- never solid on anybody's PC. Read back here before we touch it: what the host's game built is what every other game builds.
function BRX.FENCE.Ghost(gs, gps, at, owner)
    local F = BRX.FENCE
    if F.noGhost then return nil end
    local a, c = nil, nil
    local ok, err = pcall(function()
        a = gps:BeginDeferredActorSpawnFromClass(gs, StaticFindObject("/Script/Engine.LODActor"), at, 1, owner, 0)
        c = OX.Valid(a) and OX.Prop(a, "StaticMeshComponent") or nil
        if not OX.Valid(c) then error("no mesh part") end
        local solid = tonumber(c:GetCollisionEnabled())
        if solid ~= 0 then error("it is solid (" .. tostring(solid) .. ")") end
    end)
    if ok then
        if not F.ghostSaid then F.ghostSaid = true; Log("zone: wall pieces are not solid for anybody (LODActor)") end
        return a
    end
    F.noGhost = true
    if a and OX.Valid(a) then pcall(function() a:K2_DestroyActor() end) end
    Log("zone: non-solid wall piece FAILED, players without OX can't walk through the wall: " .. tostring(err))
end
function BRX.FENCE.Piece(gs, mesh, x, y, z, yaw, sc, owner)
    local gps, cls = StaticFindObject("/Script/Engine.Default__GameplayStatics"), StaticFindObject("/Script/Engine.StaticMeshActor")
    local h = math.rad(yaw) / 2
    local at = { Rotation = { X = 0, Y = 0, Z = math.sin(h), W = math.cos(h) }, Translation = { X = x, Y = y, Z = z }, Scale3D = sc }
    BRX.ForAll(nil, "/Script/Engine.LODActor"); BRX.ForAll(nil, "/Script/Engine.StaticMeshActor")
    local a = mesh and BRX.FENCE.Ghost(gs, gps, at, owner) or gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, owner, 0)      -- the middle piece has no model: nothing solid, and older OX versions look for this class
    if not OX.Valid(a) then error("the game made no wall piece") end
    local c = OX.Prop(a, "StaticMeshComponent")
    BRX.ForAll(a)
    a:SetReplicates(true)
    a.NetUpdateFrequency = 5.0
    c:SetIsReplicated(true)
    c:SetMobility(2)
    if mesh then c:SetStaticMesh(mesh) end
    pcall(function() c:SetCollisionEnabled(0) end)
    pcall(function() c:SetCastShadow(false) end)
    gps:FinishSpawningActor(a, at, 0)
    -- NEVER SetReplicateMovement here (0.3.24 did): a guest's log showed pieces jump to 0,0,0 and 12 of 20 vanish. The place arrives fine
    -- as the part's own value (same log: the others followed the circle to within 2 units)
    return a, c
end
function BRX.FENCE.Drop()
    local F = BRX.FENCE
    for _, a in ipairs(F.list or {}) do if OX.Valid(a) then pcall(function() a:K2_DestroyActor() end) end end
    F.list = nil
    BRX.REAL.Drop()
    BRX.PointAt(nil, nil, 4)
end
function BRX.FENCE.Up(gs, z)                               -- host: the centre piece (invisible, carries place and size for OX) and the 20 visible ones
    local F = BRX.FENCE
    local mesh = LoadObj(F.mesh)
    if not mesh then return nil, "zone wall model not in this version" end
    F.Drop()
    F.list = {}
    local qz, _, share = BRX.Aim(z.fx - z.cx, z.fy - z.cy, z.r0)
    z.unit, z.tall = F.unit, 1 + share                     -- the height scale carries the way to the last circle (see BRX.GuestRing)
    -- 2026-12-28 ("we don't see the zone", 0.3.27): a LODActor's part is not drawn while its MIDDLE is closer than 50 m (LODDrawDistance
    -- 5000, never sent to the others). A wall this high has its middle 80 m and more above the ground, so it is always drawn.
    z.down, z.high = 1500, 20000
    if not z.custom then z.down, z.high = 3500, 26000 end  -- the big Onslaught maps have hills and valleys
    local root, comp
    local ok, err = pcall(function()
        -- 2026-12-25 (owner as a guest: "I can't fly high, I hang there, it's like a wall, I couldn't shoot"): "no collision" is never sent,
        -- and a guest's engine doesn't read it from a model that arrives after the actor (UE SetStaticMesh vs OnRegister). This piece was
        -- an invisible solid plate as wide as the zone for every guest. It only carries place and size, so it has no model now.
        root, comp = F.Piece(gs, nil, z.cx, z.cy, z.cz, math.deg(2 * math.asin(math.max(-1, math.min(1, qz)))), { X = z.r0 / F.unit, Y = z.r0 / F.unit, Z = z.tall }, nil)
        F.list[1] = root
        comp:SetVisibility(false, false)                     -- this one is sent to everybody: nobody sees the centre piece
        F.One(gs, mesh, z, 1)
    end)
    if not ok then F.Drop(); return nil, tostring(err) end
    F.moved = z.r0
    BRX.REAL.Up(gs, z)
    F.Dress(root, z.tall)
    BRX.PointAt(gs, root, z.custom and 5 or 6)
    F.Rest(gs, mesh, z, F.list, 2)
    return root, comp
end
function BRX.FENCE.One(gs, mesh, z, i)
    local F = BRX.FENCE
    local x, y, yaw, len = F.At(i, z.r0)
    F.list[i + 1] = F.Piece(gs, mesh, z.cx + x, z.cy + y, z.cz - z.down, yaw, { X = len, Y = 0.1, Z = z.high / F.high }, F.list[i])
end
-- 2026-12-25 (dubl hosting: 115 and 144 ms freeze when the wall went up): the other 19 pieces, one per frame
function BRX.FENCE.Rest(gs, mesh, z, list, i)
    OX.Later(1, function()
        local F = BRX.FENCE
        -- wall taken down, a new one, or another match: stop
        if F.list ~= list or not OX.Valid(gs) or OX.Addr(OX.GetGameState()) ~= OX.Addr(gs) or not OX.Valid(list[i]) or not OX.Valid(mesh) then return end
        local ok, err = pcall(F.One, gs, mesh, z, i)
        if not ok then Log("zone: wall piece " .. i .. " FAILED: " .. tostring(err)) return end
        F.View()
        if i < F.n then return F.Rest(gs, mesh, z, list, i + 1) end
        BRX.PointAt(gs, list[i + 1], 4)
        if F.moved ~= z.r0 then F.moved = nil end          -- it began to close meanwhile: the next step moves them all
        Log("zone: all " .. F.n .. " wall pieces are up")
    end)
end
function BRX.FENCE.Move(z, cx, cy, r, now)                 -- host: the 20 pieces follow, twice a second while it closes
    local F = BRX.FENCE
    if not F.list or F.moved == r or not now and os.clock() - (F.at or 0) < (z.custom and 0.5 or 1) then return end
    F.at, F.moved = os.clock(), r
    for i = 1, F.n do
        local a = F.list[i + 1]
        if OX.Valid(a) then
            local x, y, _, len = F.At(i, r)
            pcall(function() a:K2_SetActorLocation({ X = cx + x, Y = cy + y, Z = z.cz - z.down }, false, {}, true) end)
            pcall(function() a:SetActorScale3D({ X = len, Y = 0.1, Z = z.high / F.high }) end)
            pcall(function() a:ForceNetUpdate() end)
        end
    end
end
function BRX.FENCE.Dress(root, tall)                       -- any OX player: the purple wall as an extra part on this PC only
    local F = BRX.FENCE
    F.own = nil
    local ok, err = pcall(function()
        local mesh, cls = LoadObj(RING_MESH), StaticFindObject("/Script/Engine.StaticMeshComponent")
        if not mesh then error("ring model not in this mode") end
        local t = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
        local c = root:AddComponentByClass(cls, false, t, false)
        if not OX.Valid(c) then error("no part made") end
        c:SetCollisionEnabled(0)
        c:SetStaticMesh(mesh)
        c:SetCollisionEnabled(0)                           -- a new model can bring its own setting
        local unit, mn, mx = 50, {}, {}
        pcall(function() c:GetLocalBounds(mn, mx); if mx.X and mx.X - mn.X > 10 then unit = (mx.X - mn.X) / 2 end end)
        F.ownUnit = unit
        c:SetRelativeScale3D({ X = F.unit / unit, Y = F.unit / unit, Z = RING_TALL / tall })
        pcall(function() c:SetCastShadow(false) end)
        StyleRing(c)
        F.own = c
    end)
    Log("zone: own wall: " .. (ok and "ok" or "FAILED, the plain blue one stays (" .. tostring(err) .. ")"))
    F.View()
end
function BRX.FENCE.View()                                  -- on this screen only: the purple wall, or what players without OX see
    local F, seen = BRX.FENCE, 0
    local plain = F.plain or not OX.Valid(F.own)
    for i, a in ipairs(F.list or {}) do
        if OX.Valid(a) then pcall(function() a:SetActorEnableCollision(false) end) end      -- solid on a guest's PC until it is said here
        local c = i > 1 and OX.Valid(a) and OX.Prop(a, "StaticMeshComponent") or nil
        if OX.Valid(c) then
            seen = seen + 1
            pcall(function() if (tonumber(c.MinDrawDistance) or 0) > 0 then c.MinDrawDistance = 0.0 end end)      -- before the line below, which passes it on
            pcall(function() c:SetHiddenInGame(not plain, false) end)
        end
    end
    local real = BRX.REAL.On()                             -- with the real wall ours is only a tint, and only if this player chose a colour
    for _, c in ipairs({ F.own or false, Look.inner or false }) do
        if c and OX.Valid(c) then pcall(function() c:SetHiddenInGame(plain or real and (Look.hex or "") == "", false) end) end
    end
    BRX.REAL.Paint()
    if OX.Valid(BRX.REAL.a) then pcall(function() BRX.REAL.a.SM_Hangman_Ring_NEW1:SetHiddenInGame(not real or BRX.STORM.On(), false) end) end      -- own colour: our wall is the storm, the purple one goes
    return seen
end
function BRX.FENCE.Collect(last, root)                     -- friend with OX: from the last piece back to the centre piece; true = all here
    local F, list, a = BRX.FENCE, {}, last
    for _ = 1, F.n do
        if not OX.Valid(a) or OX.Addr(a) == OX.Addr(root) then break end
        table.insert(list, 1, a)
        local o = nil
        pcall(function() o = a:GetOwner() end)
        a = OX.Valid(o) and o or OX.Prop(a, "Owner")
    end
    table.insert(list, 1, root)
    F.list = list
    return F.View() == F.n
end
-- 2027-01-01 (owner, a friend playing without OX: "the zone is accurate now but there are no effects for them"): the storm's screen effect is
-- drawn by OX on each PC. The engine lets a host colour another player's screen without any mod there (ClientSetCameraFade), so whoever
-- stands outside sees the zone's colour over the whole picture until they are back inside. The host has the real effect.
BRX.TINT = { a = 0.28, again = 4 }
function BRX.TINT.Send(ps, on, r, g, b)
    local pc = OX.Prop(ps, "Owner")
    if not OX.Valid(pc) then return false end
    local function byte(v) return math.floor(math.max(0, math.min(1, v)) * 255 + 0.5) end
    local a = on and BRX.TINT.a or 0
    local ok, err = pcall(function()
        pc:ClientSetCameraFade(on, { B = byte(b), G = byte(g), R = byte(r), A = 255 }, { X = -1.0, Y = a }, on and 0.3 or 0.0, false, on)
    end)
    if not ok and not BRX.TINT.err then BRX.TINT.err = true; Log("zone: screen colour for the others FAILED: " .. tostring(err)) end
    return ok
end
function BRX.TINT.Sync(gs, off)                            -- host: everybody who is hurt by the storm right now, nobody else
    local T = BRX.TINT
    T.on = T.on or {}
    if off and not next(T.on) then return end
    local now, r, g, b = os.clock(), nil, nil, nil
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local key = OX.Addr(ps)
        local had = T.on[key]
        local want = not off and Zone.hurt[key] ~= nil and BRX.Alive(OX.Prop(ps, "PawnPrivate"))
        if (want or had) and not BRX.Mine(ps) and not OX.PSIsBot(ps) then
            if want and (not had or now - had >= T.again) then      -- again now and then: the game's own fades (respawn) end ours
                if not r then r, g, b = ZoneColor() end
                if T.Send(ps, true, r, g, b) and not had then Log("zone: screen colour sent to " .. OX.PSName(ps)) end
                T.on[key] = now
            elseif not want and had then
                T.Send(ps, false, 0, 0, 0)
                T.on[key] = nil
            end
        end
    end
    if off then T.on = {} end
end
local function ZoneEnd(gs)
    pcall(BRX.TINT.Sync, gs, true)
    if Zone.hurt then for _, ps in ipairs(OX.PlayerStates(gs)) do if Zone.hurt[OX.Addr(ps)] then pcall(StormOn, ps, false, 1) end end end
    if Zone.ring and OX.Valid(Zone.ring) then pcall(function() Zone.ring:K2_DestroyActor() end) end
    if OX.Valid(BRX.marker) then pcall(function() BRX.marker:K2_DestroyActor() end) end
    Zone.ring, Zone.hurt, BRX.marker = nil, {}, nil
    BRX.PointAt(nil, nil, 1); BRX.PointAt(nil, nil, 2); BRX.PointAt(nil, nil, 3); BRX.PointAt(nil, nil, 5); BRX.PointAt(nil, nil, 6)
    BRX.FENCE.Drop()
end

-- 2026-12-18 (a friend's SEND LOG only holds the last ~2 minutes, and the zone's start was cut off): once a minute the host
-- repeats where the zone stands
function BRX.ZoneStatus()
    if not Zone.r0 or Zone.guest then return end
    -- 2026-12-19 (Dubl's log: "zone now: OFF ... round 4" every minute in an ARENA match he only joined, authority=false): Zone
    -- was left over from his last BR. Only report the zone of this world, and only on the host.
    local gs = OX.GetGameState()
    if Zone.world ~= OX.Addr(gs) or not OX.IsHost(gs) then return end
    local r = BRMap.safe and BRMap.safe.r or Zone.r0
    Log(string.format("zone now: %s, wall %s%s, radius %.0f, round %s, %d outside | phase %s", Zone.off and ("OFF (" .. tostring(Zone.offWhy or "?") .. ")") or "on",
        OX.Valid(Zone.ring) and "up" or "MISSING", Zone.why and (" (" .. Zone.why .. ")") or "", r, tostring(Zone.idx), (function()
            local n = 0 for _ in pairs(Zone.hurt or {}) do n = n + 1 end return n end)(), tostring(PhaseTag())))
end
BRX.landAt = {}                                          -- player state address -> when they touched the ground after flying in
function BRX.HurtOutside(gs, cx, cy, r, level)            -- the storm on everyone outside the circle, off again inside
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local key = OX.Addr(ps)
        local pawn = OX.Prop(ps, "PawnPrivate")
        if not OX.Valid(pawn) then Zone.hurt[key] = nil
        elseif not OX.Bool(OX.Prop(pawn, "bTearOff")) then
            local b = Zone.custom and Zone.born[key]       -- modes with respawns: 5 s before it hurts (BRX.AZ.Bodies moves them inside)
            local fresh = b and os.clock() - b.at < 5
            -- 2026-12-28 (dubl's match: 12 of 18 lost health in the sky, 4 s after the jump began): flying in never hurts, nor the first 4 s
            -- on the ground. 45 s at most, so nobody stays up there to be safe.
            local f = Falling[key]
            if f and os.clock() - f.at < 45 or BRX.landAt[key] and os.clock() - BRX.landAt[key] < 4 then fresh = true end
            local l, px, py = OX.Call(pawn, "K2_GetActorLocation"), nil, nil
            pcall(function() px, py = l.X, l.Y end)
            if px and py then
                local out = level > 0 and not fresh and not BRX.StormSafe(ps) and (px - cx) ^ 2 + (py - cy) ^ 2 > r * r
                local had = Zone.hurt[key]
                if out and (not had or had.level ~= level or had.pawn ~= OX.Addr(pawn)) then
                    if had then StormOn(ps, false, level) end
                    local ok, err = StormOn(ps, true, level)
                    Zone.hurt[key] = { level = level, pawn = OX.Addr(pawn), at = os.clock(), hp = HealthOf(ps) }
                    -- 2026-12-20 (owner: HP ticking while the game's HUD said SAFE - that label only knows the game's own zone)
                    if not had and BRX.Mine(ps) then pcall(BRX.Screen, "OUTSIDE THE ZONE - get back inside the wall!", 3) end   -- own screen only, never chat
                    if not ok and not Zone.err then Zone.err = true; Log("zone: damage FAILED: " .. tostring(err)) end
                elseif not out and had then
                    StormOn(ps, false, level)
                    Zone.hurt[key] = nil
                elseif had and not had.checked and os.clock() - had.at > 3 then
                    had.checked = true
                    Log(string.format("zone: %s outside for 3 s, health %s -> %s (level %.2f = %s a second)", OX.PSName(ps), tostring(had.hp), tostring(HealthOf(ps)),
                        had.level, BRX.AZ.Num(BRX.AZ.Dps(had.level))))
                end
            end
        end
    end
    pcall(BRX.TINT.Sync, gs)
end
local function ZoneTick(gs, comp)
    local a = OX.Addr(gs)
    if Zone.world ~= a then
        Zone = { world = a, hurt = {}, hp = {}, off = false }
        local f = io.open(MOD_DIR .. "brzone_off.txt", "r")
        if f then f:close(); Zone.off = true; Zone.offWhy = "brzone_off.txt"; Log("zone: off (brzone_off.txt)") end
    end
    if Zone.off or not BRMap.starts or #BRMap.starts < 2 then return end
    if not tostring(PhaseTag()):find("Primary", 1, true) then
        if Zone.ring then
            -- 2026-12-19 (Dubl hosting: "zone now: OFF, wall MISSING, round 4", the start cut off): say which phase ended it
            Zone.offWhy = "match phase " .. tostring(PhaseTag()) .. " in round " .. tostring(Zone.idx)
            Log("zone: off - " .. Zone.offWhy)
            ZoneEnd(gs); Zone.off = true
        end
        return
    end
    local idx = tonumber(OX.Prop(comp, "SequenceIndex")) or -1
    if idx < 1 then return end
    if Zone.five and idx < 5 then idx = 5 end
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
        BRX.MarkSpawn(gs)                                    -- before the wall: whoever has the wall has this too
        local ring, c = BRX.FENCE.Up(gs, Zone)               -- 2026-12-25: the blue wall everybody sees, also without OX
        if not ring then
            Log("zone: wall for everybody FAILED (" .. tostring(c) .. "), using the BR ring")
            Zone.unit, Zone.tall = nil, nil
            ring, c = SpawnRing(gs, Zone)
        end
        if ring then Zone.ring, Zone.comp = ring, c else Zone.why = tostring(c); Log("zone: no wall (" .. tostring(c) .. "), damage still works") end
        Log(string.format("zone: centre %.0f,%.0f radius %.0f, ends near %.0f,%.0f", x, y, Zone.r0, last.x, last.y))
        -- OX players give the wall its look when they read this line (OXCommon turns it into "!oxzone"). Until 2026-12-16 a visible
        -- "!oxzone ring" went out under the host's name ("were u typing commands in my chat").
        -- 2026-12-25: other words than before, on purpose: OX 0.3.22 and older would search for the old wall for a long time
        Say(BRX.FENCE.list and "A closing zone is on this map - stay inside the wall!" or "The zone will close on this map - stay inside the wall!")
    end
    if idx == 4 and Zone.idx == 4 and now > Zone.t0 + Zone.len + 8 then      -- the game didn't start round 5 by itself: the zone goes on alone
        Zone.five, idx = true, 5
        Log("zone: the game stays in round 4, closing circle 5 without it")
    end
    if idx >= 5 and idx ~= Zone.idx and endT - now < 20 then endT = now + (idx == 5 and 30 or 10) end      -- never closed in one jump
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
        -- every round starts from the size the circle has right now: a round that ends early made the wall jump to its next size
        Zone.idx, Zone.len, Zone.t0 = idx, math.max(1, endT - now), now
        Zone.from, Zone.to = Zone.f or 1, ZONE_STEPS[math.min(idx + 1, #ZONE_STEPS)]
        Log(string.format("zone: round %d, %.0f s (game wanted %.0f, %s), wall %s", idx, Zone.len, game, ZoneFast and "fast" or "normal",
            OX.Valid(Zone.ring) and "up" or "MISSING"))
        if idx == ZONE_LAST then Say("CIRCLE 4 of 5 - no more respawns!")
        elseif idx == ZONE_LAST + 1 then Say("FINAL CIRCLE - the zone closes completely, nowhere is safe!")
        elseif idx > ZONE_LAST then Log("zone: closed")
        else Say(string.format("The zone closes in %d seconds - the white ring on the big map is where it stops", math.floor(Zone.len * ZONE_WAIT + 0.5))) end
    end
    -- we shortened this round and the game didn't move on by itself: start the next one (never after the last round)
    if Zone.cut and idx < ZONE_LAST and now > endT + 4 and now > Zone.t0 + Zone.len + 4 and Zone.pushed ~= idx then
        Zone.pushed = idx
        local ok, err = pcall(function() comp:StartNextSequence() end)
        Log("zone: round " .. idx .. " ran out and the game kept waiting, next round: " .. (ok and "ok" or tostring(err)))
    end
    Zone.f = ZoneShare(Zone.from, Zone.to, (now - Zone.t0) / Zone.len)
    local r, cx, cy = ZoneSize(Zone, Zone.f)
    local nr, nx, ny = ZoneSize(Zone, Zone.to)
    BRMap.nextRing = nr > 1 and { x = nx, y = ny, r = nr } or nil      -- the last one closes to nothing: no white circle
    if Zone.ring and OX.Valid(Zone.ring) then
        local k = math.max(r, 1) / (Zone.unit or RING_UNIT)
        pcall(function() Zone.ring:K2_SetActorLocation({ X = cx, Y = cy, Z = Zone.cz }, false, {}, true) end)
        pcall(function() Zone.ring:SetActorScale3D({ X = k, Y = k, Z = Zone.tall or RING_TALL }) end)
        RingParams(cx, cy, Zone.cz, r)
    end
    BRMap.safe = { x = cx, y = cy, r = r, z = Zone.cz, fx = Zone.fx, fy = Zone.fy }                    -- respawns use this
    local level = math.max(1, math.min(6, ZoneFast and idx + 1 or idx))
    BRX.FENCE.Move(Zone, cx, cy, math.max(r, 1), false)
    local own = BRX.BRDMG and BRX.BRDMG[math.min(idx, #BRX.BRDMG)]                    -- !zone damage
    BRX.HurtOutside(gs, cx, cy, r, own and own.dmg and BRX.AZ.Level(own.dmg) or level)
end

--------------------------------------------------------------------------------
-- !help <command> (2026-12-25, owner: "clear instructions how to use the commands so that they understand how it works"): what it does,
-- how to type it, one example. Everyone may ask; the host's game answers in chat.
--------------------------------------------------------------------------------
BRX.HELP = {
    addzone = { "Adds a closing zone to any mode (host, in a match). Battle Royale already has one.",
        "1) Type !addzone  2) Type how many circles, 1 to 4  3) For each circle type how long until it closes, how long the closing takes, and the damage.",
        "Times: 30s = 30 seconds, 1m = 1 minute, 1:30 = a minute and a half. A plain number is seconds. Type cancel to stop.",
        "Damage = health you lose per second outside the wall: 3 to 30, 0 = none, normal = a bit more every circle. You have 100 health.",
        "All at once: !addzone 2 1m 1m 5 30s 10s 20 = 2 circles: the first waits 1m, closes in 1m, 5 damage; the second waits 30s, closes in 10s, 20 damage.",
        "Without damage: !addzone 2 1m 1m 30s 10s. Change it while the zone runs: !addzone damage 10, or per circle !addzone damage 5 20.",
        "Press M for the map: green dot = you, coloured circle = the zone now, white circle = where it closes to. M again closes it (needs OX).",
        "!addzone again = same zone once more. !addzone off = remove it. Outside the wall you lose health; whoever respawns comes back inside." },
    mode = { "Extra rules on top of any match (host): juggernaut, potato, switch, roulette, vampire, supervampire, bounty. !modes explains them.",
        "!mode potato = on, !mode potato 10 = first to 10 points wins, !mode off = back to normal. !score shows the points (anyone).",
        "!mode switch 10s = every 10 seconds. Also for potato and roulette, and while the mode is on: !mode 10s",
        "Friends don't need OX to play. These matches give no ranked points." },
    zone = { "!zone off removes the zone of this match, !zone on brings it back at full size (host).",
        "Damage per second outside the wall: !zone damage 10 for every circle, !zone damage 5 10 15 20 30 for circle 1 to 5, !zone damage normal = as before." },
    zonespeed = { "!zonespeed fast or !zonespeed normal: how quickly the Battle Royale zone closes (host)." },
    zonelook = { "!zonelook 1 to 7: how the wall looks. 6 real BR zone, 7 that and a wall of your colour, 1 storm, 2 taller, 3 see-through, 4 both, 5 old purple (host).",
        "With your own Zone color: !zonelook 6 1 to !zonelook 6 10 = how solid the storm is. !zonelook flow 1 to 10 = how fast it moves." },
    zoneview = { "!zoneview shows you the zone's wall the way players without OX see it (blue). Again = your own wall. Only on your screen." },
    zonewhere = { "!zonewhere: tells the host how far they are inside or outside the wall." },
    start = { "!start skips the wait before the match (host). Stuck with no countdown? Type !start force" },
    restart = { "!restart starts the match again for everyone (host). Type it twice within 15 seconds." },
    endmatch = { "!endmatch ends the match for everyone (host). Type it twice within 15 seconds." },
    time = { "Changes the match clock (host). !time set 10:00  |  !time add 2:00  |  !time remove 1:00" },
    timeleft = { "!timeleft shows how long the match still runs (host)." },
    pause = { "!pause freezes the match for everyone, !unpause goes on (host)." },
    kick = { "!kick <player> removes a player (host). Part of the name is enough. Example: !kick bob",
        "!kick all = everybody but you, !kick blue = your own team, !kick red = the other team. Type it twice within 15 seconds.",
        "More teams: !kick orange, red, pink, purple, violet, yellow, brown or teal." },
    ban = { "!ban <player> <reason> removes a player for good (host). Example: !ban bob cheating. Undo: !unban bob. List: !banlist" },
    mute = { "!mute <player> and !unmute <player> (host). Example: !mute bob" },
    players = { "!players lists everybody in the lobby or match (host)." },
    addbot = { "!addbot 3 adds 3 bots, !removebot 3 takes 3 away, !r bots removes all of them. 1 to 10 at a time, in a match (host)." },
    team = { "!team <player> <number> puts a player on that team, in the lobby (host). Example: !team bob 2" },
    swap = { "!swap <player> <player> trades their teams, in the lobby (host). Example: !swap bob amy" },
    shuffle = { "!shuffle mixes everybody into even teams, in the lobby (host)." },
    spec = { "!spec <player> makes a player a spectator, !unspec <player> brings them back, in the lobby (host). Example: !spec bob" },
    lock = { "!lock: nobody new can join. !unlock: open again (host)." },
    whitelist = { "!whitelist on: only trusted players can join. !trust bob adds bob, !untrust bob removes bob, !whitelist off ends it (host)." },
    limit = { "!limit 8 allows at most 8 players, !limit 0 = no limit (host)." },
    rtv = { "Anyone: !rtv votes to end the match. It ends when 60% of the players have typed it." },
    warp = { "!warp on = everybody can jump to a random safe spot, in any mode (host). !warp on 10 = every 10 seconds, !warp off ends it.",
        "Then: press your Warp key (J, or the one you picked in the OX Launcher) or type !warp. No ranked points in these matches." },
    kill = { "Anyone: !kill kills your own character, for when you're stuck. Host: !kill <player> for somebody else.",
        "Host: !kill all (everybody but you) or !kill red, blue ... for a team. No ranked points in that match." },
    unstuck = { "Anyone, in Battle Royale on Onslaught maps: !unstuck frees you. Stand still for 3 seconds. Once a minute." },
    giveitem = { "!giveitem <item> <number> puts an item in your own bag to try it (host, Battle Royale). Example: !giveitem big shield 2",
        "!itemtest checks whether every item of yours exists in this game version." },
    use = { "Anyone, in Battle Royale: !use <item> uses an item you carry. !big uses your Big Shield. Example: !use big shield" },
}
do
    local same = { again = "addzone", unpause = "pause", resume = "pause", continue = "pause", unban = "ban", banlist = "ban", unmute = "mute", removebot = "addbot", r = "addbot", unspec = "spec", unlock = "lock",
        trust = "whitelist", untrust = "whitelist", big = "use", itemtest = "giveitem", dropbig = "use", stuck = "unstuck", rockthevote = "rtv" }
    for k, v in pairs(same) do BRX.HELP[k] = BRX.HELP[v] end
end
function BRX.Help(name)
    name = OX.Lower(OX.Trim(name or "")):gsub("^!", "")
    local h = BRX.HELP[name]
    if not h then Say("No help for '" .. name .. "'. Type !help for the list, or for example !help addzone") return false end
    Say("HOW TO: !" .. name)
    for _, line in ipairs(h) do Say(line) end
    return true
end

--------------------------------------------------------------------------------
-- !addzone (2026-12-25, owner: "an option to add zones into different gamemodes"): a closing zone in any mode that has none.
-- The host types !addzone and answers in chat: how many circles (1-4), then for each one how long until it closes and how long
-- closing takes. Same wall and same storm damage as the BR zone, so friends with and without OX get it. The last circle stays
-- open (small): in modes with respawns a fully closed one would kill everybody over and over.
--------------------------------------------------------------------------------
BRX.AZ = { MAX = 4, LAST = { 0.35, 0.2, 0.15, 0.12 }, SMALL = 700, WAIT = 60 }
function BRX.AZ.Times(text)                                -- pure: "1m 30s" -> { 60, 30 }; a plain number is seconds; nil = not a time
    local out = {}
    local t = OX.Lower(text or ""):gsub("[,/;|]", " "):gsub("(%d)%s+([ms])", "%1%2")
    for w in t:gmatch("%S+") do
        if w:find("%d") then
            local v = nil
            local a, b = w:match("^(%d+):(%d%d)$")
            if not a then a, b = w:match("^(%d+)m%a*(%d+)s?%a*$") end
            if a then v = tonumber(a) * 60 + tonumber(b)
            elseif w:match("^[%d%.]+m%a*$") then v = (tonumber(w:match("^[%d%.]+")) or -1) * 60
            elseif w:match("^[%d%.]+s?%a*$") then v = tonumber(w:match("^[%d%.]+")) end
            if not v or v < 0 then return nil end
            out[#out + 1] = math.floor(v + 0.5)
        end
    end
    return out
end
-- DAMAGE PER CIRCLE (2026-12-25, owner: "able to set a zone damage per zone"). The game's own storm has a table: level 1 to 6 = 2.5, 5, 7.5,
-- 10, 15 a second and 15 every half second (read from CT_ZoneHazardEffects; level 3 measured in the owner's match: 22.5 in 3 s). It is
-- a straight line between the levels, so any number from 2.5 to 30 is some level. Less than 2.5 doesn't exist, except none at all.
function BRX.AZ.Level(d)                                   -- pure: health per second -> the storm's level; 0 = no damage
    if d <= 0 then return 0 end
    if d <= 10 then return math.max(1, d / 2.5) end
    if d <= 15 then return 4 + (d - 10) / 5 end
    return math.min(6, 7 - 30 / d)
end
function BRX.AZ.Dps(level)                                 -- pure: the way back
    if level <= 0 then return 0 end
    if level <= 4 then return 2.5 * math.max(1, level) end
    if level <= 5 then return 10 + (level - 4) * 5 end
    return 30 / (7 - math.min(6, level))
end
function BRX.AZ.Dmg(c, i) return c.dmg or BRX.AZ.Dps(math.min(6, i)) end        -- nothing chosen: every circle hurts a bit more, like in BR
function BRX.AZ.Num(d) return (string.format("%.1f", d):gsub("%.0$", "")) end
function BRX.AZ.BadDmg(d)
    if not d or d ~= 0 and (d < 2.5 or d > 30) then return "Damage is a number from 3 to 30, or 0 for none" end
end
function BRX.AZ.Words(text)                                -- pure: the answer in pieces: { v = seconds, raw = the plain number } or { d = damage }; nil = not understood
    local out = {}
    local t = OX.Lower(text or ""):gsub("[,/;|]", " "):gsub("(%d)%s+([msdh]%a*)", "%1%2")
    for w in t:gmatch("%S+") do
        local d = w:match("^([%d%.]+)[dh]%a*$")
        if d then
            if not tonumber(d) then return nil end
            out[#out + 1] = { d = tonumber(d) }
        elseif w == "normal" or w == "default" then out[#out + 1] = { normal = true }
        elseif w:find("%d") then
            local v = BRX.AZ.Times(w)
            if not v or #v ~= 1 then return nil end
            out[#out + 1] = { v = v[1], raw = tonumber(w) }
        end
    end
    return out
end
function BRX.AZ.Share(i, n)                                -- pure: size of the circle after i of n closings (1 = full)
    return 1 - (1 - BRX.AZ.LAST[n]) * i / n
end
function BRX.AZ.Bad(wait, close)                           -- pure: nil = fine, or what is wrong
    if wait and wait > 1800 then return "At most 30 minutes until it closes" end
    if close and (close < 5 or close > 1800) then return "Closing has to take 5 seconds to 30 minutes" end
end
function BRX.AZ.HasOwn(gs)                                 -- Battle Royale brings its own zone
    local full, comp = "", nil
    pcall(function() full = OX.Lower(gs:GetFullName()) end)
    local cls = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
    if OX.Valid(cls) then pcall(function() comp = gs:GetComponentByClass(cls) end) end
    return full:find("hangman", 1, true) ~= nil or OX.Valid(comp)
end
function BRX.AZ.Ask()                                      -- the question that is open now, on the host's own screen
    local W = BRX.AZ.w
    W.at = os.clock()
    local q
    if not W.n then q = "How many circles? Type a number from 1 to " .. BRX.AZ.MAX .. " in chat"
    elseif W.close then q = string.format("Circle %d of %d: how much damage per second outside the wall? 3 to 30, 0 = none, or type normal (%s)", #W.list + 1, W.n,
        BRX.AZ.Num(BRX.AZ.Dmg({}, #W.list + 1)))
    elseif W.wait then q = string.format("Circle %d of %d: how long does the closing take? Type a time, like 10s or 1m", #W.list + 1, W.n)
    else q = string.format("Circle %d of %d: how long until it starts closing? Type a time, like 30s or 1m", #W.list + 1, W.n) end
    BRX.Tell(OX.LocalPS(), (W.bad and (W.bad .. ". ") or "") .. q, BRX.AZ.WAIT)
    W.bad = nil
end
function BRX.AZ.Close(msg)                                 -- the questions are over
    BRX.AZ.w, OX.Answer = nil, nil
    if msg then BRX.Tell(OX.LocalPS(), msg, 4) end
end
function BRX.AZ.Take(p)                                    -- one piece of the answer (see Words); false = refused
    local W = BRX.AZ.w
    local function done(dmg) W.list[#W.list + 1] = { wait = W.wait, close = W.close, dmg = dmg }; W.wait, W.close = nil, nil end
    if W.close then
        if p.normal then done(nil) return true end
        if W.short and not p.d then done(nil)              -- one line without damage numbers: this is the next circle's time already
        else
            local d = p.d or p.raw
            W.bad = BRX.AZ.BadDmg(d)
            if W.bad then return false end
            done(d)
            return true
        end
    end
    if not p.v then W.bad = "That's not a " .. (W.n and "time" or "number of circles"); return false end
    if not W.n then
        if p.v < 1 or p.v > BRX.AZ.MAX then W.bad = "1 to " .. BRX.AZ.MAX .. " circles"; return false end
        W.n = p.v
    elseif not W.wait then
        W.bad = BRX.AZ.Bad(p.v, nil)
        if W.bad then return false end
        W.wait = p.v
    else
        W.bad = BRX.AZ.Bad(nil, p.v)
        if W.bad then return false end
        W.close = p.v
    end
    return true
end
function BRX.AZ.Reply(text)                                -- a chat line of the host while a question is open
    local W = BRX.AZ.w
    if not W then OX.Answer = nil return end
    local t = OX.Lower(OX.Trim(text))
    if t == "cancel" or t == "stop" then BRX.AZ.Close("No zone added") return end
    if not t:match("^%d") and not (W.close and (t == "normal" or t == "default")) then return end                  -- normal chat, not an answer
    if OX.Addr(OX.GetGameState()) ~= W.world then BRX.AZ.Close() return end
    local list = BRX.AZ.Words(t)
    -- at most what is left of this circle: one number for the count, then wait, closing and damage
    local most = not W.n and 1 or (W.close and 1 or W.wait and 2 or 3)
    if not list or #list == 0 or #list > most and not W.all then W.bad = "Didn't get that"; BRX.AZ.Ask() return end
    if W.all then                                          -- 2 numbers per circle = times only, 3 = with damage; "20dmg" always says it itself
        local plain = 0
        for _, p in ipairs(list) do if p.v then plain = plain + 1 end end
        W.short = list[1].v ~= nil and plain == 1 + 2 * list[1].v
    end
    for _, p in ipairs(list) do
        if W.n and #W.list == W.n then break end
        if not BRX.AZ.Take(p) then break end
    end
    if W.short and W.close and not W.bad then BRX.AZ.Take({ normal = true }) end
    W.short = nil
    if W.n and #W.list == W.n then BRX.AZ.Close(); BRX.AZ.Go(W.list) else BRX.AZ.Ask() end
end
function BRX.AZ.Damage(text)                               -- !addzone damage 10  or one number per circle: 5 10 20; also while the zone runs
    local A = BRX.AZ
    local br = not A.plan and A.HasOwn(OX.GetGameState())
    if not A.plan and not br then BRX.Tell(OX.LocalPS(), "There is no added zone - type !addzone first", 4) return end
    local got, list, cmd = {}, A.plan, br and "!zone damage" or "!addzone damage"
    if br then                                             -- Battle Royale: 5 circles; stays until the game is closed
        BRX.BRDMG = BRX.BRDMG or { {}, {}, {}, {}, {} }
        list = BRX.BRDMG
    end
    local function now()
        local out = {}
        for i, c in ipairs(list) do out[i] = A.Num(c.dmg or br and A.Dps(math.min(6, ZoneFast and i + 1 or i)) or A.Dmg(c, i)) end
        return table.concat(out, ", ") .. (#out > 1 and " (circle 1 to " .. #out .. ")" or "")
    end
    for w in OX.Lower(text):gsub("[,/;|]", " "):gmatch("%S+") do
        local d = tonumber((w:gsub("%a+$", "")))
        local bad = w ~= "normal" and A.BadDmg(d)
        if bad then BRX.Tell(OX.LocalPS(), bad .. ". Example: " .. cmd .. " 10", 5) return end
        got[#got + 1] = d or false
    end
    if #got == 0 then BRX.Tell(OX.LocalPS(), "Damage per second now: " .. now() .. ". Change it: " .. cmd .. " 10, or one per circle: " .. cmd .. " 5 10 20", 8) return end
    for i, c in ipairs(list) do c.dmg = got[math.min(i, #got)] or nil end
    Log("zone: damage changed: " .. now())
    Say("Zone damage per second is now " .. now())
end
function BRX.AZ.Text(list)
    local out = {}
    for i, c in ipairs(list) do out[i] = string.format("%d) after %s, closes in %s, %s dmg/s", i, Clock(c.wait), Clock(c.close), BRX.AZ.Num(BRX.AZ.Dmg(c, i))) end
    return table.concat(out, "  ")
end
function BRX.AZ.Go(list)
    local A = BRX.AZ
    if Zone.custom and Zone.world == OX.Addr(OX.GetGameState()) then ZoneEnd(OX.GetGameState()) end
    A.plan, A.last, A.run, A.world, A.err = list, list, nil, OX.Addr(OX.GetGameState()), nil
    -- the wall and the storm are loaded one per step before the zone starts, not all in one frame
    A.load = { BRX.FENCE.mesh, RING_MESH, RING_MAT, RING_MAT2, STORM_GE, "/Engine/EngineMaterials/Widget3DPassThrough_Translucent.Widget3DPassThrough_Translucent",
        "/Engine/EngineResources/WhiteSquareTexture.WhiteSquareTexture" }
    Log("addzone: " .. BRX.AZ.Text(list))
    Say("Zone added - " .. BRX.AZ.Text(list) .. (tostring(PhaseTag()):find("PreGame", 1, true) and "  (starts with the match)" or ""))
end
function BRX.AZ.Off(gs)
    if Zone.custom and Zone.world == OX.Addr(gs) then ZoneEnd(gs); Zone.off, Zone.offWhy = true, "!addzone off" end
    BRMap.safe, BRMap.nextRing = nil, nil
    BRX.AZ.plan, BRX.AZ.run = nil, nil
end
function BRX.AZ.Command(rest)
    local gs, w = OX.GetGameState(), OX.Lower(OX.Trim(rest or ""))
    if w == "help" then BRX.Help("addzone") return end
    if not OX.InMatch(gs) then BRX.Tell(OX.LocalPS(), "Start a match first, then type !addzone", 4) return end
    if not OX.IsHost(gs) then BRX.Tell(OX.LocalPS(), "Only the host can add a zone", 4) return end
    if w == "off" then
        BRX.AZ.Close()
        if BRX.AZ.plan then BRX.AZ.Off(gs); Say("Zone removed.") else BRX.Tell(OX.LocalPS(), "There is no added zone", 3) end
        return
    end
    local dm = w:match("^damage%s*(.*)$") or w:match("^dmg%s*(.*)$")
    if dm then BRX.AZ.Damage(dm) return end
    if BRX.AZ.HasOwn(gs) then BRX.Tell(OX.LocalPS(), "Battle Royale already has its own zone (!zone, !zonespeed)", 5) return end
    if w == "again" then
        if BRX.AZ.last then BRX.AZ.Close(); BRX.AZ.Go(BRX.AZ.last) else BRX.Tell(OX.LocalPS(), "No zone to repeat yet - type !addzone", 4) end
        return
    end
    BRX.AZ.w = { list = {}, world = OX.Addr(gs) }
    OX.Answer = BRX.AZ.Reply
    if w:match("^%d") then                                 -- all in one line: !addzone 2 1m 1m 30s 10s
        BRX.AZ.w.all = true
        BRX.AZ.Reply(w)
        if BRX.AZ.w then BRX.AZ.w.all = nil end
        return
    end
    Say("Adding a zone: the host answers the questions on screen by typing in chat (without !). Type cancel to stop.")
    BRX.AZ.Ask()
end
function BRX.AZ.Place(st)                                  -- pure: middle, size and end of the zone from the map's start points
    local function middle(l) local x, y, z = 0, 0, 0; for _, p in ipairs(l) do x, y, z = x + p.x / #l, y + p.y / #l, z + p.z / #l end return x, y, z end
    local function far(p, x, y) return math.sqrt((p.x - x) ^ 2 + (p.y - y) ^ 2) end
    local x, y, z = middle(st)
    local d = {}
    for i, p in ipairs(st) do d[i] = far(p, x, y) end
    table.sort(d)
    local mid, keep = d[math.ceil(#d / 2)], {}
    for _, p in ipairs(st) do if far(p, x, y) <= math.max(mid * 3, 1500) then keep[#keep + 1] = p end end      -- a start point far off the map
    x, y, z = middle(keep)
    local r = 0
    for _, p in ipairs(keep) do r = math.max(r, far(p, x, y)) end
    -- it ends at a start point near the middle: solid ground, and no team's own base
    table.sort(keep, function(a, b) return far(a, x, y) < far(b, x, y) end)
    local e = keep[math.random(1, math.max(1, math.floor(#keep / 5)))]
    return { cx = x, cy = y, cz = z, r0 = r * 1.2 + 1500, fx = e.x, fy = e.y, starts = keep, last = e }
end
-- THE GAME'S OWN ZONE (2026-12-30, owner: "I want the actual zone being in our control, not some random element we create"): tried live.
-- NEVER activate BP_CircleHazard on a map without the game's own zones: it asks its map zone (OwningZone) for its size without checking
-- that there is one (crash 2026-12-30 15:33, reading 0x4d8 of nothing), and the other players would have no such zone either.
-- So the place and size stay ours, and everything one sees and feels is the game's own: its wall model, storm damage and, from here on,
-- its screen effect outside the ring (material M_PP_Hangman_OutofRing). Only on this player's own screen.
BRX.ZFX = { paint = "/MOD_Hangman/GameplayAbilities/GameplayCues/Hazards/VFX/PlayerVFX/postProcess/M_PP_Hangman_OutofRing.M_PP_Hangman_OutofRing",
    class = "/MOD_Hangman/Hazards/Common/BP_CameraModifier_HangmanRing.BP_CameraModifier_HangmanRing_C" }
function BRX.ZFX.Ring()                                    -- the zone OX runs or the host sent; nil = none (the game's own zones have their own effect)
    if Zone.ring and not Zone.off and OX.Valid(Zone.ring) then return Zone.ring end
    local G = BRMap.gz
    return G and OX.Valid(G.ring) and G.ring or nil
end
function BRX.ZFX.Off()
    local X = BRX.ZFX
    local m, cm = X.mod, X.cm
    X.mod, X.cm, X.painted, X.was = nil, nil, nil, nil
    if OX.Valid(m) and OX.Valid(cm) then pcall(function() cm:RemoveCameraModifier(m) end); Log("zone: screen effect off") end
end
function BRX.ZFX.Paint()                                   -- the effect in the player's own zone colour; its paint exists one frame after it went on
    local X, hex = BRX.ZFX, Look.hex or ""
    if hex == "" and not X.was or X.painted == hex or not OX.Valid(X.mod) then return end
    local m = OX.Prop(X.mod, "DynamicMaterialInstance")
    if not OX.Valid(m) then return end
    X.painted = hex
    local ok, err = pcall(function()
        X.was = X.was or {}
        local r, g, b = ZoneColor()
        for _, k in ipairs({ "EdgeCOlor", "EmissiveColor", "TintColor" }) do      -- the first one is spelled like that in the game
            if not X.was[k] then local v = m:K2_GetVectorParameterValue(FName(k)); X.was[k] = { R = v.R, G = v.G, B = v.B, A = v.A } end
            local c = hex == "" and X.was[k] or BRX.REAL.Hue(X.was[k], r, g, b)
            if c then m:SetVectorParameterValue(FName(k), c) end
        end
    end)
    local w = {}
    for k, v in pairs(X.was or {}) do w[#w + 1] = string.format("%s %.2f/%.2f/%.2f", k, v.R, v.G, v.B) end
    Log("zone: screen effect colour " .. (hex == "" and "normal" or "#" .. hex) .. (ok and "" or " FAILED: " .. tostring(err)) .. " (game: " .. table.concat(w, ", ") .. ")")
end
function BRX.ZFX.Tick()                                    -- 5 times a second
    local X, s = BRX.ZFX, BRMap.safe
    if not X.Ring() or not s or (s.r or 0) <= 0 then if X.mod then X.Off() end return end
    if not X.cls or not OX.Valid(X.cls) then               -- loaded when the zone starts, not at the moment somebody steps out
        if X.none == BRMap.world then return end
        X.cls = LoadObj(X.class)
        if not X.cls then X.none = BRMap.world; Log("zone: the game's screen effect isn't in this mode") return end
        BRX.Keep(X.cls)
    end
    local me = OX.LocalPS()
    local pawn = OX.Valid(me) and OX.Prop(me, "PawnPrivate") or nil
    local out = false
    if BRX.Alive(pawn) then
        pcall(function() local l = pawn:K2_GetActorLocation(); out = (l.X - s.x) ^ 2 + (l.Y - s.y) ^ 2 > s.r ^ 2 end)
    end
    if X.mod and out then
        X.Paint()
        -- a guest with OX has the real effect: the plain colour the host sends to everybody goes
        if Zone.guest and OX.Valid(X.cm) then pcall(function() if math.abs(X.cm.FadeAmount - BRX.TINT.a) < 0.02 then X.cm:StopCameraFade() end end) end
    end
    if out == (X.mod ~= nil) then return end
    if not out then X.Off() return end
    local pc = OX.LocalPC()
    local cm = OX.Valid(pc) and OX.Prop(pc, "PlayerCameraManager") or nil
    if not OX.Valid(cm) then return end
    local m = cm:AddNewCameraModifier(X.cls)
    if OX.Valid(m) and (Look.hex or "") ~= "" then         -- 2026-12-30 (owner: "a brief moment the zone is purple, then it switches")
        local okp, e = pcall(function()
            local base = LoadObj(X.paint)
            if not base then error("effect paint not found") end
            m.DynamicMaterialInstance = StaticFindObject("/Script/Engine.Default__KismetMaterialLibrary"):CreateDynamicMaterialInstance(m, base, FName("None"), 0)
        end)
        if not okp then Log("zone: screen effect starts purple: " .. tostring(e)) end
    end
    if OX.Valid(m) then X.mod, X.cm = m, cm; X.Paint(); Log("zone: screen effect on (outside the ring)")
    else X.none, X.cls = BRMap.world, nil; Log("zone: the game made no screen effect") end
end
-- THE WALL GLIDES (2026-12-30, owner: "its movement is a little sluggish"): the zone is worked out once a second (Battle Royale) or 4 times
-- (!addzone), and the purple wall jumped with it. Between two steps it now goes on at the same speed, on this screen only.
BRX.GLIDE = {}
function BRX.GLIDE.Step(S, now, x, y, r)                   -- pure: S = memory; the last known place -> where to draw the wall now
    if not S.r or math.abs(r - S.r) > math.max(3000, S.r * 0.25) or (x - S.x) ^ 2 + (y - S.y) ^ 2 > 10000 ^ 2 then      -- first time, or another zone
        S.x, S.y, S.r, S.at, S.gap, S.vx, S.vy, S.vr, S.t = x, y, r, now, 1, 0, 0, 0, now
        S.dx, S.dy, S.dr = x, y, r
        return x, y, r, true
    end
    if x ~= S.x or y ~= S.y or r ~= S.r then
        local gap = now - S.at
        if gap >= 0.02 and gap < 2.5 then S.vx, S.vy, S.vr, S.gap = (x - S.x) / gap, (y - S.y) / gap, (r - S.r) / gap, gap
        else S.vx, S.vy, S.vr, S.gap = 0, 0, 0, 1 end      -- it stood still until now: the speed is known at the next step
        S.x, S.y, S.r, S.at = x, y, r, now
    end
    local t = now - S.at
    if t > S.gap * 1.6 then t = 0 end                      -- no news: it stopped, so back to where it really is
    local k = 1 - math.exp(-math.min(0.25, math.max(0, now - S.t)) * 9)
    S.t = now
    local ox, oy, od = S.dx, S.dy, S.dr
    S.dx, S.dy, S.dr = ox + (x + S.vx * t - ox) * k, oy + (y + S.vy * t - oy) * k, od + (r + S.vr * t - od) * k
    return S.dx, S.dy, math.max(1, S.dr), math.abs(S.dx - ox) + math.abs(S.dy - oy) + math.abs(S.dr - od) > 0.5
end
function BRX.GLIDE.Tick()                                  -- 30 times a second: two reads, two more calls only while it moves
    local F, W, ring = BRX.FENCE, BRX.GLIDE, BRX.ZFX.Ring()
    if not ring or not OX.Valid(F.own) or not F.ownUnit then W.S = nil return end
    local key = OX.Addr(F.own)
    if not W.S or W.S.key ~= key then W.S = { key = key } end
    local l, sc = ring:K2_GetActorLocation(), ring:GetActorScale3D()
    if not l or not sc or not l.X or (sc.X or 0) <= 0 then return end      -- the host took it away
    local first, now = W.S.r == nil, os.clock()
    local x, y, r = W.Step(W.S, now, l.X, l.Y, sc.X * F.unit)
    local d = W.S.drawn                                    -- against what is on the screen: one frame alone can be less than half a centimetre
    local moved = not d or math.abs(x - d[1]) + math.abs(y - d[2]) + math.abs(r - d[3]) > 0.5
    if moved then W.S.drawn, W.busy = { x, y, r }, now + 1 end
    if first then F.own:SetAbsolute(true, true, true) end  -- from now on it doesn't jump with the middle piece
    if not BRX.STORM.On() or now - (W.sent or -1) >= 0.03 then W.sent = now; BRX.REAL.Move(x, y, l.Z, r) end      -- own colour: it is hidden here, friends get 30 a second
    if first or moved then
        F.own:K2_SetWorldLocation({ X = x, Y = y, Z = l.Z }, false, {}, true)
        F.own:SetWorldScale3D({ X = r / F.ownUnit, Y = r / F.ownUnit, Z = RING_TALL })
    end
    if not first and now > (W.busy or 0) then BRX.REAL.Again(l.X, l.Y, l.Z, sc.X * F.unit) end      -- it stands still
    if first then Log("zone: wall glides on this screen") end
end
-- SPAWN INSIDE (2026-12-25, owner: "whenever people spawn back they spawn inside the zone too"). The game picks its own start points,
-- which are outside once the circle is smaller. The host moves such a new body at once to a safe place inside: a start point of the map,
-- or a checked place around the one the zone ends on (same room, floor below, room for a body), so there is always one.
function BRX.AZ.Warm(gs)                                   -- works those places out ahead, at most 4 ms per call
    local e, t0 = Zone.last, os.clock()
    Zone.near = Zone.near or { i = 0, list = {} }
    local N = Zone.near
    while N.i < 32 and os.clock() - t0 < 0.004 do
        local a, d = math.rad((N.i % 8) * 45 + 20 * math.floor(N.i / 8)), ({ 220, 420, 650, 950 })[math.floor(N.i / 8) + 1]
        N.i = N.i + 1
        local x, y, z = e.x + math.cos(a) * d, e.y + math.sin(a) * d, e.z
        if Blocked(gs, e.x, e.y, z + 40, x, y, z + 40) == false and Blocked(gs, x, y, z + 40, x, y, z - 250) == true
            and BodyBlocked(gs, x, y, z + 15, z + 70) == false then N.list[#N.list + 1] = { x = x, y = y, z = z } end
        if N.i == 32 then Log("addzone: " .. #N.list .. " of 32 places around the end point are safe to spawn on") end
    end
end
function BRX.AZ.Pick(list, circle, others, used, team, now)             -- pure: the place inside the circle farthest from enemies
    local best, bestS = nil, -math.huge
    for _, p in ipairs(list) do
        local d = math.sqrt((p.x - circle.x) ^ 2 + (p.y - circle.y) ^ 2)
        if d <= circle.r * 0.85 then
            local s = 6000
            for _, o in ipairs(others) do
                local gap = math.sqrt((p.x - o.x) ^ 2 + (p.y - o.y) ^ 2 + ((p.z or 0) - (o.z or 0)) ^ 2)
                if gap < 150 then s = s - 1e6                              -- somebody stands there
                elseif o.team ~= team or team == nil then s = math.min(s, gap) end
            end
            for _, u in ipairs(used) do if now - u.at < 4 and (p.x - u.x) ^ 2 + (p.y - u.y) ^ 2 < 150 ^ 2 then s = s - 1e5 end end
            if s > bestS then best, bestS = p, s end
        end
    end
    return best
end
function BRX.AZ.Circle()                                   -- where it is safe: while closing already the size it closes to
    local R = BRX.AZ.run
    local r, x, y = ZoneSize(Zone, R.part == "close" and R.to or Zone.f)
    return { x = x, y = y, r = math.max(r, BRX.AZ.SMALL) }
end
function BRX.AZ.MoveIn(gs, ps, try)
    local pawn = OX.Prop(ps, "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) or Zone.off or not BRX.AZ.run then return end
    local x, y = nil, nil
    pcall(function() local l = pawn:K2_GetActorLocation(); x, y = l.X, l.Y end)
    if not x then return end
    local c = BRX.AZ.Circle()
    if (x - c.x) ^ 2 + (y - c.y) ^ 2 <= (c.r * 0.95) ^ 2 then return end       -- already inside
    local others = {}
    for _, o in ipairs(OX.PlayerStates(gs)) do
        local op = OX.Addr(o) ~= OX.Addr(ps) and OX.Prop(o, "PawnPrivate") or nil
        if OX.Valid(op) and not OX.Bool(OX.Prop(op, "bTearOff")) then
            pcall(function() local l = op:K2_GetActorLocation(); others[#others + 1] = { x = l.X, y = l.Y, z = l.Z, team = OX.PSTeam(o) } end)
        end
    end
    local list = {}
    for _, p in ipairs(Zone.starts) do list[#list + 1] = p end
    for _, p in ipairs(Zone.near and Zone.near.list or {}) do list[#list + 1] = p end
    Zone.used = Zone.used or {}
    local now = os.clock()
    for i = #Zone.used, 1, -1 do if now - Zone.used[i].at > 4 then table.remove(Zone.used, i) end end
    local p = BRX.AZ.Pick(list, c, others, Zone.used, OX.PSTeam(ps), now)
    if not p then Log("addzone: no safe place inside for " .. OX.PSName(ps)) return end
    Zone.used[#Zone.used + 1] = { x = p.x, y = p.y, at = now }
    local ok = pcall(function() return pawn:K2_SetActorLocation({ X = p.x, Y = p.y, Z = p.z + 20 }, false, {}, true) end)
    Log(string.format("addzone: %s spawned outside, moved inside to %.0f,%.0f,%.0f (%s, try %d)", OX.PSName(ps), p.x, p.y, p.z, ok and "ok" or "FAILED", try))
    -- the game may still be placing a brand-new body: look once more
    if try < 3 then
        local pa = OX.Addr(pawn)
        OX.Later(400, function() if OX.Valid(ps) and OX.Addr(OX.Prop(ps, "PawnPrivate")) == pa and OX.Addr(OX.GetGameState()) == Zone.world then BRX.AZ.MoveIn(gs, ps, try + 1) end end)
    end
end
function BRX.AZ.Bodies(gs)                                 -- 10 times a second: who has a new body?
    local first = not Zone.bodies
    Zone.bodies = true
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local key, pawn = OX.Addr(ps), OX.Prop(ps, "PawnPrivate")
        if OX.Valid(pawn) and not OX.Bool(OX.Prop(pawn, "bTearOff")) then
            local b, pa = Zone.born[key], OX.Addr(pawn)
            if not b or b.pawn ~= pa then
                if b then StormOn(ps, false, 1); Zone.hurt[key] = nil end                       -- a new body starts clean
                Zone.born[key] = { pawn = pa, at = os.clock(), n = b and b.n + 1 or (first and 1 or 2) }
                if not first then BRX.SCAN.Body(ps, OX.PSName(ps)); BRX.AZ.MoveIn(gs, ps, 1) end
            end
        end
    end
end
function BRX.AZ.Begin(gs, now)
    local A, st = BRX.AZ, {}
    if A.startsOf ~= A.world then                          -- one search per match
        for _, o in ipairs(OX.FindAll(START_CLASSES)) do
            local l = OX.Call(o, "K2_GetActorLocation")
            pcall(function() if l.X and l.Z then st[#st + 1] = { x = l.X, y = l.Y, z = l.Z } end end)
        end
        A.startsOf, A.starts = A.world, st
    end
    if #A.starts < 2 then A.plan = nil; Say("This map has no start points to build a zone from."); return end
    Zone = BRX.AZ.Place(A.starts)
    Zone.world, Zone.hurt, Zone.hp, Zone.off, Zone.custom, Zone.born, Zone.f, Zone.idx = A.world, {}, {}, false, true, {}, 1, 1
    Zone.unit = RING_UNIT
    local ring, c = BRX.FENCE.Up(gs, Zone)
    if not ring then
        Log("addzone: wall for everybody FAILED (" .. tostring(c) .. "), using the BR ring")
        ring, c = SpawnRing(gs, Zone)
        Zone.unit = RING_UNIT
    end
    if ring then Zone.ring, Zone.comp = ring, c else Zone.why = tostring(c); Log("addzone: no wall (" .. tostring(c) .. "), damage still works") end
    local _, _, endT = MatchTimer()
    A.run = { i = 1, part = "wait", t0 = now, endT = endT }
    Log(string.format("addzone: on, centre %.0f,%.0f radius %.0f, ends near %.0f,%.0f, %d start points, wall %s", Zone.cx, Zone.cy, Zone.r0, Zone.fx, Zone.fy,
        #A.starts, OX.Valid(ring) and "up" or "MISSING"))
    -- OX players dress the wall when they read this line. Not the BR line: 0.3.22 and older would search for a BR ring that isn't there
    Say("A closing zone is on this map - stay inside the wall!")
    Say(string.format("Circle 1 of %d starts closing in %s", #A.plan, Clock(A.plan[1].wait)))
end
function BRX.AZ.NewRound(gs)                               -- everybody got a new body within 3 s and the match clock was set again
    local n, now = 0, os.clock()
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local b = Zone.born[OX.Addr(ps)]
        if not b or b.n < 2 or now - b.at > 3 then return false end
        n = n + 1
    end
    if n < 2 then return false end
    local _, _, endT = MatchTimer()
    return endT ~= nil and endT ~= BRX.AZ.run.endT
end
-- 2026-12-29 ("he can't see the zone either"): the chat line that tells a friend's OX about the zone went out once, at the start. Somebody
-- who joins later, or still loads, never heard it. The host says where the zone stands 12 and 35 s after a player joined.
function BRX.AZ.Closing(i, n, left, d)                      -- pure. 2027-01-02 (a friend's zone without damage: "Outside you lose 0 health a second")
    return string.format("Circle %d of %d is closing - %s to get inside!%s", i, n, Clock(left), d > 0 and " Outside you lose " .. BRX.AZ.Num(d) .. " health a second" or "")
end
function BRX.AZ.Where(R, plan, now)                        -- pure: the line for right now; the same words as the normal ones
    local n, c = #plan, plan[R.i]
    if R.part == "done" then return "Last circle - it stays like this. Stay inside!" end
    local left = math.floor((R.part == "wait" and c.wait or c.close) - (now - R.t0))
    if left < 3 then return nil end                        -- the next normal line comes in a moment
    if R.part == "wait" then return string.format("Circle %d of %d starts closing in %s", R.i, n, Clock(left)) end
    return BRX.AZ.Closing(R.i, n, left, BRX.AZ.Dmg(c, R.i))
end
function BRX.AZ.Tell(gs, now)
    local A, R = BRX.AZ, BRX.AZ.run
    local t, people = os.clock(), 0
    if t < (R.countAt or 0) then return end
    R.countAt = t + 2
    for _, ps in ipairs(OX.PlayerStates(gs)) do if not OX.PSIsBot(ps) then people = people + 1 end end
    if R.people and people > R.people then R.tell = R.part == "done" and { t + 25 } or { t + 12, t + 35 } end      -- the last circle never changes: once is enough (was said 3 times)
    R.people = people
    if R.tell and R.tell[1] and t >= R.tell[1] then
        local line = A.Where(R, A.plan, now)
        if line then table.remove(R.tell, 1); Say(line) end
    end
end
function BRX.AZ.Tick()
    local A = BRX.AZ
    if A.w and os.clock() - A.w.at > A.WAIT then A.Close("No answer - no zone added") end
    if not A.plan then return end
    local gs = OX.GetGameState()
    if not gs or OX.Addr(gs) ~= A.world or not OX.IsHost(gs) then A.plan, A.run = nil, nil return end       -- that match is gone
    if #A.load > 0 then local o = LoadObj(table.remove(A.load, 1)); if o then BRX.Keep(o) end return end
    local tag = tostring(PhaseTag())
    if tag:find("PreGame", 1, true) then return end
    if tag:find("PostGame", 1, true) then Log("addzone: match over"); A.Off(gs) return end
    local now = ServerTime(gs)
    if not now then return end
    if not A.run then A.Begin(gs, now) return end
    if Zone.off or not Zone.custom or Zone.world ~= A.world then return end
    local R, n = A.run, #A.plan
    local c = A.plan[R.i]
    A.Tell(gs, now)
    if R.part == "wait" and now - R.t0 >= c.wait then
        R.part, R.t0, R.from, R.to = "close", now, Zone.f, A.Share(R.i, n)
        Say(A.Closing(R.i, n, c.close, A.Dmg(c, R.i)))
    end
    if R.part == "close" then
        local p = math.min(1, (now - R.t0) / c.close)
        Zone.f = R.from + (R.to - R.from) * p
        if p >= 1 then
            if R.i < n then
                R.i, R.part, R.t0 = R.i + 1, "wait", now
                Zone.idx = R.i
                Say(string.format("Circle %d of %d starts closing in %s", R.i, n, Clock(A.plan[R.i].wait)))
            else R.part = "done"; Say("Last circle - it stays like this. Stay inside!") end
        end
    end
    local r, cx, cy = ZoneSize(Zone, Zone.f)
    r = math.max(r, A.SMALL)
    if r ~= R.r then                                       -- only while it moves
        R.r = r
        BRMap.safe = { x = cx, y = cy, r = r, z = Zone.cz, fx = Zone.fx, fy = Zone.fy }
        if Zone.ring and OX.Valid(Zone.ring) then
            local k = r / Zone.unit
            pcall(function() Zone.ring:K2_SetActorLocation({ X = cx, Y = cy, Z = Zone.cz }, false, {}, true) end)
            pcall(function() Zone.ring:SetActorScale3D({ X = k, Y = k, Z = Zone.tall or RING_TALL }) end)
            RingParams(cx, cy, Zone.cz, r)
        end
    end
    BRX.FENCE.Move(Zone, cx, cy, r, R.part ~= "close")
    local goal = R.part ~= "done" and R.i or 0              -- the circle it closes to next: on the map, and told to the friends
    if goal ~= R.goal then
        R.goal = goal
        local nr, nx, ny = nil, nil, nil
        if goal > 0 then nr, nx, ny = ZoneSize(Zone, A.Share(goal, n)); nr = math.max(nr, A.SMALL) end
        BRMap.nextRing = nr and { x = nx, y = ny, r = nr } or nil
        BRX.PointAt(gs, Zone.ring, BRX.FENCE.list and 5 or 3, nr)
    end
    if os.clock() - (R.hurtAt or 0) < 0.5 then return end
    R.hurtAt = os.clock()
    BRX.AZ.Warm(gs)
    BRX.HurtOutside(gs, cx, cy, r, A.Level(A.Dmg(A.plan[R.i], R.i)))
    if A.NewRound(gs) then Log("addzone: new round, the zone starts over"); ZoneEnd(gs); A.run = nil end
end

-- AN OX PLAYER WHO ISN'T THE HOST. The wall arrives as a plain white model. Until 2026-12-17 it was looked for once, 1.5 s after the
-- host's chat line: if it wasn't there yet it stayed white ("a big white 3D wall coming in"), and nobody but the host had rings or
-- events on the map. Now: a few looks from round 1 on, spread out (each one walks every placed model), until the wall is there.
BRX.LOOKS = { 1, 3, 6, 12, 25, 60 }
-- 2026-12-25 (Plaiz as a guest: 142-169 ms per look, 356 ms with the report): reading one entry costs far more than the engine's list itself.
-- tail = read only the newest that many. Returns the list, how many there are in all, and the engine's raw list.
function BRX.ActorsOf(path, tail)                          -- the engine's own list of actors in the level (not a walk over every object); nil = failed
    local gsl, cls, pc, got = StaticFindObject("/Script/Engine.Default__GameplayStatics"), StaticFindObject(path), OX.LocalPC(), {}
    if not OX.Valid(gsl) or not OX.Valid(cls) or not OX.Valid(pc) then return nil end
    if not pcall(function() gsl:GetAllActorsOfClass(pc, cls, got) end) then return nil end
    local out, total = {}, #got
    if tail and total > tail then OX.EachObj(table.move(got, total - tail + 1, total, 1, {}), function(a) out[#out + 1] = a end)
    else OX.EachObj(got, function(a) out[#out + 1] = a end) end
    return out, math.max(total, #out), got
end
-- is this actor the host's wall (1) or the event marker (2)?
function BRX.WallKind(a, all)
    if not OX.Valid(a) or not (all or tonumber(OX.Prop(a, "Role")) ~= 0) then return nil end      -- 0 = part of the map, not sent by the host
    local c = OX.Prop(a, "StaticMeshComponent")
    local m = OX.Valid(c) and OX.Prop(c, "StaticMesh") or nil
    if OX.Valid(m) then
        local n = ""
        pcall(function() n = m:GetFullName() end)
        if n:find("SM_Hangman_Ring_HP", 1, true) then return 1, c end
        -- 2026-12-25 (0.3.23, guests on Core and Eden: all 21 pieces here, no pointer readable, so no purple wall and no map): the new
        -- wall is recognised by itself too. 3 = its middle piece (as long as wide), 4 = one of the flat pieces around it.
        if n:find(BRX.FENCE.name, 1, true) and tonumber(OX.Prop(a, "Role")) ~= 0 then
            local x, y = nil, nil
            pcall(function() local v = a:GetActorScale3D(); x, y = tonumber(v.X), tonumber(v.Y) end)
            if x and y and x > 2 and math.abs(x - y) < 0.01 then return 3, c end
            if x and y and math.abs(y - 0.1) < 0.005 then return 4, c end
        end
    elseif OX.Valid(c) then
        local sy = nil
        pcall(function() sy = a:GetActorScale3D().Y end)
        if tonumber(sy) and math.abs(sy - BRX.MARK) < 0.01 then return 2 end
        local sx = nil                                     -- the new wall's middle piece: no model, as long as wide, sent by the host
        pcall(function() sx = a:GetActorScale3D().X end)
        if tonumber(sx) and tonumber(sy) and sx > 2 and math.abs(sx - sy) < 0.01 and tonumber(OX.Prop(a, "Role")) ~= 0 then return 3, c end
    end
end
-- the whole list, once a match, 400 at a time: what it finds is used by the next look
function BRX.WalkWhole(got, last)
    local world, i, f = BRMap.world, last, {}
    local function step()
        if BRMap.world ~= world or (f.ring and f.mark) then return end
        local from = math.max(1, i - 399)
        local ok = pcall(function() OX.EachObj(table.move(got, from, i, 1, {}), function(a)
            local k, c = BRX.WallKind(a, true)
            if (k == 1 or k == 3) and not f.ring then f.ring, f.comp, f.fence = a, c, k == 3 elseif k == 2 and not f.mark then f.mark = a end
        end) end)
        if f.ring or f.mark then BRMap.wallFound = f end
        i = from - 1
        if ok and i >= 1 then OX.Later(1, step) end
    end
    if last >= 1 then OX.Later(1, step) end
end
function BRX.FindWall(all, tail)
    local ring, rcomp, mark, fence = nil, nil, nil, false
    local t0 = os.clock()
    local whole = all and BRMap.wallWhole ~= BRMap.world and (tail or 1500) >= 1500
    tail = tail or 1500
    -- 2026-12-20: what the host sends is spawned after the map loads, so it sits at the END of the engine's list: the last 1500, newest
    -- first. The rest at most once per match, as a fallback, spread over many frames.
    local list, total, got = BRX.ActorsOf("/Script/Engine.StaticMeshActor", tail)
    if not list and (BRMap.wallWalks or 0) < 5 then                -- the actor list failed: the slow walk, 5 times at most
        BRMap.wallWalks = (BRMap.wallWalks or 0) + 1
        local ok, l2 = pcall(FindAllOf, "StaticMeshActor"); list = ok and l2 or nil
    end
    list = list or {}
    total = total or #list
    local f = BRMap.wallFound
    if f and OX.Valid(f.ring) then ring, rcomp, fence = f.ring, f.comp, f.fence == true end
    if f and OX.Valid(f.mark) then mark = f.mark end
    local n = 0
    for i = #list, math.max(1, #list - tail + 1), -1 do
        if ring and mark then break end
        n = n + 1
        local k, c = BRX.WallKind(list[i], all)
        if (k == 1 or k == 3) and not ring then ring, rcomp, fence = list[i], c, k == 3 elseif k == 2 and not mark then mark = list[i] end
    end
    if whole then
        BRMap.wallWhole = BRMap.world
        if got and total > tail and not ring then BRX.WalkWhole(got, total - tail) end
    end
    BRMap.wallSaid = (BRMap.wallSaid or 0) + 1
    if BRMap.wallSaid <= 6 then Log(string.format("zone: wall look checked %d of %d actors (%s) in %.0f ms, found wall %s, events %s",
        n, total, whole and "newest, the rest follows" or (all and "newest" or "sent only"), (os.clock() - t0) * 1000, tostring(ring ~= nil), tostring(mark ~= nil))) end
    return ring, rcomp, mark, fence
end
-- the flat pieces without the host's pointer: the newest 600 models of the level; true = all 20 are here
function BRX.FENCE.Gather(root)
    local F, list, said = BRX.FENCE, { root }, {}
    -- 2026-12-28 (owner on Drought: "the zone is like a rectangle split into 5", log "0 blue pieces"): only the last 600 of each kind were
    -- looked at, but a big map has its own and the host's need not be last. All LODActors now, and as many StaticMeshActors as FindWall.
    for _, k in ipairs({ { "LODActor", nil }, { "StaticMeshActor", 1500 } }) do          -- the second one: a host with 0.3.26 or older
        if #list <= F.n then
            local got, total = BRX.ActorsOf("/Script/Engine." .. k[1], k[2])
            local sent = 0
            for _, a in ipairs(got or {}) do
                if tonumber(OX.Prop(a, "Role")) ~= 0 then  -- cheap, and rules out the map's own
                    sent = sent + 1
                    if #list <= F.n and BRX.WallKind(a, false) == 4 then list[#list + 1] = a end
                end
            end
            said[#said + 1] = string.format("%s %s here, %d looked at, %d sent by the host", k[1], tostring(total or "failed"), #(got or {}), sent)
        end
    end
    F.list = list
    if #list <= F.n and F.missSaid ~= #list then F.missSaid = #list; Log("zone: " .. (#list - 1) .. " of " .. F.n .. " wall pieces found: " .. table.concat(said, " | ")) end
    return F.View() >= F.n
end
-- for the log: do the pieces stand where the circle is? (2026-12-25, owner: "it's like on the default spot, I don't see it move")
function BRX.FENCE.Check(x, y, r)
    local n, lo, hi, len = 0, nil, nil, nil
    for i, a in ipairs(BRX.FENCE.list or {}) do
        if i > 1 and OX.Valid(a) then pcall(function()
            local l, sc = a:K2_GetActorLocation(), a:GetActorScale3D()
            local d = math.sqrt((l.X - x) ^ 2 + (l.Y - y) ^ 2)
            n, lo, hi, len = n + 1, math.min(lo or d, d), math.max(hi or d, d), sc.X
        end) end
    end
    Log(string.format("zone check: circle %.0f,%.0f r %.0f | %d blue pieces %.0f to %.0f from the middle (should be %.0f), length %.2f",
        x, y, r, n, lo or 0, hi or 0, r * BRX.FENCE.fit, len or 0))
end
function BRX.PointReport()                                 -- for the log: why the host's pointers can't be used here
    local list = BRX.ActorsOf("/Script/Engine.TargetPoint")
    local out = {}
    for _, p in ipairs(list or {}) do
        if #out < 6 and tonumber(OX.Prop(p, "Role")) ~= 0 then
            local at, own = "?", "none"
            pcall(function() local l = p:K2_GetActorLocation(); at = string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) end)
            pcall(function() local o = p:GetOwner(); if OX.Valid(o) then own = OX.ClassName(o) end end)
            out[#out + 1] = at .. " of " .. own
        end
    end
    Log(string.format("zone: wall found without the host's pointers. TargetPoints here: %s, sent by the host: %s", list and #list or "list failed", #out > 0 and table.concat(out, " | ") or "none"))
end
-- 2026-12-18 (friends saw no wall; the host's damage ran): what of the host's world is here? Counts the map's own StaticMeshActors
-- against the ones the host sent, and names a few, so one friend's log says whether the host's wall is missing or not recognised.
function BRX.WallReport()
    local list, total = BRX.ActorsOf("/Script/Engine.StaticMeshActor", 600)          -- the host's are the newest; the map's own are only counted
    list = list or {}
    local sent, names, sizes = 0, {}, {}
    for _, a in ipairs(list) do
        if OX.Valid(a) and tonumber(OX.Prop(a, "Role")) ~= 0 then
            sent = sent + 1
            if #names < 4 then
                local c, n = OX.Prop(a, "StaticMeshComponent"), "no mesh"
                pcall(function() n = OX.Prop(c, "StaticMesh"):GetFullName():match("([%w_]+)$") or n end)
                local sc = "?"
                pcall(function() local v = a:GetActorScale3D(); sc = string.format("%.2f/%.2f/%.2f", v.X, v.Y, v.Z) end)
                names[#names + 1] = n .. " scale " .. sc
            end
        end
    end
    Log(string.format("zone: here: %d map pieces, %d sent by the host%s", (total or #list) - sent, sent, #names > 0 and (": " .. table.concat(names, ", ")) or ""))
end
function BRX.GuestRing(comp)
    local G = BRMap.gz
    if not G then G = { n = 0, at = 0, idx = -1 }; BRMap.gz = G end
    local now = os.clock()
    local idx = comp and tonumber(OX.Prop(comp, "SequenceIndex")) or nil
    if not idx then idx = (now - (BRMap.since or now) > 60) and 1 or -1 end          -- no round data here: from 60 s on, as round 1
    if idx ~= G.idx then G.idx = idx; if G.n >= #BRX.LOOKS then G.n = #BRX.LOOKS - 1; G.at = now + 2 end end       -- one more look each round
    if G.ring and not OX.Valid(G.ring) then G.ring, G.mark, G.r0, G.n, G.at, BRMap.safe, BRMap.nextRing, BRMap.event = nil, nil, nil, 0, now + 2, nil, nil, nil end
    -- 2026-12-17 (friends on 0.3.13 still saw a white wall): after the planned looks, keep looking every 15 s until the wall is here
    -- 2026-12-20 (owner in a public BR: 8 looks of 45-146 ms, "0 sent by the host"): a host without OX never sends a wall.
    -- Without the host's OX chat line: after 2 looks, one cheap look (newest 200) every 30 s.
    local quiet = not BRMap.oxHost and G.n >= 2 and not G.ring
    if (idx >= 1 or BRMap.oxHost) and now >= G.at and (not G.ring or not G.mark and not G.custom and (G.pointed or (G.more or 0) < 2 and G.n < #BRX.LOOKS)) then
        G.n = G.n + 1
        G.at = now + (quiet and 30 or (BRX.LOOKS[G.n] or 15))
        if G.ring then G.more = (G.more or 0) + 1 end
        -- 2026-12-20 (Dubl's log: 90 ms per look every round after the wall was found): with the wall known, only the event
        -- marker is missing, and the host spawns it last - the newest 200 are enough
        -- 2026-12-25: the host's pointers first (cheap). The first look is only that; the search is for hosts on an older version.
        local ring, rcomp, mark, custom = BRX.FindPointed()
        if ring then G.pointed, G.custom, G.fence = true, custom ~= false and custom ~= "br", custom == "fence" or custom == "br" end
        if not G.pointed and G.n > 1 then
            local fence
            ring, rcomp, mark, fence = BRX.FindWall(G.n % 2 == 0 and not quiet, (G.ring or quiet or G.n > #BRX.LOOKS and G.n % 4 ~= 0) and 200 or nil)      -- 2027-01-02 (a guest: 50 ms every 15 s all match): later looks are short
            if ring and fence and not G.ring then          -- the event marker and the round data only exist in Battle Royale
                G.fence, G.custom = true, not comp and not BRMap.br and not mark
                OX.Later(700, function() pcall(BRX.PointReport) end)
            end
        end
        if G.pointed then G.at = now + 5 end
        G.mark = mark or G.mark
        if ring and not G.ring then
            G.ring = ring
            BRMap.oxHost = true
            Zone = { world = BRMap.world, hurt = {}, hp = {}, guest = true }
            if G.fence then
                BRX.FENCE.list, G.fenceAll = nil, false
                BRX.FENCE.Dress(ring, tonumber((ring:GetActorScale3D() or {}).Z) or 1)
            else Log(string.format("zone: dressed the host's wall on look %d: %s, events from the host: %s", G.n, tostring(StyleRing(rcomp)), tostring(mark ~= nil))) end
        elseif not G.ring and (G.n <= #BRX.LOOKS or G.n % 8 == 0) then
            Log("zone: the host's wall isn't here yet (look " .. G.n .. ")")
            if G.n == 4 or G.n == #BRX.LOOKS then OX.Later(500, function() pcall(BRX.WallReport) end) end      -- not in the same frame as the look
        end
    end
    if not G.ring then return end
    if not G.fence then BRX.MeasureRing(G.ring) end
    local x, y, z, r, tall, yaw = nil, nil, nil, nil, nil, 0
    pcall(function()
        local l, sc = G.ring:K2_GetActorLocation(), G.ring:GetActorScale3D()
        x, y, z, r, tall, yaw = l.X, l.Y, l.Z, sc.X * (G.fence and BRX.FENCE.unit or RING_UNIT), sc.Z, G.ring:K2_GetActorRotation().Yaw
    end)
    if not x or not r then return end
    -- 2026-12-28 (three players without the host's pointers: "we don't see the zone"): the host took the zone away and added a new one. The old wall was
    -- destroyed but still "valid" here for up to a minute, at 0,0 with size 0, so nobody looked for the new one. Size 0 = gone.
    if r <= 0 then
        BRMap.gz, BRMap.wallFound = { n = 0, at = now + 1, idx = idx }, nil
        BRMap.safe, BRMap.nextRing, BRMap.event, BRX.FENCE.list = nil, nil, nil, nil
        Log("zone: the host took the wall away, looking for a new one")
        return
    end
    if not G.r0 and idx >= 1 then G.r0 = r / math.max(ZONE_STEPS[math.min(idx, #ZONE_STEPS)], 0.05) end
    BRMap.safe = { x = x, y = y, r = r, z = z }
    if G.fence then BRX.REAL.Find() end
    RingParams(x, y, z, r)
    local share = tall - (G.fence and 1 or RING_TALL)
    if not G.custom and G.r0 and idx >= 1 and share > 0.0005 and share < 5 then       -- an older host doesn't send it: then only the wall itself is drawn
        local to = ZONE_STEPS[math.min(idx + 1, #ZONE_STEPS)]
        local nx, ny, nr = BRX.NextRing(x, y, r, yaw, share, G.r0, to)
        BRMap.nextRing = to > 0 and { x = nx, y = ny, r = nr } or nil
    end
    if G.custom or G.fence and not G.fenceAll then         -- !addzone: the host's pointer carries the size of the next circle, 0 = last one
        if now >= (G.nextAt or 0) then
            G.nextAt = now + 3
            local p, _, _, _, more, last = BRX.FindPointed()
            if p then G.nextR = more end
            if G.fence and not G.fenceAll and last then      -- the pieces can arrive a moment later than the pointer
                G.fenceAll = BRX.FENCE.Collect(last, G.ring)
                if G.fenceAll then Log("zone: all " .. BRX.FENCE.n .. " wall pieces of the host are here") end
            elseif G.fence and not G.fenceAll and now >= (G.gatherAt or 0) then
                G.gathers = (G.gathers or 0) + 1
                G.gatherAt = now + (G.gathers < 8 and 0 or 20)      -- never gives up: a piece that isn't found stays visible in blue
                G.fenceAll = BRX.FENCE.Gather(G.ring)
                if G.fenceAll then Log("zone: all " .. BRX.FENCE.n .. " wall pieces of the host are here (found without pointer)") end
            end
        end
        local to = tonumber(G.nextR) or 0
        if not G.custom then                               -- Battle Royale: worked out above from its own rounds
        elseif to > 1 and to < r then
            local nx, ny, nr = BRX.NextRing(x, y, r, yaw, math.max(0, share), 1, to)
            BRMap.nextRing = { x = nx, y = ny, r = nr }
        else BRMap.nextRing = nil end
    end
    if G.fence and G.fenceAll and now >= (G.regather or 0) and (G.lost or 0) < 10 then
        G.regather = now + 5
        for _, a in ipairs(BRX.FENCE.list or {}) do
            if not OX.Valid(a) then
                G.lost, G.regather = (G.lost or 0) + 1, now + 10
                G.fenceAll = BRX.FENCE.Gather(G.ring)
                if not G.fenceAll then G.fenceAll = true end   -- fewer than 20 here: looked at again in 10 s, 10 times at most
                Log("zone: wall pieces were gone, looked for them again: " .. (#BRX.FENCE.list - 1) .. " here")
                break
            end
        end
    end
    if G.fence and now >= (G.checkAt or 0) and (G.checks or 0) < 30 then
        G.checkAt, G.checks = now + 15, (G.checks or 0) + 1
        BRX.FENCE.Check(x, y, r)
    end
    if not G.mark or not OX.Valid(G.mark) then return end
    local ex, ey, er, name, on = nil, nil, nil, nil, false
    pcall(function()
        local l, sc = G.mark:K2_GetActorLocation(), G.mark:GetActorScale3D()
        ex, ey, er = l.X, l.Y, sc.X * RING_UNIT
        name, on = BRX.MarkRead(sc.Z)
    end)
    local ev = BRMap.event
    if not name or not BRX.EVENTS[name] then BRMap.event = nil return end
    if not ev or ev.name ~= name then
        ev = { name = name, def = BRX.EVENTS[name], from = now + BRX.WARN, till = now + BRX.WARN + BRX.LEN, has = {} }
        BRMap.event = ev
    end
    ev.x, ev.y, ev.r = ex, ey, er
    if on and not ev.on then ev.on, ev.till = true, now + BRX.LEN end
end

--------------------------------------------------------------------------------
-- BR SWITCHES (2026-12-16): the launcher (Settings > Battle Royale) writes brsettings.txt, e.g. "crates=off". Everything is on by
-- default. Read once per match, so a change counts from the next match.
--------------------------------------------------------------------------------
function BRX.RingColor()                                   -- the map ring: the wall's colour, bright enough to see
    local x, y, z = ZoneColor()
    if Look.hex == "" then return { R = 0.75, G = 0.1, B = 1, A = 1 } end
    local k = 1 / math.max(x, y, z, 0.05)
    return { R = math.min(1, x * k), G = math.min(1, y * k), B = math.min(1, z * k), A = 1 }
end
function BRX.ZoneLive()                                    -- the "zone" line of brsettings.txt, read again every 5 s (the launcher writes it live)
    local now = os.clock()
    if BRX.zoneAt and now < BRX.zoneAt then return BRX.zoneOn end
    BRX.zoneAt, BRX.zoneOn = now + 5, true
    local f = io.open(MOD_DIR .. "brsettings.txt", "r")
    if f then
        for line in f:lines() do
            local v = line:match("^%s*[Zz][Oo][Nn][Ee]%s*=%s*(%a+)")
            if v and OX.Lower(v) == "off" then BRX.zoneOn = false end
        end
        f:close()
    end
    return BRX.zoneOn
end
function BRX.On(key)
    if BRX.world ~= BRMap.world then
        BRX.world, BRX.set = BRMap.world, {}
        local f = io.open(MOD_DIR .. "brsettings.txt", "r")
        if f then
            for line in f:lines() do
                local k, v = line:match("^%s*(%a+)%s*=%s*(%a+)")
                if k then BRX.set[OX.Lower(k)] = OX.Lower(v) end
            end
            f:close()
        end
        local say = {}
        for _, k in ipairs({ "crates", "stations", "zone", "events", "items" }) do say[#say + 1] = k .. " " .. (BRX.set[k] == "off" and "OFF" or "on") end
        Log("br settings: " .. table.concat(say, ", "))
    end
    return BRX.set[key] ~= "off"
end

-- EVENTS (2026-12-16): the real BR's zone events, one per round. 1047's own event actors belong to a BR zone and these maps have none,
-- so OX runs them itself with the game's own effects.
BRX.SECS = 20
-- 2026-12-16 (owner: "fire sales, double damage, we need all of those back, and they should happen in specific areas in the zone"
-- and "it needs to show on the map"): every event has a circle inside the safe zone, announced WARN seconds ahead.
BRX.WARN, BRX.LEN = 8, 25
BRX.EVENTS = {
    damage = { name = "EXTRA DAMAGE", aura = true, color = { R = 1, G = 0.12, B = 0.08 }, ge = "/MOD_Hangman/Events/ExtraDamage/GE_ZoneEvent_ExtraDamage.GE_ZoneEvent_ExtraDamage_C" },
    time = { name = "TIME WARP", aura = true, color = { R = 0.1, G = 0.9, B = 1 }, ge = "/MOD_Hangman/Events/TimeBubble/GE_ZoneEvent_TimeBubble.GE_ZoneEvent_TimeBubble_C" },
    emp = { name = "EMP", once = true, secs = 12, color = { R = 0.1, G = 0.3, B = 1 }, ge = "/MOD_Hangman/Events/EMP/GE_ZoneEvent_EMP.GE_ZoneEvent_EMP_C" },
    sale = { name = "FIRE SALE", color = { R = 1, G = 0.5, B = 0.02 } },
    loot = { name = "LOOT DROP", color = { R = 0.2, G = 1, B = 0.3 }, path = "crate", count = 6, packs = true },
    legend = { name = "LEGENDARY CHESTS", color = { R = 1, G = 0.85, B = 0.1 }, path = "/MOD_Hangman/Loot/Chests/BP_Chest_Legendary.BP_Chest_Legendary_C", count = 3 },
}
-- 2026-12-16 (owner: "why doesn't !start work"): start the rounds now. Only this one call - ending phases or changing the timer
-- stopped the rounds for good on 2026-12-15. The game still does its own start at about a minute: that cuts round 1 short, and
-- everyone it takes out comes straight back (freshUntil).
function BRX.StartRounds()
    if BRMap.kicked or (BRMap.idx or -1) >= 0 then return end
    BRMap.kicked, BRMap.startAsked = true, nil
    local comp = nil
    pcall(function() comp = OX.GetGameState():GetComponentByClass(StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")) end)
    local ok, err = pcall(function() comp:StartNextSequence() end)
    Log("start: rounds started by the host: " .. (ok and "ok" or tostring(err)))
    Say(ok and "Starting the match!" or "Couldn't start the rounds - they begin by themselves after about a minute.")
end
function BRX.Effect(ps, path, on)
    local pawn = OX.Prop(ps, "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return nil end      -- never touch a dying character
    local asl = StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    local ge = LoadObj(path)
    local asc = OX.Valid(asl) and OX.Call(asl, "GetAbilitySystemComponent", pawn) or nil
    if not ge or not OX.Valid(asc) then return false, ge and "player has no ability system" or "effect not in this game version" end
    return pcall(function()
        if on then asc:BP_ApplyGameplayEffectToSelf(ge, 1, asc:MakeEffectContext())
        else asc:RemoveActiveGameplayEffectBySourceEffect(ge, nil, -1) end
    end)
end
function BRX.Inside(ev, pawn)
    local ok, d = pcall(function() local l = pawn:K2_GetActorLocation(); return (l.X - ev.x) ^ 2 + (l.Y - ev.y) ^ 2 end)
    return ok and d < ev.r ^ 2
end
function BRX.Give(gs, ev)                                  -- effect on while inside the area, off again outside
    local n, why = 0, nil
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local pawn, key = OX.Prop(ps, "PawnPrivate"), OX.Addr(ps)
        if OX.Valid(pawn) and not OX.Bool(OX.Prop(pawn, "bTearOff")) then
            local has, inside = ev.has[key] == OX.Addr(pawn), BRX.Inside(ev, pawn)
            if inside and not has then
                local ok, err = BRX.Effect(ps, ev.def.ge, true)
                if ok ~= nil then ev.has[key] = OX.Addr(pawn) end
                if ok then
                    n = n + 1
                    -- 2026-12-17 (owner: "i cant portal rn somehow they're disabled", right after an EMP): a one-off hit was never
                    -- taken off again; the game's EMP effect has no end of its own here. Now it comes off after def.secs.
                    if ev.def.once then
                        BRX.undo = BRX.undo or {}
                        table.insert(BRX.undo, { ps = ps, ge = ev.def.ge, at = os.clock() + (ev.def.secs or 12), world = BRMap.world, name = ev.def.name })
                    end
                    if BRX.Mine(ps) then BRX.Screen(ev.def.name .. (ev.def.once and " hit you!" or " - you are in the area"), 3) end
                elseif err then why = err end
            elseif has and not inside and ev.def.aura then
                BRX.Effect(ps, ev.def.ge, false); ev.has[key] = nil
                if BRX.Mine(ps) then BRX.Screen("You left the " .. ev.def.name .. " area", 2) end
            end
        end
    end
    return n, why
end
-- the circle of an event: around a start point (fire sale: a buy station) well inside the safe zone
function BRX.Area(name)
    local safe, list = BRMap.safe, {}
    if not safe then return nil end
    local r = math.max(3000, math.min(10000, safe.r * 0.4))
    local from = {}
    if name == "sale" then
        for _, a in ipairs(BRMap.shops or {}) do
            local l = OX.Valid(a) and OX.Call(a, "K2_GetActorLocation") or nil
            pcall(function() from[#from + 1] = { x = l.X, y = l.Y } end)
        end
    else from = BRMap.starts or {} end
    for _, q in ipairs(from) do
        if q.x and (q.x - safe.x) ^ 2 + (q.y - safe.y) ^ 2 < (safe.r * 0.65) ^ 2 then list[#list + 1] = q end
    end
    if #list == 0 then if name == "sale" then return nil end return { x = safe.x, y = safe.y, r = r } end
    local q = list[math.random(#list)]
    return { x = q.x, y = q.y, r = r }
end
-- PACKAGES (2026-12-17, owner: "the packages are also not landing"): the loot drop only put normal crates on the ground. Now the game's own
-- airdrop falls: it flies by itself from the numbers in AirdropParams, which the game copies to every player.
BRX.AIRDROP = "/MOD_Hangman/Loot/Airdrops/BP_Airdrop_Hangman.BP_Airdrop_Hangman_C"
BRX.PACKS = 3
function BRX.DropPack(gs, st, wait)                        -- one package above this start point; returns it, or nil and why
    local now = ServerTime(gs)
    local gps, cls = StaticFindObject("/Script/Engine.Default__GameplayStatics"), FindOrLoad(BRX.AIRDROP)
    if not now or not cls or not OX.Valid(gps) then return nil, not cls and "airdrop is not in this game version" or "no match clock" end
    local low = { X = st.x, Y = st.y, Z = st.z - 90 }
    local at = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = low, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local a = nil
    local ok, err = pcall(function()
        a = gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0)
        if not OX.Valid(a) then error("the game made none") end
        local secs, high = tonumber(a.FallTime) or 0, tonumber(a.FallHeight) or 0
        if secs < 2 or secs > 30 then secs = 8 end
        if high < 2000 or high > 60000 then high = 15000 end
        local p = a.AirdropParams
        p.StartLocation = { X = low.X, Y = low.Y, Z = low.Z + high }
        p.EndLocation = low
        p.EndRotation = { Pitch = 0, Yaw = 0, Roll = 0 }
        p.StartTime, p.EndTime = now + wait, now + wait + secs
        gps:FinishSpawningActor(a, at, 0)
        BRMap.packs = BRMap.packs or {}
        table.insert(BRMap.packs, { a = a, st = st, due = os.clock() + wait + secs + 2 })
    end)
    if not ok then if OX.Valid(a) then pcall(function() a:K2_DestroyActor() end) end return nil, tostring(err) end
    return a
end
function BRX.PackTick()                                    -- once it should be down: look, and put a normal crate there if it isn't
    for k = #(BRMap.packs or {}), 1, -1 do
        local p = BRMap.packs[k]
        if os.clock() >= p.due then
            table.remove(BRMap.packs, k)
            if OX.Valid(p.a) and OX.Call(p.a, "HasLanded") == true then
                if OX.Call(p.a, "IsActive") ~= true then pcall(function() p.a:Activate() end) end
                BRMap.boxes = BRMap.boxes or {}
                table.insert(BRMap.boxes, { a = p.a, x = p.st.x, y = p.st.y, z = p.st.z, pack = true })
                Log("br event: package landed, can be opened: " .. tostring((OX.Call(p.a, "IsActive"))))
            else
                Log("br event: package did not land (" .. (OX.Valid(p.a) and "still in the air" or "gone") .. "), a crate instead")
                if OX.Valid(p.a) then pcall(function() p.a:K2_DestroyActor() end) end
                BRMap.loot = BRMap.loot or {}
                table.insert(BRMap.loot, { s = p.st, path = "crate" })
                BRMap.lootDone, BRMap.lootFail = false, 0
            end
        end
    end
end
function BRX.LootDrop(ev)
    local spots = {}
    for _, st in ipairs(BRMap.starts or {}) do
        if not st.loot and not NearLoot(st.x, st.y, 600) and (st.x - ev.x) ^ 2 + (st.y - ev.y) ^ 2 < ev.r ^ 2 then table.insert(spots, st) end
    end
    local free, n = 0, 0
    for _, st in ipairs(BRMap.starts or {}) do if not st.loot then free = free + 1 end end
    local packs, why = 0, nil
    if ev.def.packs then                                   -- under open sky only: nothing falls through a roof
        local gs, looks = OX.GetGameState(), 0
        while packs < BRX.PACKS and #spots > 0 and free > 4 and looks < 8 and not why do
            looks = looks + 1
            local st = table.remove(spots, math.random(#spots))
            if DropHeight(gs, st.x, st.y, st.z) then
                local a
                a, why = BRX.DropPack(gs, st, packs * 2)
                if a then packs, free, st.loot = packs + 1, free - 1, true end
            end
        end
        if packs > 0 then return packs, "packages from the sky" .. (why and ", then: " .. why or "") end
        why = why or "no open sky here"
    end
    while n < ev.def.count and #spots > 0 and free > 4 do                   -- a few start points always stay free
        local st = table.remove(spots, math.random(#spots))
        st.loot = true
        BRMap.loot = BRMap.loot or {}
        table.insert(BRMap.loot, { s = st, path = ev.def.path })
        n, free = n + 1, free - 1
    end
    if n > 0 then BRMap.lootDone, BRMap.lootFail = false, 0 end
    return n, why
end
-- FIRE SALE: the game's own switch on a buy station (a tag, copied to every player). The tag's name is read from the game's event.
function BRX.Sale(ev, on)
    if not on then
        for _, o in ipairs(ev.shops or {}) do
            if OX.Valid(o.a) then pcall(function() o.a:SetModifierTag({ TagName = FName(o.was) }) end) end
        end
        return 0
    end
    local cls = "/MOD_Hangman/Events/FireSale/BP_ZoneEvent_FireSale.BP_ZoneEvent_FireSale_C"
    if not FindOrLoad(cls) then return 0, "fire sale is not in this game version" end
    local tpl = StaticFindObject(cls .. ":Purchase Station Modifier_GEN_VARIABLE")
    local tag = nil
    pcall(function() tag = tpl.ModifierTag.TagName:ToString() end)
    if not tag or tag == "" or tag == "None" then return 0, "no fire sale tag" end
    ev.shops = {}
    for _, a in ipairs(BRMap.shops or {}) do
        if OX.Valid(a) and BRX.Inside(ev, a) then
            local was = "None"
            pcall(function() was = a.ModifierTag.TagName:ToString() end)
            local ok, err = pcall(function() a:SetModifierTag({ TagName = FName(tag) }) end)
            if ok then ev.shops[#ev.shops + 1] = { a = a, was = was } else return #ev.shops, tostring(err) end
        end
    end
    return #ev.shops, "tag " .. tag
end
function BRX.Stop(gs)
    local ev = BRMap.event
    BRMap.event = nil
    BRX.Mark(nil)
    if not ev then return end
    if ev.on and ev.def.aura then for _, ps in ipairs(OX.PlayerStates(gs)) do if ev.has[OX.Addr(ps)] then BRX.Effect(ps, ev.def.ge, false) end end end
    if ev.shops then BRX.Sale(ev, false) end
    if ev.on and (ev.def.aura or ev.shops) then Say(ev.def.name .. " is over") end
end
function BRX.Begin(gs, ev)                                 -- the warning time is up
    ev.on = true
    local n, why = 0, nil
    if ev.def.ge then n, why = BRX.Give(gs, ev)
    elseif ev.name == "sale" then n, why = BRX.Sale(ev, true)
    else n, why = BRX.LootDrop(ev) end
    Log(string.format("br event: %s at %.0f,%.0f within %.0f: %d %s%s", ev.name, ev.x, ev.y, ev.r, n,
        ev.def.ge and "player(s) inside" or ev.name == "sale" and "buy station(s)" or "crate(s)", why and (" (" .. tostring(why) .. ")") or ""))
    if not ev.def.ge and n == 0 then BRMap.event = nil; BRX.Mark(nil) return end
    BRX.Mark(ev)
    Say(ev.def.name .. (ev.def.once and " went off!" or " is on! Look at the big map"))
end
function BRX.Undo()                                       -- one-off event hits that are over
    local now = os.clock()
    for i = #(BRX.undo or {}), 1, -1 do
        local u = BRX.undo[i]
        if u.world ~= BRMap.world then table.remove(BRX.undo, i)
        elseif now >= u.at then
            table.remove(BRX.undo, i)
            local ok = OX.Valid(u.ps) and BRX.Effect(u.ps, u.ge, false)
            if ok and BRX.Mine(u.ps) then BRX.Screen(u.name .. " is over - portals work again", 2) end
            Log("br event: " .. u.name .. " taken off " .. (OX.Valid(u.ps) and OX.PSName(u.ps) or "?") .. ": " .. tostring(ok))
        end
    end
end
function BRX.Tick(gs, idx)
    local now = os.clock()
    pcall(BRX.Undo)
    BRX.PackTick()
    local ev = BRMap.event
    if ev then
        if now > ev.till or idx >= ZONE_LAST or not tostring(PhaseTag()):find("Primary", 1, true) then BRX.Stop(gs); BRMap.evAt = now + 6
        elseif not ev.on then if now >= ev.from then BRX.Begin(gs, ev) end
        elseif ev.def.aura then BRX.Give(gs, ev) end
    end
    if idx ~= BRMap.evRound then
        BRMap.evRound = idx
        if not BRMap.event then BRMap.evAt = now + 8 end
    end
    if BRMap.event or idx < 1 or idx >= ZONE_LAST or not BRMap.evAt or now < BRMap.evAt then return end
    BRMap.evAt = nil
    if not BRX.On("events") then return end
    if not BRMap.deck or #BRMap.deck == 0 then
        BRMap.deck = { "damage", "time", "emp" }
        if BRX.On("stations") then table.insert(BRMap.deck, "sale") end
        if BRX.On("crates") then table.insert(BRMap.deck, "loot"); table.insert(BRMap.deck, "legend") end
    end
    local name = table.remove(BRMap.deck, math.random(#BRMap.deck))
    local at = BRX.Area(name)
    if not at then BRMap.evAt = now + 3 return end
    BRMap.event = { name = name, def = BRX.EVENTS[name], x = at.x, y = at.y, r = at.r, from = now + BRX.WARN, till = now + BRX.WARN + BRX.LEN, has = {} }
    BRX.Mark(BRMap.event)
    Say(BRX.EVENTS[name].name .. " in " .. BRX.WARN .. " seconds - the area is on the big map")
    BRX.Screen(BRX.EVENTS[name].name .. " in " .. BRX.WARN .. " seconds - look at the big map", 4)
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
    local pick, why = nil, "start point"
    if own and free[math.floor(own / 45 + 0.5) % 8] >= 2 then pick = own
    else
        local best, score = 0, -1
        for i = 0, 7 do
            local v = free[i] * 2 + free[(i + 1) % 8] + free[(i + 7) % 8]
            if v > score then best, score = i, v end
        end
        pick, why = best * 45, "most room"
    end
    -- 2026-12-17: the owner sees crates opening to the wall. Which part is wrong (the room check or the lid side) shows here.
    BRMap.yawSaid = (BRMap.yawSaid or 0) + 1
    if BRMap.yawSaid <= 4 then
        local t = {}
        for i = 0, 7 do t[#t + 1] = (i * 45) .. ":" .. free[i] end
        Log(string.format("br loot: crate at %.0f,%.0f faces %.0f (%s; start faced %s; free room by angle %s)", s.x, s.y, pick, why, tostring(own), table.concat(t, " ")))
    end
    return pick
end
-- the side of the model that is its front, in degrees from the actor's own forward (measured once on a real one)
local Front = {}
local function MeasureFront(a, path)
    local yaw, from = nil, "guess"
    pcall(function()
        local arrow = a.Arrow
        if OX.Valid(arrow) then yaw, from = arrow:K2_GetComponentRotation().Yaw - a:K2_GetActorRotation().Yaw, "arrow" end
    end)
    -- the crate has no arrow in game; its parts say where the front is
    if not yaw then
        local base, turn = OX.Call(a, "K2_GetActorLocation"), 0
        pcall(function() turn = a:K2_GetActorRotation().Yaw end)
        local function at(name)                            -- how far out and at which angle this part sits, from the crate's middle
            local len, deg = nil, nil
            pcall(function()
                local l = a[name]:K2_GetComponentLocation()
                local x, y = l.X - base.X, l.Y - base.Y
                len = math.sqrt(x * x + y * y)
                deg = len > 0 and ((math.deg(math.acos(x / len)) * (y < 0 and -1 or 1) - turn + 540) % 360 - 180) or 0
            end)
            if len then Log(string.format("br loot: %s sits %.0f units out, at %.0f degrees", name, len, deg)) end
            return len, deg
        end
        -- 2026-12-17 (owner, two screenshots on two days, once with each guess): the lid opened towards the wall both times. The guesses
        -- (CurrencySpawner, then Collision_Front taken as the hinge) were never measured. The lid hangs on its hinge: where it is attached
        -- is the back, the opening is opposite. Only when that can't be read: MainSpawner and Collision_Front, which sit on the same side.
        local lenL, degL = at("SM Lid")
        if lenL and lenL > 10 then yaw, from = (degL + 360) % 360 - 180, "opposite the lid's hinge" end
        for _, name in ipairs({ "MainSpawner", "Collision_Front", "CurrencySpawner" }) do
            local len, deg = at(name)
            if not yaw and len and len > 5 and name ~= "CurrencySpawner" then yaw, from = deg, name end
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
        -- 2026-12-17 (owner: "i cant buy stuff and they dont show up in my inv"; game log: one Success, then "failed purchasing" every
        -- 0.1 s): a station drops what you buy as loot in front of it and, by default, refuses every purchase while that loot lies there.
        pcall(function() a.bAllowInteractionWhileLootSpawned = true end)
    end
    pcall(function() gps:FinishSpawningActor(a, at, 0) end)
    if not Front[path] then                                 -- first one: measure it, then turn it the right way
        MeasureFront(a, path)
        if Front[path] ~= 0 then pcall(function() a.RootComponent:K2_SetWorldRotation({ Pitch = 0, Yaw = want - Front[path], Roll = 0 }, false, {}, false) end) end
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
    -- what was bought and is still lying at a station, and how high: loot under the floor can't be picked up
    BRMap.shopLoot = BRMap.shopLoot or {}
    for k, a in ipairs(BRMap.shops) do
        if OX.Valid(a) then
            local lying, spawning, low, sz = 0, 0, nil, nil
            pcall(function() sz = a:K2_GetActorLocation().Z end)
            OX.EachObj(OX.Prop(a, "LootInfoList"), function(li)
                if OX.Bool(OX.Prop(li, "bIsSpawning")) then spawning = spawning + 1 end
                local res = OX.Prop(li, "SpawnResults")
                OX.EachObj(res and OX.Prop(res, "Loot"), function(o)
                    if not OX.Valid(o) then return end
                    lying = lying + 1
                    pcall(function() local z = o:K2_GetActorLocation().Z - sz; if not low or z < low then low = z end end)
                end)
            end)
            local txt = lying .. "|" .. spawning
            if BRMap.shopLoot[k] ~= txt and (lying > 0 or spawning > 0 or BRMap.shopLoot[k]) then
                BRMap.shopLoot[k] = txt
                Log(string.format("br loot: station %d: %d bought item(s) lying there, %d still coming out%s", k, lying, spawning,
                    low and string.format(", lowest %.0f units %s the station", math.abs(low), low < 0 and "below" or "above") or ""))
            end
        end
    end
end

LootTick = function(gs, t)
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
        local stations = BRX.On("stations") and STATIONS or 0
        local crates = BRX.On("crates") and CRATES or 0
        for i = 1, math.min(crates + stations, math.floor(#BRMap.starts * 0.8)) do      -- always leave some start points free
            local k = FarthestStart(BRMap.starts, chosen, used)
            if not k then break end
            used[k] = true
            BRMap.starts[k].loot = true
            table.insert(chosen, BRMap.starts[k])
            table.insert(BRMap.loot, { s = BRMap.starts[k], path = i <= stations and STATION or CRATE })
        end
        BRMap.placed, BRMap.lootAt, BRMap.lootFail = { 0, 0 }, 1, 0
    end
    for _ = 1, 1 do                                        -- one per step, 3 steps a second (3 in one frame froze the host)
        local l = BRMap.loot[BRMap.lootAt]
        if not l or BRMap.lootFail >= 4 then
            BRMap.lootDone = true
            Log(string.format("br loot: %d crates and %d buy stations placed, %d failed", BRMap.placed[1], BRMap.placed[2], BRMap.lootFail))
            return
        end
        BRMap.lootAt = BRMap.lootAt + 1
        local busy = false                                 -- never build a crate or station around somebody
        for _, ps in ipairs(OX.PlayerStates(gs)) do
            local pw = OX.Prop(ps, "PawnPrivate")
            local at = OX.Valid(pw) and OX.Call(pw, "K2_GetActorLocation") or nil
            pcall(function() if (at.X - l.s.x) ^ 2 + (at.Y - l.s.y) ^ 2 < 350 ^ 2 then busy = true end end)
        end
        if busy and (l.waits or 0) < 10 then l.waits = (l.waits or 0) + 1; table.insert(BRMap.loot, l); BRMap.loot[BRMap.lootAt - 1] = { s = { x = 1e9, y = 1e9 }, path = l.path, moved = true } return end
        if l.path == "crate" then l.path = CRATE end
        local a, why = nil, "somebody is standing there"
        if l.moved then why = "moved" elseif not busy then a, why = PlaceActor(gs, l.path, l.s) end
        if a then
            local k = l.path == STATION and 2 or 1
            if k == 2 then BRMap.shops = BRMap.shops or {}; table.insert(BRMap.shops, a) end
            if k == 1 then BRMap.boxes = BRMap.boxes or {}; table.insert(BRMap.boxes, { a = a, x = l.s.x, y = l.s.y, z = l.s.z }) end
            BRMap.placed[k] = BRMap.placed[k] + 1
            if BRMap.placed[k] == 1 then Log("br loot: first " .. (k == 1 and "crate" or "station") .. " placed, active=" .. tostring((OX.Call(a, "IsActive")))) end
        elseif l.moved or busy then                        -- waiting at the end of the list, or given up
        else BRMap.lootFail = BRMap.lootFail + 1; Log("br loot: could not place " .. l.path:match("([%w_]+)$") .. ": " .. tostring(why)) end
    end
end

--------------------------------------------------------------------------------
-- OWN ITEMS (2026-12-16). The first one is the Big Shield (owner: "one shield which takes longer but heals the full shields, as an
-- extra one"). The launcher (Battle Royale page) writes items.txt, one item per line:
--     name | effect | amount | seconds to use | carried at the start | most you can carry | key 5-9 | above buy stations yes/no
-- effect shield: amount = shield pieces (8 = all); heal: amount = healing pulses; speed: amount = seconds of speed.
-- The host runs everything with the game's own effects, so items work for players without OX. A hit while using one stops it.
--------------------------------------------------------------------------------
BRX.REACH = 300
BRX.MODEL = "/MOD_Hangman/Utilities/Armor/Mesh/SM_Hangman_ArmorPlate.SM_Hangman_ArmorPlate"
BRX.EFFECT = {
    shield = { "/MOD_Hangman/Utilities/Armor/GE_ArmorPlate.GE_ArmorPlate_C" },
    heal = { "/EQP_MER_HealGrenade/GameplayAbilities/GE_Meridian_HealGrenade_Self.GE_Meridian_HealGrenade_Self_C" },
    speed = { "/PRK_AER_SpeedBoostOnKill/GameplayAbilities/GE_Perk_Aeros_SpeedBoostOnKill.GE_Perk_Aeros_SpeedBoostOnKill_C" },
}
-- OWN EFFECTS (2026-12-16, owner: "it could be an ability, it could be something else"): effects.txt, one per line:
--     name | effect or ability or code | path in the game, or function name | times or seconds
-- effect = a GameplayEffect (GE_...), ability = a GameplayAbility (GA_...), code = a function in custom_items.lua.
-- times: the item's amount = how often it is applied; seconds: on for that long, then taken off again (effects only).
-- The whole guide is in HOW_TO_MAKE_ITEMS.txt. Only the host needs these files.
-- 2026-12-25, checked in the game's files: "damage" was the zone event's effect, which doubles the damage you TAKE. No effect in the game
-- makes one player's shots stronger, so it is now the time event's effect: moves, shoots and reloads a third faster (= a third more damage).
BRX.EFFECT.damage = { "/MOD_Hangman/Events/TimeBubble/GE_ZoneEvent_TimeBubble.GE_ZoneEvent_TimeBubble_C", seconds = true }
-- Speed lasts 3 s in the game (x1.25) and was put on again every 0.9 s without taking the old one off: 3 to 4 of them at once.
BRX.EFFECT.speed.seconds, BRX.EFFECT.speed.renew = true, 2.6
BRX.EFFECT.ice = { "/Game/GameplayAbilities/GameplayEffects/Movement/GE_IceMovement_Base.GE_IceMovement_Base_C", seconds = true }      -- slides, twice as fast
BRX.EFFECT.storm = { "storm", seconds = true, own = true }  -- the zone doesn't hurt you for some seconds (BRX.HurtOutside asks BRX.StormSafe)
BRX.EFFECT.jump = { "jump", run = function(_, pawn, amount) pawn:LaunchCharacter({ X = 0, Y = 0, Z = 600 + 200 * amount }, false, true) end }
BRX.LATER = { ice = true, storm = true, jump = true }      -- newer names: somebody's own effect with the same name goes first
BRX.MADE = {}
for k, e in pairs(BRX.EFFECT) do BRX.MADE[k] = e end
function BRX.StormSafe(ps)
    local b = BRMap.bags and BRMap.bags[OX.Addr(ps)]
    local t = b and b.timed and b.timed.storm
    return t ~= nil and os.clock() < t.till
end
BRX.OWN = {}
function BRX.ParseEffect(line)                             -- pure: name and effect, or nil and what is wrong
    if line:match("^%s*#") or line:match("^%s*$") then return nil end
    local f = {}
    for part in (line .. "|"):gmatch("([^|]*)|") do f[#f + 1] = OX.Trim(part) end
    local name, kind, path, how = OX.Lower(f[1] or ""), OX.Lower(f[2] or ""), f[3] or "", OX.Lower(f[4] or "")
    if not name:match("^[%w_]+$") or #name > 24 then return nil, "the name may only have letters, numbers and _" end
    if kind == "code" then
        if not path:match("^[%a_][%w_]*$") then return nil, name .. ": write the name of a function in custom_items.lua" end
        return name, { path, code = true }
    end
    if kind ~= "effect" and kind ~= "ability" then return nil, name .. ": the second part must be effect, ability or code" end
    path = path:gsub("^%w+'(.+)'$", "%1"):gsub("^PortalWars2/Content/", "/Game/"):gsub("%.uasset$", "")
    local short = path:match("([%w_]+)$") or ""
    if path:find("%.") then if not short:find("_C$") then path, short = path .. "_C", short .. "_C" end
    else path, short = path .. "." .. short .. "_C", short .. "_C" end
    -- the wrong kind of object given to the game could crash it, so the game's own name rule is checked
    if path:sub(1, 1) ~= "/" or not short:find(kind == "effect" and "^GE_" or "^GA_") then
        return nil, name .. ": the path must start with / and its last name with " .. (kind == "effect" and "GE_" or "GA_")
    end
    return name, { path, ability = kind == "ability", seconds = kind == "effect" and how == "seconds" }
end
function BRX.LoadOwn()                                     -- once per match, before items.txt
    for k in pairs(BRX.OWN) do BRX.EFFECT[k] = BRX.MADE[k] end
    BRX.OWN, BRX.Code = {}, nil
    local f = io.open(MOD_DIR .. "effects.txt", "r")
    if not f then return end
    local n, line = 0, nil
    for raw in f:lines() do
        n, line = n + 1, raw
        local name, e = BRX.ParseEffect(line)
        if name and BRX.EFFECT[name] and not (BRX.LATER[name] and not BRX.OWN[name]) then Log("effects.txt line " .. n .. ": " .. name .. " is already taken")
        elseif name then BRX.EFFECT[name], BRX.OWN[name] = e, true; Log("effects.txt: " .. name .. " = " .. e[1])
        elseif e then Log("effects.txt line " .. n .. " ignored: " .. e) end
    end
    f:close()
end
function BRX.RunCode(ps, name, amount)                     -- custom_items.lua is the player's own file
    if not BRX.Code then
        local ok, t = pcall(dofile, MOD_DIR .. "custom_items.lua")
        if not ok or type(t) ~= "table" then return false, "custom_items.lua: " .. tostring(ok and "must end with return Items" or t) end
        BRX.Code = t
    end
    if type(BRX.Code[name]) ~= "function" then return false, "custom_items.lua has no function " .. name end
    local pawn = OX.Prop(ps, "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return false, "not alive" end
    local ok, v = pcall(BRX.Code[name], ps, pawn, amount, OX)
    if not ok then return false, v end
    return v ~= false, v == false and "the function said no" or nil
end
function BRX.Ability(ps, path)
    local pawn = OX.Prop(ps, "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return false, "not alive" end
    local asl = StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    local ga = LoadObj(path)
    local asc = OX.Valid(asl) and OX.Call(asl, "GetAbilitySystemComponent", pawn) or nil
    if not ga or not OX.Valid(asc) then return false, "ability not in this game version" end
    return pcall(function() asc:K2_GiveAbilityAndActivateOnce(ga, 1, -1) end)
end
function BRX.ParseItem(line)                               -- pure: one line of items.txt, or nil. Everything is limited to sane values.
    local f = {}
    for part in (line .. "|"):gmatch("([^|]*)|") do f[#f + 1] = OX.Trim(part) end
    local name = (f[1] or ""):gsub("[^%w %-']", ""):sub(1, 24)
    local effect = OX.Lower(f[2] or "")
    if name == "" or line:match("^%s*#") or not BRX.EFFECT[effect] then return nil end
    local function num(i, lo, hi, d) return math.max(lo, math.min(hi, math.floor(tonumber(f[i]) or d))) end
    return { name = name, effect = effect, amount = num(3, 1, BRX.EFFECT[effect].seconds and 30 or BRX.EFFECT[effect].code and 9999 or 8, 8), secs = num(4, 1, 20, 6), start = num(5, 0, 5, 1),
             most = math.max(1, num(6, 1, 5, 2)), key = num(7, 5, 9, 5), where = BRX.Where(f[8]), floor = num(9, 1, 20, 6),
             chance = tonumber(f[10]) and num(10, 1, 100, 50) or nil, pack = num(11, 1, 100, 50),
             image = (f[12] or ""):match("^[%w_%-]+%.png$") }
end
-- WHERE AN ITEM IS FOUND (2026-12-17, owner: "either a floor item, a mix, a care package item, it needs to have options"):
-- field 8 = floor, crates, stations, packages, joined with + ("yes" = all but the floor, "no" = nowhere), then: how many on the floor,
-- chance in a crate in percent (auto = by the crate's colour), chance in a package in percent, picture (a .png in item_images).
function BRX.Where(text)                                   -- pure
    local t, w = OX.Lower(text or ""), {}
    if t == "" or t == "yes" then return { crates = true, stations = true, packages = true } end
    for word in t:gmatch("%a+") do
        for _, k in ipairs({ "floor", "crates", "stations", "packages" }) do if word == k or word .. "s" == k then w[k] = true end end
    end
    return w
end
function BRX.WhereText(it)
    local l = {}
    if it.where.floor then l[#l + 1] = "floor (" .. it.floor .. ")" end
    if it.where.crates then l[#l + 1] = "crates (" .. (it.chance and it.chance .. " %" or "by colour") .. ")" end
    if it.where.stations then l[#l + 1] = "buy stations" end
    if it.where.packages then l[#l + 1] = "packages (" .. it.pack .. " %)" end
    return table.concat(l, ", ")
end
function BRX.Items()                                       -- read once per match
    if BRMap.items then return BRMap.items end
    BRMap.items = {}
    pcall(BRX.LoadOwn)
    local f = io.open(MOD_DIR .. "items.txt", "r")
    if f then
        for line in f:lines() do
            local it = #BRMap.items < 5 and BRX.ParseItem(line) or nil
            if not it and line:find("|", 1, true) and not line:match("^%s*#") then Log("items.txt: can't use this line: " .. line) end
            if it then table.insert(BRMap.items, it) end
        end
        f:close()
    else table.insert(BRMap.items, BRX.ParseItem("Big Shield | shield | 8 | 3 | 1 | 2 | 5 | yes")) end
    for i, it in ipairs(BRMap.items) do
        Log(string.format("items: %d %s = %s %d, %d s to use, start %d, most %d, key %d, %s", i, it.name, it.effect, it.amount, it.secs, it.start, it.most, it.key, BRX.WhereText(it) ~= "" and "found: " .. BRX.WhereText(it) or "not on the map"))
    end
    return BRMap.items
end
function BRX.Bag(ps)                                       -- what this player carries; kept for the whole match
    BRMap.bags = BRMap.bags or {}
    local k = OX.Addr(ps)
    if not BRMap.bags[k] then
        BRMap.bags[k] = { n = {} }
        for i, it in ipairs(BRX.Items()) do BRMap.bags[k].n[i] = math.min(it.start, it.most) end
    end
    return BRMap.bags[k]
end
function BRX.Alive(pawn)
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return false end
    local hc = OX.Prop(pawn, "HealthComponent")
    if not OX.Valid(hc) then return true end
    if OX.Call(hc, "IsAlive") == false then return false end
    local state, hp = nil, nil                             -- 2026-12-17: the body stays for seconds after a death, without bTearOff
    pcall(function() state = tonumber(hc.DeathInfo.DeathState) end)
    pcall(function() hp = tonumber(hc.HealthAttributeSet.Health.CurrentValue) end)
    return (state or 0) == 0 and (hp or 1) > 0
end
function BRX.Shield(ps)                                    -- health, shield, share of the full shield (0-1)
    local h = nil
    pcall(function() h = ps.PawnPrivate.HealthComponent end)
    if not OX.Valid(h) then return nil end
    return HealthOf(ps), tonumber(OX.Call(h, "GetArmor")), tonumber(OX.Call(h, "GetArmorNormalized"))
end
function BRX.Find(text)                                    -- item number by name ("shield" finds "Big Shield"); nothing = the first one
    local q = OX.Lower(OX.Trim(text or ""))
    for i, it in ipairs(BRX.Items()) do if q == "" or OX.Lower(it.name):find(q, 1, true) then return i end end
end
-- 2026-12-16 (owner: "5 isn't working" ... "oh it did, there was no animation"): the answers were only in chat. The host's own
-- messages now show in the middle of the screen, others still get them in chat. Built like OXFactions' class card (on the game's UI
-- scene root; an own UserWidget crashed the game there).
-- the game's own title font (2026-12-16, owner: the messages looked like a web page in the game). Same way as OXFactions' GameFont.
function BRX.Font(text, size)
    local ok = pcall(function()
        local f = FindOrLoad("/Game/UI/Fonts/Supermolot/Supermolot.Supermolot")
        if not BRX.face then
            local names = {}
            pcall(function()
                f.CompositeFont.DefaultTypeface.Fonts:ForEach(function(_, e) pcall(function() names[#names + 1] = e:get().Name:ToString() end) end)
            end)
            BRX.face = names[1] or "Default"
            for _, want in ipairs({ "black", "bold", "extended bold", "extended-bold" }) do      -- the last match wins
                for _, n in ipairs(names) do if OX.Lower(n):find(want, 1, true) then BRX.face = n end end
            end
        end
        text:SetFont({ FontObject = f, TypefaceFontName = FName(BRX.face), Size = size, LetterSpacing = 40 })
    end)
    if not ok then pcall(function() text.Font.Size = size end) end
end
function BRX.Mine(ps) local me = OX.LocalPS(); return OX.Valid(me) and OX.Addr(me) == OX.Addr(ps) end
-- THE GAME'S OWN PROMPT (2026-12-16, owner: "match the actual game ui, not the one we made"): WBP_HUD_Prompt_Base is what "APPLY ARMOR"
-- and the other prompts are made of. Made with the game's widget factory, the way OXFactions makes its Q tile.
BRX.PROMPT = "/Game/UI/HUD/Common/WBP_HUD_Prompt_Base.WBP_HUD_Prompt_Base_C"
function BRX.Widget(path)
    local pc, cls = OX.LocalPC(), FindOrLoad(path)
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if not OX.Valid(pc) or not cls or not OX.Valid(wbl) then return nil end
    local w = wbl:Create(pc, cls, pc)
    return OX.Valid(w) and w or nil
end
function BRX.MakePrompt(y, action)                         -- hidden until it is needed, so showing it costs nothing
    local mgr = OX.Call(StaticFindObject("/Script/UI1047.Default__UI1047Helpers"), "GetSceneManager", OX.LocalPC())
    local root = OX.Valid(mgr) and OX.Prop(mgr, "SceneRoot") or nil
    local canvas = OX.Valid(root) and OX.Prop(root, "SceneRootPanel") or nil
    if not OX.Valid(canvas) then return nil end
    local w = BRX.Widget(BRX.PROMPT)
    if not w then return nil end
    pcall(function() w.ShowInputs = action ~= nil end)
    if action then pcall(function() w.EnhancedInputAction = action end) end
    local cs = canvas:AddChildToCanvas(w)
    cs:SetAnchors({ Minimum = { X = 0.5, Y = y }, Maximum = { X = 0.5, Y = y } })
    cs:SetAlignment({ X = 0.5, Y = 0.5 })
    cs:SetAutoSize(true)
    cs:SetZOrder(650)
    if action then pcall(function() w.ActionKeySet:SetEnhancedInputAction(action) end) end
    w:SetVisibility(1)
    return w
end
function BRX.Label(w, text) w["Update Label"](w, FText(text)) end
function BRX.MenuUp() return OX.Bool(OX.Prop(OX.LocalPC(), "bShowMouseCursor")) end      -- a menu is open (loadout, ready, pause): no OX lines over it (owner 2026-12-29)
function BRX.Clear(me, H)                                  -- may an OX line be drawn now? Not over a menu, and not over the READY sign before a round (no health yet)
    if BRX.MenuUp() then return false end
    if not OX.Valid(me) or not OX.Valid(OX.Prop(me, "PawnPrivate")) then return true end      -- dead or watching: the caller decides
    local hp = HealthOf(me)
    if hp then H.hpSeen = true end
    return hp ~= nil or not H.hpSeen                         -- a mode without health: always
end
function BRX.OnScreen(w) return OX.Valid(w) and OX.Valid(OX.Call(w, "GetParent")) end
function BRX.Screen(msg, secs, purple)
    local N = BRX.Note or {}
    BRX.Note = N
    if not N.bad then
        local ok, err = pcall(function()
            if not BRX.OnScreen(N.w) then N.w = BRX.MakePrompt(0.62) end
            if not N.w then error("the game's prompt is not there") end
            BRX.Label(N.w, msg:upper())
            N.w:SetVisibility(3)
        end)
        if ok then
            N.n = (N.n or 0) + 1
            local n = N.n
            OX.Later(math.floor((secs or 3) * 1000), function()
                if N.n == n and N.w and OX.Valid(N.w) then pcall(function() N.w:SetVisibility(1) end) end
            end)
            return true
        end
        N.bad = true
        Log("screen message: own box instead of the game's prompt: " .. tostring(err))
    end
    return BRX.ScreenBox(msg, secs, purple)
end
function BRX.ScreenBox(msg, secs, purple)                  -- the old look, only if the game's prompt can't be made
    local T = BRX.Toast or {}
    BRX.Toast = T
    T.n = (T.n or 0) + 1
    local n = T.n
    local ok, err = pcall(function()
        if not (T.box and OX.Valid(T.box) and OX.Valid(T.text) and OX.Valid(OX.Call(T.box, "GetParent"))) then
            T.box, T.text = nil, nil
            local helpers = StaticFindObject("/Script/UI1047.Default__UI1047Helpers")
            local mgr = OX.Call(helpers, "GetSceneManager", OX.LocalPC())
            local root = OX.Valid(mgr) and OX.Prop(mgr, "SceneRoot") or nil
            local canvas, tree = OX.Valid(root) and OX.Prop(root, "SceneRootPanel") or nil, OX.Valid(root) and OX.Prop(root, "WidgetTree") or nil
            if not OX.Valid(canvas) or not OX.Valid(tree) then error("no UI scene root yet") end
            local box = StaticConstructObject(StaticFindObject("/Script/UMG.Border"), tree)
            local text = StaticConstructObject(StaticFindObject("/Script/UMG.TextBlock"), tree)
            BRX.Font(text, 22)
            pcall(function() text:SetJustification(1) end)
            box:SetBrushColor({ R = 0.035, G = 0.045, B = 0.11, A = 0.78 })       -- the game's own tile colour
            box:SetPadding({ Left = 24, Top = 10, Right = 24, Bottom = 10 })
            box:SetContent(text)
            local cs = canvas:AddChildToCanvas(box)
            cs:SetAnchors({ Minimum = { X = 0.5, Y = 0.68 }, Maximum = { X = 0.5, Y = 0.68 } })
            cs:SetAlignment({ X = 0.5, Y = 0.5 })
            cs:SetAutoSize(true)
            cs:SetZOrder(650)
            T.box, T.text = box, text
        end
        T.text:SetText(FText(msg:upper()))
        pcall(function() T.text:SetColorAndOpacity({ SpecifiedColor = purple and { R = 0.50, G = 0.16, B = 1, A = 1 } or { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 }) end)
        T.box:SetVisibility(4)                              -- seen, but never takes clicks
    end)
    if not ok then if not T.err then T.err = true; Log("screen message: " .. tostring(err)) end return false end
    OX.Later(math.floor((secs or 3) * 1000), function()
        if T.n == n and T.box and OX.Valid(T.box) then pcall(function() T.box:SetVisibility(1) end) end
    end)
    return true
end
function BRX.Tell(ps, msg, secs, purple)
    if BRX.Mine(ps) and BRX.Screen(msg, secs, purple) then Log(msg) return end
    Say(msg)
end
-- the game's own "put on an armor plate" arm movement, on the host's own first-person arms. Others don't see it.
local ARMS_MOVE = "/MOD_Hangman/Utilities/Armor/Animations/AM_ARMS_SHRD_ApplyArmor_V5.AM_ARMS_SHRD_ApplyArmor_V5"
function BRX.Arms(ps, on, secs)
    if not BRX.Mine(ps) then return end
    local pawn = OX.Prop(ps, "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return end
    local ok, err = pcall(function()
        local move = Loaded[ARMS_MOVE]                      -- 2026-12-25: was a search by name (up to 32 ms) at every start and end
        if not OX.Valid(move) then if not on then return end; move = LoadObj(ARMS_MOVE) end
        local anim = pawn.FirstPersonMesh:GetAnimInstance()
        if not OX.Valid(move) or not OX.Valid(anim) then error("animation or arms not there") end
        if not on then anim:Montage_Stop(0.2, move)
        elseif not anim:Montage_IsPlaying(move) then
            local len = tonumber(anim:Montage_Play(move, 1.0, 0, 0.0, true)) or 0
            -- whole movements only: 3 s = one slow one, not one and a half
            if len > 0 and secs then anim:Montage_SetPlayRate(move, math.max(1, math.floor(secs / len + 0.5)) * len / secs) end
            if not BRX.armsSaid then BRX.armsSaid = true; Log("items: arm movement " .. tostring(len) .. " s") end
        end
    end)
    if not ok and not BRX.armsErr then BRX.armsErr = true; Log("items: no arm movement: " .. tostring(err)) end
end
-- 2026-12-16 (owner: "it uses my gun mixed with my shield"): the arm movement ran with the gun still in the hands. The game's own
-- plate ability (GA_ApplyArmorPlate) hides the weapon bar first and shows it again at the end; same call here. The bar belongs to the
-- PlayerState, so it outlives a death: every end of a use, and a timer, must show the gun again.
function BRX.Gun(ps, hide)
    if not OX.Valid(ps) or (not hide and not BRX.gunHidden) then return end
    local ok, err = pcall(function()
        local bar = ps:GetComponentByClass(StaticFindObject("/Script/GameFramework1047.GF1047QuickBarComponent"))
        if not OX.Valid(bar) then error("no weapon bar") end
        bar:OverrideQuickBarVisibility({ TagName = FName("QuickBar.Weapons") }, hide)
    end)
    if ok then BRX.gunHidden = hide end
    if not BRX.gunSaid or not ok then BRX.gunSaid = true; Log("items: gun " .. (hide and "put away: " or "back: ") .. (ok and "ok" or tostring(err))) end
end
-- The full shield is purple (owner, 2026-12-16): the game's own shield glow, in our colour, on the host's own screen.
BRX.PURPLE = { R = 150, G = 40, B = 255, A = 255 }
BRX.GLOW = "/MOD_Hangman/Utilities/Armor/VFX/ArmorApply/BP_CameraModifier_ArmorApply.BP_CameraModifier_ArmorApply_C"
BRX.BURST = "/MOD_Hangman/Utilities/Armor/VFX/ArmorUpgrade/BP_CameraModifier_ArmorUpgrade.BP_CameraModifier_ArmorUpgrade_C"
function BRX.IsFull(it) return it.effect == "shield" and it.amount >= 8 end
function BRX.Glow(path)                                    -- nil = off
    local ok, err = pcall(function()
        local pc = OX.LocalPC()
        local cam = OX.Valid(pc) and OX.Prop(pc, "PlayerCameraManager") or nil
        if not OX.Valid(cam) then BRX.glow = nil return end
        if BRX.glow and OX.Valid(BRX.glow) then cam:RemoveCameraModifier(BRX.glow) end
        BRX.glow = nil
        if not path then return end
        local cls = LoadObj(path)
        if not cls then error("effect not in this game version") end
        local m = cam:AddNewCameraModifier(cls)
        if not OX.Valid(m) then error("the camera did not take it") end
        BRX.glow = m
        m.ArmorColor = BRX.PURPLE
    end)
    if not ok and not BRX.glowErr then BRX.glowErr = true; Log("items: no purple glow: " .. tostring(err)) end
end
function BRX.Pop()                                         -- the moment the shield is full
    -- the plates just started their own effects in the normal shield colour: take the screen particles away, recolour the glow
    pcall(function()
        local cam = OX.LocalPC().PlayerCameraManager
        cam:ClearCameraLensEffects()
        local m = cam:FindCameraModifierByClass(LoadObj(BRX.GLOW))
        if OX.Valid(m) then m.ArmorColor = BRX.PURPLE end
    end)
    BRX.Glow(BRX.BURST)
    local mine = BRX.glow
    OX.Later(1200, function() if mine and BRX.glow == mine then BRX.Glow(nil) end end)
end
function BRX.Look(ps, it, on)                              -- everything the host sees while using an item
    if not BRX.Mine(ps) then return end
    if not on then
        BRX.lookN = (BRX.lookN or 0) + 1
        BRX.Arms(ps, false); BRX.Gun(ps, false); BRX.Glow(nil)
        return
    end
    BRX.lookN = (BRX.lookN or 0) + 1
    local n = BRX.lookN
    BRX.Gun(ps, true)
    BRX.Arms(ps, true, it.secs)
    if BRX.IsFull(it) then BRX.Glow(BRX.GLOW) end
    OX.Later(math.floor(it.secs * 1000) + 1500, function()  -- match over in the middle of it: nobody else would clean up
        if BRX.lookN == n then
            if OX.Valid(ps) then BRX.Look(ps, it, false) end
        end
    end)
end
function BRX.Healthy(ps)                                  -- full health? Not known = no
    local h, m = HealthOf(ps), nil
    pcall(function() m = tonumber(ps.PawnPrivate.HealthComponent.HealthAttributeSet.MaxHealth.CurrentValue) end)
    return h ~= nil and m ~= nil and m > 0 and h >= m - 0.5
end
function BRX.Timed(ps, me, fx, secs)                       -- an effect that lasts; a second one makes it longer, never stronger
    local path, now, pa = fx[1], os.clock(), OX.Addr(ps.PawnPrivate)
    me.timed = me.timed or {}
    local t = me.timed[path]
    local left = t and t.pawn == pa and math.max(0, t.till - now) or 0
    if not fx.own then
        if left > 0 then BRX.Effect(ps, path, false) end
        local ok, err = BRX.Effect(ps, path, true)
        if not ok then me.timed[path] = nil; return false, err end
    end
    me.timed[path] = { till = now + left + secs, pawn = pa, renew = fx.renew, again = fx.renew and now + fx.renew, own = fx.own }
    return true
end
function BRX.Use(ps, i)
    if not BRMap.isCase or not BRMap.since or not BRX.On("items") then Say("Items are only in Battle Royale on Onslaught maps.") return end
    local it = i and BRX.Items()[i]
    if not it then Say("No such item in this match.") return end
    local pawn, me, who = OX.Prop(ps, "PawnPrivate"), BRX.Bag(ps), OX.PSName(ps)
    if not BRX.Alive(pawn) or me.use then return end       -- 2026-12-17 (owner): 5 while dead played the animation and the effect
    if (me.n[i] or 0) < 1 then BRX.Tell(ps, "No " .. it.name .. " left" .. (BRX.WhereText(it) ~= "" and " - look here: " .. BRX.WhereText(it):gsub(" %b()", "") or ""), 3) return end
    local hp, armor, part = BRX.Shield(ps)
    if it.effect == "shield" and not part then Log("items: can't read the shield of " .. who) return end
    if it.effect == "shield" and part >= 0.999 then BRX.Tell(ps, it.name .. ": your shield is already full", 2) return end
    if it.effect == "heal" and BRX.Healthy(ps) then BRX.Tell(ps, it.name .. ": your health is already full", 2) return end
    me.use = { i = i, at = os.clock(), pawn = OX.Addr(pawn), hp = hp or 0, armor = armor or 0 }
    if not (BRX.Mine(ps) and BRX.HudOn()) then BRX.Tell(ps, string.format("Using %s... %d", it.name, it.secs), 2, BRX.IsFull(it)) end
    BRX.Look(ps, it, true)
end
function BRX.Finish(ps, me, i)
    local it, who = BRX.Items()[i], OX.PSName(ps)
    local hp0, _, part0 = BRX.Shield(ps)
    local path, ok, err, done = BRX.EFFECT[it.effect][1], true, nil, 0
    local fx = BRX.EFFECT[it.effect]
    if fx.code then ok, err = BRX.RunCode(ps, path, it.amount); done = ok and 1 or 0
    elseif fx.run then ok, err = pcall(fx.run, ps, ps.PawnPrivate, it.amount); done = ok and 1 or 0
    elseif fx.seconds then ok, err = BRX.Timed(ps, me, fx, it.amount); done = ok and 1 or 0
    else
        for _ = 1, it.amount do
            if it.effect == "shield" then local _, _, part = BRX.Shield(ps); if (part or 1) >= 0.999 then break end end
            if it.effect == "heal" and BRX.Healthy(ps) then break end
            if fx.ability then ok, err = BRX.Ability(ps, path) else ok, err = BRX.Effect(ps, path, true) end
            if not ok then break end
            done = done + 1
        end
    end
    local hp1, _, part1 = BRX.Shield(ps)
    Log(string.format("items: %s used %s: %d times, health %s -> %s, shield %s -> %s%s", who, it.name, done, tostring(hp0), tostring(hp1), tostring(part0), tostring(part1), err and (", problem: " .. tostring(err)) or ""))
    if done > 0 and (it.effect ~= "shield" or (part1 or 0) > (part0 or 0) + 0.01) then
        me.n[i] = me.n[i] - 1
        if BRX.IsFull(it) and BRX.Mine(ps) then BRX.Pop() end
        BRX.Tell(ps, it.effect == "shield" and (part1 >= 0.999 and "Shield full!" or "Shield stronger!") or (it.name .. " used!"), 2.5, BRX.IsFull(it))
    else BRX.Tell(ps, it.name .. " didn't work - you keep it", 3) end
end
function BRX.ItemTest()                                    -- !itemtest: does everything the items need exist in this game version? One item per 0.3 s
    local list, bad = BRX.Items(), {}
    for i, it in ipairs(list) do
        OX.Later(i * 300, function()
            local fx, why = BRX.EFFECT[it.effect], nil
            if not fx then why = "effect " .. it.effect .. " is gone"
            elseif fx.code then
                if not BRX.Code then local ok, t = pcall(dofile, MOD_DIR .. "custom_items.lua"); BRX.Code = ok and type(t) == "table" and t or nil; if not ok then why = tostring(t) end end
                if not why and type((BRX.Code or {})[fx[1]]) ~= "function" then why = "custom_items.lua has no function " .. fx[1] end
            elseif fx[1]:sub(1, 1) == "/" and not LoadObj(fx[1]) then why = "not in this game version: " .. fx[1] end
            Log("itemtest: " .. it.name .. " (" .. it.effect .. "): " .. (why or "ok"))
            if why then bad[#bad + 1] = it.name end
            if i == #list then BRX.Tell(OX.LocalPS(), #bad == 0 and "All " .. #list .. " items are ready" or "Doesn't work: " .. table.concat(bad, ", ") .. " (reason in UE4SS.log)", 6) end
        end)
    end
    if #list == 0 then BRX.Tell(OX.LocalPS(), "There are no items - add some in the launcher", 4) end
end
BRX.RESTOCK = 45                                           -- seconds until a buy station has a new one
BRX.CRATE_CHANCE = { [0] = 0.2, 0.2, 0.3, 0.4, 0.5, 1 }    -- owner 2026-12-16: grey 20 %, green 30, blue 40, purple 50, gold always
function BRX.CrateLevel(c)                                 -- the game's level: 0 + 1 grey, 2 green, 3 blue, 4 purple, 5 gold
    if OX.ClassName(c.a):find("Legendary", 1, true) then return 5 end
    return math.max(0, math.min(5, math.floor(tonumber(OX.Call(c.a, "GetChestLevel")) or 0)))
end
function BRX.FoundItems(place)                              -- numbers of the items found in this place; worked out once per match
    local l = BRMap.found
    if not l then
        l = { floor = {}, crates = {}, stations = {}, packages = {} }
        for i, it in ipairs(BRX.Items()) do for k in pairs(l) do if it.where[k] then table.insert(l[k], i) end end end
        BRMap.found = l
    end
    return l[place]
end
function BRX.Lay(gs, x, y, z, size, i)                     -- one item in the world, for everybody; returns it or nil
    local gps, cls, mesh = StaticFindObject("/Script/Engine.Default__GameplayStatics"), StaticFindObject("/Script/Engine.StaticMeshActor"), LoadObj(BRX.MODEL)
    if not mesh or not OX.Valid(gps) or not OX.Valid(cls) then return nil end
    local at = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = x, Y = y, Z = z }, Scale3D = { X = size, Y = size, Z = size } }
    local ok, a = pcall(function() return gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0) end)
    if not ok or not OX.Valid(a) then return nil end
    local comp = OX.Prop(a, "StaticMeshComponent")
    pcall(function() a:SetReplicates(true) end)
    pcall(function() comp:SetIsReplicated(true) end)
    pcall(function() comp:SetMobility(2) end)
    pcall(function() comp:SetStaticMesh(mesh) end)
    pcall(function() comp:SetCollisionEnabled(0) end)
    pcall(function() gps:FinishSpawningActor(a, at, 0) end)
    local b = { a = a, x = x, y = y, z = z, i = i }
    table.insert(BRMap.lying, b)
    return b
end
function BRX.PlanFloor()                                   -- spots for the floor items: at start points without a crate, spread by chance
    local spots, q = {}, {}
    for _, st in ipairs(BRMap.starts or {}) do if st.x and st.z and not st.loot then spots[#spots + 1] = st end end
    for n = 1, 20 do                                       -- in turns, so every item gets some when there are few spots
        for _, i in ipairs(BRX.FoundItems("floor")) do
            if n <= BRX.Items()[i].floor and #q < 40 and #spots > 0 then
                local st = table.remove(spots, math.random(#spots))
                q[#q + 1] = { x = st.x, y = st.y, z = st.z - 40, i = i }
            end
        end
    end
    BRMap.floorQ = q
    if #q > 0 then Log("items: " .. #q .. " will lie on the floor") end
end
function BRX.Place(gs)
    BRMap.lying, BRMap.restock = {}, {}
    BRX.PlanFloor()
    local found = BRX.FoundItems("stations")
    if #found == 0 then return end
    local spots = {}
    for _, l in ipairs(BRMap.loot or {}) do if l.path == STATION and not l.moved then table.insert(spots, l.s) end end
    if #spots == 0 then for _, l in ipairs(BRMap.loot or {}) do if not l.moved and #spots < 8 then table.insert(spots, l.s) end end end
    for n, st in ipairs(spots) do
        local ok, b = xpcall(BRX.Lay, BRX.Where, gs, st.x, st.y, st.z + 210, 4, found[(n - 1) % #found + 1])      -- one that fails must not stop the rest
        if ok and b then b.home = true elseif not ok and not BRMap.layErr then BRMap.layErr = true; Log("items: one was not placed: " .. tostring(b)) end
    end
    Log("items: " .. #BRMap.lying .. " placed above the buy stations" .. (#BRMap.lying == 0 and " (model not found?)" or ""))
end
function BRX.InCrate(c)                                    -- owner 2026-12-16: in the open crate, in the glow, just above the small shield
    local x, y, z
    pcall(function() local l = c.a.MainSpawner:K2_GetComponentLocation(); x, y, z = l.X, l.Y, l.Z end)      -- where the crate's own loot comes out
    if not z or math.abs(x - c.x) > 150 or math.abs(y - c.y) > 150 or math.abs(z - c.z) > 250 then return c.x, c.y, c.z + 10 end
    if not BRX.crateSaid then BRX.crateSaid = true; Log(string.format("items: crate loot spot is %.0f above the crate's foot", z - (c.z - 90))) end
    return x, y, z + 30
end
function BRX.Supply(gs, now)                               -- new items at the stations, and items out of opened crates
    if not BRMap.lying then return end
    for k = #BRMap.restock, 1, -1 do
        local w = BRMap.restock[k]
        if now >= w.at then
            table.remove(BRMap.restock, k)
            local b = BRX.Lay(gs, w.x, w.y, w.z, 4, w.i)
            if b then b.home = true end
        end
    end
    local f = BRMap.floorQ and table.remove(BRMap.floorQ)     -- one per look (4 a second): 40 at once would be a hitch
    if f then BRX.Lay(gs, f.x, f.y, f.z, 3, f.i) end
    local boxes = BRMap.boxes
    if not boxes or #boxes == 0 or #BRX.FoundItems("crates") + #BRX.FoundItems("packages") == 0 then return end
    for _ = 1, math.min(16, #boxes) do                     -- 16 of 46 crates per look: each one is seen within a second
        BRMap.boxAt = (BRMap.boxAt or 0) % #boxes + 1
        local c = boxes[BRMap.boxAt]
        if not c.used and OX.Valid(c.a) then               -- opened ones have had their try
            local open = OX.Call(c.a, "IsOpen") == true
            if open then
                c.used = true                              -- one try per crate and match
                local level, x, y, z, out = c.pack and 0 or BRX.CrateLevel(c), nil, nil, nil, 0
                for _, i in ipairs(BRX.FoundItems(c.pack and "packages" or "crates")) do      -- every item has its own chance
                    local it = BRX.Items()[i]
                    if math.random() < (c.pack and it.pack / 100 or it.chance and it.chance / 100 or BRX.CRATE_CHANCE[level]) then
                        if not x then x, y, z = BRX.InCrate(c) end
                        local b = BRX.Lay(gs, x + out * 40, y, z, 2, i)      -- side by side
                        out = out + 1
                        if b then
                            b.from, b.reach = now + 1.2, 200
                            Log("items: " .. it.name .. " came out of a " .. (c.pack and "package" or (({ [2] = "green", [3] = "blue", [4] = "purple", [5] = "gold" })[level] or "grey") .. " crate"))
                        end
                    end
                end
            end
        end
    end
end
-- THE KEY (2026-12-16, owner: "adjust the keybind depending on the person"): everybody's own brsettings.txt, line bigshieldkey=G.
-- It belongs to the player, not to the match: the host's items.txt can't change it. Read every 5 s, so it works at once.
BRX.KEYS = { MOUSE3 = "MIDDLE_MOUSE_BUTTON", MOUSE4 = "XBUTTON_ONE", MOUSE5 = "XBUTTON_TWO" }
for c in ("BCEFGHIJKLMNOPQRTUVXYZ"):gmatch(".") do BRX.KEYS[c] = c end      -- not W A S D
for n, word in pairs({ [0] = "ZERO", "ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX", "SEVEN", "EIGHT", "NINE" }) do BRX.KEYS[tostring(n)] = word end
function BRX.ParseKey(text)                                -- pure: the key in brsettings.txt, or nil
    for line in (text .. "\n"):gmatch("([^\r\n]*)[\r\n]") do
        local v = line:match("^%s*[bB]ig[sS]hield[kK]ey%s*=%s*(%w+)%s*$")
        if v and BRX.KEYS[v:upper()] then return v:upper() end
    end
end
function BRX.Big()                                         -- number of the Big Shield: the first item that fills the whole shield
    for i, it in ipairs(BRX.Items()) do if BRX.IsFull(it) then return i end end
end
function BRX.KeyName(i)
    if BRX.myKey and i == BRX.Big() then return BRX.myKey end
    local it = BRX.Items()[i]
    return it and tostring(it.key) or "?"
end
function BRX.ReadKeys()
    if BRX.live and os.clock() < (BRX.keyAt or 0) then return end
    BRX.keyAt = os.clock() + 5
    local f = io.open(MOD_DIR .. "brsettings.txt", "r")
    local key = f and BRX.ParseKey(f:read("*a") or "") or nil
    if f then f:close() end
    if key ~= BRX.myKey then Log("items: your Big Shield key is " .. (key or "the one from items.txt")) end
    BRX.myKey = key
    local live = {}
    if BRMap.isCase then
        -- the own key wins when another item has the same one
        for i = #BRX.Items(), 1, -1 do live[BRX.KeyName(i)] = i end
        local big = BRX.Big()
        if big then live[BRX.KeyName(big)] = big end
    elseif BRMap.guest then live[key or "5"] = 0 end
    BRX.live = live
end
function BRX.Typing()                                      -- the chat box is open: a letter is a letter
    local yes = false
    pcall(function() yes = OX.Bool(OX.Prop(OX.Prop(OX.PDS(), "TextChatVM"), "bDisplayFullChatWindow")) end)
    return yes
end
-- 2026-12-17 (friends on 0.3.12: "the bind isn't working"): the message went to whatever channel the chat box was on (squad chat never
-- reaches a host in another squad), and nothing was sent before the zone line had been seen.
function BRX.Channel()
    local n = ""
    pcall(function() n = OX.Str(OX.PDS().TextChatVM.OutgoingChannelVM.ChannelTag.TagName) end)
    return n
end
-- 2026-12-29 (a friend's log: 9 key presses, all "FAILED"): until somebody opens the chat, the game may not have a chat box at all, and the
-- key's message goes through that box. Then OX makes one of its own, never shown.
BRX.CHATBOX = "/Game/UI/Chat/WBP_TextChatInput.WBP_TextChatInput_C"
-- The match's chat box sits INSIDE another screen (WBP_S_InGameTextChat.TextChatWidget), so IsInViewport is false for it: kept per match.
function BRX.ChatBoxes()                                    -- every one, the likeliest first; walks over every object
    local list, seen = {}, {}
    local function add(w)
        if not OX.Valid(w) or OX.IsCDO(w) or seen[OX.Addr(w)] or (BRX.ownBox and OX.Addr(w) == OX.Addr(BRX.ownBox)) then return end
        seen[OX.Addr(w)] = true
        local awake, kinds = BRX.Awake(w)
        if not awake then return end                       -- a chat that isn't on the screen: takes a line, sends nothing
        list[#list + 1] = { w = w, n = kinds * 4 + (OX.Call(w, "IsVisible") == true and 2 or 0) }
    end
    -- 2026-12-29 (the chat report of a friend's PC): no WBP_TextChat_C there at all, but the line you type in (WBP_TextChatInput_C, the same
    -- kind of widget) was visible, with a player and 2 channels. One search by the class they share finds both (their logs: 4 = 1 + 3).
    for _, w in ipairs(OX.FindAll({ "PortalWarsUITextChatWidget" })) do add(w) end
    table.sort(list, function(x, y) return x.n > y.n end)
    local out = {}
    for k, e in ipairs(list) do out[k] = e.w end
    return out
end
function BRX.ChatBox()
    local gs = OX.Addr(OX.GetGameState())
    if BRX.chatGS == gs and OX.Valid(BRX.chatBox) and BRX.Awake(BRX.chatBox) then return BRX.chatBox end
    if BRX.noBox == gs then return nil end                 -- searched once this match: from then on our own box, without a search on every press
    BRX.chatBox, BRX.chatGS = BRX.ChatBoxes()[1], gs
    if not BRX.chatBox then BRX.noBox = gs end
    return BRX.chatBox
end
function BRX.SendBy(box, text)                              -- raises when it can't
    -- 2026-12-20 (a friend's log: 16 key presses went out on Team chat, the host in another squad heard none): the first channel that
    -- isn't team/squad/party chat.
    local function shared(c) c = OX.Lower(c) return c ~= "" and not c:find("team", 1, true) and not c:find("squad", 1, true) and not c:find("party", 1, true) end
    local seen, turns = {}, 0
    BRX.step = "change channel"
    while turns < 6 and not shared(BRX.Channel()) do seen[#seen + 1] = BRX.Channel(); box:CycleChatChannel(); turns = turns + 1 end
    if not BRX.chanSaid then BRX.chanSaid = true; Log("items: chat channels tried: " .. table.concat(seen, ", ") .. " -> " .. BRX.Channel()) end
    BRX.step = "make text"
    local msg = FText(text)
    BRX.step = "send"
    box:SendMessage(msg)
end
-- 2026-12-29 (owner: "add something so you can detect what is causing the actual issue"): everything the key's way to the host needs, in
-- the log. Only after a failure, at most 3 times a match and 20 s apart (it walks over every object a few times).
function BRX.ChatReport(why)
    local gs = OX.Addr(OX.GetGameState())
    local R = BRX.report
    if not R or R.gs ~= gs then R = { gs = gs, n = 0, at = -99 }; BRX.report = R end
    if R.n >= 3 or os.clock() - R.at < 20 then return end
    R.n, R.at = R.n + 1, os.clock()
    local function say(m) Log("chat report " .. R.n .. ": " .. m) end
    local function part(name, f) local ok, e = pcall(f); if not ok then say(name .. " ERROR " .. tostring(e):gsub("[\r\n]+", " "):sub(1, 200)) end end
    local function name(o) return OX.Valid(o) and OX.ClassName(o) or "none" end
    say("why: " .. why .. " | last step: " .. tostring(BRX.step))
    part("player", function()
        local pds = OX.PDS()
        local vm = pds and OX.Prop(pds, "TextChatVM")
        say("player data " .. name(pds) .. ", chat data " .. name(vm) .. ", channel data " .. name(vm and OX.Prop(vm, "OutgoingChannelVM")) .. ", channel '" .. BRX.Channel() .. "'")
    end)
    -- 2026-12-30: one search per half second (friends' logs: 151-176 ms in one frame, right when they pressed the key)
    for k, cls in ipairs({ "WBP_TextChat_C", "PortalWarsUITextChatWidget" }) do
        OX.Later(500 * k, function() if OX.Addr(OX.GetGameState()) ~= gs then return end part(cls, function()
            local ok, list = pcall(FindAllOf, cls)
            local n = ok and list and #list or 0
            say(cls .. ": " .. n .. (ok and "" or " ERROR " .. tostring(list):sub(1, 120)))
            for i = 1, math.min(n, 4) do
                local w = list[i]
                local kinds = "?"
                pcall(function() kinds = tostring(w.ActiveChatTypes:GetArrayNum()) end)
                say("  " .. i .. ": valid " .. tostring(OX.Valid(w)) .. ", template " .. tostring(OX.IsCDO(w)) .. ", visible " .. tostring(OX.Call(w, "IsVisible"))
                    .. ", parent " .. name(OX.Call(w, "GetParent")) .. ", inner " .. name(OX.Prop(w, "TextChatWidget")) .. ", player " .. name(OX.Prop(w, "CachedLocalPlayerSubsystem")) .. ", channels " .. kinds)
            end
        end) end)
    end
    part("functions", function()
        local t = {}
        for _, f in ipairs({ "SendMessage", "CycleChatChannel" }) do
            local o = StaticFindObject("/Script/PortalWarsUI.PortalWarsUITextChatWidget:" .. f)
            t[#t + 1] = f .. " " .. (OX.Valid(o) and "found" or "MISSING")
        end
        say(table.concat(t, ", "))
    end)
end
-- 2026-12-29 (chat reports of a friend's PC, 18:18): every chat box of the game had no player and no channels. The game only fills them in
-- while the box is on the screen (18:09, chat open: player + 2 channels), and an empty one sends nothing. So OX makes its own line to type
-- in, puts it on the screen without showing it, sends, and takes it off again, all in one go.
function BRX.Awake(w)                                      -- player and channels are filled in: only then it can send
    local n = 0
    pcall(function() n = w.ActiveChatTypes:GetArrayNum() end)
    return OX.Valid(OX.Prop(w, "CachedLocalPlayerSubsystem")) and n > 0, n
end
function BRX.OwnBox()
    if BRX.ownBox and OX.Valid(BRX.ownBox) then return BRX.ownBox end
    if os.clock() < (BRX.ownBoxAt or 0) then return nil end
    BRX.ownBoxAt = os.clock() + 1
    local ok, w = pcall(BRX.Widget, BRX.CHATBOX)
    BRX.ownBox = ok and w or nil
    if not BRX.ownBox then Log("items: own chat box could not be made: " .. tostring(ok and "nothing came" or w)) end
    return BRX.ownBox
end
function BRX.ByOwnBox(text)                                -- true = sent; otherwise false and why
    local w = BRX.OwnBox()
    if not w then return false, "no own box" end
    local sent, why, was = false, nil, BRX.Channel()
    local ok, err = pcall(function()
        BRX.step = "own box on screen"
        w:SetVisibility(1)                                 -- 1 = collapsed: takes no place, no clicks, no focus
        w:AddToViewport(-1000)
        local awake, n = BRX.Awake(w)
        if not awake then why = "own box stays empty (" .. n .. " channels)" return end
        BRX.SendBy(w, text)
        sent = true
    end)
    if was ~= "" then pcall(function() for _ = 1, 6 do if BRX.Channel() == was then break end w:CycleChatChannel() end end) end      -- the player's own channel back
    pcall(function() w:RemoveFromParent() end)
    if not ok then why = tostring(BRX.step) .. ": " .. tostring(err):gsub("[\r\n]+", " "):sub(1, 160) end
    if not sent then BRX.ownBox = nil end                  -- a fresh one next time
    return sent, why
end
-- !chattest (host too): sends one harmless line the way a friend's key does and says whether it came back
function BRX.ChatTest()
    local was = BRX.Channel()
    local ok, why = BRX.ByOwnBox("!oxping")
    pcall(function() if was ~= "" and BRX.Channel() ~= was then Log("chattest: channel is " .. BRX.Channel() .. " now, was " .. was) end end)
    BRX.pinged = nil
    if not ok then Log("chattest: NOT sent: " .. tostring(why)); BRX.Screen("CHAT TEST: NOT SENT", 4) BRX.ChatReport("chattest") return end
    OX.Later(2000, function()
        Log("chattest: sent, " .. (BRX.pinged and "and it came back" or "but it NEVER came back"))
        BRX.Screen(BRX.pinged and "CHAT TEST: IT WORKS" or "CHAT TEST: SENT, BUT NOTHING CAME BACK", 4)
    end)
end
function BRX.Heard(text) if BRX.asked and text == BRX.asked.text then BRX.asked = nil end end      -- our own line came back: everybody has it
-- 2026-12-29 (a friend's log on 0.3.31: 16 presses "sent", none arrived): a chat box can take a line and send nothing. A line that doesn't
-- come back within 1.2 s marks that box as deaf for this match; the Warp line is then sent again through the next box (a second one can't
-- do harm: the host's cooldown stops it). Other requests, like buying, are never repeated by themselves.
function BRX.Deaf(box, set)
    local gs = OX.Addr(OX.GetGameState())
    if not BRX.deaf or BRX.deaf.gs ~= gs then BRX.deaf = { gs = gs } end
    if set then BRX.deaf[OX.Addr(box)] = true end
    return BRX.deaf[OX.Addr(box)] == true
end
function BRX.Ask(text, again)                                     -- in somebody else's match the host does the work: ask with a chat command
    if not again and os.clock() - (BRX.askAt or -9) < 1 then return end
    BRX.askAt = os.clock()
    if not BRMap.card and not BRMap.oxHost and not text:find("warp", 1, true) then BRX.Screen("This host has no OX items", 2) return end
    local was, used, why = BRX.Channel(), "", {}
    local function try(box)
        local ok, err = pcall(BRX.SendBy, box, text)
        used = BRX.Channel()
        if was ~= "" then pcall(function() for _ = 1, 6 do if BRX.Channel() == was then break end box:CycleChatChannel() end end) end
        if not ok then why[#why + 1] = tostring(BRX.step) .. ": " .. tostring(err):gsub("[\r\n]+", " "):sub(1, 160) end
        return ok
    end
    local best = BRX.ChatBox()
    local ok = best ~= nil and not BRX.Deaf(best) and try(best)
    if not ok then                                         -- look again, and try every box there is
        local list = best and BRX.ChatBoxes() or {}         -- nothing awake at all: straight to our own
        BRX.chatBox = nil
        if best then why[#why + 1] = #list .. " box(es) awake" end
        for _, w in ipairs(list) do if w ~= best and not BRX.Deaf(w) and try(w) then ok, best = true, w; BRX.chatBox, BRX.chatGS = w, OX.Addr(OX.GetGameState()) break end end
    end
    if not ok then
        if not BRX.ownDeaf or BRX.ownDeaf ~= OX.Addr(OX.GetGameState()) then
            local sent, e = BRX.ByOwnBox(text)
            used = BRX.Channel()
            if sent then ok, best = true, "own" else why[#why + 1] = tostring(e) end
        end
    end
    Log("items: asked the host: " .. text .. (ok and "" or " - FAILED") .. ", channel " .. used .. " (was " .. was .. ")" .. (#why > 0 and " | " .. table.concat(why, " | ") or ""))
    local typed = text:gsub("^!oxwarp go$", "!warp")
    if not ok then BRX.Screen("Type " .. typed .. " in the chat", 2); BRX.ChatReport("the key could not send") return end
    local a = { text = text }
    BRX.asked = a
    OX.Later(1200, function()
        if BRX.asked ~= a then return end
        BRX.asked = nil
        if best == "own" then BRX.ownDeaf = OX.Addr(OX.GetGameState()) else BRX.Deaf(best, true) end
        Log("items: " .. text .. " never came back" .. (best == "own" and " (own chat box)" or ""))
        if text == "!oxwarp go" and (again or 0) < 3 then BRX.Ask(text, (again or 0) + 1) return end
        BRX.Screen("THE HOST DIDN'T HEAR YOU - TYPE " .. typed, 3)
        BRX.ChatReport("sent, but it never came back")
    end)
end
-- THE CARD (2026-12-17): what a friend carries is only known to the host. The host hangs one empty, invisible point on each friend's player
-- state; its place holds the numbers: X = running number, Y = count + 10 * most + 100 * seconds + 10000 * in use, Z = CARD + price.
-- The place of an actor travels when it appears, so a change is a new point, and the old one goes.
BRX.CARD = 900000
function BRX.Share(gs, ps)
    if BRMap.cardOff or BRX.Mine(ps) then return end
    local i = BRX.Big()
    if not i then return end
    local it, bag = BRX.Items()[i], BRX.Bag(ps)
    local y = (bag.n[i] or 0) + 10 * it.most + 100 * it.secs + (bag.use and bag.use.i == i and 10000 or 0)
    local z = BRX.CARD + math.floor(BRMap.price or BRX.PRICE)
    if bag.cardY == y and bag.cardZ == z and OX.Valid(bag.card) then return end
    local old, n = bag.card, (bag.cardN or 0) + 1
    local ok, a = pcall(function()
        local gps, cls = StaticFindObject("/Script/Engine.Default__GameplayStatics"), StaticFindObject("/Script/Engine.TargetPoint")
        local at = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = n, Y = y, Z = z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
        local p = gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, ps, 0)
        if not OX.Valid(p) then error("the game made none") end
        BRX.ForAll(p, "/Script/Engine.TargetPoint")
        p:SetReplicates(true)
        gps:FinishSpawningActor(p, at, 0)
        return p
    end)
    if not ok then
        BRMap.cardFails = (BRMap.cardFails or 0) + 1
        if BRMap.cardFails >= 3 then BRMap.cardOff = true end
        Log("items: can't tell " .. OX.PSName(ps) .. " what they carry: " .. tostring(a))
        return
    end
    bag.card, bag.cardN, bag.cardY, bag.cardZ = a, n, y, z
    -- only once someone has one (no line per player at the start of every match)
    -- 2026-12-20 (Dubl: his pickup never came by chat, only his use did): a new card means the number changed or the old card
    -- is gone - always say it (a remembered line from the last match had the same number and was skipped)
    if y % 10 > 0 or y >= 10000 or bag.saidY then
        bag.saidY = y
        local using = y >= 10000
        Say(string.format("%s carries %d Big Shield%s #%d", OX.PSName(ps), y % 10, using and " (using one)" or "", y))
    end
    if OX.Valid(old) then pcall(function() old:K2_DestroyActor() end) end
    if not BRMap.cardSaid then BRMap.cardSaid = true; Log("items: telling the others what they carry: ok") end
end
function BRX.ReadCard()                                    -- a friend's game, 4 times a second: a look at what hangs on my own player state
    local me = OX.LocalPS()
    if not OX.Valid(me) then return end
    local n, y, z = -1, nil, nil
    local function look(a)
        if not OX.Valid(a) or not OX.ClassName(a):find("TargetPoint", 1, true) then return end
        pcall(function() local l = a:K2_GetActorLocation(); if l.Z >= BRX.CARD - 1 and l.X > n then n, y, z = l.X, l.Y, l.Z end end)
    end
    OX.EachObj(OX.Prop(me, "Children"), look)
    if not y and OX.Valid(BRMap.cardActor) then look(BRMap.cardActor) end         -- the one found last time, until the host replaces it
    -- 2026-12-17 (friends on 0.3.13: no Big Shield): on a friend's PC "Children" is only filled when the game itself sets the owner,
    -- not when the owner arrives from the host, so it can stay empty. Then: every second, all TargetPoints, the ones owned by me.
    if not y and (BRMap.br or BRMap.oxHost) and os.clock() >= (BRMap.cardScan or 0) and OX.Valid(OX.Prop(me, "PawnPrivate")) then
        BRMap.cardScan = os.clock() + 1
        local mine = OX.Addr(me)
        for _, a in ipairs(BRX.ActorsOf("/Script/Engine.TargetPoint") or {}) do
            local owner = nil
            pcall(function() owner = a:GetOwner() end)
            if not OX.Valid(owner) then owner = OX.Prop(a, "Owner") end
            if OX.Valid(owner) and OX.Addr(owner) == mine then
                local before = y
                look(a)
                if y ~= before then BRMap.cardActor = a end
            end
        end
        if y and not BRMap.cardHow then BRMap.cardHow = true; Log("items: found the host's card by its owner") end
    end
    if not y then return end
    BRX.ApplyCard(n, y, z)
end
-- 2026-12-20 (Dubl on 0.3.20: the host sent cards, his game never found one - no "the host says I carry" in his log): the card
-- also comes as a chat line from the host ("[OX] <name> carries ..."), which OXCommon turns into "!oxbig <y> <name>".
function BRX.ApplyCard(n, y, z)
    local me = OX.LocalPS()
    if not OX.Valid(me) then return end
    y = math.floor(y + 0.5)
    local count, most, secs, using = y % 10, math.floor(y / 10) % 10, math.floor(y / 100) % 100, y >= 10000
    if not BRMap.card then
        BRMap.items = { BRX.ParseItem("Big Shield | shield | 8 | " .. secs .. " | 1 | " .. most .. " | 5 | yes") }
        Log("items: the host says I carry " .. count)
    end
    BRMap.card, BRMap.price = n, math.floor(z - BRX.CARD + 0.5)
    local bag, it = BRX.Bag(me), BRX.Items()[1]
    local had = bag.n[1] or 0
    bag.n[1] = count
    if using and not bag.use then bag.use = { i = 1, at = os.clock() }; BRX.Look(me, it, true)
    elseif not using and bag.use then
        bag.use = nil; BRX.Look(me, it, false)
        if count < had then BRX.Pop() end
    end
end
function BRX.Has()                                         -- items run here: my own match, or a host that told me what I carry
    if BRMap.isCase then return BRX.On("items") end
    return BRMap.guest == true and BRMap.card ~= nil
end
function BRX.Press(name)
    local i = BRX.live and BRX.live[name]
    local gs = OX.GetGameState()
    if not i or not BRMap.since or not gs or OX.Addr(gs) ~= BRMap.world or BRX.Typing() then return end
    local me = OX.LocalPS()
    if not BRX.Alive(OX.Valid(me) and OX.Prop(me, "PawnPrivate") or nil) then return end
    if i == 0 then BRX.Ask("!big") return end
    if not BRMap.isCase or not BRX.On("items") then return end
    if OX.Valid(me) then BRX.Use(me, i) end
end
-- THE SLOT (2026-12-16, owner: "its own slot inside the person's menu"): the match inventory has one empty tile under Consumables.
-- Ours goes there. Host only: the numbers of the others are known on the host's PC, not on theirs.
BRX.MENU = "/MOD_Hangman/UI/HUD/PlayerInventory/WBP_S_HUD_Hangman_PlayerInventory.WBP_S_HUD_Hangman_PlayerInventory_C"
BRX.TILE = "/MOD_Hangman/UI/HUD/PlayerInventory/WBP_HUD_PlayerInventory_CommonBG.WBP_HUD_PlayerInventory_CommonBG_C"
BRX.ICON = "/MOD_Hangman/UI/HUD/PlayerInventory/Textures/T_UI_Icon_Inventory_ArmorPlate.T_UI_Icon_Inventory_ArmorPlate"
BRX.ICON2 = "/MOD_Hangman/UI/HUD/PlayerInventory/Textures/T_UI_Icon_Armor.T_UI_Icon_Armor"
-- 2026-12-16 live test: the menu exists from the start of the match but is empty until it is filled; the first look gave up for good.
function BRX.SlotRow(scene)                                -- the row for our tile, the empty tile in it; or nil, nil, what is missing
    local inv = OX.Prop(scene, "Inventory")
    if not OX.Valid(inv) then return nil, nil, "no inventory in " .. OX.ClassName(scene) end
    local empty = OX.Prop(inv, "WBP_HUD_PlayerInventory_Empty")
    local row = OX.Valid(empty) and OX.Call(empty, "GetParent") or nil
    if OX.Valid(row) then return row, empty end
    local plates = OX.Prop(inv, "ArmorPlates")             -- no empty tile: the row of the normal plates
    row = OX.Valid(plates) and OX.Call(plates, "GetParent") or nil
    if OX.Valid(row) then return row, nil end
    return nil, nil, "empty tile " .. tostring(OX.Valid(empty)) .. ", plates tile " .. tostring(OX.Valid(plates)) .. ", no row"
end
-- A PICTURE PER ITEM (2026-12-17, owner: "images for the ui"): HostTools\\item_images\\<name>.png, chosen in the launcher. Read when a tile is made.
function BRX.Picture(it)
    local path = it and it.image and MOD_DIR .. "item_images\\" .. it.image
    if not path then return nil end
    local f = io.open(path, "rb")
    local head = f and f:read(8) or ""
    local size = f and f:seek("end") or 0
    if f then f:close() end
    if head ~= "\137PNG\r\n\26\n" or size < 64 or size > 2000000 then Log("items: picture of " .. it.name .. " can't be used: " .. it.image) return nil end
    local t = OX.Call(StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary"), "ImportFileAsTexture2D", OX.LocalPC(), path)
    return OX.Valid(t) and t or nil
end
BRX.TINTS = { { R = 0.1, G = 0.75, B = 1, A = 1 }, { R = 1, G = 0.55, B = 0.1, A = 1 }, { R = 0.25, G = 1, B = 0.35, A = 1 }, { R = 1, G = 0.2, B = 0.3, A = 1 }, { R = 1, G = 0.85, B = 0.2, A = 1 } }
function BRX.Main() return BRX.Big() or (BRMap.isCase and #BRX.Items() > 0 and 1 or nil) end      -- the item of the first tile
function BRX.SlotBuild(scene, row, empty, i)                  -- the same tile, icon and number as the normal plates, in purple
    local w = BRX.Widget(BRX.TILE)
    if not w then error("the game's tile can't be made") end
    BRX.slotNew = w
    w.ItemWidth, w.ItemHeight = 97, 97
    w["In Show FUI"] = false
    row:AddChildToHorizontalBox(w)
    w.MasterSize:SetWidthOverride(97); w.MasterSize:SetHeightOverride(97)
    pcall(function() w["Show/Hide Rarity and Sub Details Horizontal"](w, false) end)
    pcall(function() w["Update Item Name"](w, FText(""), false) end)
    pcall(function() w["Update Item Subtitle"](w, false, FText("")) end)
    local it = i and BRX.Items()[i]
    local pic = BRX.Picture(it)
    local icon, small = pic or FindOrLoad(BRX.ICON), FindOrLoad(BRX.ICON2)
    if icon then
        w.ItemImage:SetBrushFromTexture(icon, false)
        w.ItemImage:SetDesiredSizeOverride({ X = 60, Y = 60 })
        w.ItemImage:SetColorAndOpacity(pic and { R = 1, G = 1, B = 1, A = 1 } or it and not BRX.IsFull(it) and BRX.TINTS[i] or { R = 0.50, G = 0.16, B = 1, A = 1 })
        w.ItemImageScale:SetStretch(7)                     -- the size as given, like the normal plates; the default shrank ours to 3/4
        w.ItemImageSwitcher:SetActiveWidget(w.ItemImageScale)
    end
    local num = w.WBP_HUD_PlayerInventory_AttributeAmount
    num:SetVisibility(3)
    pcall(function() num.PERCENT:SetVisibility(1) end)
    if small and (not it or it.effect == "shield") then pcall(function() num.IMG_Icon:SetBrushFromTexture(small, false); num.IMG_Icon:SetVisibility(3) end) end
    w:SetVisibility(0)                                     -- feels the mouse: dropping needs to know what is under it
    if empty then empty:SetVisibility(1) end
    BRX.slotNew = nil
    if not BRX.slotSaid then BRX.slotSaid = true; Log("items: slot added to the inventory menu, icon " .. (icon and "ok" or "missing")) end
    return { scene = OX.Addr(scene), page = scene, size = w, num = num, i = i }
end
-- DROP (2026-12-16, owner: "I'm unable to drop it"): the game's drop key is in compiled code and hooks are off, so every usual one works
-- while the mouse is on our tile.
BRX.DROPKEYS = { X = true, G = true, Q = true, Z = true, C = true, F = true }
function BRX.Over(T)                                       -- is the mouse on our tile in the open menu
    T = T or BRX.Slot
    return T ~= nil and BRX.slotWorld == BRMap.world and OX.Valid(T.size) and OX.Valid(T.page) and OX.Call(T.page, "IsVisible") == true
        and OX.Call(T.size, "IsHovered") == true
end
function BRX.Drop(ps, i)                                   -- one in front of the player, for anybody; true = dropped
    local bag, pawn = BRX.Bag(ps), OX.Prop(ps, "PawnPrivate")
    if (bag.n[i] or 0) < 1 or bag.use or not BRX.Alive(pawn) then return false end
    local at, f = OX.Call(pawn, "K2_GetActorLocation"), OX.Call(pawn, "GetActorForwardVector")
    local x, y, z
    pcall(function() x, y, z = at.X + f.X * 120, at.Y + f.Y * 120, at.Z - 50 end)
    if not z then return false end
    BRMap.lying = BRMap.lying or {}
    local b = BRX.Lay(OX.GetGameState(), x, y, z, 2, i)
    if not b then return false end
    -- by: not for the one who dropped it until they have stepped away, or 4 s have passed (2026-12-17, owner: "i can drop the big
    -- shields but i cant pick them up" - standing next to it, it never came back)
    b.from, b.reach, b.by, b.byTill = os.clock() + 0.5, 200, OX.Addr(ps), os.clock() + 4
    bag.n[i] = bag.n[i] - 1
    Log("items: " .. OX.PSName(ps) .. " dropped " .. BRX.Items()[i].name .. ", has " .. bag.n[i])
    return true
end
function BRX.DropHere()
    local me, i = OX.LocalPS(), nil
    if not BRX.Has() or not BRMap.since or not OX.Valid(me) or os.clock() - (BRX.dropAt or -9) < 0.3 then return end
    if BRX.Over() then i = BRX.Main() end
    for _, T in ipairs(BRX.Slot and BRX.Slot.more or {}) do if not i and BRX.Over(T) then i = T.i end end
    if not i then return end
    BRX.dropAt = os.clock()
    if BRMap.card then if (BRX.Bag(me).n[i] or 0) > 0 then BRX.Ask("!dropbig") end return end
    BRX.Drop(me, i)
end
-- 2026-12-17: a menu's class is only loaded once the player has opened it. Asking for it before that searched every object in the game
-- (40 ms), 4 times a second: the main cause of the choppy hosted matches on 2026-12-16. Now: found = remembered for this match,
-- not found = next look in 20 s, or 1 s while the mouse pointer is on screen (a menu is open).
BRX.cls = {}
function BRX.Cls(path)
    local c, now = BRX.cls[path], os.clock()
    if not c or c.world ~= BRMap.world then c = { world = BRMap.world, at = -100 }; BRX.cls[path] = c end
    -- 2026-12-18 (friends' logs: a 16-21 ms search every 30 s): a class that was found stays found while it is valid
    if c.o and OX.Valid(c.o) and (c.ok or OX.ClassName(c.o):find("GeneratedClass", 1, true)) then c.ok = true; return c.o end
    if not c.o and now - c.at < (OX.Bool(OX.Prop(OX.LocalPC(), "bShowMouseCursor")) and 1 or 20) then return nil end
    c.at, c.o, c.ok = now, nil, nil
    local o = StaticFindObject(path)
    if OX.Valid(o) then c.o = o end
    return c.o
end
function BRX.SlotTick()
    if BRX.slotWorld ~= BRMap.world then BRX.slotWorld, BRX.slotFails, BRX.slotAt, BRX.slotWhy = BRMap.world, 0, 0, nil end
    if BRX.slotFails >= 3 or os.clock() < BRX.slotAt or not BRX.Has() then return end
    local i, me, pc = BRX.Main(), OX.LocalPS(), OX.LocalPC()
    local cls = BRX.Cls(BRX.MENU)
    if not i or not OX.Valid(me) or not OX.Valid(pc) or not OX.Valid(cls) then return end
    local mgr = OX.Call(StaticFindObject("/Script/UI1047.Default__UI1047Helpers"), "GetSceneManager", pc)
    local scene = OX.Valid(mgr) and OX.Call(mgr, "FindSceneOfClass", cls) or nil
    if not OX.Valid(scene) then BRX.slotAt = os.clock() + 0.5 return end      -- menu not open: look twice a second
    if not BRX.Slot or BRX.Slot.scene ~= OX.Addr(scene) or not OX.Valid(BRX.Slot.size) then
        BRX.Slot = nil
        BRX.slotAt = os.clock() + 1                        -- not ready: look again in a second (three reads, no search)
        local row, empty, why = BRX.SlotRow(scene)
        if not row then
            if why ~= BRX.slotWhy then BRX.slotWhy = why; Log("items: menu not ready for the slot yet: " .. why) end
            return
        end
        BRX.Slot = BRX.SlotBuild(scene, row, empty, i)
        BRX.Slot.more = {}
        if BRMap.isCase then
            for j = 1, #BRX.Items() do if j ~= i then table.insert(BRX.Slot.more, BRX.SlotBuild(scene, row, nil, j)) end end
        end
        BRX.slotAt = 0
    end
    BRX.SlotShow(BRX.Slot, BRX.Bag(me).n[i] or 0)
    for _, T in ipairs(BRX.Slot.more or {}) do if OX.Valid(T.size) then BRX.SlotShow(T, BRX.Bag(me).n[T.i] or 0) end end
end
function BRX.SlotShow(T, n)
    local over = BRX.Over(T)
    if over ~= (T.over or false) then T.over = over; pcall(function() T.size["Update Hover State"](T.size, over) end) end
    if T.now == n then return end
    T.now = n
    T.num.TXT_Amount:SetText(FText(tostring(n)))
    T.size:SetRenderOpacity(n > 0 and 1 or 0.25)           -- like the game's own empty tiles
end
-- IN THE SHOP (2026-12-16, owner: "I don't see it in the buy station"): the station's stock list is closed to Lua, but the shop screen has 12
-- tiles and the unused ones are empty. Ours is the game's own tile in the place of the last empty one; a click pays with match money.
-- Only on the host's screen: the others take theirs from above the station or out of crates.
BRX.SHOP = "/MOD_Hangman/UI/PurchaseStation/WBP_S_PurchaseStation.WBP_S_PurchaseStation_C"
BRX.SHOPTILE = "/MOD_Hangman/UI/PurchaseStation/PurchaseOptions/WBP_PurchaseOption_Other.WBP_PurchaseOption_Other_C"
BRX.PRICE = 150                                            -- when the shop has no normal plates to go by
function BRX.PriceOf(goods)                                -- pure: three normal plates = one full shield
    for _, g in ipairs(goods) do
        if g.name:upper():find("PLATE", 1, true) and g.price > 0 then return g.price * 3 end
    end
    return BRX.PRICE
end
function BRX.Money(ps)                                     -- match money and the set it is in
    local pawn = OX.Valid(ps) and OX.Prop(ps, "PawnPrivate") or nil
    local asc = OX.Valid(pawn) and not OX.Bool(OX.Prop(pawn, "bTearOff")) and AscOf(pawn) or nil
    local set
    if asc then OX.EachObj(OX.Prop(asc, "SpawnedAttributes"), function(a) if not set and OX.ClassName(a):find("HangmanAttributeSet", 1, true) then set = a end end) end
    local v
    if set then pcall(function() v = tonumber(set.Currency.CurrentValue) end) end
    return v, set
end
function BRX.Pay(ps, price)                                -- true = paid
    local have, set = BRX.Money(ps)
    if not have or have < price then return false end
    local base = tonumber(set.Currency.BaseValue) or have
    set.Currency.BaseValue = base - price
    set.Currency.CurrentValue = have - price
    -- tells the game's counters about the new amount, as if it had come from a server
    local ok, err = pcall(function() set:OnRep_Currency({ BaseValue = base, CurrentValue = have }) end)
    local now = BRX.Money(ps)
    Log(string.format("items: paid %d, money %d -> %s%s", price, have, tostring(now), ok and "" or ", counter not told: " .. tostring(err)))
    return now ~= nil and now <= have - price + 0.5
end
function BRX.TileText(o) local t = ""; pcall(function() t = o:GetText():ToString() end); return (t:gsub("<[^>]*>", "")) end
function BRX.ShopGoods(box)                                -- what the station sells: name and price of every filled tile, and the last empty tile
    local goods, empty = {}, nil
    for k = 0, 11 do
        local t = box:GetChildAt(k)
        if OX.Valid(t) then
            if OX.Bool(OX.Prop(t, "bIsFocusable")) then
                local c = t.WBP_PurchaseOption_CommonBG
                goods[#goods + 1] = { name = BRX.TileText(c.TXT_ItemName), price = tonumber((BRX.TileText(c.WBP_HM_PriceTag.TXT_FinalCost):gsub("%D", ""))) or 0 }
            else empty = t end
        end
    end
    return goods, empty
end
function BRX.ShopPaint(S, n, most, money)
    local c = S.tile.WBP_PurchaseOption_CommonBG
    c["Update EmptyTile"](c, false, false)
    c["Disable Interaction"](c, false)
    c["Update Item Name"](c, FText("BIG SHIELD"))
    pcall(function() c.TXT_ItemType:SetText(FText(n .. " / " .. most)) end)
    c["Update Item Cost"](c, S.price, S.price, money, true)  -- price, coin, and red when there isn't enough
    S.tile:SetRenderOpacity(n >= most and 0.4 or 1)
    local tex = FindOrLoad(BRX.ICON)
    if tex then pcall(function()
        local d = c.WBP_DynamicImage
        d.InTexture = tex
        d.IMG_StretchedImage:GetDynamicMaterial():SetTextureParameterValue(FName("Thumbnail"), tex)
        d.IMG_StretchedImage:SetColorAndOpacity({ R = 0.50, G = 0.16, B = 1, A = 1 })
        d:UpdateLoading(false)
    end) end
end
function BRX.ShopTick()
    if BRX.shopWorld ~= BRMap.world then BRX.shopWorld, BRX.shopFails, BRX.shopAt, BRX.Shop = BRMap.world, 0, 0, nil end
    if BRX.shopFails >= 3 or os.clock() < BRX.shopAt or not BRX.Has() then return end
    BRX.shopAt = os.clock() + 0.4
    local i, me, pc = BRX.Big(), OX.LocalPS(), OX.LocalPC()
    local it, cls = i and BRX.Items()[i], BRX.Cls(BRX.SHOP)
    if not it or not it.where.stations or not OX.Valid(me) or not OX.Valid(pc) or not OX.Valid(cls) then return end
    local mgr = OX.Call(StaticFindObject("/Script/UI1047.Default__UI1047Helpers"), "GetSceneManager", pc)
    local scene = OX.Valid(mgr) and OX.Call(mgr, "FindSceneOfClass", cls) or nil
    if not OX.Valid(scene) then return end                  -- shop not open
    local page = OX.Prop(scene, "WBP_PurchaseStation_V2")
    local box = OX.Valid(page) and OX.Prop(page, "OtherOptions") or nil
    if not OX.Valid(box) then return end
    local S = BRX.Shop
    if not S or S.scene ~= OX.Addr(scene) or not OX.Valid(S.tile) then
        local goods, empty = BRX.ShopGoods(box)
        local priced = false
        for _, g in ipairs(goods) do priced = priced or g.price > 0 end
        if not priced then return end                      -- the game has not filled it yet
        S = { scene = OX.Addr(scene), tile = BRX.Widget(BRX.SHOPTILE) }
        if not S.tile then error("the game's shop tile can't be made") end
        BRX.Shop = S
        box:AddChildToWrapBox(S.tile)
        S.empty = empty
        local l = {}
        for _, g in ipairs(goods) do l[#l + 1] = g.name .. " " .. g.price end
        Log("items: tile added to the shop, price " .. BRX.PriceOf(goods) .. "; on sale: " .. table.concat(l, ", "))
    end
    local goods, empty = BRX.ShopGoods(box)
    if empty ~= nil and not OX.Valid(S.empty) then S.empty = empty end
    if OX.Valid(S.empty) then                              -- our tile stands in for one empty tile, as long as that one is empty
        S.empty:SetVisibility(OX.Bool(OX.Prop(S.empty, "bIsFocusable")) and 0 or 1)
    end
    S.price, S.i = BRMap.card and BRMap.price or BRX.PriceOf(goods), i
    if BRMap.isCase then BRMap.price = S.price end
    local n, money = BRX.Bag(me).n[i] or 0, BRX.Money(me) or 0
    local now = n .. "|" .. S.price .. "|" .. math.floor(money)
    local c = S.tile.WBP_PurchaseOption_CommonBG
    if S.now ~= now or (S.paints or 0) < 3 or BRX.TileText(c.TXT_ItemName) ~= "BIG SHIELD" then      -- the first paints can come before the tile is ready
        S.now, S.paints = now, (S.paints or 0) + 1
        BRX.ShopPaint(S, n, it.most, money)
    end
end
function BRX.Sell(ps)                                      -- a friend clicked the tile in their own shop: same price, only next to a station
    local i, pawn = BRX.Big(), OX.Prop(ps, "PawnPrivate")
    local it, near = i and BRX.Items()[i], false
    if not it or not it.where.stations or not BRX.Alive(pawn) then return false end
    local at = OX.Call(pawn, "K2_GetActorLocation")
    for _, l in ipairs(BRMap.loot or {}) do
        if l.path == STATION and at and (at.X - l.s.x) ^ 2 + (at.Y - l.s.y) ^ 2 < 1000 ^ 2 then near = true break end
    end
    local bag, price = BRX.Bag(ps), BRMap.price or BRX.PRICE
    if not near or (bag.n[i] or 0) >= it.most or not BRX.Pay(ps, price) then Log("items: " .. OX.PSName(ps) .. " could not buy (near " .. tostring(near) .. ")") return false end
    bag.n[i] = (bag.n[i] or 0) + 1
    Log("items: " .. OX.PSName(ps) .. " bought a Big Shield for " .. price .. ", now " .. bag.n[i])
    return true
end
function BRX.ShopBuy()                                     -- left mouse button while our tile is under the mouse
    local S, me = BRX.Shop, OX.LocalPS()
    if not S or not S.price or BRX.shopWorld ~= BRMap.world or not BRX.Has() or not OX.Valid(S.tile) or not OX.Valid(me) then return end
    if OX.Call(S.tile, "IsHovered") ~= true or os.clock() - (S.at or -9) < 0.3 then return end
    S.at = os.clock()
    local it, bag, c = BRX.Items()[S.i], BRX.Bag(me), S.tile.WBP_PurchaseOption_CommonBG
    if (bag.n[S.i] or 0) >= it.most then BRX.Screen("You can't carry more", 2) return end
    if BRMap.card then BRX.Ask("!buybig") return end
    if not BRX.Pay(me, S.price) then Log("items: shop: not enough money for " .. S.price) return end      -- the tile shakes by itself
    bag.n[S.i] = (bag.n[S.i] or 0) + 1
    pcall(function() c:PlayAnimation(c.OnPurchase, 0, 1, 0, 1, false) end)
    Log("items: bought a Big Shield, now " .. bag.n[S.i])
    BRX.shopAt = 0
end
-- WHAT TO PRESS (2026-12-16, owner: shield at 0 = the full one, only a part gone = the normal plate; and it must be there at once).
-- Made at the start of the match and only switched on and off; the shield is looked at 20 times a second.
-- Live 2026-12-16: the game shows its own "APPLY ARMOR" for the normal plates, ours was a second one. So "plate" = leave it to the game.
function BRX.Advice(part, big, plates)                     -- pure: "big", "plate" or nil
    if not part or part >= 0.999 then return nil end
    if part <= 0.01 then return big > 0 and "big" or plates > 0 and "plate" or nil end
    return plates > 0 and "plate" or big > 0 and "big" or nil
end
function BRX.Plates(ps)                                    -- how many normal plates I carry (from my own health bar)
    local H = BRX.Hud
    if not OX.Valid(H.vm) or H.vmOf ~= OX.Addr(ps) then
        if os.clock() < (H.vmAt or 0) then return 0 end
        H.vmAt, H.vm, H.vmOf = os.clock() + 2, nil, OX.Addr(ps)
        local cls = StaticFindObject("/Script/GameFramework1047.GF1047ViewModelControllerComponent")
        local comp = OX.Valid(cls) and OX.Call(ps, "GetComponentByClass", cls) or nil
        if OX.Valid(comp) then
            OX.EachObj(OX.Prop(comp, "ViewModelControllers"), function(c)
                if not H.vm and OX.ClassName(c):find("PlayerHealthViewModelController", 1, true) then
                    local vm = OX.Prop(c, "PlayerHealthVM")
                    if OX.Valid(vm) then H.vm = vm end
                end
            end)
        end
        if not OX.Valid(H.vm) then return 0 end
    end
    return tonumber(OX.Prop(H.vm, "ArmorPlateCount")) or 0
end
-- 2026-12-29 (owner as a guest: "the zone is far, the map says I'm in the zone, there's no UI"): "outside the zone" was only ever
-- shown on the host's own screen. Every OX player with an !addzone zone has this line now. Battle Royale keeps the game's own.
-- the countdown (owner, 2026-12-29: "there needs to be a countdown"): t = { part, left, i, n } or nil when the time isn't known
function BRX.ZoneLeft(now)
    local A = BRX.AZ
    if Zone.custom then                                    -- the host knows it exactly
        local R = A.run
        local c = R and A.plan and A.plan[R.i]
        if not R or not c then return nil end
        if R.part == "done" then return { part = "done" } end
        local gs = OX.GetGameState()
        local st = gs and ServerTime(gs)
        if not st then return nil end
        return { part = R.part, left = math.max(0, (R.part == "close" and c.close or c.wait) - (st - R.t0)), i = R.i, n = #A.plan }
    end
    local T = BRX.ZTime                                    -- the others: from the host's last chat line
    if not T or T.world ~= BRMap.world then return nil end
    if T.part == "done" then return { part = "done" } end
    if now > T.till + 3 then return nil end
    return { part = T.part, left = math.max(0, T.till - now), i = T.i, n = T.n }
end
function BRX.ZoneText(d, r, closing, t)                    -- pure: d = my distance from the middle; nil = nothing to say; true = I'm outside
    local m = math.floor(math.abs(r - d) / 100 + 0.5)
    if d > r then return string.format("OUTSIDE THE ZONE - %d M TO SAFETY", math.max(1, m)), true end
    local at = t and t.left and math.ceil(t.left)
    at = at and string.format("%d:%02d", math.floor(at / 60), at % 60)
    if at and t.part == "wait" then return string.format("ZONE %d OF %d CLOSES IN %s - WALL %d M AWAY", t.i, t.n, at, m), false end
    if at and t.part == "close" then return string.format("ZONE %d OF %d CLOSING %s - WALL %d M AWAY", t.i, t.n, at, m), false end
    if t and t.part == "done" then return string.format("LAST ZONE - WALL %d M AWAY", m), false end
    return string.format(closing and "ZONE CLOSING - WALL %d M AWAY" or "IN THE ZONE - WALL %d M AWAY", m), false
end
function BRX.ZoneLine()
    local H = BRX.ZHud
    if not H or H.world ~= BRMap.world then H = { world = BRMap.world, tries = 0 }; BRX.ZHud = H end
    local text, out, s = nil, nil, BRMap.safe
    if s and (s.r or 0) > 0 and (Zone.custom or BRMap.gz and BRMap.gz.custom) and BRX.AZ.Live() then
        local now = os.clock()
        if H.r and s.r < H.r - 1 then H.shrunk = now end
        H.r = s.r
        local me = OX.LocalPS()
        local pawn = OX.Valid(me) and OX.Prop(me, "PawnPrivate") or nil
        local hp = OX.Valid(pawn) and HealthOf(me) or nil
        if hp then H.hp = true end
        if BRX.Alive(pawn) and not BRX.MenuUp() and (hp or not H.hp) then       -- no health yet = the intro before a round: the line would cover the READY sign
            pcall(function()
                local l = pawn:K2_GetActorLocation()
                text, out = BRX.ZoneText(math.sqrt((l.X - s.x) ^ 2 + (l.Y - s.y) ^ 2), s.r, H.shrunk ~= nil and now - H.shrunk < 3, BRX.ZoneLeft(now))
            end)
        end
    else H.r, H.shrunk = nil, nil end
    if not text then
        if H.on and OX.Valid(H.w) then H.w:SetVisibility(1) end
        H.on = false
        return
    end
    if not BRX.OnScreen(H.w) then
        if H.tries >= 10 or os.clock() < (H.at or 0) then return end
        H.tries, H.at, H.on, H.text = H.tries + 1, os.clock() + 2, false, nil
        H.w = BRX.MakePrompt(0.165)
        if not H.w then return end
        Log("zone: line on this screen ready")
    end
    if H.text ~= text then H.text = text; BRX.Label(H.w, text) end
    if not H.on then H.on = true; H.w:SetVisibility(3) end
    if H.out ~= out then H.out = out; Log("zone: this player is " .. (out and "OUTSIDE" or "inside") .. " (" .. text .. ")") end
end
function BRX.HudOn() local H = BRX.Hud; return H ~= nil and H.ready == true and H.world == BRMap.world end
function BRX.HudShow(what, text)                           -- what: "big" or nil
    local H = BRX.Hud
    if H.text ~= text and what == "big" then H.text = text; BRX.Label(H.big, text) end
    if H.what == what then return end
    H.what = what
    H.big:SetVisibility(what == "big" and 3 or 1)
    H.seen = H.seen or {}
    if what and not H.seen[what] then
        H.seen[what] = true
        Log(string.format("items: prompt '%s' on, visible %s, drawn at %s", what, tostring((OX.Call(H[what], "IsVisible"))), tostring((OX.Call(H[what], "GetRenderOpacity")))))
    end
end
function BRX.HudTick()
    local H = BRX.Hud
    if not H or H.world ~= BRMap.world then H = { world = BRMap.world, tries = 0 }; BRX.Hud = H end
    if not H.ready or not BRX.OnScreen(H.big) then
        if H.tries >= 10 or os.clock() < (H.at or 0) then H.ready = false return end
        H.tries, H.at, H.ready, H.what, H.text = H.tries + 1, os.clock() + 2, false, nil, nil
        if OX.Valid(H.big) then pcall(function() H.big:RemoveFromParent() end) end
        H.big = BRX.MakePrompt(0.68)
        if not H.big then return end
        H.ready = true
        Log("items: shield prompt ready")
    end
    local me, i = OX.LocalPS(), BRX.Big()
    local pawn = OX.Valid(me) and OX.Prop(me, "PawnPrivate") or nil
    if not BRX.Alive(pawn) then BRX.HudShow(nil) return end
    local bag = BRX.Bag(me)
    if bag.use then
        local it = BRX.Items()[bag.use.i]
        BRX.HudShow("big", it.name:upper())
        H.big:SetProgressPercent(math.max(0, math.min(1, (os.clock() - bag.use.at) / it.secs)))
        H.bar = true
        return
    end
    if H.bar then H.bar = nil; H.big:SetProgressPercent(0) end
    local hc = OX.Prop(pawn, "HealthComponent")
    local part = OX.Valid(hc) and tonumber(OX.Call(hc, "GetArmorNormalized")) or nil
    local what = part and part < 0.999 and BRX.Advice(part, i and bag.n[i] or 0, BRX.Plates(me)) or nil
    if what == "plate" then what = nil end
    BRX.HudShow(what, what == "big" and "[" .. BRX.KeyName(i) .. "]  FULL SHIELD" or nil)
end
function BRX.ItemTick(gs)
    if not BRMap.starts or not BRX.On("items") or #BRX.Items() == 0 then return end
    if BRMap.lootDone and not BRMap.lying then BRX.Place(gs) end
    local now = os.clock()
    BRX.Supply(gs, now)
    BRMap.bots = BRMap.bots or {}
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local k = OX.Addr(ps)
        local me = BRMap.bags and BRMap.bags[k]
        if BRMap.bots[k] == nil then BRMap.bots[k] = OX.PSIsBot(ps) end
        if not BRMap.bots[k] then BRX.Share(gs, ps) end
        if me or not BRMap.bots[k] then                    -- a bot without items: nothing to look at
        local pawn = OX.Prop(ps, "PawnPrivate")
        local up = BRX.Alive(pawn)
        for path, t in pairs(me and me.timed or {}) do      -- own effects that last a number of seconds
            if not up or OX.Addr(pawn) ~= t.pawn then me.timed[path] = nil
            elseif now > t.till then
                me.timed[path] = nil
                if not t.own then BRX.Effect(ps, path, false) end
                for _, it in ipairs(BRX.Items()) do if BRX.EFFECT[it.effect][1] == path then BRX.Tell(ps, it.name .. " is over", 2) break end end
            elseif t.again and now >= t.again then         -- the game's own effect is shorter: take it off, put it on again
                t.again = now + t.renew
                BRX.Effect(ps, path, false); BRX.Effect(ps, path, true)
            end
        end
        if me and me.use then
            local u = me.use
            local it = BRX.Items()[u.i]
            if not up or OX.Addr(pawn) ~= u.pawn then me.use = nil; BRX.Look(ps, it, false)
            else
                local hp, armor = BRX.Shield(ps)
                if (hp or 0) < u.hp - 0.5 or (armor or 0) < u.armor - 0.5 then
                    me.use = nil; BRX.Look(ps, it, false); BRX.Tell(ps, "You were hit - " .. it.name .. " stopped (you keep it)", 3)
                elseif now - u.at >= it.secs then me.use = nil; BRX.Look(ps, it, false); BRX.Finish(ps, me, u.i)
                else
                    u.hp, u.armor = hp or 0, armor or 0
                    local left = math.ceil(it.secs - (now - u.at))
                    if left ~= u.left and BRX.Mine(ps) and not BRX.HudOn() then u.left = left; BRX.Screen(string.format("Using %s... %d", it.name, left), 2, BRX.IsFull(it)) end
                    BRX.Arms(ps, true, it.secs)
                end
            end
        end
        if up and BRMap.lying and #BRMap.lying > 0 and not BRMap.bots[k] then
            local x, y, z, who = nil, nil, nil, k
            pcall(function() local l = pawn:K2_GetActorLocation(); x, y, z = l.X, l.Y, l.Z end)
            for k = #BRMap.lying, 1, -1 do
                local b = BRMap.lying[k]
                local it = BRX.Items()[b.i]
                if b.by and x and b.by == who and ((x - b.x) ^ 2 + (y - b.y) ^ 2 > 260 ^ 2 or now >= (b.byTill or 0)) then b.by = nil end
                if x and z and b.by ~= who and now >= (b.from or 0) and (x - b.x) ^ 2 + (y - b.y) ^ 2 < (b.reach or BRX.REACH) ^ 2 and math.abs(z - b.z) < 500 and BRX.Bag(ps).n[b.i] < it.most then
                    table.remove(BRMap.lying, k)
                    if b.home then table.insert(BRMap.restock, { at = now + BRX.RESTOCK, x = b.x, y = b.y, z = b.z, i = b.i }) end
                    if OX.Valid(b.a) then pcall(function() b.a:K2_DestroyActor() end) end
                    BRX.Bag(ps).n[b.i] = BRX.Bag(ps).n[b.i] + 1
                    Log("items: " .. OX.PSName(ps) .. " picked up " .. it.name .. ", has " .. BRX.Bag(ps).n[b.i])
                    BRX.Tell(ps, "Found " .. it.name .. "! " .. (BRX.Mine(ps) and ("Press " .. BRX.KeyName(b.i)) or ("Type !use " .. OX.Lower(it.name))), 4)
                    break
                end
            end
        end
        end
    end
end

-- !unstuck: anyone in the match, back into the sky near where they are. Once a minute, after standing 3 s without losing health
-- or shield (it must not be a way out of a fight).
-- !kill (2026-12-16, owner): yourself for anyone, "!kill name" for the host only. The game's own Kill on the character; if that did
-- nothing after a second, the character is dropped far below the map, where every map ends a life.
BRX.killed = {}
function BRX.Kill(ps, by)
    local pawn, k, who = OX.Prop(ps, "PawnPrivate"), OX.Addr(ps), OX.PSName(ps)
    if not BRX.Alive(pawn) then if by then BRX.Tell(OX.LocalPS(), who .. " isn't alive right now", 3) end return end
    local now = os.clock()
    if not by and now - (BRX.killed[k] or -60) < 5 then return end
    BRX.killed[k] = now
    local ok, err = pcall(function() pawn:Kill(nil) end)
    Log("kill: " .. who .. (by and " by the host" or " (own command)") .. (ok and "" or (", Kill failed: " .. tostring(err))))
    local a = OX.Addr(pawn)
    OX.Later(1000, function()
        if not OX.Valid(ps) then return end
        local p2 = OX.Prop(ps, "PawnPrivate")
        if not OX.Valid(p2) or OX.Addr(p2) ~= a or not BRX.Alive(p2) then Log("kill: " .. who .. " is out") return end
        local l = OX.Call(p2, "K2_GetActorLocation")
        local ok2 = pcall(function() p2:K2_SetActorLocation({ X = l.X, Y = l.Y, Z = l.Z - 500000 }, false, {}, true) end)
        Log("kill: " .. who .. " was still alive, dropped below the map " .. tostring(ok2))
    end)
end
function BRX.KillAll(what)                                 -- !kill all | red | blue ... (2026-12-29): everybody but the host, bots too; true = it was one of these
    local which = BRX.COLORWORD[what:match("^all (%a+)$") or what:match("^(%a+) team$") or what]
    if not which then return false end
    local gs, players = OX.GetGameState(), {}
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local mine = BRX.Mine(ps)
        if mine or BRX.Alive(OX.Prop(ps, "PawnPrivate")) then players[#players + 1] = { ps = ps, name = OX.PSName(ps), is_local = mine } end
    end
    local teams, noTeam = BRX.KickTeams("match", players)
    if noTeam and which ~= "all" then BRX.Tell(OX.LocalPS(), "You are not on a team: use !kill all or !kill <name>", 3) return true end
    local list, world = teams[which] or {}, OX.Addr(gs)
    if #list == 0 then BRX.Tell(OX.LocalPS(), "Nobody alive there to kill", 3) return true end
    BRX.PM.Flag(gs)                                        -- the host could win that way: no ranked points
    for i, p in ipairs(list) do
        OX.Later(60 * i, function() if OX.Addr(OX.GetGameState()) == world and OX.Valid(p.ps) then BRX.Kill(p.ps, true) end end)
    end
    Say("The host killed " .. (which == "all" and "everybody" or "team " .. which) .. " (" .. #list .. "). No ranked points in this match.")
    return true
end
function BRX.FindPS(name)                                  -- full name first, then a part that fits only one player
    local q, part, n = OX.Lower(OX.Trim(name)), nil, 0
    for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do
        local pn = OX.Lower(OX.PSName(ps))
        if pn == q then return ps end
        if pn:find(q, 1, true) then part, n = ps, n + 1 end
    end
    if n == 1 then return part end
    return nil, n > 1 and "More than one player fits that name" or "No player called " .. name
end
function BRX.Unstuck(ps, again)
    local gs, k = OX.GetGameState(), OX.Addr(ps)
    if not BRMap.isCase or not BRMap.since or not BRMap.starts or not gs or OX.Addr(gs) ~= BRMap.world then return end
    local pawn = OX.Prop(ps, "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) or Falling[k] then return end
    BRMap.freed = BRMap.freed or {}
    local now = os.clock()
    if again == 0 then
        local wait = math.ceil(60 - (now - (BRMap.freed[k] or -60)))
        if wait > 0 then BRX.Tell(ps, "!unstuck works again in " .. wait .. " seconds", 3) return end
        BRMap.freed[k] = now
        local hp, armor = BRX.Shield(ps)
        BRX.Tell(ps, OX.PSName(ps) .. ": hold on, 3 seconds...", 3)
        OX.Later(3000, function()
            if not OX.Valid(ps) then return end
            local hp2, armor2 = BRX.Shield(ps)
            if (hp2 or 0) < (hp or 0) - 0.5 or (armor2 or 0) < (armor or 0) - 0.5 then
                BRMap.freed[k] = nil
                BRX.Tell(ps, "You were hit - !unstuck stopped", 3)
                return
            end
            BRX.Unstuck(ps, 1)
        end)
        return
    end
    local x, y, z = nil, nil, nil
    pcall(function() local l = pawn:K2_GetActorLocation(); x, y, z = l.X, l.Y, l.Z end)
    if not x or not z then return end
    local at = DropPoint(gs, { x = x, y = y, z = z }, OX.PSTeam(ps), again < 25)
    if not at then
        if again < 30 then OX.Later(100, function() if OX.Valid(ps) then BRX.Unstuck(ps, again + 1) end end) else Log("unstuck: no free sky found") end
        return
    end
    if pcall(function() return pawn:K2_SetActorLocation(at, false, {}, true) end) then
        StartFalling(ps)
        Log(string.format("unstuck: %s moved from %.0f,%.0f,%.0f to %.0f,%.0f,%.0f", OX.PSName(ps), x, y, z, at.X, at.Y, at.Z))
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
        if full:find("multiteam_" .. k, 1, true) then
            local name = path:match("([%w_]+)$")
            local a, b = path, "/MOD_Hangman/UI/HUD/Macromap/Preview/" .. name
            if k == "erosion" or k == "sanctum" then a, b = b, a end       -- 13 of 13 logs: only there on these two, and a miss costs 40 ms
            for _, dir in ipairs({ a, b }) do      -- the newer game may keep only one of them
                local t = FindOrLoad(dir .. "." .. name)
                Log("minimap picture: " .. dir .. " " .. (t and "loaded" or "not there"))
                if t then return t, dir end
            end
            return nil, path
        end
    end
end
-- the BR map widgets: what is in them, and (test, owner's PC) the overhead picture put in the empty image
local function MinimapWidgets()
    local pic, path = MapPicture()
    Log("minimap picture: " .. tostring(path) .. " loaded=" .. tostring(pic ~= nil))
    for _, t in ipairs(OX.FindAll({ "Texture2D" })) do       -- what map pictures does the game have in memory at all
        local full = ""
        pcall(function() full = t:GetFullName() end)
        if full:find("WorldMap", 1, true) or full:find("inimap_", 1, true) then Log("minimap texture in memory: " .. full) end
    end
    local list = OX.FindAll({ "PortalWarsHangmanUIMinimapWidget", "PortalWarsUIMinimapWidget" })
    Log("minimap widgets on screen or waiting: " .. #list)
    for _, w in ipairs(list) do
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
-- 2026-12-16: the game hides its map picture until the file has loaded, and the one these maps ask for (/MAP_x/T_UI_WorldMap_x) is
-- gone from the current version. The BR mode has its own copy, so put that one into the picture. Looks only while the owner is alive
-- (the round start takes the whole HUD away for a moment), every 5 s, at most 12 times without a result.
-- THE BIG MAP SCREEN (2026-12-16, owner's screenshot: it opens empty). It shows one tile per BR zone and these maps have none. Its
-- background is an empty picture, so the map goes in there: once into the screen's template (every opening copies it) and into a
-- screen that already exists. Put back when the match is over, so the real BR map looks as always. No player arrow on it.
function BRX.BigMapPut(im, pic)
    local slot = OX.Prop(im, "Slot")
    im:SetBrushFromTexture(pic, false)
    im:SetDesiredSizeOverride({ X = 1000, Y = 1000 })
    im:SetColorAndOpacity({ R = 1, G = 1, B = 1, A = 0.95 })
    if OX.Valid(slot) then slot:SetHorizontalAlignment(2); slot:SetVerticalAlignment(2) end      -- middle: the picture is square
end
-- 2026-12-19 (kup's log: a 229 ms freeze right here): it also searched every object for map screens already open. There never
-- were any at this point, and BRX.MapBuild puts the picture into a screen when it opens anyway, so the search is gone.
function BRX.BigMap(pic)
    local t0 = os.clock()
    local cls = "/MOD_Hangman/UI/HUD/Macromap/WBP_S_Macromap.WBP_S_Macromap_C"
    if not FindOrLoad(cls) then Log("big map: screen not found") return end
    local t1 = os.clock()
    local im = StaticFindObject(cls .. ":WidgetTree.Background")
    if not OX.Valid(im) then Log("big map: background not found") return end
    local ok, err = pcall(BRX.BigMapPut, im, pic)
    BRX.bigOn = true
    Log(string.format("big map: picture put in: %s (%.0f ms: screen %.0f, picture %.0f)", ok and "ok" or tostring(err),
        (os.clock() - t0) * 1000, (t1 - t0) * 1000, (os.clock() - t1) * 1000))
end
-- WHAT IS DRAWN ON IT: you (dot with a nose), the safe circle, the event's circle. Only while the map screen is open.
-- The picture of Drought: centre = world 0,0, edge = 50000 units away, up = +Y, right = -X (checked 2026-12-16 with the start points:
-- the south base and both northern stations land where they should). Other maps show the picture only until that is checked there.
BRX.HALF = { multiteam_erosion = 50000 }
local DOT = "/Game/UI/Common/Materials/M_UI_Circle.M_UI_Circle"
function BRX.MapCanvas(D, tree)                            -- the 1000 x 1000 box with the dots and rings (BR map screen and !addzone map)
    local dot = FindOrLoad(DOT)
    if not dot then error("no dot picture for the map") end
    local function New(c) return StaticConstructObject(StaticFindObject("/Script/UMG." .. c), tree) end
    local box, canvas = New("SizeBox"), New("CanvasPanel")
    box:SetWidthOverride(1000); box:SetHeightOverride(1000)
    box:SetContent(canvas)
    local function Put(w, name)
        local cs = canvas:AddChildToCanvas(w)
        cs:SetAlignment({ X = 0.5, Y = 0.5 })
        D[name], D.at[name] = w, cs
    end
    for _, name in ipairs({ "event", "safeRing", "nextRing", "nose", "me" }) do
        local im = New("Image")
        local wide = name == "safeRing" and 5 or name == "nextRing" and 3 or nil
        if wide then                                        -- an outline only: the interface's own round box, no picture needed
            local c = name == "safeRing" and BRX.RingColor() or { R = 1, G = 1, B = 1, A = 1 }
            local ok, err = pcall(function()
                local b = im.Brush
                b.DrawAs = 4                                -- rounded box
                b.TintColor = { SpecifiedColor = { R = 0, G = 0, B = 0, A = 0 }, ColorUseRule = 0 }
                b.OutlineSettings.Color = { SpecifiedColor = c, ColorUseRule = 0 }
                b.OutlineSettings.Width = wide
                b.OutlineSettings.RoundingType = 1          -- as round as the height allows = a circle
                im:SetBrush(b)
            end)
            if not ok then
                if not BRX.ringErr then BRX.ringErr = true; Log("big map: rings as filled circles: " .. tostring(err)) end
                im:SetBrushFromMaterial(dot)
                im:SetColorAndOpacity({ R = c.R, G = c.G, B = c.B, A = 0.3 })
            end
        else im:SetBrushFromMaterial(dot) end
        im:SetVisibility(1)
        Put(im, name)
    end
    D.me:SetColorAndOpacity({ R = 0.25, G = 1, B = 0.1, A = 1 })
    D.nose:SetColorAndOpacity({ R = 1, G = 1, B = 1, A = 1 })
    local label = New("TextBlock")
    BRX.Font(label, 16)
    label:SetVisibility(1)
    Put(label, "label")
    D.at.label:SetAutoSize(true)
    box:SetVisibility(3)                                    -- never takes clicks
    D.box = box
    return box
end
function BRX.MapBuild(scene)
    local D = { scene = OX.Addr(scene), at = {} }
    local tree = OX.Prop(scene, "WidgetTree")
    local root = OX.Valid(tree) and OX.Prop(tree, "RootWidget") or nil
    if not OX.Valid(root) then error("map screen has no root") end
    local box = BRX.MapCanvas(D, tree)
    local slot = root:AddChildToOverlay(box)
    slot:SetHorizontalAlignment(2); slot:SetVerticalAlignment(2)
    local bg = OX.Prop(scene, "Background")
    if OX.Valid(bg) and OX.Valid(BRMap.pic) then pcall(BRX.BigMapPut, bg, BRMap.pic); D.bg = bg end
    if not BRX.drawSaid then BRX.drawSaid = true; Log("big map: you, the zone and events are drawn on it") end
    return D
end
function BRX.MapShow(D, name, half, x, y, size)
    -- 2026-12-16: every call makes the screen lay itself out again (8-13 ms, 5 times a second), so only when something changed
    D.was = D.was or {}
    local w = D.was[name] or {}
    D.was[name] = w
    if not x then
        if w.on ~= false then w.on = false; D[name]:SetVisibility(1) end
        return
    end
    local px, py, ps = math.floor(500.5 - x / half * 500), math.floor(500.5 - y / half * 500), size and math.floor(size + 0.5)
    if w.x ~= px or w.y ~= py then w.x, w.y = px, py; D.at[name]:SetPosition({ X = px, Y = py }) end
    if ps and w.size ~= ps then w.size = ps; D.at[name]:SetSize({ X = ps, Y = ps }) end
    if w.on ~= true then w.on = true; D[name]:SetVisibility(3) end
end
function BRX.MapBase(D, half, ox, oy)                      -- you, the circle now (coloured), the next one (white); ox, oy = middle of the map
    local me = OX.LocalPS()
    local pawn = OX.Valid(me) and OX.Prop(me, "PawnPrivate") or nil
    local x, y, yaw = nil, nil, nil
    if OX.Valid(pawn) and not OX.Bool(OX.Prop(pawn, "bTearOff")) then
        pcall(function() local l = pawn:K2_GetActorLocation(); x, y, yaw = l.X, l.Y, pawn:K2_GetActorRotation().Yaw end)
    end
    BRX.MapShow(D, "me", half, x and x - ox, y and y - oy, 20)
    local a = math.rad(yaw or 0)
    BRX.MapShow(D, "nose", half, x and x - ox + math.cos(a) * half * 0.026, y and y - oy + math.sin(a) * half * 0.026, 10)
    local sf = BRMap.safe
    local on = sf and Zone.world == BRMap.world and not Zone.off
    BRX.MapShow(D, "safeRing", half, on and sf.x - ox or nil, on and sf.y - oy or nil, on and sf.r / half * 1000 or nil)
    local nx = on and BRMap.nextRing or nil
    BRX.MapShow(D, "nextRing", half, nx and nx.x - ox or nil, nx and nx.y - oy or nil, nx and nx.r / half * 1000 or nil)
    return x, y, on, sf, nx
end
function BRX.MapDraw()
    if not BRX.bigOn or BRX.drawErr or not BRMap.since or os.clock() < (BRX.lookAt or 0) then return end
    if BRMap.half == nil then
        local full = ""
        pcall(function() full = OX.Lower(OX.GetGameState():GetFullName()) end)
        BRMap.half = false
        for k, v in pairs(BRX.HALF) do if full:find(k, 1, true) then BRMap.half = v end end
    end
    if not BRMap.half then return end
    if not OX.Valid(BRX.uiHelpers) then BRX.uiHelpers = StaticFindObject("/Script/UI1047.Default__UI1047Helpers") end
    local helpers, cls = BRX.uiHelpers, BRX.Cls("/MOD_Hangman/UI/HUD/Macromap/WBP_S_Macromap.WBP_S_Macromap_C")
    local pc = OX.LocalPC()
    if not OX.Valid(cls) or not OX.Valid(pc) then return end
    local mgr = OX.Call(helpers, "GetSceneManager", pc)
    local scene = OX.Valid(mgr) and OX.Call(mgr, "FindSceneOfClass", cls) or nil
    if not OX.Valid(scene) then BRX.lookAt = os.clock() + 0.5 return end      -- map not open: look twice a second, not five times
    if not BRX.Draw or BRX.Draw.scene ~= OX.Addr(scene) or not OX.Valid(BRX.Draw.box) then BRX.Draw = BRX.MapBuild(scene) end
    local D, half = BRX.Draw, BRMap.half
    local x, y, on, sf, nx = BRX.MapBase(D, half, 0, 0)
    local ev = BRMap.event
    if not BRX.placeSaid and x and on then
        BRX.placeSaid = true
        Log(string.format("big map: you at %.0f,%.0f, ring %.0f,%.0f r %.0f, next %.0f,%.0f r %.0f, ring shown %s", x, y, sf.x, sf.y, sf.r, nx and nx.x or 0, nx and nx.y or 0, nx and nx.r or 0, tostring(OX.Call(D.safeRing, "IsVisible"))))
    end
    if ev then
        local c = ev.def.color
        if D.evOn ~= ev.on or D.evName ~= ev.def.name then
            D.evOn, D.evName = ev.on, ev.def.name
            D.event:SetColorAndOpacity({ R = c.R, G = c.G, B = c.B, A = ev.on and 0.45 or 0.25 })
        end
        local left = math.max(0, math.ceil((ev.on and ev.till or ev.from) - os.clock()))
        local txt = ev.def.name .. (ev.on and " " or " in ") .. left
        if D.txt ~= txt then D.txt = txt; D.label:SetText(FText(txt)) end
    end
    BRX.MapShow(D, "event", half, ev and ev.x or nil, ev and ev.y or nil, ev and ev.r / half * 1000 or nil)
    BRX.MapShow(D, "label", half, ev and ev.x or nil, ev and ev.y or nil)
end
function BRX.BigMapBack()
    if not BRX.bigOn then return end
    BRX.bigOn = false
    local D = BRX.Draw
    BRX.Draw = nil
    if D and OX.Valid(D.box) then pcall(function() D.box:RemoveFromParent() end) end
    if D and D.bg and OX.Valid(D.bg) then pcall(function() D.bg:SetColorAndOpacity({ R = 0, G = 0, B = 0, A = 0 }) end) end
    local im = StaticFindObject("/MOD_Hangman/UI/HUD/Macromap/WBP_S_Macromap.WBP_S_Macromap_C:WidgetTree.Background")
    if not OX.Valid(im) then return end                      -- unloaded: the next load is the original again
    local ok = pcall(function()
        im.Brush.ResourceObject = nil
        im:SetDesiredSizeOverride({ X = 3840, Y = 2160 })
        im:SetColorAndOpacity({ R = 0.371238, G = 0.318547, B = 0.514918, A = 0.7 })
        local slot = OX.Prop(im, "Slot")
        if OX.Valid(slot) then slot:SetHorizontalAlignment(0); slot:SetVerticalAlignment(0) end
    end)
    if not ok then pcall(function() im:SetColorAndOpacity({ R = 0, G = 0, B = 0, A = 0 }) end) end
    Log("big map: put back " .. (ok and "ok" or "(hidden)"))
end
function BRX.MapPictureTick()
    if os.clock() < (BRMap.picAt or 0) or (BRMap.picMiss or 0) >= 12 or os.clock() - BRMap.since < 8 then return end
    BRMap.picAt = os.clock() + 5
    for _, im in ipairs(BRMap.picOn or {}) do if OX.Valid(im) then return end end           -- still in place
    local me = OX.LocalPS()
    local pawn = OX.Valid(me) and OX.Prop(me, "PawnPrivate") or nil
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return end
    if BRMap.pic == nil or BRMap.pic and not OX.Valid(BRMap.pic) then
        local tp = os.clock()
        BRMap.pic = MapPicture() or false                    -- the game may have dropped it
        local ms = (os.clock() - tp) * 1000
        if ms >= 8 then Log(string.format("map picture: found in %.0f ms", ms)) end
    end
    if not BRMap.pic then BRMap.picMiss = 12 return end
    if not BRMap.bigDone then
        BRMap.bigDone = true
        local okb, eb = pcall(BRX.BigMap, BRMap.pic)
        if not okb then Log("big map ERROR: " .. tostring(eb)) end
    end
    BRMap.picMiss = 12                                       -- the round thing in the corner is a radar (WBP_HUD_Radar) and has no picture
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
        pcall(BRX.BigMapBack)
        BRMap = { world = a, isCase = false, since = nil, starts = nil, anchor = {}, used = {}, done = {}, tries = {}, diedAt = {}, said = false }
        if a == 0 or not OX.InMatch(gs) then
            if a ~= 0 and not OX.Lower(OX.ClassName(gs)):find("menu", 1, true) then BRMap.world = nil end      -- still loading: look again
            return
        end
        local full = ""
        pcall(function() full = OX.Lower(gs:GetFullName()) end)
        BRMap.isCase = not full:find("hangman", 1, true)
        if not OX.IsHost(gs) then BRMap.guest, BRMap.isCase = BRMap.isCase, false end
    end
    if not BRMap.isCase and not BRMap.guest then return end
    local seq = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
    local comp = nil
    if OX.Valid(seq) then pcall(function() comp = gs:GetComponentByClass(seq) end) end
    if BRMap.guest then                                      -- someone else hosts: only our own map pictures
        -- 2026-12-17: without the game's round data nothing ran here, no zone and no items. Now it runs anyway, and logs it once.
        if OX.Valid(comp) then BRMap.br = true end
        if not BRMap.br and not BRMap.oxHost then return end         -- a normal match hosted by someone else: nothing to do
        if not OX.Valid(comp) and not BRMap.noComp then BRMap.noComp = true; Log("br map: no round data from the host's game, going by the host's OX chat line") end
        BRMap.since = BRMap.since or os.clock()
        pcall(BRX.MapPictureTick)
        local okg, eg = BRX.Part("host's zone", BRX.GuestRing, OX.Valid(comp) and comp or nil)
        if not okg and not BRMap.gzErr then BRMap.gzErr = true; Log("zone (from the host) ERROR: " .. tostring(eg)) end
        return
    end
    -- 2026-12-15 live test on Drought: this waited for round 0, but the game sits ~60 s in its "free roam" phase first (and
    -- !start had ended that phase, so round 0 never came). Now: go as soon as the BR mode itself (Primary) is running.
    if not OX.Valid(comp) or not tostring(PhaseTag()):find("Primary", 1, true) then BRMap.since = nil return end
    if not BRMap.since then BRMap.since = os.clock(); Log("br map: Battle Royale is running on a map without BR zones") end
    local idx = tonumber(OX.Prop(comp, "SequenceIndex")) or -1
    if idx ~= BRMap.idx then
        -- the game removes every body when round 0 starts: bring everyone straight back (from the sky), no respawn wait
        if idx == 0 or (BRMap.kicked and os.clock() - BRMap.since < 130) then BRMap.freshUntil = os.clock() + 10 end
        BRMap.idx = idx; Log(string.format("br map: round index %d at %.0f s", idx, os.clock() - BRMap.since))
    end
    -- the game starts round 0 by itself. 2026-12-16 logs: 82-87 s after the mode begins; our push at 80 s came just before it, so the
    -- rounds were started twice: a round was skipped and the game took everybody's body away. Only step in long after that.
    if idx < 0 and not BRMap.kicked and os.clock() - BRMap.since > 150 then
        BRMap.kicked = true
        local ok, err = pcall(function() comp:StartNextSequence() end)
        Log("br map: rounds never started, starting them: " .. (ok and "ok" or tostring(err)))
    end
    if Zone.world == a then                                  -- 2026-12-18: the launcher's "Closing zone" switch now works mid-match too
        local live = BRX.ZoneLive()
        if live ~= Zone.lastSet then
            Zone.lastSet = live
            if not live and not Zone.off then ZoneEnd(gs); Zone.off = true; Zone.offWhy = "launcher setting"; Log("zone: off (launcher setting)")
            elseif live and Zone.off and Zone.lastSet ~= nil and Zone.offBySet then
                Zone = { world = a, hurt = {}, hp = {}, off = false, lastSet = live }; Log("zone: on again (launcher setting)")
            end
            if not live then Zone.offBySet = true end
        end
    end
    if BRMap.startAsked and os.clock() - BRMap.since >= 12 then BRX.StartRounds() end
    pcall(BRX.MapPictureTick)
    local oke, ee = pcall(BRX.Tick, gs, idx)
    if not oke and not BRMap.evErr then BRMap.evErr = true; Log("br event ERROR: " .. tostring(ee)) end
    -- 2026-12-16 (owner: "the game is very choppy"): all of this ran in one frame, up to 220 ms. Now a list of steps, one per 50 ms.
    local steps = {}
    BRMap.steps = steps
    table.insert(steps, function()
        local okz, ez = BRX.Part("zone", ZoneTick, gs, comp)
        if not okz and not Zone.err then Zone.err = true; Log("zone ERROR: " .. tostring(ez)) end
    end)
    local t = os.clock() - BRMap.since
    if idx >= 0 and not BRMap.dropped and t > 3 and BRMap.starts then BRMap.dropped = true; DropEveryone(gs) end
    if next(Falling) then table.insert(steps, function()
        local okf, ef = BRX.Part("falling", FallingTick)
        if not okf and not BRMap.err then BRMap.err = true; Log("br map ERROR: " .. tostring(ef)) end
    end) end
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
    local function Loot()
        if BRMap.lootErr then return end
        local okl, el = BRX.Part("crates", LootTick, gs, t)
        if not okl then BRMap.lootErr = true; Log("br loot ERROR: " .. tostring(el)) end
    end
    table.insert(steps, function() BRX.Part("stations", KeepShopsOpen) end)
    if t >= 3 then table.insert(steps, function()  -- 90 s: late loaders still get in, nobody joins mid-fight
        local okn, n = BRX.Part("spawns", SpawnSquads, false)
        if not okn then
            if not BRMap.err then BRMap.err = true; Log("br map ERROR: " .. tostring(n)) end
        elseif n > 0 and not BRMap.said then BRMap.said = true; Say("Battle Royale on this map: everyone gets a start point") end
    end) end
    if not BRMap.lootDone then for _ = 1, 3 do table.insert(steps, Loot) end end
end

-- SPLIT WORLDS SCAN (2026-12-18, owner: bring back "OG Split Worlds": pregame lobby with loadouts, the sky bus through every map,
-- the giant see-through portals between maps, 64 players). The old map (MAP_Hangman) is gone from the game; MAP_HangmanR3 and the
-- ship / ship lane / level portal code are still there. This writes HostTools\splitworlds_scan.txt: what this match really holds.
-- Once per match on Split Worlds and Onslaught maps (20 s in), and on "!swscan" from the host. Reads only, changes nothing.
SW = {}
function SW.V(v)                                           -- any value, short
    local t = type(v)
    if t == "nil" or t == "number" or t == "boolean" or t == "string" then return tostring(v) end
    local s = nil
    pcall(function() if v.X and v.Y and v.Z then s = string.format("(%.0f,%.0f,%.0f)", v.X, v.Y, v.Z) end end)
    if s then return s end
    pcall(function() s = v:ToString() end)
    if s then return s end
    pcall(function() s = v:GetFullName() end)
    if s then return (s:gsub("^%S+ ", "")) end
    pcall(function() s = OX.Str(v) end)
    return s or t
end
function SW.Props(o, names)
    local out = {}
    for _, n in ipairs(names) do
        local ok, v = pcall(function() return o[n] end)
        if ok and v ~= nil then out[#out + 1] = n .. "=" .. SW.V(v) end
    end
    return table.concat(out, " ")
end
function SW.Count(o) local n = 0; OX.EachObj(o, function() n = n + 1 end); return n end
function SW.Scan(why, deep)                                -- deep: also walk every object for the option objects (one stutter; !swscan only)
    local L = { "# OX Split Worlds scan " .. os.date("%Y-%m-%d %H:%M:%S") .. " (" .. why .. ")" }
    local gs = OX.GetGameState()
    local full = ""
    pcall(function() full = gs:GetFullName() end)
    L[#L + 1] = "game state: " .. full .. "  host=" .. tostring(OX.IsHost(gs)) .. "  players=" .. #OX.PlayerStates(gs)
    local function actors(cls, names, more)
        local list = BRX.ActorsOf(cls)
        L[#L + 1] = ""
        L[#L + 1] = "== " .. cls .. ": " .. (list and #list or "list failed")
        for i, a in ipairs(list or {}) do
            if i > 40 then L[#L + 1] = "  ..." break end
            local at = ""
            pcall(function() at = SW.V(a:K2_GetActorLocation()) end)
            local line = "  " .. SW.V(a) .. " at " .. at .. " active=" .. tostring(OX.Call(a, "IsActive")) .. " hidden=" .. tostring(OX.Prop(a, "bHidden"))
            line = line .. " " .. SW.Props(a, names)
            if more then pcall(function() line = line .. " " .. more(a) end) end
            L[#L + 1] = line
        end
    end
    actors("/Script/PortalWarsHangman.PortalWarsHangmanZone", { "InternalName", "bEnabled", "bEnableShip", "bAlwaysClose", "bRuntimeEnabled",
        "GroundLevel", "ZoneBounds1", "ZoneBounds2", "ClosedSequenceIndex", "OpenSequenceIndex", "ZoneName", "ShipPortalClass" },
        function(a) return "adjacent=" .. SW.Count(OX.Prop(a, "AdjacentZones")) .. " open=" .. SW.Count(OX.Prop(a, "OpenAdjacencies")) end)
    actors("/Script/PortalWarsHangman.PortalWarsHangmanShipLane", { "OwningZone", "Direction" })
    actors("/Script/PortalWarsHangman.PortalWarsHangmanShipPortal", { "ThisZone", "ConnectedZone" })
    actors("/Script/PortalWarsHangman.PortalWarsHangmanShip", { "bSpawnFirstPortal", "bSpawnLastPortal", "PortalClass" })
    actors("/Script/PortalWarsHangman.PortalWarsHangmanZonePortal", { "TargetPortal", "GateOpenPosition", "GateClosePosition", "State", "bShowIndicator" })
    actors("/Script/GameFramework1047.GF1047LevelPortal", { "TargetPortal", "PortalClass", "PortalSkinClass", "bScalePortal", "bShowIndicator", "Portal" })
    actors("/Script/PortalWarsHangman.PortalWarsHangmanCircleHazard", { "CircleVisual", "bUseZoneBoundsForCenter" },
        function(a) return "stages=" .. SW.Count(OX.Prop(a, "Stages")) end)
    -- settings of this match (the game's own option objects)
    L[#L + 1] = ""
    L[#L + 1] = "== game options" .. (deep and "" or " (only with !swscan)")
    for _, cn in ipairs(not deep and {} or { "PortalWarsGameOptions_HangmanShip", "PortalWarsGameOptions_HangmanShipBots", "PortalWarsGameOptions_HangmanSpawnSelection",
                          "PortalWarsGameOptions_SpawnSelection", "PortalWarsGameOptions_HangmanPortals", "PortalWarsGameOptions_HangmanProgressiveZoneActivation",
                          "PortalWarsGameOptions_HangmanSequence", "PortalWarsGameOptions_HangmanRespawns" }) do
        local ok, list = pcall(FindAllOf, cn)
        for _, o in ipairs(ok and list or {}) do
            if not OX.IsCDO(o) then
                L[#L + 1] = "  " .. SW.V(o) .. "  " .. SW.Props(o, { "bEnableSpawnFromShip", "TotalShipMovementTime", "MinTimeBetweenDrops", "bUseDropSpawning",
                    "bUseBuddySpawning", "bUseArenaSpawning", "bPreferBuddySpawnsOverArena", "bAllowSpawnsInClosingZones", "DropSpawnBuddyRelativeHeight",
                    "bStartWithClosedPortals", "bCloseDuringSafeSequences", "bCloseAdjacentClosingZones", "CloseUntilSequence", "EarlyOpenSequence", "bEarlyOpenAllZones",
                    "bEnabled", "bPredictZoneActivation", "bForceAllZonesToClose", "SequenceStart", "Frequency", "InitialNumberOfZonesToClose",
                    "AdditionalZonesToCloseEachSequence", "MinimumOpenZones", "NumberOfZonesToReopen", "bCloseWhenAtMinimumZoneCount" })
            end
        end
    end
    -- the game state's parts: which run the ship, the zones, the spawning
    L[#L + 1] = ""
    L[#L + 1] = "== game state components"
    pcall(function()
        for _, c in ipairs(gs:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.ActorComponent")) or {}) do
            local cn = OX.ClassName(c)
            if cn:find("Hangman") or cn:find("Ship") or cn:find("Spawn") or cn:find("PreGame") or cn:find("Zone") then
                local extra = ""
                if cn:find("ShipManager") then
                    pcall(function() extra = "lanes=" .. SW.Count(c.CurrentState.LaneStates) .. " start=" .. SW.V(c.CurrentState.ServerStartTime) .. " end=" .. SW.V(c.CurrentState.ServerEndTime) .. " ship=" .. SW.V(c.ShipClass) end)
                end
                L[#L + 1] = "  " .. cn .. " " .. extra
            end
        end
    end)
    -- what the game ships for this mode and map (the asset list, nothing is loaded)
    local helpers = StaticFindObject("/Script/AssetRegistry.Default__AssetRegistryHelpers")
    local reg
    pcall(function() reg = helpers:GetAssetRegistry() end)
    if type(reg) == "table" and not OX.Valid(reg) then for _, v in pairs(reg) do if OX.Valid(v) then reg = v break end end end
    for _, root in ipairs({ "/MAP_HangmanR3", "/MOD_Hangman/GameModes", "/MOD_Hangman/GiantPortals", "/MOD_Hangman/Ship", "/MOD_Hangman/UI/PreGame",
                            "/MOD_Hangman/UI/HUD/Ship", "/MOD_Hangman/Playlists", "/Game/Playlists" }) do
        local out = {}
        local ok = OX.Valid(reg) and pcall(function() reg:GetAssetsByPath(FName(root), out, true, false) end)
        local names = {}
        for _, a in ipairs(out) do
            local item = (type(a) == "userdata" and a.get) and a:get() or a
            local pkg, cls = "?", "?"
            pcall(function() pkg = OX.Str(item.PackageName) end)
            pcall(function() cls = OX.Str(item.AssetClassPath.AssetName) end)
            if not pkg:find("/_Generated_/", 1, true) and not pkg:find("BuiltData", 1, true) then names[#names + 1] = pkg .. "  [" .. cls .. "]" end
        end
        table.sort(names)
        L[#L + 1] = ""
        L[#L + 1] = "== assets under " .. root .. ": " .. #names .. (ok and "" or " (asset list not readable)")
        for i, n in ipairs(names) do if i > 150 then L[#L + 1] = "  ..." break end L[#L + 1] = "  " .. n end
    end
    local f = io.open(MOD_DIR .. "splitworlds_scan.txt", "w")
    if f then f:write(table.concat(L, "\n") .. "\n"); f:close() end
    Log("split worlds scan written (" .. #L .. " lines, " .. why .. ")")
end
OX.GameLoop(5000, function()
    local gs = OX.GetGameState()
    if not OX.InMatch(gs) then return end
    local w = OX.Addr(gs)
    if SW.world == w then return end
    if not SW.since or SW.sinceWorld ~= w then SW.since, SW.sinceWorld = os.clock(), w return end
    if os.clock() - SW.since < 20 then return end
    SW.world = w
    local full = ""
    pcall(function() full = OX.Lower(gs:GetFullName()) end)
    -- 2026-12-18: the automatic scan cost 266-339 ms on friends' PCs mid-match. Its job is done (the result is in memory/ROADMAP);
    -- it now runs only when the host types !swscan.
    if SW.AUTO and (full:find("hangman", 1, true) or full:find("multiteam", 1, true)) then
        local ok, err = pcall(SW.Scan, "automatic, 20 s into the match")
        if not ok then Log("split worlds scan ERROR: " .. tostring(err)) end
    end
end)

-- 2026-12-18 OG Split Worlds step 2: today's map has no giant portals at all (scan: 0 of every kind), but the game still ships the
-- old one (BP_Hangman_BigPortal). "!swportal" from the host puts a linked pair down: one ahead of you, its partner 60 m to your
-- right. "!swportal off" takes them away. A test: it logs every step so the next build knows which parts work.
SW.BIG = "/MOD_Hangman/GiantPortals/BP_Hangman_BigPortal.BP_Hangman_BigPortal_C"
SW.pair = SW.pair or {}
-- 2026-12-20 (owner: "the portal is just a 3D thing and it isn't a portal"): BP_Hangman_BigPortal is only the frame, the
-- lights and a pre-drawn see-through picture (TC_* cube textures); the old map's zone portals did the teleporting and that
-- map is gone. So the host does it: 30 times a second each player is checked against both rings; whoever passes through
-- one comes out of the other at the matching spot, facing out, with their speed turned the same way. 1 s cooldown.
SW.walk = SW.walk or { prev = {}, cool = {} }
local function V3(x, y, z) return { X = x, Y = y, Z = z } end
local function Dot(a, b) return a.X * b.X + a.Y * b.Y + a.Z * b.Z end
function SW.RingOf(a)
    local ring = nil
    pcall(function() ring = a.SM_Hangman_GiantPortal_FXring end)
    local c = nil
    pcall(function() local l = (OX.Valid(ring) and ring or a.RootComponent):K2_GetComponentLocation(); c = V3(l.X, l.Y, l.Z) end)
    if not c then return nil end
    local f, r = nil, nil
    pcall(function() local v = a:GetActorForwardVector(); f = V3(v.X, v.Y, 0) end)
    pcall(function() local v = a:GetActorRightVector(); r = V3(v.X, v.Y, 0) end)
    if not f or not r then return nil end
    -- which flat axis is the ring's thin side (its normal): from the ring's own size, once
    local nrm, rad = f, 4000
    pcall(function()
        local mn, mx = {}, {}
        ring:GetLocalBounds(mn, mx)
        if mx.X and mn.X then
            local ex, ey, ez = (mx.X - mn.X) / 2, (mx.Y - mn.Y) / 2, (mx.Z - mn.Z) / 2
            local sc = a:GetActorScale3D()
            if ex <= ey then nrm = f; rad = math.min(ey * sc.Y, ez * sc.Z) else nrm = r; rad = math.min(ex * sc.X, ez * sc.Z) end
            rad = rad * 0.92
        end
    end)
    local l = math.sqrt(nrm.X ^ 2 + nrm.Y ^ 2); nrm = V3(nrm.X / l, nrm.Y / l, 0)
    return { c = c, n = nrm, s = V3(-nrm.Y, nrm.X, 0), rad = rad, yaw = math.deg(math.atan(nrm.Y / (nrm.X ~= 0 and nrm.X or 1e-9))) + (nrm.X < 0 and 180 or 0) }
end
function SW.WalkStart()
    SW.walk.rings = {}
    for i, a in ipairs(SW.pair) do SW.walk.rings[i] = SW.RingOf(a) end
    local A, B = SW.walk.rings[1], SW.walk.rings[2]
    if not A or not B then Log("swportal walk: can't read the rings") SW.walk.on = false return end
    SW.walk.on, SW.walk.prev, SW.walk.cool = true, {}, {}
    Log(string.format("swportal walk: on - ring 1 at %.0f %.0f %.0f facing %.0f, ring 2 at %.0f %.0f %.0f facing %.0f, radius %.0f cm",
        A.c.X, A.c.Y, A.c.Z, A.yaw, B.c.X, B.c.Y, B.c.Z, B.yaw, math.min(A.rad, B.rad)))
end
function SW.Through(pawn, A, B, f, sd, up)
    local fo = -f + (f > 0 and -90 or 90)                         -- the other side of B, 90 cm out
    local to = V3(B.c.X + B.n.X * fo - B.s.X * sd, B.c.Y + B.n.Y * fo - B.s.Y * sd, B.c.Z + up)
    local turn = B.yaw - A.yaw + 180
    local rad = math.rad(turn)
    local cs, sn = math.cos(rad), math.sin(rad)
    local vel = nil
    pcall(function() local v = pawn:GetVelocity(); vel = V3(v.X * cs - v.Y * sn, v.X * sn + v.Y * cs, v.Z) end)
    pawn:K2_SetActorLocation(to, false, {}, true)
    pcall(function() if vel then pawn.CharacterMovement.Velocity = vel end end)
    local pc = nil
    pcall(function() pc = pawn.Controller end)
    if OX.Valid(pc) then
        pcall(function()
            local cr = pc:GetControlRotation()
            local nr = { Pitch = cr.Pitch, Yaw = cr.Yaw + turn, Roll = 0 }
            pc:SetControlRotation(nr)
            pcall(function() pc:ClientSetRotation(nr, false) end)
        end)
    end
    return to
end
OX.GameLoop(33, function()
    if not SW.walk.on then return end
    local A, B = SW.walk.rings and SW.walk.rings[1], SW.walk.rings and SW.walk.rings[2]
    if not A or not B or not OX.Valid(SW.pair[1]) or not OX.Valid(SW.pair[2]) then SW.walk.on = false return end
    local now = os.clock()
    for _, ps in ipairs(OX.PlayerStates()) do
        local pawn = OX.Prop(ps, "PawnPrivate")
        if OX.Valid(pawn) and not OX.Bool(OX.Prop(pawn, "bTearOff")) then
            local key = OX.Addr(pawn)
            local okl, l = pcall(function() return pawn:K2_GetActorLocation() end)
            if okl and l then
                local pos = V3(l.X, l.Y, l.Z)
                for i, R in ipairs({ A, B }) do
                    local v = V3(pos.X - R.c.X, pos.Y - R.c.Y, pos.Z - R.c.Z)
                    local f, sd, up = Dot(v, R.n), Dot(v, R.s), v.Z
                    local pk = key .. ":" .. i
                    local was = SW.walk.prev[pk]
                    SW.walk.prev[pk] = f
                    if was and (was > 0) ~= (f > 0) and math.abs(was - f) < 400 and math.sqrt(sd * sd + up * up) < R.rad
                        and now >= (SW.walk.cool[key] or 0) then
                        local okt, to = pcall(SW.Through, pawn, R, (i == 1) and B or A, f, sd, up)
                        SW.walk.cool[key] = now + 1.0
                        SW.walk.prev = {}
                        SW.walk.n = (SW.walk.n or 0) + 1
                        if SW.walk.n <= 20 then
                            Log(string.format("swportal walk: %s went through ring %d%s", OX.PSName(ps), i, okt and string.format(" -> %.0f %.0f %.0f", to.X, to.Y, to.Z) or (" FAILED: " .. tostring(to))))
                        end
                        break
                    end
                end
            end
        end
    end
end)
function SW.PortalsOff()
    SW.walk.on = false
    for _, a in ipairs(SW.pair) do pcall(function() a:K2_DestroyActor() end) end
    SW.pair = {}
end
-- 2026-12-19 (owner's first try: bus "size ?" and nothing seen; portals spawned with bIsActive empty): write what a spawned
-- actor is made of (every component: class, model asset, visible/hidden, where) and, once per class, the functions it has
-- whose names hint at opening / switching on. One-off per command, never polled.
SW.FnSaid = SW.FnSaid or {}
function SW.Dump(a, tag)
    if not OX.Valid(a) then return end
    pcall(function()
        local l = a:K2_GetActorLocation()
        Log(string.format("%s: actor %s at %.0f %.0f %.0f hidden=%s", tag, OX.ClassName(a), l.X, l.Y, l.Z, SW.V(OX.Prop(a, "bHidden"))))
    end)
    local acls = StaticFindObject("/Script/Engine.ActorComponent")
    local comps = {}
    pcall(function() comps = a:K2_GetComponentsByClass(acls) end)
    local n = 0
    local list = {}
    if type(comps) == "table" then
        for _, c in ipairs(comps) do                                                -- UE4SS hands a returned array back as a Lua table
            if not OX.Valid(c) then pcall(function() c = c:get() end) end           -- entries can still be wrapped (18:24 run: 14 entries, none printed)
            list[#list + 1] = c
        end
    else
        pcall(function() comps:ForEach(function(_, e) list[#list + 1] = e:get() end) end)
    end
    Log(tag .. ": component list is a " .. type(comps) .. " with " .. #list .. " entr" .. (#list == 1 and "y" or "ies"))
    pcall(function()
        for _, c in ipairs(list) do
            n = n + 1
            if n > 40 then break end
            if not OX.Valid(c) then goto nextc end
            local asset = ""
            pcall(function() local m = c.StaticMesh; if OX.Valid(m) then asset = " mesh=" .. m:GetFullName() end end)
            pcall(function() local m = c.SkeletalMesh or c.SkinnedAsset; if OX.Valid(m) then asset = asset .. " skel=" .. m:GetFullName() end end)
            local where = ""
            pcall(function() local w = c:K2_GetComponentLocation(); where = string.format(" at %.0f %.0f %.0f", w.X, w.Y, w.Z) end)
            Log(string.format("%s:   %s %s visible=%s hiddenInGame=%s%s%s", tag, OX.ClassName(c), OX.Str(c:GetFName()),
                SW.V(OX.Prop(c, "bVisible")), SW.V(OX.Prop(c, "bHiddenInGame")), asset, where))
            ::nextc::
        end
    end)
    Log(tag .. ": " .. n .. " component(s)")
    local cls = nil
    pcall(function() cls = a:GetClass() end)
    local key = OX.Valid(cls) and OX.ClassName(a) or nil
    if not key or SW.FnSaid[key] then return end
    SW.FnSaid[key] = true
    local names, guard = {}, 0
    while OX.Valid(cls) and guard < 12 do
        guard = guard + 1
        pcall(function()
            cls:ForEachFunction(function(fn)
                local nm = OX.Str(fn:GetFName())
                local low = OX.Lower(nm)
                if low:find("open") or low:find("activ") or low:find("gate") or low:find("enable") or low:find("portal") or low:find("start") or low:find("visib") then
                    names[#names + 1] = nm
                end
            end)
        end)
        local sup = nil
        pcall(function() sup = cls:GetSuperStruct() end)
        cls = sup
    end
    Log(tag .. ": functions of " .. key .. " and its parents: " .. (#names > 0 and table.concat(names, ", ") or "(none found)"))
end
-- 2026-12-19 (first !swportal: spawned, linked, never opened). The giant portal class has PortalOpen,
-- "On Zone Portal Gate Opened" and UpdatePortalWithDestination. Write what each takes; call the ones that take
-- nothing (a call with missing inputs is not risked), gate event first, then PortalOpen.
SW.OPEN_FNS = { "UpdatePortalWithDestination", "On Zone Portal Gate Opened", "PortalOpen" }
function SW.OpenPortal(a, i)
    if not OX.Valid(a) then return end
    local cls = nil
    pcall(function() cls = a:GetClass() end)
    if not OX.Valid(cls) then return end
    local found = {}
    pcall(function()
        cls:ForEachFunction(function(fn)
            local nm = OX.Str(fn:GetFName())
            for _, want in ipairs(SW.OPEN_FNS) do
                if nm == want then
                    -- 18:24 run: a Blueprint function lists its own working values (CallFunc_*, Temp_*, K2Node_*) next to
                    -- its inputs, so PortalOpen looked like it needed 16 inputs. Only real inputs count now.
                    local params = {}
                    pcall(function()
                        fn:ForEachProperty(function(pr)
                            local pn = OX.Str(pr:GetFName())
                            local isParm = nil
                            pcall(function() isParm = pr:HasAnyPropertyFlags(0x80) end)        -- CPF_Parm
                            if isParm == nil then
                                isParm = not (pn:find("^CallFunc_") or pn:find("^Temp_") or pn:find("^K2Node_") or pn:find("^Local"))
                            end
                            if isParm then
                                local cn = "?"
                                pcall(function() cn = OX.Str(pr:GetClass():GetFName()) end)
                                params[#params + 1] = pn .. ":" .. cn
                            end
                        end)
                    end)
                    found[want] = params
                end
            end
        end)
    end)
    for _, want in ipairs(SW.OPEN_FNS) do
        local params = found[want]
        if not params then
            Log("swportal " .. i .. ": " .. want .. " not on this class")
        elseif want == "On Zone Portal Gate Opened" and #params == 3 then
            local ok, e = pcall(function()
                local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
                local t = gps:GetTimeSeconds(a)
                a[want](a, a.Portal, t, t + 2.0)
            end)
            Log("swportal " .. i .. ": called " .. want .. " (its portal, now, now+2 s) -> " .. (ok and "ok" or ("failed: " .. tostring(e))))
        elseif #params > 0 then
            Log("swportal " .. i .. ": " .. want .. " takes " .. table.concat(params, ", ") .. " - not called")
        else
            local ok, e = pcall(function() a[want](a) end)
            Log("swportal " .. i .. ": called " .. want .. " -> " .. (ok and "ok" or ("failed: " .. tostring(e))))
        end
    end
end
function SW.PortalTest()
    SW.PortalsOff()
    local gs, pawn = OX.GetGameState(), nil
    pcall(function() pawn = OX.LocalPC().Pawn end)
    if not OX.Valid(pawn) then return "no body (spawn first)" end
    local cls = FindOrLoad(SW.BIG)
    if not cls then return "giant portal class not found" end
    local l, yaw = pawn:K2_GetActorLocation(), pawn:K2_GetActorRotation().Yaw
    local rad = math.rad(yaw)
    local fx, fy, rx, ry = math.cos(rad), math.sin(rad), -math.sin(rad), math.cos(rad)
    local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local function quat(y) local h = math.rad(y) / 2; return { X = 0, Y = 0, Z = math.sin(h), W = math.cos(h) } end
    local spots = { { x = l.X + fx * 2500, y = l.Y + fy * 2500, z = l.Z - 90, yaw = yaw + 180 },
                    { x = l.X + rx * 6000, y = l.Y + ry * 6000, z = l.Z - 90, yaw = yaw } }
    for i, sp in ipairs(spots) do
        local at = { Rotation = quat(sp.yaw), Translation = { X = sp.x, Y = sp.y, Z = sp.z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
        local ok, a = pcall(function() return gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0) end)
        if not ok or not OX.Valid(a) then Log("swportal: portal " .. i .. " refused: " .. tostring(a)) return "spawn refused" end
        pcall(function() a.bActivateOnBeginPlay = true end)
        pcall(function() a:SetReplicates(true) end)
        BRX.ForAll(a)
        pcall(function() gps:FinishSpawningActor(a, at, 0) end)
        SW.pair[i] = a
    end
    local A, B = SW.pair[1], SW.pair[2]
    local function link(x, y, tag)
        local how = "no"
        if pcall(function() x.TargetPortal = y end) then how = "direct" end
        local back = "?"
        pcall(function() back = tostring(x.TargetPortal) end)
        Log("swportal: " .. tag .. " link set=" .. how .. " reads back " .. back)
    end
    link(A, B, "A->B"); link(B, A, "B->A")
    for i, a in ipairs(SW.pair) do
        pcall(function() a:Activate() end)
        local bits = {}
        for _, k in ipairs({ "bIsActive", "Portal", "PortalClass", "PortalSkinClass", "RootPrimitive", "bScalePortal" }) do
            bits[#bits + 1] = k .. "=" .. SW.V(OX.Prop(a, k))
        end
        local ext = "?"
        pcall(function() local o, e = {}, {}; a:GetActorBounds(false, o, e); ext = SW.V(e) end)
        Log("swportal: portal " .. i .. " " .. table.concat(bits, " ") .. " size " .. ext)
    end
    for i, a in ipairs(SW.pair) do pcall(SW.Dump, a, "swportal " .. i) end
    for i, a in ipairs(SW.pair) do pcall(SW.OpenPortal, a, i) end
    pcall(SW.WalkStart)
    OX.Later(3000, function()
        for i, a in ipairs(SW.pair) do
            if OX.Valid(a) then Log("swportal: 3 s later portal " .. i .. " active=" .. SW.V(OX.Prop(a, "bIsActive")) .. " Portal=" .. SW.V(OX.Prop(a, "Portal"))) end
        end
    end)
    return "giant portal pair placed: one ahead, its partner 60 m to your right (!swportal off removes them)"
end

-- "!swbus": the old sky bus (BP_Ship) flown by us. The old map's bus paths were straight, flat lines of 380-490 m flown in
-- 60 s (TotalShipMovementTime). This test flies one 450 m line through the spot 40 m above you, starting 225 m behind you.
SW.SHIP = "/MOD_Hangman/Ship/BP_Ship.BP_Ship_C"
function SW.BusOff() if OX.Valid(SW.bus) then pcall(function() SW.bus:K2_DestroyActor() end) end SW.bus = nil end
function SW.BusTest()
    SW.BusOff()
    local gs, pawn = OX.GetGameState(), nil
    pcall(function() pawn = OX.LocalPC().Pawn end)
    if not OX.Valid(pawn) then return "no body (spawn first)" end
    local cls = FindOrLoad(SW.SHIP)
    if not cls then return "bus class not found" end
    local l, yaw = pawn:K2_GetActorLocation(), pawn:K2_GetActorRotation().Yaw
    local rad, len, secs = math.rad(yaw), 45000, 60
    local fx, fy = math.cos(rad), math.sin(rad)
    local sx, sy, z = l.X - fx * len / 2, l.Y - fy * len / 2, l.Z + 4000
    local h = rad / 2
    local at = { Rotation = { X = 0, Y = 0, Z = math.sin(h), W = math.cos(h) }, Translation = { X = sx, Y = sy, Z = z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local ok, a = pcall(function() return gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0) end)
    if not ok or not OX.Valid(a) then Log("swbus: refused: " .. tostring(a)) return "spawn refused" end
    pcall(function() a:SetReplicates(true) end)
    BRX.ForAll(a)
    pcall(function() a:SetReplicateMovement(true) end)
    pcall(function() gps:FinishSpawningActor(a, at, 0) end)
    SW.bus = a
    local ext = "?"
    pcall(function() local o, e = {}, {}; a:GetActorBounds(false, o, e); ext = SW.V(e) end)
    Log("swbus: bus spawned, size " .. ext .. " flying " .. len .. " units in " .. secs .. " s")
    pcall(SW.Dump, a, "swbus")
    local t0 = os.clock()
    local function step()
        if not OX.Valid(SW.bus) or SW.bus ~= a then return end
        local f = (os.clock() - t0) / secs
        if f >= 1 then Log("swbus: flight over"); SW.BusOff() return end
        pcall(function() a:K2_SetActorLocation({ X = sx + fx * len * f, Y = sy + fy * len * f, Z = z }, false, {}, true) end)
        OX.Later(33, step)
    end
    OX.Later(33, step)
    return "bus flying over you for 60 s (!swbus off removes it)"
end

--------------------------------------------------------------------------------
-- PARTY MODES (2026-12-26, owner: "more gamemodes"): !mode <name> puts extra rules on top of whatever the host is playing. Only the host's
-- game does the work and only with calls that already ran in live matches (effects, heal, plates, kill, moving a body), so friends with
-- and without OX can play. These matches give no ranked points: MatchReporter reads OX_PARTY (host) or the "!oxparty" line (friends).
--------------------------------------------------------------------------------
BRX.PM = { PER = 6, FUSE = 25, SWAP = 30, SPIN = 40, SPINLEN = 15, TOUCH = 300 }
BRX.PM.ORDER = { "juggernaut", "potato", "switch", "roulette", "vampire", "supervampire", "bounty" }
BRX.PM.FAST = "/MOD_Hangman/Events/TimeBubble/GE_ZoneEvent_TimeBubble.GE_ZoneEvent_TimeBubble_C"
BRX.PM.SPINS = {
    { name = "TURBO", what = "everybody moves, shoots and reloads faster", ge = BRX.PM.FAST },
    { name = "DOUBLE DAMAGE", what = "every hit hurts twice as much", ge = "/MOD_Hangman/Events/ExtraDamage/GE_ZoneEvent_ExtraDamage.GE_ZoneEvent_ExtraDamage_C" },
    { name = "ICE", what = "the floor is slippery", ge = "/Game/GameplayAbilities/GameplayEffects/Movement/GE_IceMovement_Base.GE_IceMovement_Base_C" },
    { name = "NO PORTALS", what = "portals are down", ge = "/MOD_Hangman/Events/EMP/GE_ZoneEvent_EMP.GE_ZoneEvent_EMP_C" },
    { name = "BOUNCE", what = "everybody gets thrown into the air", jump = 5 },
    { name = "MEDIC", what = "everybody is healed", heal = true },
}
function BRX.PM.From(actor, depth)                          -- actor -> its player (same way as MatchReporter's PSFromActor)
    if depth > 4 or not OX.Valid(actor) then return nil end
    if OX.Lower(OX.ClassName(actor)):find("playerstate", 1, true) then return actor end
    local ps = OX.Prop(actor, "PlayerState")
    if OX.Valid(ps) then return ps end
    local c = OX.Prop(actor, "Controller")
    ps = OX.Valid(c) and OX.Prop(c, "PlayerState") or nil
    if OX.Valid(ps) then return ps end
    for _, up in ipairs({ OX.Prop(actor, "Instigator") or false, OX.Call(actor, "GetOwner") or false }) do
        if up and OX.Valid(up) and OX.Addr(up) ~= OX.Addr(actor) then
            local f = BRX.PM.From(up, depth + 1)
            if f then return f end
        end
    end
end
function BRX.PM.Killer(hc)
    if not OX.Valid(hc) then return nil end
    local asl, ctx = StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary"), nil
    pcall(function() ctx = hc.DeathInfo.ContextHandle end)
    if ctx ~= nil and OX.Valid(asl) then
        for _, fn in ipairs({ "EffectContextGetOriginalInstigatorActor", "EffectContextGetInstigatorActor", "EffectContextGetEffectCauser" }) do
            local a = nil
            pcall(function() a = asl[fn](asl, ctx) end)
            local ps = BRX.PM.From(a, 0)
            if ps then return ps end
        end
    end
    return BRX.PM.From(OX.Call(hc, "GetLastDamagedBy"), 0)
end
function BRX.PM.Add(ps, n)
    local P = BRX.PM
    local k = OX.Addr(ps)
    local s = P.score[k] or { n = 0 }
    s.n, s.name = s.n + n, OX.PSName(ps)
    P.score[k] = s
    if P.goal and s.n >= P.goal and not P.over then P.over = s.name .. " wins " .. P.def.title .. " with " .. s.n .. " points!" end
end
function BRX.PM.Top(max)                                    -- pure: "1. Amy 5  2. Bob 3"
    local l = {}
    for _, s in pairs(BRX.PM.score or {}) do l[#l + 1] = s end
    table.sort(l, function(a, b) if a.n ~= b.n then return a.n > b.n end return a.name < b.name end)
    local out = {}
    for i = 1, math.min(max or 5, #l) do out[i] = i .. ". " .. l[i].name .. " " .. l[i].n end
    return #out > 0 and table.concat(out, "  ") or "no points yet", l
end
-- 2026-12-29 (owner, Takedown: "we don't get hp back in vampire mode"): the heal grenade's effect reads its amount from the grenade's
-- own table, which is only there when that grenade is in the match. So the host sets the health itself, as BRX.Pay does with money.
-- Idea (attribute set + OnRep + ForceNetUpdate) from Splitgate Reborn, MIT, (c) 2026 Daniel Klingel.
function BRX.PM.Full(ps)                                    -- true = health is full now
    local pawn = OX.Prop(ps, "PawnPrivate")
    local had = HealthOf(ps)
    if not BRX.Alive(pawn) or not had or had <= 0 then return false end      -- never bring a dying character back
    if BRX.Healthy(ps) then Log("party: " .. OX.PSName(ps) .. " had full health already") return true end
    local ok, err = pcall(function()
        local set = pawn.HealthComponent.HealthAttributeSet
        local max, base = tonumber(set.MaxHealth.CurrentValue), tonumber(set.Health.BaseValue)
        if not max or max <= 0 or max > 100000 then error("no full health known") end
        set.Health.BaseValue, set.Health.CurrentValue = max, max
        pcall(function() set:OnRep_Health({ BaseValue = base, CurrentValue = had }) end)      -- the host's own health bar
        pcall(function() ps:ForceNetUpdate() end)
        pcall(function() pawn:ForceNetUpdate() end)
    end)
    local name, world = OX.PSName(ps), OX.Addr(OX.GetGameState())
    Log(string.format("party: heal %s %.0f -> %s%s", name, had, tostring(HealthOf(ps)), ok and "" or " (" .. tostring(err) .. ")"))
    OX.Later(1000, function()                               -- did the game keep it?
        if OX.Addr(OX.GetGameState()) == world and OX.Valid(ps) then Log("party: " .. name .. " a second later: " .. tostring(HealthOf(ps))) end
    end)
    return ok and BRX.Healthy(ps)
end
function BRX.PM.Heal(ps, plates)
    if not BRX.PM.Full(ps) then for _ = 1, 6 do if BRX.Healthy(ps) or not BRX.Effect(ps, BRX.EFFECT.heal[1], true) then break end end end
    for _ = 1, plates or 0 do
        local _, _, a = BRX.Shield(ps)
        if not a or a ~= a or a >= 0.999 or not BRX.Effect(ps, BRX.EFFECT.shield[1], true) then break end
        local _, _, b = BRX.Shield(ps)
        if not b or b <= a then break end                   -- a mode without shields
    end
end
function BRX.PM.Any(not_)                                   -- somebody alive, real players first
    local people, bots = {}, {}
    for _, e in ipairs(BRX.PM.live) do
        if e.k ~= not_ then table.insert(OX.PSIsBot(e.ps) and bots or people, e) end
    end
    local l = #people > 0 and people or bots
    return l[1] and l[math.random(#l)] or nil
end
function BRX.PM.Is(k) for _, e in ipairs(BRX.PM.live) do if e.k == k then return e end end end
function BRX.PM.At(e)
    local x, y, z = nil, nil, nil
    pcall(function() local l = e.pawn:K2_GetActorLocation(); x, y, z = l.X, l.Y, l.Z end)
    if x and y and z then return x, y, z end
end
-- 2026-12-29 (owner: one player was teleported, another was not): pairs left one player standing with an odd number, and when a partner died in
-- between, the other stayed too. Now everybody takes the next one's place in one big random circle, and who didn't arrive is moved again.
-- 2026-12-29 (owner: "setting the time adjustable, so switch can be 10 seconds"): !mode switch 10s, or !mode 10s while it runs
BRX.PM.TIMES = { switch = { 30, 8, 300, "everybody switches every %d seconds" }, potato = { 25, 8, 120, "a bomb takes %d seconds" }, roulette = { 40, 15, 300, "the wheel turns every %d seconds" },
    supervampire = { 45, 15, 300, "a kill every %d seconds or you die" } }
BRX.PM.secs = {}
function BRX.PM.Secs(name) return BRX.PM.secs[name] or BRX.PM.TIMES[name][1] end
function BRX.PM.About(name)                                 -- pure: the mode's text with the time that is really set
    local T, a = BRX.PM.TIMES[name], BRX.PM.MODES[name].about
    if not T then return a end
    a = a:gsub("[Ee]very " .. T[1] .. " seconds", function(m) return m:sub(1, 6) .. BRX.PM.Secs(name) .. " seconds" end)
    if name == "potato" then a = a .. " A bomb takes " .. BRX.PM.Secs(name) .. " seconds." end
    return a
end
function BRX.PM.SetTime(name, n)                            -- true = set
    local T = BRX.PM.TIMES[name]
    if not T then Say("Only switch, potato, roulette and supervampire have a time, for example !mode switch 10s") return false end
    local v = math.max(T[2], math.min(T[3], n))
    BRX.PM.secs[name] = v
    if v ~= n then Say("The time for " .. name .. " can be " .. T[2] .. " to " .. T[3] .. " seconds, so it is " .. v) end
    return true
end
function BRX.PM.Circle(live)
    local l, q = {}, {}
    for _, e in ipairs(live) do
        local x, y, z = BRX.PM.At(e)
        if x and not Falling[e.k] then table.insert(l, math.random(#l + 1), { k = e.k, x = x, y = y, z = z }) end
    end
    if #l < 2 then return q end
    for i, a in ipairs(l) do
        local b = l[i % #l + 1]
        q[i] = { k = a.k, from = { a.x, a.y, a.z }, to = { b.x, b.y, b.z } }
    end
    return q
end
function BRX.PM.Move(m, hard)                               -- hard: also tells the player's own game
    local e = BRX.PM.Is(m.k)
    if not e or not BRX.Alive(e.pawn) then return false end
    m.pawn = OX.Addr(e.pawn)
    local at = { X = m.to[1], Y = m.to[2], Z = m.to[3] + 20 }      -- a little higher: the two bodies aren't equally tall
    local ok = pcall(function() e.pawn:K2_SetActorLocation(at, false, {}, true) end)
    if hard and not OX.PSIsBot(e.ps) then
        pcall(function()
            local c = e.pawn.Controller
            c:ClientSetLocation(at, c:GetControlRotation())
        end)
    end
    return ok
end
function BRX.PM.Moved(R)                                    -- who is still where they were?
    local n, again, left = 0, {}, {}
    for _, m in ipairs(R.moved or {}) do
        local e = BRX.PM.Is(m.k)
        if e and OX.Addr(e.pawn) == m.pawn then
            local x, y, z = BRX.PM.At(e)
            local function far(p) return math.sqrt((p[1] - x) ^ 2 + (p[2] - y) ^ 2 + (p[3] - z) ^ 2) end
            -- in a portal at that moment, the game puts them at the portal's exit instead (owner, 2026-12-29): far from both places
            if x and (far(m.to) > 1500 or far(m.to) > 600 and far(m.from) < far(m.to)) then left[#left + 1] = m; again[#again + 1] = OX.PSName(e.ps); BRX.PM.Move(m, true) else n = n + 1 end
        end
    end
    Log("party: switch moved " .. n .. (#again > 0 and ", pushed again: " .. table.concat(again, ", ") or ""))
    R.tries, R.moved = (R.tries or 0) + 1, left
    return #left > 0 and R.tries < 3
end
BRX.PM.MODES = {
    juggernaut = { title = "JUGGERNAUT", min = 2, about = "One player is the Juggernaut: faster and healed with every kill. Kill the Juggernaut to become it. Juggernaut's kill = 2 points, killing the Juggernaut = 3.",
        crown = function(R, e)
            R.who = e.k
            BRX.PM.Heal(e.ps, 8)
            Say(OX.PSName(e.ps) .. " is the JUGGERNAUT - take them down!")
        end,
        kill = function(R, D, killer, victim, vk)
            local kk = killer and OX.Addr(killer) or nil
            if kk == vk then kk = nil end
            if vk == R.who then
                R.who = nil
                local e = kk and BRX.PM.Is(kk)
                if kk then BRX.PM.Add(killer, 3) end
                if e then D.crown(R, e) end                 -- else: the next pass picks somebody
            elseif kk and kk == R.who then BRX.PM.Add(killer, 2); BRX.PM.Heal(killer, 2) end
        end,
        tick = function(R, D, now)
            if R.who and BRX.PM.Is(R.who) then R.gone = nil return end
            R.gone = R.gone or now
            if now - R.gone < 3 then return end
            local e = BRX.PM.Any()
            if e then R.gone = nil; D.crown(R, e) end
        end,
        ge = function(R, k) return k == R.who and BRX.PM.FAST or nil end },
    potato = { title = "HOT POTATO", min = 2, about = "One player carries a bomb. Touch somebody to pass it on before it blows up. Everybody who survives a bomb gets 1 point.",
        give = function(R, e, now, first)
            local old = R.who
            R.who, R.from, R.since = e.k, old, now
            if first then R.till, R.said = now + BRX.PM.Secs("potato"), nil else R.till = math.max(R.till, now + 5) end
            Say(string.format("%s has the BOMB! %d seconds - touch somebody to pass it on", OX.PSName(e.ps), math.ceil(R.till - now)))
        end,
        kill = function(R, D, killer, victim, vk)
            if vk ~= R.who then return end
            local e = killer and OX.Addr(killer) ~= vk and BRX.PM.Is(OX.Addr(killer)) or nil
            if e then D.give(R, e, BRX.PM.t) else R.who, R.next = nil, BRX.PM.t + 3 end
        end,
        tick = function(R, D, now)
            if not R.who then
                if now < (R.next or 0) then return end
                local e = #BRX.PM.live >= 2 and BRX.PM.Any(R.last) or nil
                if e then R.from = nil; D.give(R, e, now, true) end
                return
            end
            local me = BRX.PM.Is(R.who)
            if not me then R.who, R.next = nil, now + 3 return end      -- left, or gone without a killer
            if now >= R.till then
                Say("BOOM! " .. OX.PSName(me.ps) .. " blew up. Everybody else gets a point")
                R.last, R.who, R.next = R.who, nil, now + 6
                for _, e in ipairs(BRX.PM.live) do if e.k ~= me.k then BRX.PM.Add(e.ps, 1) end end
                BRX.Kill(me.ps, true)
                return
            end
            if R.till - now <= 10 and R.said ~= R.till then R.said = R.till; BRX.Tell(me.ps, OX.PSName(me.ps) .. ": the bomb blows up in " .. math.ceil(R.till - now) .. "!", 3) end
            if now - R.since < 1.5 then return end           -- no ping-pong while two people stand together
            local x, y, z = BRX.PM.At(me)
            if not x then return end
            for _, e in ipairs(BRX.PM.live) do
                if e.k ~= me.k and (e.k ~= R.from or now - R.since > 4) then
                    local a, b, c = BRX.PM.At(e)
                    if a and (a - x) ^ 2 + (b - y) ^ 2 + (c - z) ^ 2 < BRX.PM.TOUCH ^ 2 then D.give(R, e, now) return end
                end
            end
        end },
    switch = { title = "SWITCHEROO", min = 2, kills = 1, about = "Every 30 seconds everybody trades places with somebody else. A kill = 1 point.",
        tick = function(R, D, now)
            R.at = R.at or now + BRX.PM.Secs("switch")
            if R.q then                                       -- a few per pass: no hitch with 25 players
                for _ = 1, 12 do                              -- was one pair per pass: with 10 players the last went a second late (owner)
                    local m = table.remove(R.q)
                    if not m then R.q = nil break end
                    if BRX.PM.Move(m, true) then R.moved[#R.moved + 1] = m end
                end
                if not R.q then R.checkAt, R.tries = now + 0.7, 0 end
                return
            end
            if R.checkAt and now >= R.checkAt then R.checkAt = BRX.PM.Moved(R) and now + 0.7 or nil end
            if now >= R.at - 5 and not R.said then R.said = true; Say("SWITCHEROO in 5 seconds!") end
            if now < R.at then return end
            R.at, R.said, R.moved = now + BRX.PM.Secs("switch"), nil, {}
            R.q = BRX.PM.Circle(BRX.PM.live)
        end },
    roulette = { title = "ROULETTE", min = 1, kills = 1, about = "Every 40 seconds the wheel picks something for everybody, for 15 seconds: turbo, double damage, ice, no portals, bounce or a heal. A kill = 1 point.",
        tick = function(R, D, now)
            R.at = R.at or now + 5
            if R.on and now >= R.till then R.on = nil end
            if now >= R.at then
                local i = math.random(#BRX.PM.SPINS - 1)
                if i >= (R.last or 99) then i = i + 1 end     -- never the same twice in a row
                R.last, R.on, R.till, R.at, R.jumpAt, R.healed = i, BRX.PM.SPINS[i], now + math.min(BRX.PM.SPINLEN, BRX.PM.Secs("roulette") - 5), now + BRX.PM.Secs("roulette"), now, {}
                Say("ROULETTE: " .. R.on.name .. " - " .. R.on.what)
            end
            local on = R.on
            if on and on.jump and now >= R.jumpAt then
                R.jumpAt = now + on.jump
                for _, e in ipairs(BRX.PM.live) do pcall(BRX.EFFECT.jump.run, e.ps, e.pawn, 3) end
            elseif on and on.heal then
                local n = 0
                for _, e in ipairs(BRX.PM.live) do
                    if n < 3 and not R.healed[e.k] then R.healed[e.k] = true; n = n + 1; BRX.PM.Heal(e.ps, 2) end
                end
            end
        end,
        ge = function(R) return R.on and R.on.ge or nil end },
    vampire = { title = "VAMPIRE", min = 1, kills = 1, about = "Every kill heals you to full and gives back shield. A kill = 1 point.",
        kill = function(R, D, killer, victim, vk) if killer and OX.Addr(killer) ~= vk then BRX.PM.Heal(killer, 3) end end },
    -- 2027-01-02 (owner): "jump boosted, speed boosted, regen boosted, still healed to full, the longer the streak the more" + "the streak goes up
    -- exponentially, and who gets no kill within the time is eliminated".
    supervampire = { title = "SUPER VAMPIRE", min = 2, about = "A kill every 45 seconds or you die! Everybody is faster, jumps higher and heals quicker, and every kill heals you to full. Each kill in a row grows your boost more than the last. Kills in a row give 1, 2, 4, 8, 16 points.",
        kill = function(R, D, killer, victim, vk)
            local S = BRX.PM.SV
            S.Init(R)
            local had, bled = R.run[vk] or 0, R.bled[vk]
            R.run[vk], R.bled[vk] = 0, nil
            if had >= 3 then Say("The streak of " .. had .. " by " .. OX.PSName(victim) .. " is over") end
            if bled or not killer or OX.Addr(killer) == vk then return end      -- out of time: nobody's kill
            local k = OX.Addr(killer)
            local n = (R.run[k] or 0) + 1
            R.run[k], R.till[k], R.warn[k] = n, BRX.PM.t + BRX.PM.Secs("supervampire"), nil
            BRX.PM.Add(killer, S.Points(n))
            BRX.PM.Heal(killer, 3)
            if n == 3 or n == 5 or n >= 8 and n % 4 == 0 then Say(OX.PSName(killer) .. " is on a streak of " .. n .. " - stop them!") end
        end,
        tick = function(R, D, now) BRX.PM.SV.Tick(R, now) end,
        stop = function(R) for _, e in ipairs(BRX.PM.live) do pcall(BRX.PM.SV.Hold, R, e, nil) end end },
    bounty = { title = "BOUNTY", min = 2, kills = 1, about = "Three kills without dying put a bounty on your head. It grows with every kill, and whoever takes you down gets it. A kill = 1 point.",
        kill = function(R, D, killer, victim, vk)
            R.run = R.run or {}
            local had = R.run[vk] or 0
            R.run[vk] = 0
            if not killer or OX.Addr(killer) == vk then if had >= 3 then Say("The bounty on " .. OX.PSName(victim) .. " is gone") end return end
            local k = OX.Addr(killer)
            R.run[k] = (R.run[k] or 0) + 1
            if had >= 3 then BRX.PM.Add(killer, had); Say(OX.PSName(killer) .. " collected the bounty on " .. OX.PSName(victim) .. ": +" .. had) end
            if R.run[k] >= 3 then Say(OX.PSName(killer) .. " is worth " .. R.run[k] .. " points - go get them!") end
        end },
}
-- SUPER VAMPIRE's own parts. Speed, jump and regen are the game's own attributes (Adrenaline Rush in OXFactions writes the same ones): the game
-- sends them to every player itself, so friends without OX have the boost too.
BRX.PM.SV = { GROW = 1.35, WARN = { 10, 7, 4, 2 } }
function BRX.PM.SV.Points(n) return math.floor(2 ^ math.min(4, math.max(0, n - 1))) end      -- pure: 1, 2, 4, 8, 16, 16 ...
function BRX.PM.SV.Boost(n)                                 -- pure: times the normal value; the caps keep it playable
    local g = BRX.PM.SV.GROW ^ n
    return { MaxSpeedModifier = 1 + math.min(0.9, 0.10 * g), JumpZVelocityMultiplier = 1 + math.min(1.25, 0.15 * g),
        HealthRegenRate = math.min(10, 1.5 * g), HealthRegenDelay = math.max(0.15, 0.7 / g) }
end
function BRX.PM.SV.Init(R)
    if R.till then return end
    R.run, R.till, R.warn, R.bled, R.body, R.sets, R.base = {}, {}, {}, {}, {}, {}, {}
end
function BRX.PM.SV.Sets(R, e)                               -- the two attribute sets of this body; looked for at most 5 times a life
    local S, pawn = BRX.PM.SV, OX.Addr(e.pawn)
    local c = R.sets[e.k]
    if not c or c.pawn ~= pawn then c = { pawn = pawn, tries = 0 }; R.sets[e.k] = c end
    if not OX.Valid(c.health) then pcall(function() c.health = e.pawn.HealthComponent.HealthAttributeSet end) end
    if not OX.Valid(c.move) and c.tries < 5 then
        c.tries = c.tries + 1
        if not OX.Valid(S.asl) then S.asl = StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary") end
        pcall(function()
            local asc = S.asl:GetAbilitySystemComponent(e.pawn)
            OX.EachObj(OX.Prop(asc, "SpawnedAttributes"), function(a) if OX.ClassName(a):find("MovementAttributeSet", 1, true) then c.move = a end end)
        end)
        if not OX.Valid(c.move) and c.tries == 5 and not S.said then S.said = true; Log("party: no speed and jump values found on " .. OX.PSName(e.ps)) end
    end
    return c
end
function BRX.PM.SV.Hold(R, e, n)                            -- keeps this body's values at its streak; n = nil puts the normal ones back
    if not R.sets then return 0 end
    local c, want, wrote = BRX.PM.SV.Sets(R, e), n and BRX.PM.SV.Boost(n) or nil, {}
    for _, a in ipairs({ { c.move, "MaxSpeedModifier" }, { c.move, "JumpZVelocityMultiplier" }, { c.health, "HealthRegenRate" }, { c.health, "HealthRegenDelay" } }) do
        local set, name = a[1], a[2]
        if OX.Valid(set) then
            local cur, id = nil, OX.Addr(set) .. name
            pcall(function() cur = tonumber(set[name].CurrentValue) end)
            if cur and not R.base[id] and want and cur > 0 and cur < 1000 then R.base[id] = cur end
            local base = R.base[id]
            local v = base and (want and base * want[name] or base)
            if cur and v and math.abs(cur - v) > 0.001 * v then
                pcall(function() set[name].BaseValue, set[name].CurrentValue = v, v end)
                wrote[#wrote + 1] = string.format("%s %.2f->%.2f", name, cur, v)
            end
        end
    end
    if #wrote > 0 then
        pcall(function() e.ps:ForceNetUpdate() end)
        pcall(function() e.pawn:ForceNetUpdate() end)
        R.logs = (R.logs or 0) + 1
        if R.logs <= 40 then Log("party: boost " .. OX.PSName(e.ps) .. " streak " .. tostring(n) .. ": " .. table.concat(wrote, ", ")) end
    end
    return #wrote
end
function BRX.PM.SV.Enemy(e)                                 -- is anybody else alive this player could still get?
    local mine, teams, other = OX.PSTeam(e.ps), false, false
    for _, o in ipairs(BRX.PM.live) do
        if o.k ~= e.k and not o.out then
            other = true
            if OX.PSTeam(o.ps) ~= mine then return true end
        end
    end
    if not other then return false end                      -- FFA can have everybody on one number: then everybody else is an enemy
    for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do
        local t = OX.PSTeam(ps)
        if t ~= mine and t ~= 254 and t ~= 255 then teams = true end
    end
    return not teams
end
function BRX.PM.SV.Warn(e, left)                            -- a red pulse, also on the screen of a player without OX
    if OX.PSIsBot(e.ps) then return end
    if BRX.Mine(e.ps) then BRX.PartyFlash({ 0.9, 0, 0, 0.35, 0.8 }) return end
    pcall(function() OX.Prop(e.ps, "Owner"):ClientSetCameraFade(true, { B = 0, G = 0, R = 230, A = 255 }, { X = 0.35, Y = 0.0 }, 0.8, false, false) end)
end
function BRX.PM.SV.Tick(R, now)
    local P, S = BRX.PM, BRX.PM.SV
    S.Init(R)
    local secs, gap = P.Secs("supervampire"), now - (R.seen or now)
    R.seen, R.beat = now, (R.beat or 0) + 1
    if gap > 1.5 then for k, t in pairs(R.till) do R.till[k] = t + gap end end      -- nobody to fight for a while: that time doesn't count
    local out, names = 0, {}
    for i, e in ipairs(P.live) do
        local k, body = e.k, OX.Addr(e.pawn)
        if R.body[k] ~= body then R.body[k], R.run[k], R.till[k], R.warn[k], R.bled[k] = body, 0, now + 2 * secs, nil, nil end      -- a new life starts with twice the time
        if (i + R.beat) % 2 == 0 then S.Hold(R, e, R.run[k] or 0) end      -- everybody twice a second
        local left = R.till[k] - now
        if left <= 0 then
            if not S.Enemy(e) then R.till[k], R.warn[k] = now + secs, nil      -- the last team standing is never killed by the clock
            elseif out < 2 then
                out, e.out, R.bled[k], R.till[k] = out + 1, true, true, now + 10
                names[#names + 1] = OX.PSName(e.ps)
                BRX.Kill(e.ps, true)
            end
        else
            for w, at in ipairs(S.WARN) do
                if left <= at and (R.warn[k] or 0) < w and left > (S.WARN[w + 1] or 0) then R.warn[k] = w; S.Warn(e, left) end
            end
        end
    end
    if #names > 0 then Say("Out of blood: " .. table.concat(names, ", ")) end
end
function BRX.PM.KillsOf(ps)                                 -- the kill counter the game sends to everybody (same as OXSpectate)
    local n = nil
    pcall(function()
        ps.ReplicatedStatsContainer.Items:ForEach(function(_, e)
            local item = e:get()
            local tag = OX.Str(item.ID.TagName)
            if tag:match("%.Kills$") and not tag:find("Team", 1, true) then n = tonumber(item.Value) or n end
        end)
    end)
    return n
end
function BRX.PM.SV.Mine(B, H, me, now)                      -- your own clock on your own screen: { left, streak }; nil = not running
    local P, body = BRX.PM, OX.Prop(me, "PawnPrivate")
    if not BRX.Alive(body) or InPreGame() then H.sv = nil return nil end
    if P.def and P.name == "supervampire" and OX.IsHost() then
        local R, k = P.run, OX.Addr(me)
        return R.till and R.till[k] and { R.till[k] - P.t, R.run[k] or 0 } or nil
    end
    if not B.secs then return nil end                       -- a guest who didn't hear the start doesn't know the time
    local V, a = H.sv, OX.Addr(body)
    if not V or V.body ~= a then V = { body = a, till = now + 2 * B.secs, n = 0, kills = P.KillsOf(me), at = now + 0.5 }; H.sv = V end
    if now >= V.at then
        V.at = now + 0.5
        local n = P.KillsOf(me)
        if n and V.kills and n > V.kills then V.n, V.till = V.n + n - V.kills, now + B.secs end
        V.kills = n or V.kills
    end
    return { V.till - now, V.n }
end
function BRX.PM.Effects(max)                                -- brings everybody's effect in line with the mode, a few per pass
    local P, n = BRX.PM, 0
    for k, f in pairs(P.fx) do                              -- first off: a dead body took its effect with it
        local e = P.Is(k)
        if not e or OX.Addr(e.pawn) ~= f.pawn then P.fx[k] = nil
        elseif n < max and (P.stop or P.def.ge(P.run, k)) ~= f.ge then BRX.Effect(e.ps, f.ge, false); P.fx[k] = nil; n = n + 1 end
    end
    if P.stop then return end
    for _, e in ipairs(P.live) do
        local ge = P.def.ge(P.run, e.k)
        if ge and not P.fx[e.k] and n < max then
            n = n + 1
            local ok, err = BRX.Effect(e.ps, ge, true)
            if ok ~= nil then P.fx[e.k] = { ge = ge, pawn = OX.Addr(e.pawn) } end
            if err and not P.said[ge] then P.said[ge] = true; Log("party: effect failed: " .. tostring(err) .. " " .. ge) end
        end
    end
end
function BRX.PM.Look(gs)                                    -- who is alive, and who just died
    local P, dead = BRX.PM, {}
    P.live = {}
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local team = OX.PSTeam(ps)
        if team ~= 254 and team ~= 255 then
            local k, pawn = OX.Addr(ps), OX.Prop(ps, "PawnPrivate")
            if BRX.Alive(pawn) then
                P.live[#P.live + 1] = { k = k, ps = ps, pawn = pawn }
                P.was[k] = OX.Prop(pawn, "HealthComponent") or false
            elseif P.was[k] ~= nil then
                dead[#dead + 1] = { k = k, ps = ps, hc = P.was[k] or nil }
                P.was[k] = nil
            end
        end
    end
    return dead
end
-- ON EVERY OX PLAYER'S SCREEN (2026-12-29, owner: "bounty doesn't work" - it counted, but only the small chat said so). Host and friends read
-- the same chat lines, so nobody needs anything new from the host.
-- the effect: a short colour flash on the player's own screen (the engine's camera fade), and a big line for the one it is about.
-- { red, green, blue, strength, seconds, who = only this player (nil = everybody), pop = big line }
function BRX.PartyFx(p)                                     -- pure
    if p:find("^[A-Z ]+ is ON[%.,]") then return { 0.6, 0.3, 1, 0.3, 0.8 } end
    local who = p:match("^(.+) is the JUGGERNAUT %-")
    if who then return { 1, 0.7, 0.1, 0.4, 1, who = who, pop = "YOU ARE THE JUGGERNAUT" } end
    who = p:match("^(.+) has the BOMB! %d+ seconds")
    if who then return { 1, 0.35, 0, 0.4, 0.8, who = who, pop = "YOU HAVE THE BOMB" } end
    if p:find("^BOOM! ") then return { 1, 0.1, 0, 0.45, 1 } end
    who = p:match("^(.+) is worth %d+ points %-")
    if who then return { 1, 0.1, 0.1, 0.3, 0.8, who = who, pop = "THERE IS A BOUNTY ON YOU" } end
    who = p:match("^(.+) collected the bounty on ")
    if who then return { 1, 0.8, 0.1, 0.4, 1, who = who, pop = "BOUNTY COLLECTED" } end
    local sw, sn = p:match("^(.+) is on a streak of (%d+) %-")
    if sw then return { 0.9, 0, 0.1, 0.35, 0.8, who = sw, pop = "STREAK OF " .. sn } end
    local spin = p:match("^ROULETTE: (.-) %-")
    local c = spin and ({ TURBO = { 1, 0.8, 0 }, ["DOUBLE DAMAGE"] = { 1, 0.1, 0.1 }, ICE = { 0.3, 0.8, 1 }, ["NO PORTALS"] = { 0.4, 0.2, 1 }, BOUNCE = { 1, 0.3, 0.8 }, MEDIC = { 0.1, 1, 0.3 } })[spin]
    if c then return { c[1], c[2], c[3], 0.35, 1, pop = spin } end
end
function BRX.PartyFlash(f)
    pcall(function() OX.LocalPC().PlayerCameraManager:StartCameraFade(f[4], 0, f[5], { R = f[1], G = f[2], B = f[3], A = 1 }, false, false) end)
    if f.pop then BRX.Screen(f.pop, 2.5) end
end
function BRX.PartyRead(p, now)
    local B = BRX.PLine
    if not B or B.world ~= BRMap.world or p:find("^[A-Z ]+ is ON[%.,]") then B = { world = BRMap.world, worth = {} }; BRX.PLine = B end
    B.fx = BRX.PartyFx(p) or B.fx
    local title = p:match("^([A-Z ]+) is ON[%.,]")
    if title == "SUPER VAMPIRE" then B.secs = tonumber(p:match("A kill every (%d+) seconds")) end
    local ns = p:match("^SUPER VAMPIRE: now a kill every (%d+) seconds")
    if ns then B.secs = tonumber(ns); B.msg, B.till = "A KILL EVERY " .. ns .. " SECONDS", now + 4 return end
    local sw, sn = p:match("^(.+) is on a streak of (%d+) %-")
    if sw then B.msg, B.till = sw .. " IS ON A STREAK OF " .. sn, now + 3 return end
    if p:find("^Out of blood: ") then return end
    if title then B.mode = title; B.msg, B.till = title .. " IS ON", now + 6 return end
    if p:find("^[A-Z ]+ is off%.") or p:find("^[A-Z ]+ is over[:%.]") or p:find(" wins [A-Z ]+ with %d+ points!") then BRX.PLine = nil return end
    local who, n = p:match("^(.+) is worth (%d+) points %-")
    if who then B.worth[who] = tonumber(n) return end
    local by, on, plus = p:match("^(.+) collected the bounty on (.+): %+(%d+)$")
    if by then B.worth[on] = nil; B.msg, B.till = by .. " GOT THE BOUNTY ON " .. on .. ": +" .. plus, now + 5 return end
    on = p:match("^The bounty on (.+) is gone$")
    if on then B.worth[on] = nil return end
    who = p:match("^(.+) is the JUGGERNAUT %-")
    if who then B.jug = who return end
    who, n = p:match("^(.+) has the BOMB! (%d+) seconds")
    if who then B.bomb, B.boom = who, now + tonumber(n) return end
    if p:find("^BOOM! ") then B.bomb = nil; B.msg, B.till = p:match("^(BOOM! .- blew up)") or "BOOM!", now + 4 return end
    who = p:match("^ROULETTE: (.+)$")
    if who then B.msg, B.till = who, now + 15 return end
    if p:find("^SWITCHEROO in 5") then B.swap, B.first, B.spots, B.mine = now + 5, nil, nil, nil end
end
function BRX.PartyText(me, now)                             -- pure: what the line says, nil = nothing
    local B = BRX.PLine
    if not B or B.world ~= BRMap.world then return nil end
    local V = B.blood
    local left = V and math.max(0, math.ceil(V[1]))
    local clock = V and string.format("%s %d:%02d", V[2] > 0 and "STREAK " .. V[2] .. " - NEXT KILL WITHIN" or "GET A KILL WITHIN", math.floor(left / 60), left % 60)
    if clock and V[1] <= 10 then return clock end           -- the last seconds are more important than news
    if B.msg and now < B.till then return B.msg end
    if clock then return clock end
    if B.swap and now < B.swap then return "SWITCHEROO IN " .. math.ceil(B.swap - now) end
    if B.bomb and now < B.boom + 3 then
        local s = math.max(0, math.ceil(B.boom - now))
        return B.bomb == me and "YOU HAVE THE BOMB - TOUCH SOMEBODY! " .. s or B.bomb .. " HAS THE BOMB - " .. s
    end
    if B.jug then return B.jug == me and "YOU ARE THE JUGGERNAUT" or "JUGGERNAUT: " .. B.jug end
    if B.worth[me] then return "BOUNTY ON YOU: " .. B.worth[me] .. " POINTS" end
    local top
    for w, n in pairs(B.worth) do if not top or n > B.worth[top] or n == B.worth[top] and w < top then top = w end end
    return top and "BOUNTY: " .. top .. " IS WORTH " .. B.worth[top] .. " POINTS" or nil
end
-- the switch as this player sees it: the EMP burst of the game on everybody who jumped, and whose place you got (owner, 2026-12-29:
-- "tp puts me someone random": the other one is gone by then, so nothing showed that it was a trade)
-- The BR event's NS_Hangman_EMP_Effect_3P was only sparks around a body, nothing to see on its own (owner live 2026-12-29: "no explosion").
-- Now the EMP grenade's explosion (OXFactions uses it too); the canister explosion where a game version doesn't have it.
BRX.BOOMS = { "/Game/VFX/NiagaraSystems/EMP/NS_EMPGrenade_Explosion.NS_EMPGrenade_Explosion",
    "/Game/Blueprints/Environment/LevelInteractables/ExplosiveCanisters/Resources/NS_Ph_CanisterExplosion.NS_Ph_CanisterExplosion" }
BRX.EMP = BRX.BOOMS[1]
function BRX.Boom()                                         -- once: which explosion does this game have?
    if BRX.boomed then return end
    BRX.boomed = true
    for _, path in ipairs(BRX.BOOMS) do
        if LoadObj(path) then BRX.EMP = path; Log("effect: explosion is " .. path:match("([%w_]+)$")) return end
    end
    Log("effect: no explosion found in this game version")
end
function BRX.Front(pawn, p)                                 -- 3 m in front of your own eyes: around you it would be inside the camera
    local at = { x = p.x, y = p.y, z = p.z }
    pcall(function() local f = pawn:GetActorForwardVector(); if f.X and f.Y then at.x, at.y = p.x + f.X * 300, p.y + f.Y * 300 end end)
    return at
end
BRX.PORTALFX = { close = "/Game/CosmeticPreviews/PrePostGame/VFX/NS_PrePostGame_Close.NS_PrePostGame_Close", open = "/Game/CosmeticPreviews/PrePostGame/VFX/NS_PrePostGame_Open.NS_PrePostGame_Open" }
function BRX.Burst(pawn, at, portal)                        -- the EMP at once, mixed with the game's portal closing (or opening) wave (owner)
    BRX.noFx = BRX.noFx or {}
    BRX.Boom()
    for _, path in ipairs({ BRX.EMP, BRX.PORTALFX[portal] }) do
        if not BRX.noFx[path] then
            local sys = LoadObj(path)
            local ok, err = pcall(function()
                if not sys then error("not in this game version") end
                local c = StaticFindObject("/Script/Niagara.Default__NiagaraFunctionLibrary"):SpawnSystemAtLocation(pawn, sys, { X = at.x, Y = at.y, Z = at.z },
                    { Pitch = 0, Yaw = 0, Roll = 0 }, { X = 1, Y = 1, Z = 1 }, true, true, 0, false)
                if path ~= BRX.EMP then pcall(function() c:SetVariableFloat(FName("User.PortalDelay"), 0) end) end      -- no waiting
            end)
            if not ok then BRX.noFx[path] = true; Log("effect " .. path:match("([%w_]+)$") .. ": " .. tostring(err)) end      -- never looked for again
        end
    end
end
function BRX.Jumped(old, new)                               -- pure: who jumped further than anybody runs in a quarter second
    local out = {}
    for k, n in pairs(new) do
        local o = old and old[k]
        if o and o.body == n.body and (n.x - o.x) ^ 2 + (n.y - o.y) ^ 2 + (n.z - o.z) ^ 2 > 800 ^ 2 then out[k] = n end
    end
    return out
end
function BRX.PlaceOf(old, k, n)                             -- pure: whose place is this? nil = nobody was near it
    local best, d2
    for q, o in pairs(old) do
        local d = (n.x - o.x) ^ 2 + (n.y - o.y) ^ 2 + (n.z - o.z) ^ 2
        if q ~= k and d < 1000 ^ 2 and (not d2 or d < d2) then best, d2 = o.name, d end
    end
    return best
end
function BRX.SwitchWatch(B, me, now)
    if now < B.swap - 0.6 then
        if not B.warm then B.warm = true; BRX.Boom(); for _, f in ipairs({ BRX.EMP, BRX.PORTALFX.close }) do if not (BRX.noFx and BRX.noFx[f]) then LoadObj(f) end end end      -- loaded before it is needed
        return
    end
    if now > B.swap + 2.5 then B.swap, B.spots, B.mine = nil, nil, nil return end
    local new = {}
    for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do
        local pawn = OX.Prop(ps, "PawnPrivate")
        if BRX.Alive(pawn) then
            pcall(function()
                local l = pawn:K2_GetActorLocation()
                new[OX.Addr(ps)] = { x = l.X, y = l.Y, z = l.Z, body = OX.Addr(pawn), name = OX.PSName(ps) }
            end)
        end
    end
    local first = B.first or new                            -- where everybody stood before the switch
    B.first = first
    local k, got = OX.Addr(me), BRX.Jumped(B.spots, new)
    B.spots = new
    if now > B.swap + 2.2 then B.first = nil end
    if next(got) == nil then return end
    local mine, n = OX.Prop(me, "PawnPrivate"), 0
    for q, at in pairs(got) do
        n = n + 1
        if n <= 12 and OX.Valid(mine) then BRX.Burst(mine, q == k and BRX.Front(mine, at) or at, "close") end
    end
    if got[k] and not B.mine then
        B.mine = true
        local who = BRX.PlaceOf(first, k, got[k])
        BRX.PartyFlash({ 0.5, 0.3, 1, 0.45, 0.6, pop = who and "SWITCHED - YOU TOOK " .. who .. "'S PLACE" or "SWITCHED" })
    end
end
function BRX.PartyLine()
    local H = BRX.PHud
    if not H or H.world ~= BRMap.world then H = { world = BRMap.world, tries = 0 }; BRX.PHud = H end
    local me, B, now = OX.LocalPS(), BRX.PLine, os.clock()
    if B and OX.Valid(me) and B.world == BRMap.world then
        local f = B.fx
        B.fx = nil
        if f and (not f.who or f.who == OX.PSName(me)) then BRX.PartyFlash(f) end
        if B.swap then BRX.SwitchWatch(B, me, now) end
        B.blood = B.mode == "SUPER VAMPIRE" and BRX.PM.SV.Mine(B, H, me, now) or nil
        if B.mode == "VAMPIRE" or B.mode == "SUPER VAMPIRE" then                         -- healed by a kill: from low to full at once
            local body, hp = OX.Addr(OX.Prop(me, "PawnPrivate")), HealthOf(me)
            if hp and H.hp and H.hp > 0 and H.body == body and hp - H.hp >= 25 and BRX.Healthy(me) then BRX.PartyFlash({ 0.9, 0, 0.1, 0.4, 0.7, pop = "KILL - HEALED" }) end
            H.hp, H.body = hp, body
        end
    end
    local text = OX.Valid(me) and BRX.Clear(me, H) and OX.InMatch(OX.GetGameState()) and not tostring(PhaseTag()):find("PostGame", 1, true) and BRX.PartyText(OX.PSName(me), os.clock()) or nil
    if not text then
        if H.on and OX.Valid(H.w) then H.w:SetVisibility(1) end
        H.on = false
        return
    end
    if not BRX.OnScreen(H.w) then
        if H.tries >= 10 or os.clock() < (H.at or 0) then return end
        H.tries, H.at, H.on, H.text = H.tries + 1, os.clock() + 2, false, nil
        H.w = BRX.MakePrompt(0.215)                         -- under the zone line (0.165)
        if not H.w then return end
        Log("party: line on this screen ready")
    end
    if H.text ~= text then H.text = text; BRX.Label(H.w, text) end
    if not H.on then H.on = true; H.w:SetVisibility(3) end
end
function BRX.PM.Flag(gs) OX.ShSet("OX_PARTY", tostring(OX.Addr(gs))); OX.SayRaw("!oxparty on") end
function BRX.PM.Start(name, goal, mix)
    local P, gs = BRX.PM, OX.GetGameState()
    if not gs or not OX.IsHost(gs) or not OX.InMatch(gs) then return false, "Start a match first, then type !mode " .. name end
    if P.def then P.End() end
    P.mix = mix
    local D = P.MODES[name]
    P.def, P.name, P.world, P.goal, P.over, P.stop = D, name, OX.Addr(gs), goal, nil, nil
    P.run, P.score, P.was, P.live, P.fx, P.said, P.fails, P.count = {}, {}, {}, {}, {}, {}, 0, 0
    P.t, P.at = 1000, nil
    P.load = { BRX.EFFECT.shield[1] }                       -- not the heal: looking for it froze the host 60 ms each time (2026-12-29)
    if name == "juggernaut" then P.load[2] = P.FAST end
    if name == "roulette" then for _, s in ipairs(P.SPINS) do P.load[#P.load + 1] = s.ge end end
    P.Flag(gs)
    Say(D.title .. " is ON" .. (goal and (", first to " .. goal .. " points") or "") .. ". " .. P.About(name))
    Say("!score shows the points. No ranked points in this match." .. (InPreGame() and " It starts with the match." or ""))
    return true
end
function BRX.PM.End(msg)
    local P = BRX.PM
    if not P.def then return end
    P.stop = true
    if P.fx and P.def.ge then pcall(P.Effects, 999) end     -- everything off again
    if P.def.stop then pcall(P.def.stop, P.run) end
    Log("party: " .. P.name .. " off, " .. (P.Top(10)))
    if msg then Say(msg) end
    P.def, P.live, P.was, P.fx = nil, {}, {}, {}
end
function BRX.PM.Tick()
    local P = BRX.PM
    local gs = OX.GetGameState()
    if not gs or OX.Addr(gs) ~= P.world or not OX.IsHost(gs) then P.def, P.live, P.was, P.fx = nil, {}, {}, {} return end      -- that match is gone
    if #P.load > 0 then local o = LoadObj(table.remove(P.load, 1)); if o then BRX.Keep(o) end return end
    local tag = tostring(PhaseTag())
    if tag:find("PostGame", 1, true) then
        local top, l = P.Top(5)
        if P.mix then P.Award(); local cups = P.Cups(); P.mix = nil; P.End("PARTY MIX is over. Trophies: " .. cups) return end
        P.End(l[1] and (P.def.title .. " is over: " .. top) or nil)
        return
    end
    if InPreGame() then return end
    -- its own clock: stands still while the match is paused (!pause), so no bomb goes off meanwhile
    local c = os.clock()
    if BRX.paused == P.world then P.at = c return end
    P.t, P.at = P.t + math.max(0, math.min(1, c - (P.at or c))), c
    local now, D, R = P.t, P.def, P.run
    local dead = P.Look(gs)
    for _, d in ipairs(dead) do
        local killer = P.Killer(d.hc)
        if killer and D.kills and OX.Addr(killer) ~= d.k then P.Add(killer, D.kills) end
        if D.kill then D.kill(R, D, killer, d.ps, d.k) end
    end
    if #OX.PlayerStates(gs) > P.count then                  -- somebody joined: their OX must know too that this match isn't ranked
        if P.count > 0 then OX.SayRaw("!oxparty on") end
        P.count = #OX.PlayerStates(gs)
    end
    if D.tick and #P.live >= D.min then D.tick(R, D, now) end
    if D.ge then P.Effects(P.PER) end
    if P.mix and P.t >= 1000 + 240 then                     -- P.t starts at 1000 with every mode and stands still while paused
        P.Award()
        local ok, why = P.NextMix()
        if not ok then P.mix = nil; Log("party mix: " .. tostring(why)) end
        return
    end
    if P.over then local m = P.over; P.End(m .. " " .. (P.Top(3))) end
end
-- MIX: another mode every 4 minutes. The best of each round gets a trophy; the most trophies win the evening.
function BRX.PM.Best()                                      -- pure: names of the best of this round, nil without points
    local _, l = BRX.PM.Top(1)
    if not l[1] or l[1].n <= 0 then return nil end
    local out = {}
    for _, s in ipairs(l) do if s.n == l[1].n then out[#out + 1] = s.name end end
    return out
end
function BRX.PM.Cups()
    local l, out = {}, {}
    for n, c in pairs(BRX.PM.mix and BRX.PM.mix.cups or {}) do l[#l + 1] = { name = n, c = c } end
    table.sort(l, function(a, b) if a.c ~= b.c then return a.c > b.c end return a.name < b.name end)
    for i = 1, math.min(5, #l) do out[i] = l[i].name .. " " .. l[i].c end
    return #out > 0 and table.concat(out, ", ") or "nobody yet"
end
function BRX.PM.Award()
    local X, best = BRX.PM.mix, BRX.PM.Best()
    if not X or not best then return end
    for _, n in ipairs(best) do X.cups[n] = (X.cups[n] or 0) + 1 end
    Say("Round " .. X.round .. " goes to " .. table.concat(best, " + ") .. ". Trophies: " .. BRX.PM.Cups())
end
function BRX.PM.NextMix()
    local P = BRX.PM
    local X = P.mix
    if #X.left == 0 then for _, n in ipairs(P.ORDER) do if n ~= P.name then table.insert(X.left, math.random(#X.left + 1), n) end end end
    X.round = X.round + 1
    local ok, why = P.Start(table.remove(X.left), nil, X)
    return ok, why
end
-- !votemode potato: 60 % of the real players, like !rtv. The host's !mode off always wins.
function BRX.PM.Vote(who, word)
    local P, gs = BRX.PM, OX.GetGameState()
    local pick = P.Named(word)
    if not pick then Say("Vote for one of these: !votemode " .. table.concat(P.ORDER, " | ") .. " | mix") return end
    -- a party match gives no RP: without this, a losing team could vote its loss away at the end
    if not P.def and P.world ~= OX.Addr(gs) and not InPreGame() and (ServerTime(gs) or 999) > 180 then
        Say("Voting for a party mode works in the first 3 minutes. The host can still use !mode") return
    end
    if not P.votes or P.votes.world ~= OX.Addr(gs) then P.votes = { world = OX.Addr(gs), by = {}, cool = 0 } end
    local V = P.votes
    if os.clock() < V.cool then Say("The next vote is possible in " .. math.ceil(V.cool - os.clock()) .. " s") return end
    local here, humans, n = {}, 0, 0
    for _, ps in ipairs(OX.PlayerStates(gs)) do if not OX.PSIsBot(ps) then humans = humans + 1; here[OX.Lower(OX.PSName(ps))] = true end end
    local k = OX.Lower(who or "")
    if not here[k] or V.by[k] == pick then return end
    V.by[k] = pick
    for v, p in pairs(V.by) do if not here[v] then V.by[v] = nil elseif p == pick then n = n + 1 end end
    local need = math.max(1, math.ceil(humans * 0.6))
    Say(string.format("%s votes for %s (%d/%d) - !votemode %s", who, pick, n, need, pick))
    if n < need then return end
    V.by, V.cool = {}, os.clock() + 120
    P.Go(pick)
end
function BRX.PM.Named(w)                                    -- pure: full name, or the first 3 letters on
    w = OX.Lower(OX.Trim(w or ""))
    if w == "mix" then return "mix" end
    for _, n in ipairs(BRX.PM.ORDER) do if n == w or #w >= 3 and n:sub(1, #w) == w then return n end end
end
function BRX.PM.Go(name, goal)
    local P = BRX.PM
    local ok, why
    if name == "mix" then
        P.mix = { left = {}, cups = {}, round = 0 }
        Say("PARTY MIX: another mode every 4 minutes, the best of each round gets a trophy")
        ok, why = P.NextMix()
        if not ok then P.mix = nil end
    else ok, why = P.Start(name, goal) end
    if not ok then Say(why) end
end
function BRX.PM.List()
    Say("PARTY MODES (host): !mode <name>, with a goal: !mode potato 10, with a time: !mode switch 10s. !mode mix = a new one every 4 minutes, !mode random picks one, !mode off ends it. Players: !votemode <name>")
    for _, n in ipairs(BRX.PM.ORDER) do Say(n .. " - " .. BRX.PM.About(n)) end
end
function BRX.PM.Command(cmd, rest, isLocal)
    local P = BRX.PM
    if not OX.IsHost() or not OX.InMatch() then return end
    local secs
    local w, goal = OX.Trim((OX.Lower(OX.Trim(rest or "")):gsub("(%d+)%s*s%a*", function(n) secs = secs or tonumber(n) return "" end, 1))):gsub("super%s+vampire", "supervampire"):match("^(%a*)%s*(%d*)$")
    if cmd == "score" or cmd == "modes" or (cmd == "mode" and not isLocal) then      -- anybody may ask, one answer every 5 s
        if not isLocal and os.clock() - (P.askAt or -9) < 5 then return end
        P.askAt = os.clock()
        if cmd == "modes" then P.List() elseif P.def then Say(P.def.title .. ": " .. (P.Top(6)) .. (P.mix and (". Trophies: " .. P.Cups()) or "")) elseif cmd == "score" and not isLocal then return
        else Say("No party mode is on. !modes shows them") end
        return
    end
    if not w then Say("Use !mode <name> <points>, for example !mode potato 10") return end
    if w == "off" or w == "stop" then
        P.mix = nil
        if P.def then P.End(P.def.title .. " is off. " .. (P.Top(5))) else Say("No party mode is on.") end
        return
    end
    if secs and goal == "" and P.def and not P.mix and (w == "" or P.Named(w) == P.name) then      -- only the time of the mode that is on: points stay
        if P.SetTime(P.name, secs) then
            local n, R = P.Secs(P.name), P.run
            for k, t in pairs(P.name == "supervampire" and R.till or {}) do R.till[k] = math.min(t, P.t + n) end
            if P.name ~= "potato" and R.at then R.at = math.min(R.at, P.t + n) end      -- potato: from the next bomb on
            Say(P.def.title .. ": now " .. P.TIMES[P.name][4]:format(n))
        end
        return
    end
    if w == "" then
        if goal == "" and not secs then P.List() else Say("Use !mode <name> <points>, for example !mode potato 10") end
        return
    end
    if w == "random" then w = P.ORDER[math.random(#P.ORDER)] end
    local hit = P.Named(w)
    if not hit then Say("No mode called '" .. tostring(w or rest) .. "'. There is: " .. table.concat(P.ORDER, ", ") .. ", mix, random") return end
    local g = tonumber(goal)
    if secs and (hit == "mix" or not P.SetTime(hit, secs)) then if hit == "mix" then Say("The mix has no time of its own") end return end
    if g and P.TIMES[hit] and not secs then Say(g .. " = points to win. For the time type !mode " .. hit .. " " .. g .. "s") end
    P.Go(hit, g and g > 0 and math.min(g, 999) or nil)
end

-- WARP (2026-12-29, owner: "an ability like the switch, so that we can tp out of nowhere to a random spot, in all modes and maps").
-- The host types !warp on (or !warp on 15 = every 15 seconds); then everybody has it: J with OX, or !warp in the chat without. The host's
-- game does the move. Spots: the map's own start points, and ground where players really stood in this match, so nobody lands in a wall.
-- 2027-01-01 (owner, hosting Split Worlds: "we just got tp to a different map"): that map is five maps at once, 100 km apart, and the start points
-- of all five were in the list. WORLD = 20 km: further away is another map.
BRX.WP = { KEY = "J", WAIT = 20, MAX = 80, WORLD = 2000000 }
function BRX.WP.ParseKey(text)                              -- pure: everybody's own key, the line warpkey=G in brsettings.txt (the launcher asks for it)
    for line in (text .. "\n"):gmatch("([^\r\n]*)[\r\n]") do
        local v = line:match("^%s*[wW]arp[kK]ey%s*=%s*(%w+)%s*$")
        if v and BRX.KEYS[v:upper()] then return v:upper() end
    end
end
function BRX.WP.ReadKey(now)
    local W = BRX.WP
    if not now and os.clock() < (W.keyAt or 0) then return end
    W.keyAt = os.clock() + 5
    local f = io.open(MOD_DIR .. "brsettings.txt", "r")
    local key = f and W.ParseKey(f:read("*a") or "") or "J"
    if f then f:close() end
    if key ~= W.KEY then Log("warp: your key is " .. key) end
    W.KEY = key
end
function BRX.WP.Line()                                     -- what the line on your own screen says; nil = nothing (owner 2026-12-29: another ability's number was taken for Warp's)
    local W, me = BRX.WP, OX.LocalPS()
    if not W.Live() or not OX.Valid(me) or InPreGame() or tostring(PhaseTag()):find("PostGame", 1, true) or not W.At(me) then return nil end
    local till = OX.IsHost() and W.ready and W.ready[OX.Addr(me)] or not OX.IsHost() and W.mineAt or 0
    local left = math.ceil(till - os.clock())
    return left > 0 and "WARP IN " .. left or "WARP READY: " .. W.KeyWord()
end
function BRX.WP.Draw()
    local H = BRX.WP.hud or { tries = 0 }
    BRX.WP.hud = H
    local text = BRX.Clear(OX.LocalPS(), H) and BRX.WP.Line() or nil
    if not text then
        if H.on and OX.Valid(H.w) then H.w:SetVisibility(1) end
        H.on = false
        return
    end
    if not BRX.OnScreen(H.w) then
        if H.tries >= 10 or os.clock() < (H.at or 0) then return end
        H.tries, H.at, H.on, H.text = H.tries + 1, os.clock() + 2, false, nil
        H.w = BRX.MakePrompt(0.265)                         -- under the zone line and the party line
        if not H.w then return end
        Log("warp: line on this screen ready")
    end
    if H.text ~= text then H.text = text; BRX.Label(H.w, text) end
    if not H.on then H.on = true; H.w:SetVisibility(3) end
end
function BRX.WP.KeyWord() return (BRX.WP.KEY:gsub("^MOUSE", "MOUSE ")) end
function BRX.WP.Pick(list, me, others, safe)                -- pure: a random spot away from here, from other players and inside the zone
    for _, need in ipairs({ { 2500, 1200 }, { 1500, 600 }, { 800, 300 } }) do
        local good = {}
        for _, p in ipairs(list) do
            local ok = (p.x - me.x) ^ 2 + (p.y - me.y) ^ 2 + (p.z - me.z) ^ 2 > need[1] ^ 2
            if ok then ok = math.abs(p.x - me.x) < BRX.WP.WORLD and math.abs(p.y - me.y) < BRX.WP.WORLD end      -- same map
            if ok and safe then ok = (p.x - safe.x) ^ 2 + (p.y - safe.y) ^ 2 < (safe.r * 0.85) ^ 2 end
            if ok then for _, o in ipairs(others) do if (p.x - o.x) ^ 2 + (p.y - o.y) ^ 2 + (p.z - o.z) ^ 2 < need[2] ^ 2 then ok = false break end end end
            if ok then good[#good + 1] = p end
        end
        if #good > 0 then return good[math.random(#good)] end
    end
end
function BRX.WP.At(ps)
    local pawn, x, y, z = OX.Prop(ps, "PawnPrivate"), nil, nil, nil
    if not BRX.Alive(pawn) then return nil end
    pcall(function() local l = pawn:K2_GetActorLocation(); x, y, z = l.X, l.Y, l.Z end)
    return x and z and { x = x, y = y, z = z, pawn = pawn } or nil
end
function BRX.WP.Live()
    local gs = OX.GetGameState()
    return gs ~= nil and BRX.WP.world == OX.Addr(gs) and OX.InMatch(gs) and gs or nil
end
function BRX.WP.Learn()                                     -- host, every 2 s: where players stand on the ground
    local W, gs = BRX.WP, BRX.WP.Live()
    if not gs or not OX.IsHost(gs) then return end
    local all = OX.PlayerStates(gs)
    -- somebody new: told at once and again after 10, 20, 35 and 60 s. A friend's game that still loads misses the first ones
    -- (owner live 2026-12-29: sent 17:47:42, the friend was in at 17:47:51 and never heard of it).
    local now, tell = os.clock(), false
    if W.count and #all > W.count then tell = true; W.again = { now + 10, now + 20, now + 35, now + 60 } end
    W.count = #all
    if W.again and W.again[1] and now >= W.again[1] then
        tell = true
        while W.again[1] and now >= W.again[1] do table.remove(W.again, 1) end
    end
    if tell then OX.SayRaw("!oxparty on"); OX.SayRaw("!oxwarp on " .. W.wait .. " go") end
    for _, ps in ipairs(all) do
        local a = not Falling[OX.Addr(ps)] and W.At(ps) or nil
        if a then
            local ground = false
            pcall(function() ground = a.pawn.CharacterMovement:IsMovingOnGround() == true end)
            for _, p in ipairs(ground and W.spots or {}) do if (p.x - a.x) ^ 2 + (p.y - a.y) ^ 2 + (p.z - a.z) ^ 2 < 800 ^ 2 then ground = false break end end
            if ground then
                local i = #W.spots - W.starts < W.MAX and #W.spots + 1 or W.starts + math.random(W.MAX)
                W.spots[i] = { x = a.x, y = a.y, z = a.z }
            end
        end
    end
end
function BRX.WP.Use(ps)                                     -- host
    local W, gs = BRX.WP, BRX.WP.Live()
    if not gs or not OX.IsHost(gs) or not OX.Valid(ps) then return false end
    local k, now, mine = OX.Addr(ps), os.clock(), BRX.Mine(ps)
    if InPreGame() or BRX.paused == W.world or tostring(PhaseTag()):find("PostGame", 1, true) then return false end
    local a = W.At(ps)
    if not a or Falling[k] then
        Log("warp: " .. OX.PSName(ps) .. (a and " is still falling in" or " is not alive"))
        if mine then BRX.Screen("YOU CAN'T WARP RIGHT NOW", 1.5) end
        return false
    end
    if now < (W.ready[k] or 0) then
        Log(string.format("warp: %s has to wait %.1f s more (every %d s)", OX.PSName(ps), W.ready[k] - now, W.wait))
        if mine then BRX.Screen("WARP READY IN " .. math.ceil(W.ready[k] - now), 1.5) end return false end
    local others = {}
    for _, o in ipairs(OX.PlayerStates(gs)) do if OX.Addr(o) ~= k then others[#others + 1] = W.At(o) end end
    local safe = BRMap.world == W.world and BRMap.safe and (BRMap.safe.r or 0) > 0 and BRMap.safe or nil
    local p = W.Pick(W.spots, a, others, safe)
    if not p then if mine then BRX.Screen("NO SAFE SPOT TO WARP TO", 2) end Log("warp: no spot for " .. OX.PSName(ps) .. " (" .. #W.spots .. " known)") return false end
    W.ready[k] = now + W.wait
    local body, tries = OX.Addr(a.pawn), 0
    local function push()                                   -- in a portal the first move can get lost: look again, twice at most
        -- the friend's own game is told from the first try on: without that it pulled them back, 1.8 s late (owner's log 2026-12-29 17:19:38)
        local at = { X = p.x, Y = p.y, Z = p.z + 20 }
        tries = tries + 1
        pcall(function() a.pawn:K2_SetActorLocation(at, false, {}, true) end)
        if not mine and not OX.PSIsBot(ps) then pcall(function() local c = a.pawn.Controller; c:ClientSetLocation(at, c:GetControlRotation()) end) end
        OX.Later(500, function()
            if OX.Addr(OX.GetGameState()) ~= W.world or not OX.Valid(ps) then return end
            local n = W.At(ps)
            if not n or OX.Addr(n.pawn) ~= body then return end
            local d = math.sqrt((n.x - p.x) ^ 2 + (n.y - p.y) ^ 2 + (n.z - p.z) ^ 2)
            if d > 1500 and tries < 3 then push() return end
            Log(string.format("warp: %s, %s after %d move(s), %.0f m from the spot", OX.PSName(ps), d > 1500 and "FAILED" or "ok", tries, d / 100))
        end)
    end
    if mine then OX.SayRaw("!oxwarp by") end                -- the others' "!warp" line is already in everybody's chat
    push()
    BRX.Burst(a.pawn, a, "close")                          -- the host's own screen: in the same moment
    if mine then BRX.PartyFlash({ 0.2, 0.7, 1, 0.45, 0.6, pop = "WARPED - AGAIN IN " .. (W.wait or W.WAIT) }) end
    BRX.Burst(a.pawn, mine and BRX.Front(a.pawn, p) or p, "open")
    return true
end
function BRX.WP.Watch(ps)                                   -- every OX player: when this one jumps, the EMP burst at both places, a flash for yourself
    local W = BRX.WP
    local a = OX.Valid(ps) and W.At(ps) or nil
    if not a then return end
    local world, body, mine, n = W.world, OX.Addr(a.pawn), BRX.Mine(ps), 0
    local function look()
        n = n + 1
        local b = OX.Addr(OX.GetGameState()) == world and OX.Valid(ps) and W.At(ps) or nil
        if not b or OX.Addr(b.pawn) ~= body then return end
        if (b.x - a.x) ^ 2 + (b.y - a.y) ^ 2 + (b.z - a.z) ^ 2 > 700 ^ 2 then
            if mine then BRX.PartyFlash({ 0.2, 0.7, 1, 0.45, 0.6, pop = "WARPED - AGAIN IN " .. (W.wait or W.WAIT) }); W.mineAt = os.clock() + (W.wait or W.WAIT) end
            BRX.Burst(b.pawn, a, "close")
            BRX.Burst(b.pawn, mine and BRX.Front(b.pawn, b) or b, "open")
            return
        end
        a.x, a.y, a.z = b.x, b.y, b.z
        if n < 80 then OX.Later(50, look) end
    end
    OX.Later(50, look)
end
function BRX.WP.Warm()                                     -- one effect per quarter second (friends' logs: 88-107 ms in one frame when Warp went on)
    OX.Later(250, BRX.Boom)
    for k, f in ipairs({ BRX.PORTALFX.close, BRX.PORTALFX.open }) do OX.Later(250 + 250 * k, function() if not (BRX.noFx and BRX.noFx[f]) then LoadObj(f) end end) end
end      -- so the first jump has no hitch
function BRX.WP.Set(on, secs)                               -- host
    local W, gs = BRX.WP, OX.GetGameState()
    if not gs or not OX.IsHost(gs) or not OX.InMatch(gs) then Say("Start a match first, then type !warp on") return end
    if not on then
        if W.world ~= OX.Addr(gs) then Say("Warp is not on.") return end
        W.world = nil; OX.SayRaw("!oxwarp off"); BRX.Screen("YOU TURNED WARP OFF", 3); Say("The host turned WARP off. No more random jumps in this match.") return
    end
    if W.world ~= OX.Addr(gs) then
        W.world, W.ready, W.spots, W.count = OX.Addr(gs), {}, {}, nil
        W.again = { os.clock() + 10, os.clock() + 30 }      -- also for who is loading right now
        for _, o in ipairs(OX.FindAll(START_CLASSES)) do
            local l = OX.Call(o, "K2_GetActorLocation")
            pcall(function() if l.X and l.Z then W.spots[#W.spots + 1] = { x = l.X, y = l.Y, z = l.Z } end end)
        end
        W.starts = #W.spots
        W.Warm()
        BRX.PM.Flag(gs)                                     -- not a normal match any more: no ranked points
    end
    W.ReadKey(true)
    W.wait = math.max(3, math.min(300, secs or W.WAIT))
    for k, t in pairs(W.ready) do W.ready[k] = math.min(t, os.clock() + W.wait) end
    OX.SayRaw("!oxwarp on " .. W.wait .. " go")
    BRX.Screen("WARP EVERY " .. W.wait .. " SECONDS - YOUR KEY IS " .. W.KeyWord(), 4)
    Say("WARP is on: press your Warp key (OX Launcher > Settings, J if you never changed it) or type !warp to jump to a random spot. Every " .. W.wait .. " seconds. No ranked points in this match.")
    Log("warp: on, " .. #W.spots .. " start points, every " .. W.wait .. " s")
end
function BRX.WP.Command(cmd, rest, sender, isLocal)
    local W = BRX.WP
    local w, n = OX.Lower(OX.Trim(rest)):match("^(%a*)%s*(%d*)")
    w = ({ disable = "off", disabled = "off", stop = "off", enable = "on", start = "on" })[w] or w
    local go = cmd == "oxwarp" and w == "go"                -- a friend's Warp key: the same as a typed !warp
    if cmd == "oxwarp" and not go then                      -- the host's news, for the other OX players
        if isLocal or OX.IsHost() then return end
        if w == "on" then
            local world = OX.Addr(OX.GetGameState())        -- it comes again when somebody joins: your own countdown goes on then
            local news = W.world ~= world or W.wait ~= (tonumber(n) or W.WAIT)      -- the host repeats this line: say it once
            W.wait = tonumber(n) or W.WAIT
            W.quiet = rest:find(" go", 1, true) ~= nil      -- this host understands the hidden line
            W.mineAt = W.world == world and W.mineAt and math.min(W.mineAt, os.clock() + W.wait) or nil
            W.world = world; W.Warm(); W.ReadKey(true); if news then BRX.Screen("WARP EVERY " .. W.wait .. " SECONDS - YOUR KEY IS " .. W.KeyWord(), 4) end
        elseif w == "off" then
            if W.world then BRX.Screen("THE HOST TURNED WARP OFF", 3) end
            W.world = nil
        elseif w == "by" and W.Live() then W.Watch((BRX.FindPS(sender))) end
        return
    end
    if w == "on" or w == "off" or n ~= "" then
        if isLocal and OX.IsHost() then W.Set(w ~= "off", tonumber(n)) elseif isLocal then Say("Only the host can switch warp on or off.") end
        return
    end
    if not W.Live() then if isLocal and not go then BRX.Screen(OX.IsHost() and "TYPE !WARP ON FIRST" or "WARP IS OFF IN THIS MATCH", 2) end return end
    local ps = nil
    if isLocal then ps = OX.LocalPS() else for _, p in ipairs(OX.PlayerStates(OX.GetGameState())) do if OX.PSName(p) == sender then ps = p break end end end
    if not OX.Valid(ps) then return end
    if OX.IsHost() then W.Use(ps) else W.Watch(ps) end
end
-- 2026-12-29 (owner: "it keeps showing !warp whenever I warp ... hide that unless we actually type it"): the mods talk over the chat
-- in lines that begin with "!ox". They are taken out of the chat LIST on this screen; the chat's own data stays, so every mod still
-- reads them. Players without OX have the game's plain chat and still see them.
BRX.Hush = { gap = 30 }
-- 0.3.32 live: never found, the chat screen isn't WBP_TextChat_C in this game version. So: any list on the screen that holds chat lines.
function BRX.Hush.Find()                                    -- the chat list with the most lines; walks over every object
    local best, most, all = nil, 0, 0
    for _, l in ipairs(OX.FindAll({ "ListView" })) do
        all = all + 1
        local n = tonumber(OX.Call(l, "GetNumItems")) or 0
        local e = n > most and OX.Call(l, "GetItemAt", 0) or nil
        if OX.Valid(e) and OX.ClassName(e):find("TextChatEntry", 1, true) then best, most = l, n end
    end
    return best, most, all
end
function BRX.Hush.List()                                    -- looked for at most every 30 s
    local H, gs = BRX.Hush, OX.Addr(OX.GetGameState())
    local known = H.gs == gs and OX.Valid(H.list)
    local wrong = H.want and os.clock() - H.want > 2         -- an OX line came 2 s ago and wasn't in this list
    if H.want and (not known or wrong) and os.clock() >= (H.at or 0) then
        H.fails = H.failGs == gs and H.fails or 0
        H.failGs = gs
        if H.fails >= 2 then H.want = nil return known and H.list or nil end      -- up to 72 ms each: twice without a result is enough for one match
        H.at = os.clock() + H.gap
        local n, all
        H.list, n, all = H.Find()
        H.gs, H.want = gs, nil
        if not H.list then H.fails = H.fails + 1 end
        if H.told ~= gs then H.told = gs; Log("chat: list on this screen " .. (H.list and "found, " .. n .. " lines" or "NOT found") .. " (" .. all .. " lists)") end
        known = OX.Valid(H.list)
    end
    return known and H.list or nil
end
function BRX.Hush.Tick()                                    -- 20 times a second: normally two cheap calls
    local H = BRX.Hush
    local l = H.List()
    if not l then return end
    local n = tonumber(OX.Call(l, "GetNumItems")) or 0
    local last = n > 0 and OX.Call(l, "GetItemAt", n - 1) or nil
    local key = n .. "|" .. OX.Addr(l) .. "|" .. OX.Addr(last) .. "|" .. (last and OX.Str(OX.Prop(last, "Message")) or "")
    if key == H.key then return end
    local out = {}
    for i = 0, n - 1 do
        local e = OX.Call(l, "GetItemAt", i)
        if OX.Valid(e) and OX.Trim(OX.Str(OX.Prop(e, "Message"))):find("^!ox%a") then out[#out + 1] = e end
    end
    for _, e in ipairs(out) do l:RemoveItem(e) end
    if #out > 0 then H.want = nil end
    if #out > 0 and not H.said then H.said = true; Log("chat: OX's own lines are hidden on this screen (" .. #out .. " now)") end
    H.key = #out == 0 and key or nil                        -- looked at once more after a removal
end
function BRX.WP.Press()
    local W = BRX.WP
    local stop = not W.Live() and "this game doesn't know that Warp is on" or BRX.Typing() and "a text box or menu is open" or nil
    if stop then
        if OX.InMatch() and (W.stop ~= stop or os.clock() - (W.stopAt or -99) > 10) then W.stop, W.stopAt = stop, os.clock(); Log("warp key: pressed, stopped: " .. stop) end
        return
    end
    if OX.IsHost() then W.Use(OX.LocalPS()) return end
    local left = (W.mineAt or 0) - os.clock()
    if left > 0 then BRX.Screen("WARP READY IN " .. math.ceil(left), 1.5) return end
    if not W.At(OX.LocalPS()) then Log("warp key: pressed, stopped: no living character") return end
    -- (not BRMap.oxHost = true: that started the search for a zone wall before there was a zone, live 2026-12-29 18:09)
    BRX.Ask(W.quiet and "!oxwarp go" or "!warp")     -- a host before 0.3.32 only knows !warp
end
-- !kick all | blue | red | orange ... (2026-12-29, owner: "all the team colors"). The host's own team is always blue on the host's screen.
-- With one other team that one is red; with more, each has the colour of its number (the game's DefaultGF1047.ini, TeamData).
-- The host always stays. In a match bots are left alone (a kicked bot only dies and comes back): !r bots takes them out.
BRX.TEAMCOLOR = { [0] = "orange", "red", "pink", "purple", "violet", "yellow", "brown", "teal" }
BRX.COLORWORD = { all = "all", everyone = "all", everybody = "all", blue = "blue", red = "red", orange = "orange", pink = "pink", purple = "purple", violet = "violet",
    yellow = "yellow", gold = "yellow", brown = "brown", teal = "teal", cyan = "teal", green = "teal" }
function BRX.KickTeams(where, players)                      -- colour -> players (never the host); second result: the host has no team
    local team, mine, ids, n = {}, nil, {}, 0
    if where == "lobby" then
        OX.EachObj(OX.Prop(GetLobbyVM(), "Teams"), function(t)
            local id
            pcall(function() id = t.TeamID.TeamID end)
            OX.EachObj(OX.Prop(t, "Players"), function(lp) team[OX.Addr(lp)] = id end)
        end)
    end
    local function T(p)
        local t
        if where == "lobby" then t = team[OX.Addr(p.vm)] else t = OX.PSTeam(p.ps) end      -- nil: spectators
        if t == 254 or t == 255 then return nil end
        return t
    end
    for _, p in ipairs(players) do if p.is_local then mine = T(p) end end
    for _, p in ipairs(players) do
        local t = T(p)
        if t ~= nil and t ~= mine and not ids[t] then ids[t] = true; n = n + 1 end
    end
    local out = { all = {} }
    for _, p in ipairs(players) do
        if not p.is_local and not (p.bot and where == "match") then
            local t = T(p)
            table.insert(out.all, p)
            local c = t ~= nil and mine ~= nil and (t == mine and "blue" or n == 1 and "red" or BRX.TEAMCOLOR[t]) or nil
            if c then out[c] = out[c] or {}; table.insert(out[c], p) end
        end
    end
    return out, mine == nil
end
function BRX.KickAll(what, where, players)                  -- true = it was one of these
    local which = BRX.COLORWORD[what:match("^all (%a+)$") or what:match("^(%a+) team$") or what]
    if not which then return false end
    local teams, noTeam = BRX.KickTeams(where, players)
    local list = teams[which] or {}
    if noTeam and which ~= "all" then Say("You are not on a team, so blue and red are not clear. Use !kick <name> or !kick all") return true end
    if #list == 0 and which ~= "all" and #teams.all > 0 then
        local have = {}
        for c, l in pairs(teams) do if c ~= "all" then have[#have + 1] = c .. " (" .. #l .. ")" end end
        table.sort(have)
        Say("Nobody to kick on " .. which .. ". Teams with players: " .. (#have > 0 and table.concat(have, ", ") or "none")) return true
    end
    if #list == 0 then Say("Nobody to kick there." .. (where == "match" and " Bots: !r bots" or "")) return true end
    local key = "kick " .. what
    if ConfirmCmd ~= key or os.clock() - ConfirmEnd > 15 then
        ConfirmCmd, ConfirmEnd = key, os.clock()
        local names = {}
        for i = 1, math.min(8, #list) do names[i] = list[i].name end
        Say(string.format("This kicks %d: %s%s. Type !%s again within 15 s", #list, table.concat(names, ", "), #list > 8 and " and more" or "", key))
        return true
    end
    ConfirmCmd = ""
    local world = OX.Addr(OX.GetGameState())
    for i, p in ipairs(list) do                             -- one every 0.3 s; a player who left meanwhile is skipped
        OX.Later(300 * i, function()
            if OX.Addr(OX.GetGameState()) == world and OX.Valid(p.ps or p.vm) then Kick(p, "kicked by host", true) end
        end)
    end
    return true
end
local function OnCommand(text, sender, isLocal)
    local cmd, rest = text:match("^!(%a+)%s*(.*)$")
    if not cmd then return end
    cmd = OX.Lower(cmd)
    if isLocal then BRX.Heard(text) end
    if cmd == "oxping" then if isLocal then BRX.pinged = true end return end
    if cmd == "chattest" then if isLocal then pcall(BRX.ChatTest) end return end
    if cmd:find("^ox") then BRX.Hush.want = BRX.Hush.want or os.clock() end
    if cmd == "resume" or cmd == "continue" then cmd = "unpause" end
    if cmd == "oxparty" then
        local p = rest:match("^line (.+)$")
        if p then BRX.PartyRead(p:sub(1, 160), os.clock()) end
        return
    end
    if cmd == "oxzone" then
        if not isLocal then
            BRMap.oxHost = true
            local G = BRMap.gz
            if G and not G.ring then                       -- the wall is up now, but the looks may be a minute apart already (live 12-28: 24 s late)
                if rest:find("^ring") then G.n, G.at = 0, os.clock() + 1 elseif G.at > os.clock() + 2 then G.at = os.clock() + 1 end
            end
        end
        local part, i, n, secs = rest:match("^(%a+)%s+(%d+)%s+(%d+)%s+(%d+)")
        if part == "wait" or part == "close" then BRX.ZTime = { world = BRMap.world, part = part, i = tonumber(i), n = tonumber(n), till = os.clock() + math.min(3600, tonumber(secs)) }
        elseif rest:find("^last") then BRX.ZTime = { world = BRMap.world, part = "done" } end
        return
    end
    -- 2026-12-19 (owner: "they tried the commands when dubl was host, none worked"): host commands only run when the host types
    -- them; a friend's try was dropped without a word. Say so in the log (at most once per command and player every 30 s).
    local HOSTCMD = { swscan = true, zone = true, addzone = true, swbus = true, swportal = true }
    if not isLocal and (HOSTCMD[cmd] or Commands[cmd]) then
        BRX.cmdSaid = BRX.cmdSaid or {}
        local k = cmd .. "|" .. tostring(sender)
        if os.clock() - (BRX.cmdSaid[k] or -99) > 30 then
            BRX.cmdSaid[k] = os.clock()
            Log(string.format("command !%s from %s not run: only the host (the player hosting this lobby) can use it%s", cmd, tostring(sender),
                OX.IsHost() and "" or " - and this PC isn't the host"))
        end
    end
    if cmd == "swscan" and isLocal then
        local ok, err = pcall(SW.Scan, "!swscan", true)
        Say(ok and "Split Worlds scan written to HostTools\\splitworlds_scan.txt" or ("scan failed: " .. tostring(err)))
        return
    end
    -- 2026-12-20 (owner: "I'm in the zone and take no damage", screenshot next to the purple wall): where am I against the
    -- circle the damage uses? Typed, never polled.
    if cmd == "oxbig" then
        if isLocal or OX.IsHost() then return end
        local y, who = (rest or ""):match("^(%d+)%s+(.+)$")
        -- 2026-12-20 (Plaiz's log: "!oxbig 322 [OX] Plaiz100VR"): Say already puts "[OX] " in front, so the name came with it
        while who and who:find("^%[OX%]%s*") do who = who:gsub("^%[OX%]%s*", "", 1) end
        local me = OX.LocalPS()
        if y and OX.Valid(me) and OX.Lower(OX.Trim(who)) == OX.Lower(OX.PSName(me)) then
            if not BRMap.chatCard then BRMap.chatCard = true; Log("items: the host's card came by chat") end
            BRMap.guest = true
            pcall(BRX.ApplyCard, (BRMap.card or 0) + 1, tonumber(y), BRX.CARD + math.floor(BRMap.price or BRX.PRICE))
        end
        return
    end
    if cmd == "zonewhere" and isLocal then
        local s, me = BRMap.safe, OX.LocalPS()
        local pawn = OX.Valid(me) and OX.Prop(me, "PawnPrivate") or nil
        local l = OX.Valid(pawn) and OX.Call(pawn, "K2_GetActorLocation") or nil
        if not s or not l then Say("No zone circle right now.") return end
        local d = math.sqrt((l.X - s.x) ^ 2 + (l.Y - s.y) ^ 2)
        local h = Zone.hurt and Zone.hurt[OX.Addr(me)]
        local msg = string.format("You are %.0f m %s the zone wall (circle %.0f m wide). Zone damage on you: %s%s", math.abs(s.r - d) / 100,
            d > s.r and "OUTSIDE" or "inside", s.r / 50, h and ("ON, " .. BRX.AZ.Num(BRX.AZ.Dps(h.level)) .. " health a second") or "off", Zone.off and " | zone is OFF" or "")
        Say(msg); Log("zonewhere: " .. msg .. string.format(" | me %.0f,%.0f centre %.0f,%.0f r %.0f", l.X, l.Y, s.x, s.y, s.r))
        return
    end
    -- !help <command> and !addzone help: anyone may ask, the host's game answers (a guest's typed line reaches it by chat)
    local topic = cmd == "help" and OX.Trim(rest or "") or (cmd == "addzone" and OX.Lower(OX.Trim(rest or "")) == "help" and "addzone") or ""
    if topic ~= "" then
        if not OX.IsHost() then return end
        if not isLocal then                                -- friends: one answer every 5 s, so nobody floods the chat
            if os.clock() - (BRX.helpAt or -9) < 5 then return end
            BRX.helpAt = os.clock()
        end
        BRX.Help(topic)
        return
    end
    if cmd == "zoneview" and isLocal then                    -- on your own screen: the wall as players without OX see it
        if not BRX.FENCE.list then BRX.Screen("There is no zone wall in this match right now", 3) return end
        BRX.FENCE.plain = not BRX.FENCE.plain
        BRX.FENCE.View()
        BRX.Screen(BRX.FENCE.plain and "This is the wall players without OX see. !zoneview again = back" or "Your own wall is back", 4)
        return
    end
    if cmd == "addzone" and isLocal then BRX.AZ.Command(rest) return end
    if cmd == "zone" and isLocal and (BRX.AZ.plan or BRX.AZ.last) and OX.IsHost() and not BRX.AZ.HasOwn(OX.GetGameState()) then       -- the added zone
        local w = OX.Lower(OX.Trim(rest or ""))
        if w == "on" then w = "again" end
        if w:find("^damage") or w:find("^dmg") then BRX.AZ.Command(w) return end
        if w == "off" or w == "again" then BRX.AZ.Command(w) else Say("Added zone: " .. (BRX.AZ.plan and BRX.AZ.Text(BRX.AZ.plan) or "off") .. ". !zone on | off") end
        return
    end
    if cmd == "zone" and isLocal and OX.IsHost() then                                        -- 2026-12-18 owner: "an option to turn off the zone"
        local gs, w = OX.GetGameState(), OX.Lower(rest or "")
        if w:find("^damage") or w:find("^dmg") then BRX.AZ.Damage((w:gsub("^%a+%s*", "")))
        elseif w == "off" then
            pcall(ZoneEnd, gs); Zone.world, Zone.off = OX.Addr(gs), true
            Log("zone: off (!zone off)"); Say("Zone OFF for this match: no wall, no damage. !zone on brings it back.")
        elseif w == "on" then
            Zone = { world = OX.Addr(gs), hurt = {}, hp = {}, off = false, lastSet = BRX.ZoneLive() }
            Log("zone: on again (!zone on)"); Say("Zone ON again: it starts over from full size.")
        else
            Say("Zone is " .. ((Zone.off and "OFF") or "on") .. ". Type !zone off, !zone on or !zone damage 10. The launcher's Battle Royale tab sets it for every match.")
        end
        return
    end
    if cmd == "swbus" and isLocal then
        if OX.Lower(rest or "") == "off" then SW.BusOff(); Say("bus removed") return end
        local ok, msg = pcall(SW.BusTest)
        Say(ok and tostring(msg) or ("swbus failed: " .. tostring(msg)))
        return
    end
    -- 2026-12-20 (owner: "the portal is just a 3D thing, it isn't a portal" - BP_Hangman_BigPortal is only the frame and
    -- the see-through surface): one-off scan (typed, never polled) of the real portals and level portals in the map, to find
    -- the classes that actually teleport.
    if cmd == "swscan" and isLocal then
        local n = 0
        for _, cn in ipairs({ "GF1047LevelPortal", "GF1047Portal", "GF1047PortalWall" }) do
            local all = {}
            pcall(function() all = FindAllOf(cn) or {} end)
            Log("swscan: " .. #all .. " x " .. cn)
            for i, a in ipairs(all) do
                if i > 12 then break end
                if OX.Valid(a) then
                    n = n + 1
                    local cls, full, sc, lk, tgt, pc = "?", "?", "?", "?", "?", "?"
                    pcall(function() cls = a:GetClass():GetFullName() end)
                    pcall(function() full = a:GetFullName() end)
                    pcall(function() local v = a:GetActorScale3D(); sc = string.format("%.2f %.2f %.2f", v.X, v.Y, v.Z) end)
                    pcall(function() local v = a.LinkedPortal; lk = OX.Valid(v) and v:GetFullName() or "none" end)
                    pcall(function() tgt = tostring(a.TargetPortal) end)
                    pcall(function() local v = a.PortalClass; pc = OX.Valid(v) and v:GetFullName() or "none" end)
                    Log(string.format("swscan:   %s | class %s | scale %s | linked %s | target %s | portal class %s", full, cls, sc, lk, tgt, pc))
                end
            end
        end
        Say("scan written to the log (" .. n .. " actors)")
        return
    end
    if cmd == "swportal" and isLocal then
        if OX.Lower(rest or "") == "off" then SW.PortalsOff(); Say("giant portals removed") return end
        local ok, msg = pcall(SW.PortalTest)
        Say(ok and tostring(msg) or ("swportal failed: " .. tostring(msg)))
        return
    end
    if cmd == "dropbig" or cmd == "buybig" then                                               -- anyone may drop a Big Shield, for a squad mate
        if not OX.IsHost() or not BRMap.isCase or not BRMap.since or not BRX.On("items") then return end
        local who = isLocal and OX.LocalPS() or nil
        if not isLocal then for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do if OX.PSName(ps) == sender then who = ps break end end end
        if OX.Valid(who) and BRX.Big() then if cmd == "buybig" then BRX.Sell(who) else BRX.Drop(who, BRX.Big()) end end
        return
    end
    if cmd == "big" or cmd == "use" then                                   -- anyone in the match may use their own
        if not OX.IsHost() then return end
        if isLocal then local me = OX.LocalPS(); if OX.Valid(me) then BRX.Use(me, cmd == "big" and BRX.Big() or BRX.Find(cmd == "use" and rest or "")) end return end
        for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do if OX.PSName(ps) == sender then BRX.Use(ps, cmd == "big" and BRX.Big() or BRX.Find(cmd == "use" and rest or "")) return end end
        return
    end
    if cmd == "unstuck" or cmd == "stuck" then                             -- 2026-12-16: a player was stuck in a canyon and had to jump off the map
        if not OX.IsHost() then return end
        local who = isLocal and OX.LocalPS() or nil
        if not isLocal then for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do if OX.PSName(ps) == sender then who = ps break end end end
        if OX.Valid(who) then BRX.Unstuck(who, 0) end
        return
    end
    if cmd == "mode" or cmd == "modes" or cmd == "score" then BRX.PM.Command(cmd, rest, isLocal) return end
    if cmd == "warp" or cmd == "oxwarp" then BRX.WP.Command(cmd, rest, sender, isLocal) return end
    if cmd == "votemode" then
        if OX.IsHost() and OX.InMatch() then BRX.PM.Vote(isLocal and OX.PSName(OX.LocalPS()) or sender, rest) end
        return
    end
    if cmd == "kill" then
        local gs = OX.GetGameState()
        if not OX.IsHost(gs) or not OX.InMatch(gs) then return end
        local name = OX.Trim(rest)
        if name ~= "" and OX.Lower(name) ~= OX.Lower(sender) then
            if not isLocal then return end                                 -- only the host may pick somebody else
            if BRX.KillAll(OX.Lower(name)) then return end
            local ps, why = BRX.FindPS(name)
            if ps then BRX.Kill(ps, true) else BRX.Tell(OX.LocalPS(), why, 3) end
            return
        end
        if isLocal then BRX.Kill(OX.LocalPS(), false) return end
        for _, ps in ipairs(OX.PlayerStates(gs)) do if OX.PSName(ps) == sender then BRX.Kill(ps, false) return end end
        return
    end
    -- 2026-12-20: !rtv (rock the vote), after Splitgate Reborn's LobbyHost /rtv (Splitgate-Architects/Splitgate-Mods, MIT).
    -- Any player may type it; when 60% of the real players have, the match ends the way the host's !endmatch ends it.
    -- (Reborn's vote then picks the next map from a playlist; OX goes back to the lobby and the host picks.)
    if cmd == "rtv" or cmd == "rockthevote" then
        local gs = OX.GetGameState()
        if not OX.IsHost(gs) or not OX.InMatch(gs) then return end
        if InPreGame() then Say("!rtv works once the match has started.") return end
        RTV = (RTV and RTV.gs == OX.Addr(gs)) and RTV or { gs = OX.Addr(gs), who = {}, cool = 0 }
        if os.clock() < RTV.cool then Say("!rtv is cooling down - try again in " .. math.ceil(RTV.cool - os.clock()) .. " s.") return end
        local me = isLocal and OX.PSName(OX.LocalPS()) or sender
        local humans = 0
        for _, ps in ipairs(OX.PlayerStates(gs)) do if not OX.PSIsBot(ps) then humans = humans + 1 end end
        local need = math.max(1, math.ceil(humans * 0.6))
        local had = RTV.who[OX.Lower(me or "?")]
        RTV.who[OX.Lower(me or "?")] = true
        local n = 0
        for _ in pairs(RTV.who) do n = n + 1 end
        if had and n < need then Say(tostring(me) .. ", you already voted (" .. n .. "/" .. need .. ").") return end
        Say(tostring(me) .. " wants to end this match - !rtv (" .. n .. "/" .. need .. ")")
        if n >= need then
            RTV.who, RTV.cool = {}, os.clock() + 60
            Say("Vote passed - ending the match")
            if not NextPhase() then Say("Couldn't end the match") end
        end
        return
    end
    if not Commands[cmd] or not isLocal then return end

    if cmd == "lock" or cmd == "unlock" then
        Gate.locked = cmd == "lock"
        Gate.seen = {}
        if Gate.locked then
            local _, ps = Context()
            for _, p in ipairs(ps or {}) do Gate.seen[OX.Lower(p.name)] = true end
            Say("Lobby LOCKED - new players are removed (trusted players can still join). !unlock to open it.")
        else Say("Lobby UNLOCKED - anyone can join.") end
        return
    end
    if cmd == "whitelist" then
        local a = OX.Lower(OX.Trim(rest or ""))
        if a == "on" or a == "off" then
            Gate.wl = a == "on"
            Say(Gate.wl and "Whitelist ON - only trusted players can join (!trust <name>)." or "Whitelist OFF.")
        else
            local n = {}
            for k in pairs(Gate.trusted) do n[#n + 1] = k end
            Say("Whitelist " .. (Gate.wl and "ON" or "OFF") .. " | trusted: " .. (#n > 0 and table.concat(n, ", ") or "nobody yet") .. " | !whitelist on|off, !trust / !untrust <name>")
        end
        return
    end
    if cmd == "trust" or cmd == "untrust" then
        local n = OX.Lower(OX.Trim(rest or ""))
        if n == "" then Say("Usage: !" .. cmd .. " <name>") return end
        Gate.trusted[n] = (cmd == "trust") or nil
        Gate.Save()
        Say(cmd == "trust" and (n .. " is trusted (passes lock and whitelist)") or (n .. " is no longer trusted"))
        return
    end
    if cmd == "limit" then
        local v = tonumber(OX.Trim(rest or ""))
        if not v then Say("Player limit: " .. ((Gate.limit or 0) > 0 and tostring(Gate.limit) or "off") .. " | !limit <number> or !limit 0 for off") return end
        Gate.limit = math.max(0, math.floor(v))
        Say(Gate.limit > 0 and ("Player limit " .. Gate.limit .. " - newest players over it are removed (trusted players are kept).") or "Player limit off.")
        return
    end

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
            if (b.id ~= "" and b.id == q) or OX_BanName(b.name) == OX_BanName(q) then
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
        Say("Match: !start [force] !restart !endmatch !timeleft !time <set|add|remove> <m:ss> !zonelook <1-6> !zonespeed <fast|normal>")
        Say("How does a command work? Type !help and its name, like !help addzone")
        Say("Party modes: !modes shows them, !mode juggernaut | potato | switch | roulette | vampire | supervampire | bounty | mix, !mode off, !score. Players can vote: !votemode <name>")
        Say("Zone in any mode: !addzone (asks you how many circles, the times and the damage) | !addzone damage 10 | !addzone again | !addzone off")
        Say("!players !kick !ban !unban !banlist !addbot [n] !removebot [n] !r bots !shuffle !mute !unmute")
        Say("Lobby: !lock !unlock !whitelist on|off !trust <name> !untrust <name> !limit <n> | anyone: !rtv (vote to end the match)")
        Say("!pause !unpause !spec <player> !unspec <player> !team <player> <number> !swap <player> <player> !kd [player] !use <item> !unstuck !kill [player] !effects")
        Say("Music: !play <song name or youtube link> !queue !skip | only for you: !play !mysong <name> !songs !stop !vol <0-100>")
        Say("Ranked: !top !rank !last | Pass: !pass !passtop !rewards | Perf: !perf !fps !perfbench")
        Say("Spectating: !watch <name> !freecam !spot save <name> !spots !tour | Comp: !comp !ready !forcestart !series bo3 A B !poi add <name> !claim <poi> !compinfo")
        return
    end

    if cmd == "r" then                                     -- 2026-12-29 (owner): !r bots = all bots out, !r 3 = three of them
        local w = OX.Lower(OX.Trim(rest))
        if tonumber(w) then cmd = "removebot"
        elseif w ~= "bots" and w ~= "bot" and w ~= "boots" and w ~= "all" then Say("!r bots removes every bot, !r 3 removes three (host)") return
        else
            if where ~= "match" then Say("!r bots works in a match (set lobby bots in game settings).") return end
            if not authority then Say("Only the host can remove bots.") return end
            local function count() local n = 0; for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do if OX.PSIsBot(ps) then n = n + 1 end end return n end
            local before, world = count(), OX.Addr(OX.GetGameState())
            if before == 0 or not BotSpawner() then Say("There are no bots in this match.") return end
            local function step(left)                      -- one at a time, a tenth of a second apart: no freeze with 20 bots
                if OX.Addr(OX.GetGameState()) ~= world then return end
                local comp = BotSpawner()
                if left > 0 and comp and count() > 0 then
                    pcall(function() comp:RemoveOneBot() end)
                    OX.Later(100, function() step(left - 1) end)
                    return
                end
                OX.Later(1000, function()
                    if OX.Addr(OX.GetGameState()) ~= world then return end
                    local still = count()
                    Say(still == 0 and "All bots removed (" .. before .. ")" or string.format("Removed %d of %d bots, %d are still here - type !r bots again", math.max(0, before - still), before, still))
                end)
            end
            step(before)
            return
        end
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

    -- !pause / !unpause / !team / !swap (2026-12-16): ideas and the safe way to pause (slowing time to almost nothing, so chat keeps
    -- working) from Splitgate Reborn, MIT, (c) 2026 Daniel Klingel
    if cmd == "pause" or cmd == "unpause" then
        if where ~= "match" then Say("!" .. cmd .. " works in a match.") return end
        if not authority then Say("Only the host can !" .. cmd .. ".") return end
        local gs, gps = OX.GetGameState(), StaticFindObject("/Script/Engine.Default__GameplayStatics")
        if cmd == "pause" then Say("Match PAUSED - the host types !unpause to go on") end      -- said first: time still runs
        local ok, err = pcall(function() gps:SetGlobalTimeDilation(gs, cmd == "pause" and 0.001 or 1.0) end)
        if ok then BRX.paused = cmd == "pause" and OX.Addr(gs) or nil end
        Log(cmd .. ": " .. (ok and "ok" or tostring(err)) .. ", speed now " .. tostring(OX.Call(gps, "GetGlobalTimeDilation", gs)))
        if not ok then Say("Couldn't " .. cmd .. " the match") elseif cmd == "unpause" then Say("Match goes on!") end
        return
    end
    if cmd == "team" or cmd == "swap" then
        if where ~= "lobby" then Say("!" .. cmd .. " works in the lobby before the match.") return end
        if not authority then Say("Only the lobby leader can !" .. cmd .. ".") return end
        local vm, teams = GetLobbyVM(), {}
        OX.EachObj(OX.Prop(vm, "Teams"), function(t)
            local id, m = nil, {}
            pcall(function() id = t.TeamID.TeamID end)
            OX.EachObj(OX.Prop(t, "Players"), function(lp) m[OX.Addr(lp)] = true end)
            if id then table.insert(teams, { id = id, has = m }) end
        end)
        local function TeamOf(p) for _, t in ipairs(teams) do if t.has[OX.Addr(p.vm)] then return t.id end end end
        local function Move(p, id) return pcall(function() vm:AddOrMovePlayerToTeamAsync(p.vm, { TeamID = id }) end) end
        if #teams < 2 then Say("This mode has no teams to pick.") return end
        local p, left, err = OX.ResolveArgs(players, rest)
        if not p then Say(err .. ". Use !team <player> <1-" .. #teams .. "> or !swap <player> <player>") return end
        if cmd == "team" then
            local t = teams[tonumber(left) or 0]
            if not t then Say("Use !team <player> <1-" .. #teams .. ">") return end
            Say(Move(p, t.id) and (p.name .. " moved to team " .. left) or "Couldn't move " .. p.name)
            return
        end
        local q, _, err2 = OX.ResolveArgs(players, left)
        if not q then Say(err2 .. ". Use !swap <player> <player>") return end
        local a, b = TeamOf(p), TeamOf(q)
        if not a or not b or a == b then Say("Those two aren't on different teams.") return end
        Say(Move(p, b) and Move(q, a) and ("Swapped " .. p.name .. " and " .. q.name) or "Swap failed")
        return
    end

    -- 2026-12-19 (owner: better spectating): move a player into or out of the lobby's spectator slots
    if cmd == "spec" or cmd == "unspec" then
        if where ~= "lobby" then Say("!" .. cmd .. " works in the lobby before the match.") return end
        if not authority then Say("Only the lobby leader can !" .. cmd .. ".") return end
        local vm = GetLobbyVM()
        local p, _, err = OX.ResolveArgs(players, rest)
        if not p then Say(err .. ". Use !" .. cmd .. " <player>") return end
        local target, label = nil, nil
        if cmd == "spec" then
            pcall(function() target = vm.Spectators.TeamID.TeamID end)
            label = " is spectating"
        else
            local best = nil
            local function Count(t) local n = 0 OX.EachObj(OX.Prop(t, "Players"), function() n = n + 1 end) return n end
            OX.EachObj(OX.Prop(vm, "Teams"), function(t)
                local id, n = nil, Count(t)
                pcall(function() id = t.TeamID.TeamID end)
                if id and (not best or n < best.n) then best = { id = id, n = n } end
            end)
            if best then target = best.id else pcall(function() target = vm.FFATeam.TeamID.TeamID end) end
            label = " is playing"
        end
        if target == nil then Say("This lobby has no " .. (cmd == "spec" and "spectator slots" or "player team") .. ".") return end
        local ok = pcall(function() vm:AddOrMovePlayerToTeamAsync(p.vm, { TeamID = target }) end)
        Say(ok and (p.name .. label) or ("Couldn't move " .. p.name))
        return
    end

    if cmd == "shuffle" then
        if where ~= "lobby" then Say("!shuffle works in the lobby before the match.") return end
        if not authority then Say("Only the lobby leader can shuffle.") return end
        BRX.SHUF.Go()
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

    if (cmd == "giveitem" or cmd == "itemtest") and isLocal then           -- 2026-12-25: try items without looking for them in crates
        local gs, me = OX.GetGameState(), OX.LocalPS()
        if not OX.IsHost(gs) then BRX.Tell(me, "Only the host can do that", 3) return end
        if not OX.InMatch(gs) or not BRMap.isCase or not BRX.On("items") then BRX.Tell(me, "Items are only in Battle Royale on Onslaught maps", 4) return end
        local list = BRX.Items()
        if cmd == "itemtest" then BRX.ItemTest() return end
        local name, n = OX.Trim(rest or ""):match("^(.-)%s*(%d*)$")
        local i = BRX.Find(name)
        if not i then local l = {}; for k, it in ipairs(list) do l[k] = it.name end; BRX.Tell(me, "No item '" .. name .. "'. You have: " .. table.concat(l, ", "), 5) return end
        BRX.Bag(me).n[i] = math.min(list[i].most, BRX.Bag(me).n[i] + math.max(1, tonumber(n) or 1))
        BRX.Tell(me, "You have " .. BRX.Bag(me).n[i] .. " x " .. list[i].name .. " - press " .. tostring(BRX.KeyName(i)), 4)
        return
    end
    if cmd == "effects" then                                               -- names for own items: what the game has loaded right now
        local names, seen = {}, {}
        local ok, list = pcall(FindAllOf, "BlueprintGeneratedClass")
        for _, c in ipairs(ok and list or {}) do
            local full = ""
            if OX.Valid(c) then pcall(function() full = c:GetFullName() end) end
            local path = full:match("^%S+%s+(/%S+%.G[EA]_[%w_]+_C)$")
            if path and not seen[path] then seen[path] = true; names[#names + 1] = (path:find("%.GE_") and "effect  | " or "ability | ") .. path end
        end
        table.sort(names)
        local f = io.open(MOD_DIR .. "effects_found.txt", "w")
        if f then f:write("# Effects and abilities the game had loaded. Copy a line's two parts into effects.txt, see HOW_TO_MAKE_ITEMS.txt\n" .. table.concat(names, "\n") .. "\n"); f:close() end
        Log("effects: " .. #names .. " names in effects_found.txt")
        if not BRX.Screen(#names .. " effects and abilities saved in effects_found.txt", 5) then Say(#names .. " effects saved.") end
        return
    end

    if cmd == "zonelook" then
        local n = tonumber(rest:match("%d+") or "")
        if not authority then Say("Only the host can !zonelook.")
        elseif OX.Lower(rest):match("^%s*flow") or OX.Lower(rest):match("^%s*speed") then
            local was = rest:match("%d+")
            Say("Storm flow: " .. BRX.STORM.Speed(was) .. " of 10" .. (was and "" or ". !zonelook flow 1 to !zonelook flow 10") .. (BRX.STORM.Want() and "" or " (only seen with your own Zone color)"))
        elseif not n or n < 1 or n > 7 then Say("Zone wall: !zonelook 6 the real BR zone, 7 the real zone and a wall of your colour, 1 storm, 2 taller storm, 3 see-through, 4 both, 5 old purple (now " .. (Look.mix and 7 or Look.real and 6 or Look.n) .. "). See-through: !zonelook 3 <1-10>")
        else
            local name = SetLook(math.floor(n), tonumber(rest:match("%d+%s+(%d+)") or ""))
            Say("Zone wall look " .. math.floor(n) .. ": " .. name .. (n == 3 and (", strength " .. Look.s .. " of 10") or ""))
        end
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
            Log("start: spawned " .. n .. ", round " .. tostring(BRMap.idx) .. (why and (" (" .. tostring(why) .. ")") or ""))
            if (BRMap.idx or -1) >= 0 then Say(n > 0 and ("Spawned " .. n .. " player(s)") or "The match is already underway.") return end
            if BRMap.kicked then Say("Already starting...") return end
            if os.clock() - BRMap.since < 12 then
                BRMap.startAsked = true                    -- typed early: BRMapTick does it as soon as everything is in
                Say("Starting in " .. math.ceil(12 - (os.clock() - BRMap.since)) .. " seconds!")
                return
            end
            BRX.StartRounds()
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

    if cmd == "kick" and BRX.KickAll(OX.Lower(OX.Trim(rest)):gsub("%s+", " "), where, players) then return end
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
local LastToast = OX.ShGet("OX_TOAST")

LoadBans()

-- HostTools reads chat for every OX mod (see CHAT BUS in OXCommon), so it polls faster than its own work needs
OX.GameLoop(400, function()
    local ok, err = pcall(PollChat)
    if not ok then Log("chat ERROR: " .. tostring(err)) end
    -- OXComp (!ready, !forcestart) asks for the start here, so there is only one way to start a match
    if os.clock() - (BRX.beatAt or -9) > 2 then BRX.beatAt = os.clock(); OX.ShSet("OX_HOST_BEAT", tostring(os.clock())) end
    local want = OX.ShGet("OX_START")
    if want and want ~= "" then
        OX.ShSet("OX_START", "")
        local gs = OX.GetGameState()
        if gs and want == tostring(OX.Addr(gs)) and OX.IsHost(gs) then
            local oks, errs = pcall(OnCommand, "!start", OX.PSName(OX.LocalPS()), true)
            if not oks then Log("start ERROR: " .. tostring(errs)) end
        end
    end
end)
if OX.WatchLogins then OX.WatchLogins() end

-- landing spots ahead of time: 4 ms at a time, only until the list of this map is done
OX.GameLoop(50, function()
    if not BRMap.isCase then return end
    local steps = BRMap.steps
    local todo = steps and #steps > 0
    if not todo and (not BRMap.starts or BRMap.warm == true or os.clock() < (BRMap.warmAt or 0)) then return end
    local gs = OX.GetGameState()
    if not gs or OX.Addr(gs) ~= BRMap.world or not OX.InMatch(gs) then BRMap.steps = nil return end
    if todo then table.remove(steps, 1)() return end        -- this second's work first, one step per frame
    local ok, err = BRX.Part("landing spots", WarmSpots, gs)
    if not ok then BRMap.warm = true; Log("br map: landing spots ERROR: " .. tostring(err)) end
end)

-- the rest of a drop or a group spawn: one player every 100 ms, only while there is work
OX.GameLoop(100, function()
    if not BRMap.isCase or not (BRMap.dropQ or BRMap.more) then return end
    local gs = OX.GetGameState()
    if not gs or OX.Addr(gs) ~= BRMap.world or not tostring(PhaseTag()):find("Primary", 1, true) then BRMap.dropQ, BRMap.more = nil, false return end
    local ok, err = BRX.Part("drop", function() if not DropNext(gs) and BRMap.more then SpawnSquads(false) end end)
    if not ok then
        BRMap.dropQ, BRMap.more = nil, false
        if not BRMap.err then BRMap.err = true; Log("br map ERROR: " .. tostring(err)) end
    end
end)

-- THE MAP (2026-12-25, owner: "it also needs to show the map and where the zone is like in Onslaught BR"). Only Battle Royale has a
-- map screen, so this is an own panel with the same drawing (BRX.MapCanvas / MapBase): M opens and closes it, for the host and for
-- every friend with OX. Arena maps have no overhead picture in the game files: it is photographed once from above. The camera hangs just
-- above the highest start point and only sees what is below it, so roofs are not in the way. Plain colours without light (BaseColor).
BRX.AZ.SHOT = 1024
function BRX.AZ.Panel()
    local mgr = OX.Call(StaticFindObject("/Script/UI1047.Default__UI1047Helpers"), "GetSceneManager", OX.LocalPC())
    local root = OX.Valid(mgr) and OX.Prop(mgr, "SceneRoot") or nil
    local canvas, tree = OX.Valid(root) and OX.Prop(root, "SceneRootPanel") or nil, OX.Valid(root) and OX.Prop(root, "WidgetTree") or nil
    if not OX.Valid(canvas) or not OX.Valid(tree) then error("no UI scene root") end
    local function New(c) return StaticConstructObject(StaticFindObject("/Script/UMG." .. c), tree) end
    local D = { at = {} }
    local back, over, pic = New("Border"), New("Overlay"), New("Image")
    back:SetBrushColor({ R = 0.035, G = 0.045, B = 0.11, A = 0.9 })
    back:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
    pcall(function() back:SetClipping(1) end)                -- the first ring may reach past the edge
    back:SetContent(over)
    pic:SetVisibility(1)
    local a = over:AddChildToOverlay(pic)
    a:SetHorizontalAlignment(0); a:SetVerticalAlignment(0)
    over:AddChildToOverlay(BRX.MapCanvas(D, tree))
    local cs = canvas:AddChildToCanvas(back)
    cs:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
    cs:SetAlignment({ X = 0.5, Y = 0.5 })
    cs:SetAutoSize(true)
    cs:SetZOrder(640)
    pcall(function() back:SetRenderScale({ X = 0.75, Y = 0.75 }) end)
    back:SetVisibility(1)
    D.back, D.pic = back, pic
    return D
end
function BRX.AZ.Area(sf)                                   -- the piece of world on the map: middle, half size, camera height
    local full = ""
    pcall(function() full = OX.Lower(OX.GetGameState():GetFullName()) end)
    local st = BRX.AZ.startsOf == BRMap.world and BRX.AZ.starts or nil
    if not st then
        st = {}
        for _, o in ipairs(OX.FindAll(START_CLASSES)) do
            pcall(function() local l = o:K2_GetActorLocation(); if l.X and l.Z then st[#st + 1] = { x = l.X, y = l.Y, z = l.Z } end end)
        end
        BRX.AZ.starts, BRX.AZ.startsOf = st, BRMap.world
    end
    local at = #st >= 2 and BRX.AZ.Place(st) or { cx = sf.x, cy = sf.y, cz = sf.z or 0, r0 = sf.r, starts = {} }
    local top = nil
    for _, p in ipairs(at.starts) do top = math.max(top or p.z, p.z) end
    local out = { x = at.cx, y = at.cy, half = at.r0 * 1.04, z = (top or at.cz) + 350 }
    for k, v in pairs(BRX.HALF) do if full:find(k, 1, true) then out.x, out.y, out.half, out.known = 0, 0, v, true end end
    return out
end
function BRX.AZ.ShotFile(n)                                -- tries that never finished (the game closed while taking the photo)
    local path = MOD_DIR .. "mapphoto.try"
    if n == nil then
        local f = io.open(path, "r")
        local v = f and tonumber(f:read("*l") or "") or 0
        if f then f:close() end
        return v
    end
    local f = io.open(path, "w")
    if f then f:write(tostring(n)); f:close() end
end
function BRX.AZ.Shoot(M)                                   -- a camera of this PC only, never sent to anyone
    local gps, lib = StaticFindObject("/Script/Engine.Default__GameplayStatics"), StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    local cls, gs, A = StaticFindObject("/Script/Engine.SceneCapture2D"), OX.GetGameState(), M.area
    if not OX.Valid(gps) or not OX.Valid(lib) or not OX.Valid(cls) then error("no camera class") end
    -- a picture format without transparency: this kind of photo has 0 in it, which would show nothing on screen
    local rt = lib:CreateRenderTarget2D(gs, 16, 16, 2, { R = 0, G = 0, B = 0, A = 1 }, false, false)
    if not OX.Valid(rt) then error("no picture to draw on") end
    rt.OverrideFormat = 26
    lib:ResizeRenderTarget2D(rt, BRX.AZ.SHOT, BRX.AZ.SHOT)
    M.D.pic:SetBrushResourceObject(rt)                       -- the panel keeps it alive
    M.rt = rt
    -- straight down, up on the picture = +Y like the BR pictures (pitch -90, yaw 90). Turned here already: K2_SetActorRotation fails in
    -- the game ("expected 3 parameters", owner's match 2026-12-25), so there was no photo
    local at = { Rotation = { X = -0.5, Y = 0.5, Z = 0.5, W = 0.5 }, Translation = { X = A.x, Y = A.y, Z = A.z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local cam = gps:BeginDeferredActorSpawnFromClass(gs, cls, at, 1, nil, 0)
    if not OX.Valid(cam) then error("no camera") end
    M.cam = cam
    local c = OX.Prop(cam, "CaptureComponent2D")
    c.bCaptureEveryFrame, c.bCaptureOnMovement = false, false
    c.ProjectionType, c.OrthoWidth = 1, A.half * 2
    c.bAutoCalculateOrthoPlanes, c.bUpdateOrthoPlanes = false, false      -- on, it moves the camera back above the roof
    c.CaptureSource, c.TextureTarget = 7, rt
    gps:FinishSpawningActor(cam, at, 0)
    for _, ps in ipairs(OX.PlayerStates(gs)) do                             -- no players in the photo
        local pawn = OX.Prop(ps, "PawnPrivate")
        if OX.Valid(pawn) then pcall(function() c:HideActorComponents(pawn, true) end) end
    end
    c:CaptureScene()
    M.capture = c
end
function BRX.AZ.MapGone()
    local M = BRX.AZ.map
    BRX.AZ.map = nil
    if not M then return end
    if M.cam and OX.Valid(M.cam) then pcall(function() M.cam:K2_DestroyActor() end) end
    if M.D and OX.Valid(M.D.back) then pcall(function() M.D.back:RemoveFromParent() end) end
    if M.tried then BRX.AZ.ShotFile(0) end
end
-- 2026-12-25 (owner, BR on Core: "I couldn't see the map"): Battle Royale on a map without a ready picture gets the !addzone map
function BRX.AZ.NoPicture()
    if BRMap.noPic == nil then
        local full = ""
        pcall(function() full = OX.Lower(OX.GetGameState():GetFullName()) end)
        if full == "" then return false end
        BRMap.noPic = true
        for k in pairs(MAP_PIC) do if full:find("multiteam_" .. k, 1, true) then BRMap.noPic = false end end
        if full:find("hangman", 1, true) then BRMap.noPic = false end          -- the game's own BR has its own map
    end
    return BRMap.noPic
end
function BRX.AZ.BRZone()                                   -- a Battle Royale zone (ours or the host's) that needs this map
    local G = BRMap.gz
    local ring = nil
    if Zone.guest then ring = G and not G.custom and G.ring elseif BRMap.isCase then ring = Zone.ring end
    return ring and OX.Valid(ring) and BRX.AZ.NoPicture() or false
end
function BRX.AZ.Live()                                     -- is there an added zone in this match, ours or the host's?
    local gs, G = OX.GetGameState(), BRMap.gz
    if not gs or OX.Addr(gs) ~= BRMap.world or not BRMap.safe or Zone.world ~= BRMap.world or Zone.off then return false end
    if Zone.custom then return BRX.AZ.run ~= nil end
    if BRX.AZ.BRZone() then return true end
    return G ~= nil and G.custom == true and G.ring ~= nil and OX.Valid(G.ring)
end
function BRX.AZ.MapStep()                                  -- one thing per call, so nothing of it is a long frame
    local M, now = BRX.AZ.map, os.clock()
    if not BRX.AZ.Live() then
        if M and (M.world ~= BRMap.world or now - (M.seen or 0) > 3) then BRX.AZ.MapGone()
        elseif M and M.on and M.D then M.on = false; M.D.back:SetVisibility(1) end
        return
    end
    if M and (M.world ~= BRMap.world or M.D and not BRX.OnScreen(M.D.back)) then BRX.AZ.MapGone(); M = nil end
    if not M then BRX.AZ.map = { world = BRMap.world, step = 1, seen = now, at = now + 1 } return end
    M.seen = now
    if M.step == 1 and now >= M.at then
        M.area = BRX.AZ.Area(BRMap.safe); M.step = 2
    elseif M.step == 2 then
        M.D = BRX.AZ.Panel(); M.step = 3
    elseif M.step == 3 then                                  -- the picture: the BR one where the game has it, else a photo
        M.step = 5
        local pic = M.area.known and MapPicture() or nil
        if pic then
            M.D.pic:SetBrushFromTexture(pic, false); M.D.pic:SetVisibility(3)
        elseif BRX.AZ.ShotFile() >= 2 then
            Log("zone map: no photo, the game closed twice while taking one (delete HostTools\\mapphoto.try to try again)")
        else
            BRX.AZ.ShotFile(BRX.AZ.ShotFile() + 1)
            M.tried = true
            local t0 = os.clock()
            local ok, err = pcall(BRX.AZ.Shoot, M)
            Log(string.format("zone map: photo from above %.0f,%.0f height %.0f, %.0f wide: %s (%.0f ms)", M.area.x, M.area.y, M.area.z, M.area.half * 2,
                ok and "ok" or tostring(err), (os.clock() - t0) * 1000))
            if ok then M.D.pic:SetVisibility(3); M.step, M.at = 4, now + 1.5
            else M.failed, M.tried = true, nil; BRX.AZ.ShotFile(0) end                 -- an error isn't a crash: try again next match
        end
        BRX.Screen("Press M for the map and the zone", 5)
    elseif M.step == 4 and now >= M.at then                  -- once more: the first photo can miss things the graphics card didn't have ready
        M.shots = (M.shots or 0) + 1
        M.at = now + 1.5
        if M.shots == 1 then pcall(function() M.capture:CaptureScene() end)
        else
            M.step = 5
            if OX.Valid(M.cam) then pcall(function() M.cam:K2_DestroyActor() end) end
            M.cam, M.capture, M.tried = nil, nil, nil
            BRX.AZ.ShotFile(0)
        end
    end
    if M.on and M.D then BRX.MapBase(M.D, M.area.half, M.area.x, M.area.y) end
end
function BRX.AZ.MapKey()
    local M = BRX.AZ.map
    if not M or not M.D or M.step < 4 or not BRX.AZ.Live() or BRX.Typing() then return end
    if not M.on and OX.Bool(OX.Prop(OX.LocalPC(), "bShowMouseCursor")) then                 -- a menu is open
        if not BRX.AZ.BRZone() then return end               -- in Battle Royale it can be the game's own (empty) map, opened by the same M
        local cls = BRX.Cls("/MOD_Hangman/UI/HUD/Macromap/WBP_S_Macromap.WBP_S_Macromap_C")
        local mgr = OX.Call(StaticFindObject("/Script/UI1047.Default__UI1047Helpers"), "GetSceneManager", OX.LocalPC())
        if not OX.Valid(cls) or not OX.Valid(mgr) or not OX.Valid(OX.Call(mgr, "FindSceneOfClass", cls)) then return end
    end
    M.on = not M.on
    if M.on then BRX.MapBase(M.D, M.area.half, M.area.x, M.area.y) end
    M.D.back:SetVisibility(M.on and 3 or 1)
    if not M.said then M.said = true; Log("zone map: opened with M") end
end

-- THE SCANNER (2026-12-25, owner: "add scanners so whenever I test it with my friends it's there"). Every line starts with "zonescan".
-- It only reads. HOST: circle, everyone's place, storm on or off, health, and how each respawn ended. FRIEND: what arrived on their PC:
-- the wall, its paint, the circles, the map, and where their own body was after a respawn (did the host's move reach them?).
BRX.SCAN = { n = 0 }
function BRX.SCAN.Spot(ps)                                 -- where somebody is: x, y, z, distance past the wall (minus = inside)
    local pawn, sf = OX.Prop(ps, "PawnPrivate"), BRMap.safe
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) or not sf then return nil end
    local x, y, z = nil, nil, nil
    pcall(function() local l = pawn:K2_GetActorLocation(); x, y, z = l.X, l.Y, l.Z end)
    if not x then return nil end
    return x, y, z, math.sqrt((x - sf.x) ^ 2 + (y - sf.y) ^ 2) - sf.r, pawn
end
function BRX.SCAN.Say(text) Log("zonescan " .. (Zone.custom and "HOST " or "FRIEND ") .. text) end
function BRX.SCAN.Body(ps, who)                            -- a new body: where it is at once, after 0.6 s and after 2 s
    local world, out, first = BRMap.world, {}, OX.Addr(OX.Prop(ps, "PawnPrivate"))
    local function look(tag)
        if BRMap.world ~= world or not OX.Valid(ps) then return end
        local x, y, z, d, pawn = BRX.SCAN.Spot(ps)
        if x and OX.Addr(pawn) ~= first then x = nil end
        out[#out + 1] = tag .. " " .. (x and string.format("%.0f,%.0f,%.0f %s by %.0f", x, y, z, d > 0 and "OUTSIDE" or "inside", math.abs(d)) or "no body")
        if tag == "2s" then
            BRX.SCAN.Say("respawn " .. who .. ": " .. table.concat(out, " | "))
            local c = BRX.SCAN.count or { ok = 0, bad = 0 }
            BRX.SCAN.count = c
            if x and d > 0 then c.bad = c.bad + 1 elseif x then c.ok = c.ok + 1 end
        end
    end
    look("0s")
    OX.Later(600, function() look("0.6s") end)
    OX.Later(2000, function() look("2s") end)
end
function BRX.SCAN.Wall()
    local F, c, n = BRX.FENCE, Look.comp, 0
    for k, a in ipairs(F.list or {}) do if k > 1 and OX.Valid(a) then n = n + 1 end end
    local fence = F.list and string.format("blue pieces %d/%d%s, ", n, F.n, F.plain and " shown by !zoneview" or "") or "no blue pieces, "
    if F.list and F.list[2] and OX.Valid(F.list[2]) then     -- on a friend's PC this is what the model file says: 0 = you can walk through it
        local solid = OX.Call(OX.Prop(F.list[2], "StaticMeshComponent"), "GetCollisionEnabled")
        fence = fence .. "solid " .. tostring(solid) .. (tonumber(solid) and tonumber(solid) > 0 and " (WRONG, people get stuck)" or "") .. ", "
    end
    if not OX.Valid(c) then return fence .. "own wall MISSING" end
    local mat = "?"
    pcall(function() mat = OX.ClassName(c:GetMaterial(0)) end)
    return fence .. "own wall up, visible " .. tostring((OX.Call(c, "IsVisible"))) .. ", paint " .. mat
end
function BRX.SCAN.Map()
    local M = BRX.AZ.map
    if BRX.AZ.mapErr == BRMap.world then return "ERROR" end
    if not M then return "none" end
    return (M.on and "open" or "closed") .. ", step " .. M.step .. ", photo " .. (M.failed and "FAILED" or M.rt and "taken" or "no") .. ", opened " .. tostring(M.said == true)
end
function BRX.SCAN.Tick()
    local S, now = BRX.SCAN, os.clock()
    if not BRX.AZ.Live() then
        if S.world and (S.world ~= BRMap.world or now - S.seen > 5) then
            local c = S.count or { ok = 0, bad = 0 }
            Log(string.format("zonescan END: %d respawns ended inside, %d OUTSIDE", c.ok, c.bad))
            S.world, S.count, S.body = nil, nil, nil
        end
        return
    end
    S.seen = now
    if S.world ~= BRMap.world then S.world, S.at, S.count, S.body = BRMap.world, 0, nil, nil end
    local me = OX.LocalPS()
    if not Zone.custom and OX.Valid(me) then                 -- the host's own loop reports everybody's bodies (BRX.AZ.Bodies)
        local pawn = OX.Prop(me, "PawnPrivate")
        if OX.Valid(pawn) and not OX.Bool(OX.Prop(pawn, "bTearOff")) then
            local a = OX.Addr(pawn)
            if S.body and S.body ~= a then S.Body(me, "me") end
            S.body = a
        end
    end
    if now < S.at then return end
    S.at = now + 10
    local sf, nx = BRMap.safe, BRMap.nextRing
    S.Say(string.format("circle %.0f,%.0f r %.0f, next %s, wall %s, map %s", sf.x, sf.y, sf.r, nx and string.format("%.0f,%.0f r %.0f", nx.x, nx.y, nx.r) or "none", S.Wall(), S.Map()))
    if Zone.custom then
        local R, list = BRX.AZ.run, {}
        for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do
            local x, _, _, d, pawn = S.Spot(ps)
            local h, hp = Zone.hurt[OX.Addr(ps)], nil
            if x then pcall(function() hp = HealthOf(ps) end) end
            list[#list + 1] = OX.PSName(ps) .. (OX.PSIsBot(ps) and " (bot)" or "") .. " " .. (x and string.format("%s %.0f hp %s%s", d > 0 and "OUT" or "in", math.abs(d), tostring(hp), h and " STORM" or "") or "dead")
        end
        S.Say(string.format("part %s of circle %s/%s, phase %s: %s", tostring(R.part), tostring(R.i), tostring(#(BRX.AZ.plan or {})), tostring(PhaseTag()), table.concat(list, "; ")))
    elseif OX.Valid(me) then
        local x, y, z, d = S.Spot(me)
        S.Say(x and string.format("me %.0f,%.0f,%.0f %s by %.0f", x, y, z, d > 0 and "OUTSIDE" or "inside", math.abs(d)) or "me: no body")
    end
end

OX.GameLoop(500, function()                                -- the scanner of the added zone, on the host's and on every friend's PC
    if BRX.SCAN.err or not BRX.SCAN.world and not (Zone.custom or BRMap.gz and BRMap.gz.custom) then return end
    local ok, err = BRX.Part("zone scanner", BRX.SCAN.Tick)
    if not ok then BRX.SCAN.err = true; Log("zonescan ERROR: " .. tostring(err)) end
end)
OX.GameLoop(200, function()                                -- !addzone's own map
    if BRX.AZ.mapErr == BRMap.world or not BRX.AZ.map and not (Zone.custom or BRMap.gz and BRMap.gz.custom or BRX.AZ.BRZone()) then return end
    local ok, err = BRX.Part("zone map", BRX.AZ.MapStep)
    if not ok then BRX.AZ.mapErr = BRMap.world; Log("zone map ERROR: " .. tostring(err)); pcall(BRX.AZ.MapGone) end
end)
OX.GameLoop(200, function()                                -- the open map screen, 5 times a second
    if not BRX.bigOn then return end
    local ok, err = BRX.Part("big map", BRX.MapDraw)
    if not ok and not BRX.drawErr then BRX.drawErr = true; Log("big map drawing ERROR: " .. tostring(err)) end
end)

-- LOADED BEFORE THE FIGHT (2026-12-25; log of 12-20: first zone 123 ms, first legendary crate 76 ms, first shield use 32 ms, first
-- event 34 ms). Everything BR needs later is loaded in the warm-up, one thing every 0.3 s, and put on the game instance's own keep
-- list (the same way OXSkins keeps its models), because the engine throws away what nobody uses.
BRX.Warm = { world = nil, q = nil, n = 0, ms = 0, worst = 0, missing = {} }
function BRX.WarmList()
    local sm = StormMap()
    local list = { RING_MESH, RING_MAT, RING_MAT2, "/Engine/EngineMaterials/Widget3DPassThrough_Translucent.Widget3DPassThrough_Translucent",
        "/Engine/EngineResources/WhiteSquareTexture.WhiteSquareTexture", ARMS_MOVE, BRX.GLOW, BRX.BURST, BRX.ICON, BRX.ICON2 }
    if sm then list[#list + 1] = sm.rvt end
    if BRMap.isCase then
        for _, p in ipairs({ FALL_GE, STORM_GE, BRX.FENCE.mesh, BRX.MODEL, CRATE, STATION, SHOP, BRX.AIRDROP }) do list[#list + 1] = p end
        for _, it in ipairs(BRX.On("items") and BRX.Items() or {}) do        -- only effects of items this match has
            local fx = BRX.EFFECT[it.effect] or {}
            for _, p in ipairs(fx) do if type(p) == "string" and p:sub(1, 1) == "/" then list[#list + 1] = p end end
        end
        for _, e in pairs(BRX.EVENTS) do list[#list + 1] = e.ge; if e.path then list[#list + 1] = e.path end end
    end
    local seen, out = {}, {}
    for _, p in ipairs(list) do if p:sub(1, 1) == "/" and not seen[p] then seen[p] = true; out[#out + 1] = p end end
    return out
end
function BRX.Keep(o)
    return pcall(function()
        local W = BRX.Warm
        if not OX.Valid(W.gi) then W.gi = OX.Call(StaticFindObject("/Script/Engine.Default__GameplayStatics"), "GetGameInstance", OX.LocalPC()) end
        local list, a = W.gi.ReferencedObjects, OX.Addr(o)
        for i = 1, #list do if OX.Addr(list[i]) == a then return end end
        list[#list + 1] = o
    end)
end
function BRX.WarmTick()
    local W = BRX.Warm
    if not BRMap.since or not (BRMap.isCase or BRMap.guest) then return end
    if W.world ~= BRMap.world then W.world, W.q, W.n, W.ms, W.worst, W.missing = BRMap.world, BRX.WarmList(), 0, 0, 0, {} end
    if not W.q then return end
    local path = table.remove(W.q, 1)
    while path and OX.Valid(Loaded[path]) do path = table.remove(W.q, 1) end        -- still here from the last match
    if path then
        local t0 = os.clock()
        local o = LoadObj(path)
        if o then W.n = W.n + 1; BRX.Keep(o) else W.missing[#W.missing + 1] = path:match("([%w_]+)$") end
        local d = (os.clock() - t0) * 1000
        W.ms, W.worst = W.ms + d, math.max(W.worst, d)
        return
    end
    W.q = nil
    Log(string.format("warm-up: %d things loaded ahead, %.0f ms in all, worst %.0f ms%s", W.n, W.ms, W.worst, #W.missing > 0 and (", not there: " .. table.concat(W.missing, " ")) or ""))
end
OX.GameLoop(300, function()
    local ok, err = pcall(BRX.WarmTick)
    if not ok then BRX.Warm.q = nil; Log("warm-up ERROR: " .. tostring(err)) end
end)

OX.GameLoop(33, function()
    if BRX.FENCE.own then BRX.Part("storm colour", BRX.STORM.Tick) end
end)
-- The wall between two steps of the zone. 2026-12-30 (owner: "stutters whenever the zone closes", at 145 FPS): 30 steps a second are seen as
-- jumps of the wall's edge. While it moves it goes with every frame now, standing still 30 looks a second as before.
OX.GameLoop(1, function()
    local W = BRX.GLIDE
    if W.err or not BRX.FENCE.own then return end
    local now = os.clock()
    if now > (W.busy or 0) and now - (W.looked or -1) < 0.03 then return end
    W.looked = now
    local ok, err = BRX.Part("wall glide", W.Tick)
    if not ok then W.err = true; Log("zone: glide ERROR: " .. tostring(err)) end
end)
OX.GameLoop(200, function()                                -- the game's own screen effect outside the ring
    if BRX.ZFX.err or not BRMap.safe and not BRX.ZFX.mod then return end
    local ok, err = BRX.Part("zone screen", BRX.ZFX.Tick)
    if not ok then BRX.ZFX.err = true; Log("zone: screen effect ERROR: " .. tostring(err)); pcall(BRX.ZFX.Off) end
end)
OX.GameLoop(250, function()                                -- party modes
    if not BRX.PM.def then return end
    local ok, err = BRX.Part("party mode", BRX.PM.Tick)
    if not ok then
        BRX.PM.fails = (BRX.PM.fails or 0) + 1
        Log("party ERROR: " .. tostring(err))
        if BRX.PM.fails >= 3 then pcall(BRX.PM.End, "The party mode had an error and was switched off.") end
    end
end)
OX.GameLoop(250, function()                                -- !addzone: the questions and the added zone
    if not BRX.AZ.plan and not BRX.AZ.w then return end
    local ok, err = BRX.Part("added zone", BRX.AZ.Tick)
    if not ok then
        BRX.AZ.fails = (BRX.AZ.fails or 0) + 1
        Log("addzone ERROR: " .. tostring(err))
        if BRX.AZ.fails >= 3 then BRX.AZ.fails = 0; pcall(BRX.AZ.Off, OX.GetGameState()); Say("The added zone had an error and was removed.") end
    end
end)
OX.GameLoop(100, function()                                -- !addzone: new bodies are put inside the circle at once
    if not BRX.AZ.run or not Zone.custom or Zone.off or BRX.AZ.bodyErr then return end
    local gs = OX.GetGameState()
    if not gs or OX.Addr(gs) ~= Zone.world then return end
    local ok, err = BRX.Part("added zone spawns", BRX.AZ.Bodies, gs)
    if not ok then BRX.AZ.bodyErr = true; Log("addzone spawns ERROR: " .. tostring(err)) end
end)
-- Own items: pick-ups and the seconds of use, 4 times a second while such a match runs
OX.GameLoop(250, function()
    if not BRMap.since or not (BRMap.isCase or BRMap.guest) then BRX.live = nil return end
    local okk, ek = pcall(BRX.ReadKeys)
    if not okk and not BRX.keyErr then BRX.keyErr = true; Log("items: keys ERROR: " .. tostring(ek)) end
    if BRMap.guest and not BRMap.cardErr then
        local okc, ec = pcall(BRX.ReadCard)
        if not okc then BRMap.cardErr = true; Log("items: card ERROR: " .. tostring(ec)) end
    end
    if not BRX.Has() and not BRMap.isCase or BRMap.itemErr then return end
    local oks, es = BRX.Part("inventory tile", BRX.SlotTick)
    if not oks then
        BRX.slotFails, BRX.slotAt = (BRX.slotFails or 0) + 1, os.clock() + 3
        if OX.Valid(BRX.slotNew) then pcall(function() BRX.slotNew:RemoveFromParent() end) end      -- no half-made tile left behind
        BRX.slotNew, BRX.Slot = nil, nil
        Log("items: no slot in the menu (try " .. BRX.slotFails .. " of 3): " .. tostring(es))
    end
    local okb, eb = BRX.Part("shop tile", BRX.ShopTick)
    if not okb then
        local S = BRX.Shop
        if S and OX.Valid(S.tile) then pcall(function() S.tile:RemoveFromParent() end) end
        if S and OX.Valid(S.empty) then pcall(function() S.empty:SetVisibility(0) end) end
        BRX.Shop, BRX.shopFails, BRX.shopAt = nil, (BRX.shopFails or 0) + 1, os.clock() + 3
        Log("items: no tile in the shop (try " .. BRX.shopFails .. " of 3): " .. tostring(eb))
    end
    if not BRMap.isCase then return end
    local gs = OX.GetGameState()
    if not gs or OX.Addr(gs) ~= BRMap.world or not tostring(PhaseTag()):find("Primary", 1, true) then return end
    if os.clock() < (BRMap.itemAt or 0) then return end
    local ok, err = BRX.Part("items", BRX.ItemTick, gs)
    if not ok then                                         -- 2026-12-28: one error took the Big Shields away for the whole match
        BRMap.itemFails, BRMap.itemAt = (BRMap.itemFails or 0) + 1, os.clock() + 2
        BRMap.itemErr = BRMap.itemFails >= 10 or nil
        Log("items ERROR " .. BRMap.itemFails .. " of 10: " .. tostring(err))
    end
end)
OX.GameLoop(250, function()
    local H = BRX.ZHud
    if H and H.err then return end
    if not (Zone.custom or BRMap.gz and BRMap.gz.custom) and not (H and H.on) then return end
    local ok, err = BRX.Part("zone line", BRX.ZoneLine)
    if not ok then BRX.ZHud = BRX.ZHud or {}; BRX.ZHud.err = true; Log("zone: line ERROR: " .. tostring(err)) end
end)
OX.GameLoop(250, function()
    local H = BRX.PHud
    if H and H.err then return end
    if not BRX.PLine and not (H and H.on) then return end
    local ok, err = BRX.Part("party line", BRX.PartyLine)
    if not ok then BRX.PHud = BRX.PHud or {}; BRX.PHud.err = true; Log("party: line ERROR: " .. tostring(err)) end
end)
OX.GameLoop(50, function()                                 -- hide OX's own chat lines on this screen
    local H = BRX.Hush
    if H.err or not OX.InMatch(OX.GetGameState()) then return end
    local ok, err = BRX.Part("chat lines", H.Tick)
    if not ok then H.err = true; Log("chat lines ERROR: " .. tostring(err)) end
end)
OX.GameLoop(250, function()                                -- the Warp line: also runs once more after "off", to hide it
    local W = BRX.WP
    if W.hudErr or not W.world and not (W.hud and W.hud.on) then return end
    local ok, err = BRX.Part("warp line", W.Draw)
    if not ok then W.hudErr = true; Log("warp line ERROR: " .. tostring(err)); if W.hud and OX.Valid(W.hud.w) then pcall(function() W.hud.w:SetVisibility(1) end) end end
end)
OX.GameLoop(2000, function()
    if not BRX.WP.world or BRX.WP.err then return end
    pcall(BRX.WP.ReadKey)
    local ok, err = BRX.Part("warp", BRX.WP.Learn)
    if not ok then BRX.WP.err = true; Log("warp ERROR: " .. tostring(err)) end
end)
OX.GameLoop(50, function()                                 -- the shield prompt: 20 times a second, it has to be there at once
    if not BRMap.since or BRMap.itemErr or BRX.hudErr or not BRX.Has() then
        if BRX.Hud and BRX.Hud.ready and BRX.Hud.what then pcall(BRX.HudShow, nil) end
        return
    end
    local ok, err = BRX.Part("shield prompt", BRX.HudTick)
    if not ok then
        BRX.hudErr = true
        if BRX.Hud then BRX.Hud.ready = false; if OX.Valid(BRX.Hud.big) then pcall(function() BRX.Hud.big:SetVisibility(1) end) end end
        Log("items: shield prompt ERROR: " .. tostring(err))
    end
end)
function BRX.Click(shop)
    if not BRX.Slot and not (shop and BRX.Shop) then return end
    ExecuteInGameThread(function()
        local ok, err = pcall(function() if shop and BRX.Shop then BRX.ShopBuy() end; if BRX.Slot then BRX.DropHere() end end)
        if not ok then Log("items: click ERROR: " .. tostring(err)) end
    end)
end
RegisterKeyBind(Key.LEFT_MOUSE_BUTTON, function() BRX.Click(true) end)
RegisterKeyBind(Key.RIGHT_MOUSE_BUTTON, function() BRX.Click(false) end)
for name, word in pairs(BRX.KEYS) do                        -- all are registered once, only the ones in use do something
    if Key[word] then RegisterKeyBind(Key[word], function()
        if name == "M" and BRX.AZ.map then                 -- !addzone's map; one binding per key, so it can't get in the items' way
            ExecuteInGameThread(function()
                local ok, err = pcall(BRX.AZ.MapKey)
                if not ok then Log("zone map: key ERROR: " .. tostring(err)) end
            end)
        end
        local warp = BRX.WP and BRX.WP.world and name == BRX.WP.KEY
        if warp then
            ExecuteInGameThread(function()
                local ok, err = pcall(BRX.WP.Press)
                if not ok then Log("warp: key ERROR: " .. tostring(err)) end
            end)
        end
        if BRX.DROPKEYS[name] and not (BRX.live and BRX.live[name]) then BRX.Click(false) end      -- your own key keeps meaning "use"
        if warp or not (BRX.live and BRX.live[name]) then return end      -- the own Warp key never also uses an item
        ExecuteInGameThread(function()
            local ok, err = pcall(BRX.Press, name)
            if not ok then Log("items: key ERROR: " .. tostring(err)) end
        end)
    end) end
end

local Ticks = 0
OX.GameLoop(POLL_MS, function()
    Ticks = Ticks + 1
    if Ticks == 1 then Log("Poll loop running.") end
    if Ticks % 60 == 0 then pcall(RefreshSharedBans); pcall(BRX.PartReport); pcall(BRX.ZoneStatus) end
    if Ticks % math.max(1, math.floor(2000 / POLL_MS)) == 0 then pcall(ZoneColorTick) end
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
        -- on-screen messages from other OX mods (OXMusic), on this player's screen only: "id|seconds|text"
        local toast = OX.ShGet("OX_TOAST")
        if toast and toast ~= LastToast then
            LastToast = toast
            local secs, msg = toast:match("^[^|]*|(%d+)|(.*)$")
            if msg and where then BRX.Screen(msg, tonumber(secs)) end
        end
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
