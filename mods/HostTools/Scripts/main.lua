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

local function BotSpawner()
    local gs = OX.GetGameState()
    if not gs then return nil end
    local comp = nil
    pcall(function()
        local cdo = StaticFindObject("/Script/AIFramework1047.Default__AIF1047BotSpawningComponent")
        comp = cdo:FindBotSpawningComponent(gs, false)
    end)
    if OX.Valid(comp) then return comp end
    return nil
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
                Kick(p, "banned" .. (b.reason ~= "" and (": " .. b.reason) or ""))
            end
        end
    end
end

--------------------------------------------------------------------------------
-- Commands
--------------------------------------------------------------------------------
local Commands = { players = true, kick = true, ban = true, unban = true, banlist = true, start = true,
                   addbot = true, removebot = true, shuffle = true, mute = true, unmute = true, help = true }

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
                pcall(function() now = f.obj:GetCurrentTime() end)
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

local function OnCommand(text, sender, isLocal)
    local cmd, rest = text:match("^!(%a+)%s*(.*)$")
    if not cmd then return end
    cmd = OX.Lower(cmd)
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
        Say("!players !kick !ban !unban !banlist !start !addbot [n] !removebot [n] !shuffle !mute !unmute")
        Say("Ranked: !top !rank !last | Pass: !pass !passtop !rewards | Perf: !perf !fps !perfbench")
        Say("Comp: !comp !ready !forcestart !series bo3 A B !poi add <name> !claim <poi> !compinfo")
        return
    end

    if cmd == "addbot" or cmd == "removebot" then
        if where ~= "match" then Say("!" .. cmd .. " works in a match (set lobby bots in game settings).") return end
        if not authority then Say("Only the host can change bots.") return end
        local n = math.max(1, math.min(10, tonumber(OX.Trim(rest)) or 1))
        local comp = BotSpawner()
        if not comp then Say("No bot spawner in this mode.") return end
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

    if cmd == "start" then
        if where ~= "match" then Say("In the lobby, press Play to start. !start skips the in-match wait.") return end
        if not authority then Say("Only the host can !start.") return end
        local n, timers, waits, already = SkipWaiting()
        if already then
            Say("The match is already underway - !start only shortens the pre-game countdown.")
        elseif timers + waits == 0 then
            Say("No countdown to shorten right now.")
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

local Ticks = 0
OX.GameLoop(POLL_MS, function()
    Ticks = Ticks + 1
    if Ticks == 1 then Log("Poll loop running.") end
    if Ticks % 60 == 0 then pcall(RefreshSharedBans) end
    local ok, err = pcall(function()
        PollChat()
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

Log("Loaded. !help for commands | F5 diagnostic | Ctrl+F6 reload banlist.txt")
