--[[
    MatchReporter - match history + ranked leaderboard. Part of OX.

    Every finished match -> matches\<time>_<map>.json
    Then ratings.txt (Elo) and leaderboard.txt are updated.

    Chat (anyone in the match can use these; answers are posted by the host):
      !top        top 5 by rating
      !rank [name]  rating, position, W/L, K/D
      !last       result of the last recorded match
    F8 prints the live scoreboard + all stat tags to UE4SS.log.

    Reads only: GameState.PlayerArray/MatchState/CurrentExperienceBlock/GameScores,
                PlayerState name/bot/UniqueId/TeamID/ReplicatedStatsContainer.
]]

local OX = require("OXCommon")
local Log = OX.Logger("MatchReporter")
local MOD_DIR = OX.ModDir()
local POLL_MS = 2000  -- v5

-- Ranked settings
local START_RATING = 0          -- RP v3: everyone starts at Bronze IV, 0 RP
local K = 32
local INCLUDE_BOTS = false      -- bots never get a leaderboard row
local MIN_MATCH_SECONDS = 30
local MIN_PARTICIPANTS = 2
local RANKED_BR_ONLY = false    -- true = only battle royale matches change ratings (2026-12-15: every mode has a ladder)

-- Crash isolation (16:44 crash, EXCEPTION_ACCESS_VIOLATION right after these were added).
-- Each risky native read is OFF until proven safe; BREADCRUMBS logs before each read
-- so a crash shows which one it was.
local SAFE = { placements = true, alive = true, world = true }
local BREADCRUMBS = true
local Crumbed = {}
local function Crumb(what)
    if BREADCRUMBS and not Crumbed[what] then Crumbed[what] = true; Log("about to read: " .. what) end
end

local OUT_DIR = MOD_DIR .. "matches\\"
do
    local f = io.open(OUT_DIR .. ".keep", "a")
    if f then f:close() else OUT_DIR = MOD_DIR end
end
local RATINGS_PATH = MOD_DIR .. "ratings.txt"
local BOARD_PATH = MOD_DIR .. "leaderboard.txt"

-- Test mode (host: !testmode on/off): bot matches are rated, bot kills count, and
-- everything goes to ratings-test.txt / leaderboard-test.txt so real ranks stay clean.
local TEST_FLAG = MOD_DIR .. "testmode.txt"
local TEST = false
local function ApplyTestMode(on)
    TEST = on
    INCLUDE_BOTS = on
    RATINGS_PATH = MOD_DIR .. (on and "ratings-test.txt" or "ratings.txt")
    BOARD_PATH = MOD_DIR .. (on and "leaderboard-test.txt" or "leaderboard.txt")
end
do local f = io.open(TEST_FLAG, "r"); if f then f:close(); ApplyTestMode(true) end end

local function Say(msg) OX.Say(msg, Log) end

--------------------------------------------------------------------------------
-- Stats
--------------------------------------------------------------------------------
local function ReadStats(ps)
    local stats = {}
    pcall(function()
        ps.ReplicatedStatsContainer.Items:ForEach(function(_, e)
            local item = e:get()
            local tag = OX.Str(item.ID.TagName)
            if tag ~= "" then stats[tag] = item.Value end
        end)
    end)
    return stats
end

-- Find kills/deaths/assists among unknown stat tag names.
local EXCLUDE = { "streak", "multi", "double", "triple", "headshot", "melee", "portal",
                  "spree", "first", "longest", "best", "max", "team", "self", "suicide", "while" }
-- 2026-12-26 (owner's log: 12-25 ms once a minute, "24 players 23 ms"): every name was split and compared with all the words again for
-- every player, three times. A name never changes its meaning, so that is done once per name.
local StatName = {}
local function PickStat(stats, words)
    local best, bestLen = nil, math.huge
    for tag, v in pairs(stats) do
        local t = StatName[tag]
        if t == nil then
            local low = OX.Lower(tag)
            local last = low:match("([^%.]+)$") or low
            t = { last = last, len = #low }
            for _, x in ipairs(EXCLUDE) do if last:find(x, 1, true) then t = false break end end
            StatName[tag] = t
        end
        if t and t.len < bestLen then
            for _, w in ipairs(words) do
                if t.last == w then best, bestLen = v, t.len break end
            end
        end
    end
    return best
end

-- 2026-12-19 (kup's logs: the backup snapshot took 10-14 ms every 30 s, scores and placements under 8): PickStat compared every
-- stat name with word lists, 3 times for each of 24 players. A player's stats table is only replaced when it is read again
-- (one player per tick), so the answer is kept per table.
KDAMemo = setmetatable({}, { __mode = "k" })
local function KDA(stats)
    local m = KDAMemo[stats]
    if m then return m[1], m[2], m[3] end
    m = { PickStat(stats, { "kills", "kill", "eliminations", "elims" }) or 0,
          PickStat(stats, { "deaths", "death" }) or 0,
          PickStat(stats, { "assists", "assist" }) or 0 }
    KDAMemo[stats] = m
    return m[1], m[2], m[3]
end

--------------------------------------------------------------------------------
-- Snapshot
--------------------------------------------------------------------------------
local function MapName(gs)
    local n = OX.Str(OX.Prop(OX.Prop(gs, "MapData"), "MapName"))
    if n ~= "" then return n end
    return "unknown"
end

local function WorldName(gs)
    if not SAFE.world then return "" end
    Crumb("world name")
    -- NEVER call GetWorld(): UE4SS's GetWorld uses a vtable slot this build shifted;
    -- it crashed the game (2026-11-28 16:46). Parse the map from the full object path:
    -- "PortalWarsGameStateV2 /Game/Maps/.../HangmanR3_Main.HangmanR3_Main:PersistentLevel.X"
    local full = ""
    pcall(function() full = gs:GetFullName() end)
    return full:match("([%w_]+)%.[%w_]+:PersistentLevel") or full:match("/([%w_]+)%.") or ""
end

local function IsBR(world, map)
    local w, m = OX.Lower(world), OX.Lower(map)
    return w:find("hangman", 1, true) ~= nil or m:find("royale", 1, true) ~= nil or m:find("hangman", 1, true) ~= nil
end

-- BR ON ONSLAUGHT MAPS (2026-12-16): the world name says nothing there (MultiTeam_*), so such a match counted as a team match without
-- scores: everyone "#1", everyone got win XP. The BR round component on the game state is the sign (HostTools uses the same one).
local function IsZoneBR(gs)
    local yes = false
    pcall(function()
        local cls = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
        if OX.Valid(cls) then yes = OX.Valid(gs:GetComponentByClass(cls)) end
    end)
    return yes
end

-- Places there: the squad that was alive last is first; the game's own score only splits a tie. Nobody is first in a match that stopped
-- early (several squads still alive) or with one squad. Returns the units in order and whether somebody really won.
local function ZonePlaces(units, scores)
    local function better(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return (tonumber(scores[a.key]) or 0) > (tonumber(scores[b.key]) or 0)
    end
    table.sort(units, better)
    local place = 0
    for i, u in ipairs(units) do
        if i == 1 or better(units[i - 1], u) then place = i end
        u.place = place
    end
    local tied = 0
    for _, u in ipairs(units) do if u.place == 1 then tied = tied + 1 end end
    if tied > 1 then for _, u in ipairs(units) do if u.place == 1 then u.place = tied end end end
    return units, #units > 1 and tied == 1
end

local function PSFromActor(actor, depth)
    depth = depth or 0
    if depth > 4 or not OX.Valid(actor) then return nil end
    if OX.Lower(OX.ClassName(actor)):find("playerstate", 1, true) then return actor end
    local ps = OX.Prop(actor, "PlayerState")
    if OX.Valid(ps) then return ps end
    local c = OX.Prop(actor, "Controller")
    ps = c and OX.Prop(c, "PlayerState")
    if OX.Valid(ps) then return ps end
    local inst = OX.Prop(actor, "Instigator")
    if OX.Valid(inst) and OX.Addr(inst) ~= OX.Addr(actor) then
        local f = PSFromActor(inst, depth + 1)
        if f then return f end
    end
    local owner = OX.Call(actor, "GetOwner")
    if OX.Valid(owner) and OX.Addr(owner) ~= OX.Addr(actor) then return PSFromActor(owner, depth + 1) end
    return nil
end

local ASL = nil
local function ResolveKiller(hc)
    if not OX.Valid(hc) then return nil end
    ASL = OX.Valid(ASL) and ASL or StaticFindObject("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    local ctx = nil
    pcall(function() ctx = hc.DeathInfo.ContextHandle end)
    if ctx ~= nil and OX.Valid(ASL) then
        for _, fn in ipairs({ "EffectContextGetOriginalInstigatorActor", "EffectContextGetInstigatorActor",
                              "EffectContextGetEffectCauser" }) do
            local a = nil
            pcall(function() a = ASL[fn](ASL, ctx) end)
            local ps = PSFromActor(a)
            if ps then return ps end
        end
    end
    return PSFromActor(OX.Call(hc, "GetLastDamagedBy"))
end

local function Phase(gs)
    local tag = OX.Str(OX.Prop(OX.Prop(gs, "CurrentExperienceBlock"), "TagName"))
    local ms = OX.Str(OX.Prop(gs, "MatchState"))
    local ip = OX.Call(gs, "IsMatchInProgress")
    if ip == nil then ip = (ms == "InProgress") end
    return tag, ms, ip == true
end

-- Official placements: GameScores.Placements (TMap<int32 place, {Participants}>).
local function ReadPlacements(gs)
    local byTeam, byPlayer = {}, {}
    if not SAFE.placements then return byTeam, byPlayer end
    Crumb("official placements")
    pcall(function()
        gs.GameScores.Placements:ForEach(function(k, v)
            local place = k:get()
            v:get().Participants:ForEach(function(_, pe)
                local pp = pe:get()
                local tid, pname = nil, nil
                pcall(function() tid = pp.Participant.TeamID.TeamID end)
                pcall(function()
                    local ps = pp.Participant.Player:Get()
                    if OX.Valid(ps) then pname = OX.PSName(ps) end
                end)
                if pname and pname ~= "" then byPlayer[pname] = place
                elseif tid ~= nil then byTeam[tostring(tid)] = place end
            end)
        end)
    end)
    return byTeam, byPlayer
end

local function ReadScores(gs)
    local teams, players = {}, {}
    pcall(function()
        gs.GameScores.Scores:ForEach(function(k, v)
            local key, score = k:get(), v:get()
            local tid, pname = nil, nil
            pcall(function() tid = key.TeamID.TeamID end)
            pcall(function()
                local ps = key.Player:Get()
                if OX.Valid(ps) then pname = OX.PSName(ps) end
            end)
            if pname and pname ~= "" then players[pname] = score
            elseif tid ~= nil then teams[tostring(tid)] = score end
        end)
    end)
    return teams, players
end

local M = nil   -- current match record (forward-declared for Snapshot)

-- useCache: per-player stats come from M.statCache (refreshed a few players per tick)
-- instead of reading all 24 in one frame. The end-of-match snapshot always reads fresh.
local SnapProfAt = -100
SnapProfAt2 = -100
local function Snapshot(gs, useCache)
    local t0 = os.clock()
    -- PERF (2026-11-30): scores + placements cost 11-19 ms (TMap walks). A backup snapshot
    -- (useCache) refreshes them only every 4th time (~2 min) and reuses the last read in
    -- between; the end-of-match snapshot (useCache = nil) always reads fresh.
    local teams, pscores, placeTeam, placePlayer
    local reuse = useCache and M and M.sp and ((M.spCount or 0) % 4 ~= 0)
    if useCache and M then M.spCount = (M.spCount or 0) + 1 end
    if reuse then
        teams, pscores, placeTeam, placePlayer = M.sp.teams, M.sp.pscores, M.sp.placeTeam, M.sp.placePlayer
    else
        teams, pscores = ReadScores(gs)
    end
    local t1 = os.clock()
    if not reuse then
        placeTeam, placePlayer = ReadPlacements(gs)
        if M then M.sp = { teams = teams, pscores = pscores, placeTeam = placeTeam, placePlayer = placePlayer } end
    end
    local t2 = os.clock()
    -- PROFILE (2026-11-30): the backup snapshot costs 11-19 ms - name the slow part
    if useCache and (t2 - t0) > 0.008 and os.clock() - (SnapProfAt or -100) > 60 then
        SnapProfAt = os.clock()
        Log(string.format("snapshot parts: scores %.1f ms, placements %.1f ms", (t1 - t0) * 1000, (t2 - t1) * 1000))
    end
    -- map / world names are fixed for the match: read once (PERF 2026-11-30)
    local world = (M and M.cWorld) or WorldName(gs)
    if M and world ~= "" then M.cWorld = world end
    local tag, ms = Phase(gs)
    local players = {}
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local stats = nil
        if useCache and M and M.statCache then stats = M.statCache[OX.Addr(ps)] end
        if stats == nil then
            stats = ReadStats(ps)
            if useCache and M then M.statCache = M.statCache or {}; M.statCache[OX.Addr(ps)] = stats end
        end
        local k, d, a = KDA(stats)
        -- 2026-12-17: the backup snapshot (12-19 ms every 30 s) read name, id, bot and team of all 24 players again each time;
        -- the tick above already keeps them, and an id never changes
        local pa = useCache and M and OX.Addr(ps) or nil
        local pi = pa and M.pinfo and M.pinfo[pa] or nil
        if pi and pi.name == "" then pi = nil end
        local name = pi and pi.name or OX.PSName(ps)
        local isBot, team = nil, nil
        if pi then isBot, team = pi.bot, pi.team else isBot, team = OX.PSIsBot(ps), OX.PSTeam(ps) end
        local id = pa and M.ids and M.ids[pa] or nil
        -- 2027-01-02 (guests' logs: 15-20 ms every 30 s; 13 of 17 ids can't be read on a guest's PC and each miss was searched again every
        -- time): the backup snapshot tries twice per player. The end-of-match snapshot still reads everything fresh.
        local tries = pa and M.idTries and M.idTries[pa] or 0
        if id == nil and tries >= 2 then id = "" end
        if id == nil then
            id = OX.PSId(ps)
            if pa and id == "" then M.idTries = M.idTries or {}; M.idTries[pa] = tries + 1 end
            if pa and (id ~= "" or isBot) then M.ids = M.ids or {}; M.ids[pa] = id end
        end
        local hk = M and M.kd and M.kd[name]
        local allK, allD = k, d
        if not TEST then k, d = hk and hk.k or 0, hk and hk.d or 0 end   -- real-player kills only (test mode: all)
        table.insert(players, {
            name = name, id = id, bot = isBot, team = team,
            kills = k, deaths = d, assists = a, kills_incl_bots = allK, deaths_incl_bots = allD,
            score = pscores[name], stats = stats,
        })
    end
    local t3 = os.clock()
    local map = (M and M.cMap) or MapName(gs)
    if M and map ~= "" then M.cMap = map end
    local isHost, isBR = OX.IsHost(gs), IsBR(world, map)
    -- 2026-12-20 (Kup's 0.3.19 logs: snapshot 9-21 ms, scores+placements under 8): name the rest too, once a minute at most
    if useCache and (os.clock() - t0) > 0.008 and os.clock() - (SnapProfAt2 or -100) > 60 then
        SnapProfAt2 = os.clock()
        Log(string.format("snapshot parts: scores+places %.1f ms, %d players %.1f ms, map/host %.1f ms", (t2 - t0) * 1000, #players, (t3 - t2) * 1000, (os.clock() - t3) * 1000))
    end
    local lastAlive = {}
    if M and M.team_last_alive then for t, v in pairs(M.team_last_alive) do lastAlive[t] = v end end
    return {
        map = map, world = world, br = isBR, zbr = M ~= nil and M.zbr == true, experience = tag, match_state = ms, host = isHost,
        players = players, team_scores = teams, player_scores = pscores,
        place_by_team = placeTeam, place_by_player = placePlayer, team_last_alive = lastAlive,
    }
end

--------------------------------------------------------------------------------
-- Results: placement per player (1 = best). Teams if >1 team present, else FFA.
--------------------------------------------------------------------------------
local SPECTATOR_TEAMS = { [254] = true, [255] = true }   -- 254 seen for a spectating host

-- LADDERS (2026-12-15): every mode is ranked, each on its own board: br | team (arena, rounds) | ffa.
-- Told apart by the game's own final scores: teams hold scores = team mode, players hold them = FFA.
local LADDER_NAME = { br = "BR", team = "Team", ffa = "FFA" }
local function LadderOf(s)
    if not s then return nil end
    if s.br then return "br" end
    if s.zbr then return nil end                           -- Onslaught-map BR: places and XP, no RP yet (owner's decision)
    if next(s.team_scores or {}) ~= nil then return "team" end
    if next(s.player_scores or {}) ~= nil then return "ffa" end
    return nil
end

local EARLY_ALIVE_S = 5            -- seen alive this short before the leave = still in the match (players are read every 2 s)
local function Placements(s)
    local byTeam, teamList = {}, {}
    for _, p in ipairs(s.players) do
        if p.team ~= nil and SPECTATOR_TEAMS[p.team] then goto continue end
        local t = p.team ~= nil and tostring(p.team) or ("solo:" .. p.name)
        if not byTeam[t] then byTeam[t] = {}; table.insert(teamList, t) end
        table.insert(byTeam[t], p)
        ::continue::
    end
    local isTeams = #teamList > 1 and #teamList < #s.players
    -- FFA (2026-12-15): the game scores PLAYERS there. "Team" numbers mean nothing (late joiners all sit on team 0).
    local ladder = LadderOf(s)
    if ladder == "ffa" then isTeams = false end
    -- 2026-12-16 BUG: with one player per team (1v1, four solo squads) the team score was ignored and everyone was "#1".
    if ladder == "team" then isTeams = #teamList > 1 end

    local units = {}
    if s.br then
        -- Battle royale: rank squads by the game's official placement; fall back to
        -- when each squad last had someone alive (later = better).
        local haveOfficial = next(s.place_by_team) ~= nil or next(s.place_by_player) ~= nil
        for _, t in ipairs(teamList) do
            local place = s.place_by_team[t]
            if not place then
                for _, p in ipairs(byTeam[t]) do place = place or s.place_by_player[p.name] end
            end
            local u = { key = t, members = byTeam[t], official = place }
            if haveOfficial then u.score = -(place or 999)
            else u.score = s.team_last_alive[t] or 0 end
            table.insert(units, u)
        end
        table.sort(units, function(a, b) return a.score > b.score end)
        local place = 0
        for i, u in ipairs(units) do
            if i == 1 or u.score < units[i - 1].score then place = i end
            u.place = (haveOfficial and u.official) or place
        end
        -- 2026-12-17 BUG: after an early leave every squad still alive was "#1" (+125 RP and a win for each). They are only sure
        -- of the last place among the living: 3 alive = at least 3rd. One squad alive = it won.
        -- The same when the match is ended by force (12-16 05:55: 10 people got +125); there only an exact tie counts.
        if s.early or not haveOfficial then
            local window = s.early and EARLY_ALIVE_S or 0
            local last, open = 0, {}
            for _, u in ipairs(units) do last = math.max(last, s.team_last_alive[u.key] or 0) end
            for _, u in ipairs(units) do if not u.official and last - (s.team_last_alive[u.key] or 0) <= window then table.insert(open, u) end end
            s.open = #open
            if #open > 1 then
                s.nowin = true
                for _, u in ipairs(open) do u.open, u.place = true, #open end
            elseif #open == 1 then open[1].place = 1 end
            table.sort(units, function(a, b) return a.place < b.place end)
        end
        return units, true
    elseif s.zbr then
        for _, t in ipairs(teamList) do
            table.insert(units, { key = t, members = byTeam[t], score = s.team_last_alive[t] or 0 })
        end
        local won
        units, won = ZonePlaces(units, s.team_scores or {})
        s.nowin = not won
        return units, true
    elseif isTeams then
        for _, t in ipairs(teamList) do
            local score = s.team_scores[t]
            -- 2026-12-15 BUG: the game leaves a team with 0 rounds out of its score list; its KILLS were used instead, so a
            -- 3-0 winner was recorded as losing "16 to 3". With any official score present, missing = 0.
            if score == nil and ladder == "team" then score = 0 end
            if score == nil then  -- no official scores at all: fall back to team kills
                score = 0
                for _, p in ipairs(byTeam[t]) do score = score + (p.score or p.kills or 0) end
            end
            table.insert(units, { key = t, score = score, members = byTeam[t] })
        end
    else
        -- the winner holds the official score; everyone else by the game's own points, then kills
        for _, p in ipairs(s.players) do
            if not (ladder == "ffa" and SPECTATOR_TEAMS[p.team]) then
                local pts = p.stats and tonumber(p.stats["GameStats.Player.Score"]) or 0
                local score = p.score or p.kills or 0
                if ladder == "ffa" then score = (p.score or 0) * 1e9 + pts * 1000 + (p.kills or 0) end
                table.insert(units, { key = p.name, score = score, members = { p } })
            end
        end
    end
    table.sort(units, function(a, b) return a.score > b.score end)
    local place = 0
    for i, u in ipairs(units) do
        if i == 1 or u.score < units[i - 1].score then place = i end
        u.place = place
    end
    return units, isTeams
end

--------------------------------------------------------------------------------
-- Ratings: key | name | rating | matches | wins | losses | draws | kills | deaths | bot
--------------------------------------------------------------------------------
-- ===================== OX Ranked v3: Apex-style RP (2026-11-29) =====================
-- 6 tiers x 4 divisions (IV -> I, I best), 1200 RP per tier, 300 per division; Champion =
-- 7200+ RP AND top 10 on the leaderboard (others with 7200+ show Proelium I).
local GAME_RANKS = { "Bronze", "Silver", "Gold", "Platinum", "Diamond", "Proelium", "Champion" }
local RP_TIER, RP_DIV = 1200, 300
local CHAMPION_RP, CHAMPION_TOP = 7200, 10
local ROMAN = { [4] = "IV", [3] = "III", [2] = "II", [1] = "I" }
local ENTRY_COST = { 0, 10, 20, 30, 40, 50, 60 }          -- by tier index + 1
local PLACE_RP = { 125, 95, 70, 55, 45 }                -- 1st..5th among real squads
local TOP_HALF_RP = 30
local KILL_RP = { 25, 20, 17 }                          -- per kill for 1st..3rd
local KILL_RP_TOP_HALF, KILL_RP_REST, KILL_CAP = 13, 10, 6
local PROTECT_MATCHES = 3
local RankPos = {}                                      -- key -> leaderboard position (Sorted())

-- returns tierIndex (0-based), division (4..1), label
local function GameRank(rp, pos)
    rp = math.max(0, rp or 0)
    if rp >= CHAMPION_RP and pos and pos <= CHAMPION_TOP then
        local div = 4 - math.min(3, math.floor((rp - CHAMPION_RP) / RP_DIV))
        return 6, div, "Champion " .. ROMAN[div]
    end
    if rp >= CHAMPION_RP then return 5, 1, "Proelium I" end
    local idx = math.min(5, math.floor(rp / RP_TIER))
    local div = 4 - math.min(3, math.floor((rp - idx * RP_TIER) / RP_DIV))
    return idx, div, GAME_RANKS[idx + 1] .. " " .. ROMAN[div]
end
local function Tier(rp, pos) local _, _, l = GameRank(rp, pos) return l end

local Ratings = {}
local function TierOf(r) return Tier(r.rating, RankPos[r.key]) end

-- 2026-12-26 BUG: names like "Name | clan tag" are real, and "|" separates the columns of our files. They are saved with "/", so they
-- have to be looked up that way too.
-- (the saved RP of these players was never found again: they started over in every session)
local function Plain(n) return (tostring(n or ""):gsub("[|%c]", "/")) end
local function RKey(p) return "name:" .. OX.Lower(Plain(p.name)) end

local RP_HEADER = "# OX ranked RP v3"
local function LoadRatings()
    Ratings = {}
    local f = io.open(RATINGS_PATH, "r")
    if not f then return end
    -- New season: an Elo-era file (no RP header) is archived and RP starts fresh.
    local first = f:read("*l") or ""
    if first:sub(1, #RP_HEADER) ~= RP_HEADER then
        f:close()
        local arch = RATINGS_PATH:gsub("%.txt$", "") .. "-elo-archive-" .. os.date("%Y%m%d_%H%M%S") .. ".txt"
        os.rename(RATINGS_PATH, arch)
        Log("New RP season: old Elo ratings archived to " .. arch)
        return
    end
    for line in f:lines() do
        if line:sub(1, 1) ~= "#" then
            local c = {}
            for x in (line .. "|"):gmatch("([^|]*)|") do table.insert(c, OX.Trim(x)) end
            if #c >= 10 then
                Ratings[c[1]] = { key = c[1], name = c[2], rating = tonumber(c[3]) or START_RATING,
                    matches = tonumber(c[4]) or 0, wins = tonumber(c[5]) or 0, losses = tonumber(c[6]) or 0,
                    draws = tonumber(c[7]) or 0, kills = tonumber(c[8]) or 0, deaths = tonumber(c[9]) or 0,
                    bot = c[10] == "bot", peak = tonumber(c[11]) or tonumber(c[3]) or START_RATING,
                    streak = tonumber(c[12]) or 0, best_streak = tonumber(c[13]) or 0, top3 = tonumber(c[14]) or 0,
                    protect = tonumber(c[15]) or 0, floor = tonumber(c[16]) or 0 }
            end
        end
    end
    f:close()
end

local ME_PATH = MOD_DIR .. "me.txt"
local MyNameCache = nil
local function MyName()
    -- Only learn the name inside a match: in the menu the local PlayerState is called
    -- "Player" and that overwrote the real name (06:28 bug).
    local n = ""
    if OX.InMatch() then
        local ps = OX.LocalPS()
        n = ps and OX.PSName(ps) or ""
        if OX.Lower(n) == "player" then n = "" end
    end
    if n ~= "" and n ~= MyNameCache then
        MyNameCache = n
        local f = io.open(ME_PATH, "w"); if f then f:write(n); f:close() end
    end
    if not MyNameCache then
        local f = io.open(ME_PATH, "r"); if f then MyNameCache = OX.Trim(f:read("*a") or ""); f:close() end
        if MyNameCache and OX.Lower(MyNameCache) == "player" then MyNameCache = "" end
    end
    return (MyNameCache ~= "" and MyNameCache) or nil
end

local function Sorted()
    local list = {}
    for _, r in pairs(Ratings) do table.insert(list, r) end
    table.sort(list, function(a, b) return a.rating > b.rating end)
    RankPos = {}
    for i, r in ipairs(list) do RankPos[r.key] = i end
    return list
end

local function SaveRatings()
    local f = io.open(RATINGS_PATH, "w")
    if f then
        f:write(RP_HEADER .. " | key | name | rp | matches | wins | losses | draws | kills | deaths | bot | peak | streak | best_streak | top3 | protect | floor" .. string.char(10))
        for _, r in ipairs(Sorted()) do
            f:write(table.concat({ (r.key:gsub("|", "/")), (r.name:gsub("|", "/")), math.floor(r.rating + 0.5), r.matches,
                r.wins, r.losses, r.draws, r.kills, r.deaths, r.bot and "bot" or "human",
                math.floor((r.peak or r.rating) + 0.5), r.streak or 0, r.best_streak or 0, r.top3 or 0,
                r.protect or 0, r.floor or 0 }, " | ") .. string.char(10))
        end
        f:close()
    end
    local b = io.open(BOARD_PATH, "w")
    if b then
        b:write(string.format("OX LEADERBOARD  (updated %s)\n\n", os.date("%Y-%m-%d %H:%M")))
        b:write(string.format("%-4s %-24s %6s %-13s %4s %4s %4s %6s %5s %5s\n", "#", "Player", "RP", "Tier", "M",
            "W", "Top3", "K/D", "Peak", "Strk"))
        for i, r in ipairs(Sorted()) do
            local kd = r.deaths > 0 and r.kills / r.deaths or r.kills
            b:write(string.format("%-4d %-24s %6d %-13s %4d %4d %4d %6.2f %5d %5d%s\n", i, r.name:sub(1, 24),
                math.floor(r.rating + 0.5), TierOf(r),
                r.matches, r.wins, r.top3 or 0, kd, math.floor((r.peak or r.rating) + 0.5), r.best_streak or 0,
                r.bot and "  (bot)" or ""))
        end
        b:write("\nOX Ranked v3: RP, divisions IV -> I. Champion = 7200+ RP and top 10.\n")
        b:close()
    end
end

local function UpdateRatings(s)
    local allUnits, isTeams = Placements(s)
    -- Bots don't count at all: squads with no real player are not opponents.
    -- (Placement numbers stay the game's official ones.)
    local units = {}
    for _, u in ipairs(allUnits) do
        local human = INCLUDE_BOTS
        for _, m in ipairs(u.members) do if not m.bot then human = true end end
        if human then table.insert(units, u) end
    end
    local eligible = 0
    for _, p in ipairs(s.players) do if INCLUDE_BOTS or not p.bot then eligible = eligible + 1 end end
    if eligible < MIN_PARTICIPANTS or #units < 2 then
        Log("Not rated: not enough participants/teams.")
        return nil
    end

    -- Make sure everyone has a row; refresh display names.
    for _, p in ipairs(s.players) do
        if INCLUDE_BOTS or not p.bot then
            local k = RKey(p)
            Ratings[k] = Ratings[k] or { key = k, rating = START_RATING, matches = 0, wins = 0, losses = 0,
                                         draws = 0, kills = 0, deaths = 0, peak = START_RATING, streak = 0,
                                         best_streak = 0, top3 = 0 }
            Ratings[k].name = p.name
            Ratings[k].bot = p.bot
        end
    end

    -- RP v3: rank the REAL-player squads by the game's official order (bots never count).
    table.sort(units, function(x, y) return (x.place or 99) < (y.place or 99) end)
    local n = #units
    local hp = 0
    for i, u in ipairs(units) do
        if i == 1 or u.place ~= units[i - 1].place then hp = i end
        u.hplace = hp
    end
    local open = 0                                            -- squads still alive at an early leave: the place they are sure of
    for _, u in ipairs(units) do if u.open then open = open + 1 end end
    for _, u in ipairs(units) do if u.open then u.hplace = open end end
    local function PlaceRP(h)
        if n > 1 and h == n then return 0 end                 -- last real squad gets nothing
        if PLACE_RP[h] then return PLACE_RP[h] end
        if h <= math.ceil(n / 2) then return TOP_HALF_RP end
        return 0
    end
    local function KillValue(h)
        if KILL_RP[h] then return KILL_RP[h] end
        if h <= math.ceil(n / 2) then return KILL_RP_TOP_HALF end
        return KILL_RP_REST
    end

    local changes, breakdown = {}, {}
    Sorted()                                                  -- fresh RankPos for entry tiers
    for _, u in ipairs(units) do
        for _, p in ipairs(u.members) do
            local r = Ratings[RKey(p)]
            if r and (INCLUDE_BOTS or not p.bot) then
                local old = r.rating
                local idx = GameRank(old, RankPos[r.key])
                local entry = ENTRY_COST[idx + 1] or 0
                local place = PlaceRP(u.hplace)
                local kc = math.min(KILL_CAP, p.kills or 0)
                local kills = kc * KillValue(u.hplace)
                local new = math.max(0, old + place + kills - entry)
                local protected = false
                if (r.protect or 0) > 0 then
                    if new < (r.floor or 0) then new = r.floor; protected = true end
                    r.protect = r.protect - 1
                end
                local oldTier = math.min(5, math.floor(old / RP_TIER))
                local newTier = math.min(5, math.floor(new / RP_TIER))
                if newTier > oldTier then r.protect = PROTECT_MATCHES; r.floor = newTier * RP_TIER end
                r.rating = new
                r.peak = math.max(r.peak or new, new)
                if n >= 4 and u.hplace <= 3 then r.top3 = (r.top3 or 0) + 1 end
                r.matches = r.matches + 1
                r.kills = r.kills + (p.kills or 0)
                r.deaths = r.deaths + (p.deaths or 0)
                if s.nowin and u.open then                    -- not over for them: no win, no loss
                elseif u.hplace == 1 then
                    r.wins = r.wins + 1
                    r.streak = (r.streak or 0) + 1
                    r.best_streak = math.max(r.best_streak or 0, r.streak)
                else
                    r.losses = r.losses + 1
                    r.streak = 0
                end
                changes[p.name] = math.floor(new - old + 0.5)
                breakdown[p.name] = { place = place, kills = kills, kc = kc, entry = entry, hplace = u.hplace, n = n,
                                      protected = protected }
            end
        end
    end
    SaveRatings()
    return units, isTeams, changes, breakdown
end

--------------------------------------------------------------------------------
-- TEAM + FFA RP (2026-12-15). Same tiers, divisions, entry costs and promotion protection as BR. Keep in step with
-- applyLadder() in brain/src/ranked.js (the shared leaderboard computes it there; this is the local copy).
--------------------------------------------------------------------------------
local DUEL_RP = { 60, 0 }                 -- two teams: winner, loser
local DRAW_RP = 20
local FIELD_RP = { 75, 50, 35 }           -- three or more teams / FFA: 1st..3rd; rest of the top half 20; last 0
local FIELD_TOP_HALF = 20
local LADDER_KILL_RP, LADDER_KILL_CAP = 2, 15
local LADDER_MIN_HUMANS, LADDER_MIN_SECONDS = 4, 90

local function Active(p)                  -- really played: an idle joiner is neither rated nor an opponent
    if (p.kills or 0) + (p.deaths or 0) + (p.kills_incl_bots or 0) + (p.deaths_incl_bots or 0) > 0 then return true end
    return (p.stats and tonumber(p.stats["GameStats.Player.Damage"]) or 0) > 0
end

local function UpdateLadder(s, duration, reason)
    local all, isTeams = Placements(s)
    local function no(why) Log("Not rated: " .. why) return all, isTeams, nil, nil end
    if reason == "left_match" or not tostring(s.experience):find("PostGame", 1, true) then return no("the match didn't finish.") end
    if duration < LADDER_MIN_SECONDS then return no("match lasted " .. duration .. "s (< " .. LADDER_MIN_SECONDS .. "s).") end
    local units, humans = {}, 0
    for _, u in ipairs(all) do
        local m = {}
        for _, p in ipairs(u.members) do if (INCLUDE_BOTS or not p.bot) and Active(p) then table.insert(m, p) end end
        if #m > 0 then table.insert(units, { key = u.key, score = u.score, place = u.place, members = m }); humans = humans + #m end
    end
    if humans < (TEST and 2 or LADDER_MIN_HUMANS) or #units < 2 then
        return no("needs " .. LADDER_MIN_HUMANS .. " active real players on at least 2 sides (had " .. humans .. ").")
    end
    local n = #units
    local hp = 0
    for i, u in ipairs(units) do
        if i == 1 or u.place ~= units[i - 1].place then hp = i end
        u.hplace = hp
    end
    local draw = n == 2 and units[1].hplace == units[2].hplace
    local function placeRP(h)
        if draw then return DRAW_RP end
        if n == 2 then return DUEL_RP[h] or 0 end
        if h == n then return 0 end
        return FIELD_RP[h] or (h <= math.ceil(n / 2) and FIELD_TOP_HALF or 0)
    end
    local changes, breakdown = {}, {}
    Sorted()
    for _, u in ipairs(units) do
        for _, p in ipairs(u.members) do
            local k = RKey(p)
            local r = Ratings[k] or { key = k, rating = START_RATING, matches = 0, wins = 0, losses = 0, draws = 0, kills = 0,
                                      deaths = 0, peak = START_RATING, streak = 0, best_streak = 0, top3 = 0 }
            Ratings[k] = r
            r.name, r.bot = p.name, p.bot
            local old = r.rating
            local entry = ENTRY_COST[GameRank(old, RankPos[k]) + 1] or 0
            local place = placeRP(u.hplace)
            local kc = math.min(LADDER_KILL_CAP, p.kills or 0)
            local kills = kc * LADDER_KILL_RP
            local new, protected = math.max(0, old + place + kills - entry), false
            if (r.protect or 0) > 0 then
                if new < (r.floor or 0) then new = r.floor; protected = true end
                r.protect = r.protect - 1
            end
            local oldTier, newTier = math.min(5, math.floor(old / RP_TIER)), math.min(5, math.floor(new / RP_TIER))
            if newTier > oldTier then r.protect = PROTECT_MATCHES; r.floor = newTier * RP_TIER end
            r.rating, r.peak = new, math.max(r.peak or new, new)
            if n >= 4 and u.hplace <= 3 then r.top3 = (r.top3 or 0) + 1 end
            r.matches, r.kills, r.deaths = r.matches + 1, r.kills + (p.kills or 0), r.deaths + (p.deaths or 0)
            if draw then r.draws = (r.draws or 0) + 1
            elseif u.hplace == 1 then
                r.wins, r.streak = r.wins + 1, (r.streak or 0) + 1
                r.best_streak = math.max(r.best_streak or 0, r.streak)
            else r.losses, r.streak = r.losses + 1, 0 end
            changes[p.name] = math.floor(new - old + 0.5)
            breakdown[p.name] = { place = place, kills = kills, kc = kc, entry = entry, hplace = u.hplace, n = n, protected = protected }
        end
    end
    SaveRatings()
    return units, isTeams, changes, breakdown
end

-- Runs fn with another ladder's board loaded, then puts the BR board back (files: ratings-team.txt, ratings-ffa.txt).
local function WithLadder(ladder, fn, ...)
    if ladder ~= "team" and ladder ~= "ffa" then return fn(...) end
    local keep = { RATINGS_PATH, BOARD_PATH, Ratings, RankPos }
    local tail = "-" .. ladder .. (TEST and "-test" or "") .. ".txt"
    RATINGS_PATH, BOARD_PATH, RankPos = MOD_DIR .. "ratings" .. tail, MOD_DIR .. "leaderboard" .. tail, {}
    LoadRatings()
    Sorted()
    local ok, err = pcall(fn, ...)
    RATINGS_PATH, BOARD_PATH, Ratings, RankPos = keep[1], keep[2], keep[3], keep[4]
    if not ok then Log("ladder " .. ladder .. " ERROR: " .. tostring(err)) end
end

--------------------------------------------------------------------------------
-- ONE RP FOR EVERYONE (2026-12-29: players' ranks differed on every PC, each PC only counted the matches it was in).
-- The site (ox-brain) is the truth. The launcher writes its boards to shared-<ladder>.txt next to this mod, or on a PC with
-- OXBrain its helper writes them there. Format: "# at <unix time>", then pos | name | rp | ... Taken over outside matches only,
-- and only a copy that is newer than the last match, so a fresh result isn't undone by an old copy.
--------------------------------------------------------------------------------
MRShared = { at = 0, last = 0, seen = {}, wait = 45 }
function MRShared.Read(ladder)                             -- newest copy: rows, unix time, season
    local best, when, season = nil, 0, nil
    for _, path in ipairs({ MOD_DIR .. "shared-" .. ladder .. ".txt",
        (MOD_DIR:gsub("MatchReporter\\?$", "")) .. "OXBrain\\leaderboard" .. (ladder == "br" and "" or "-" .. ladder) .. ".txt" }) do
        local f = io.open(path, "r")
        if f then
            local rows, at, sn = {}, 0, nil
            for line in f:lines() do
                local t, q = line:match("^# at (%d+)%s*s?e?a?s?o?n?%s*(%d*)")
                if t then at, sn = tonumber(t) or 0, tonumber(q)
                elseif line:sub(1, 1) ~= "#" then
                    local name, rp = line:match("^%s*%d+%s*|%s*(.-)%s*|%s*(%d+)%s*|")
                    if name and name ~= "" then rows[#rows + 1] = { name = name, rp = tonumber(rp) } end
                end
            end
            f:close()
            if at > when and (#rows > 0 or sn) then best, when, season = rows, at, sn end      -- an empty board is real when it names its season
        end
    end
    return best, when, season
end
function MRShared.Season(ladder, season)                  -- the site started a new season (ranks reset): true once per PC
    local path = MOD_DIR .. "shared-season-" .. ladder .. ".txt"
    local f, old = io.open(path, "r"), nil
    if f then old = tonumber(f:read("*l") or ""); f:close() end
    if not season or old == season then return false end
    f = io.open(path, "w")
    if f then f:write(tostring(season)); f:close() end
    return f ~= nil and (old ~= nil or season > 1)         -- season 1 = the numbers from before; updating after a reset starts fresh too
end
function MRShared.Apply(rows)                              -- into the board that is loaded now; returns how many changed
    local n = 0
    for _, x in ipairs(rows) do
        local k = RKey(x)
        local r = Ratings[k]
        if not r then
            r = { key = k, name = x.name, rating = START_RATING, matches = 0, wins = 0, losses = 0, draws = 0, kills = 0,
                  deaths = 0, peak = START_RATING, streak = 0, best_streak = 0, top3 = 0 }
            Ratings[k] = r
            n = n + 1
        elseif math.floor(r.rating + 0.5) ~= x.rp then n = n + 1 end
        r.rating, r.peak = x.rp, math.max(r.peak or 0, x.rp)
    end
    return n
end
function MRShared.Tick()
    if TEST or os.clock() < MRShared.at then return end
    MRShared.at = os.clock() + 10
    for _, ladder in ipairs({ "br", "team", "ffa" }) do
        local rows, when, season = MRShared.Read(ladder)
        if rows and when ~= MRShared.seen[ladder] and when >= MRShared.last + (MRShared.last > 0 and MRShared.wait or 0) then
            MRShared.seen[ladder] = when
            WithLadder(ladder, function()
                local keep = RATINGS_PATH:gsub("%.txt$", "") .. "-before-shared.txt"      -- this PC's own numbers, saved once
                local old, f = io.open(keep, "r"), nil
                if old then old:close() else
                    f = io.open(RATINGS_PATH, "r")
                    if f then local t = f:read("*a"); f:close(); local w = io.open(keep, "w"); if w then w:write(t); w:close() end end
                end
                local fresh = MRShared.Season(ladder, season)
                if fresh then                              -- keep the old board in a file, start from the site's
                    local a, t = io.open(RATINGS_PATH, "r"), nil
                    if a then t = a:read("*a"); a:close() end
                    a = t and io.open((RATINGS_PATH:gsub("%.txt$", "")) .. "-before-season-" .. season .. ".txt", "w")
                    if a then a:write(t); a:close() end
                    if a or not t then Ratings = {}; Log("shared ranks: " .. ladder .. ": new season " .. season .. ", everyone starts again") end
                end
                local n = MRShared.Apply(rows)
                if n > 0 or fresh then SaveRatings(); Log(string.format("shared ranks: %s: %d of %d players updated from the site", ladder, n, #rows)) end
            end)
        end
    end
end

--------------------------------------------------------------------------------
-- LIVE RP (2026-11-29): during a BR, project what this player would get if the match
-- ended now, and write it to live.txt for the in-match HUD (LeaderboardUI draws it).
--   live|<rp>|<pos>|<delta>|<hplace>|<n>|<kills>|<placeRP>|<killRP>|<entry>|<alive 0/1>|<rated 0/1>
-- Squads = real-player squads only (bots never count). Alive squad -> worst case
-- place = number of real squads still alive; once wiped, the place is locked in.
--------------------------------------------------------------------------------
local LIVE_PATH = MOD_DIR .. "live.txt"
local LiveLast, LiveAt = nil, 0
local function WriteLive(line)
    if line == LiveLast then return end
    LiveLast = line
    local f = io.open(LIVE_PATH, "w")
    if f then f:write(line); f:close() end
end
local function LiveOff() WriteLive("off") end

-- 2026-12-19 (owner: the leaderboard page should "show the person playing a match and their points going up"):
-- the host writes every real player's squad, kills and alive state to OXBrain\live.json every 5 s; the OXBrain helper sends it
-- to the brain (POST /v1/live), which works out everyone's RP as if the match ended now for the live page.
MRFeed = { at = 0, path = (MOD_DIR:gsub("MatchReporter\\?$", "")) .. "OXBrain\\live.json" }
function MRFeed.Write(text)
    local f = io.open(MRFeed.path, "w")
    if f then f:write(text); f:close() end
end
function MRFeed.Id() return tostring(M and M.snapshot and M.snapshot.world or "?") .. "|" .. tostring(M and M.started or 0) end
function MRFeed.Tick()
    if os.clock() < MRFeed.at then return end
    MRFeed.at = os.clock() + 5
    local s = M and M.snapshot
    if not (s and s.br and s.host and M.started) then return end
    local squads, order, bots = {}, {}, 0
    for _, r in ipairs(M.roster or {}) do
        local t = r.team
        if r.bot then bots = bots + 1
        elseif not (t ~= nil and SPECTATOR_TEAMS[t]) then
            local key = t ~= nil and tostring(t) or ("solo:" .. r.name)
            local q = squads[key]
            if not q then q = { alive = false, players = {} }; squads[key] = q; table.insert(order, key) end
            if r.alive then q.alive = true end
            table.insert(q.players, { name = r.name, alive = r.alive and true or false, kills = (M.kd and M.kd[r.name] and M.kd[r.name].k) or 0 })
        end
    end
    -- a squad keeps the place it had when it was wiped (squads alive at that moment + 1)
    M.feed_place = M.feed_place or {}
    local aliveN = 0
    for _, key in ipairs(order) do if squads[key].alive then aliveN = aliveN + 1 end end
    local list = {}
    for _, key in ipairs(order) do
        local q = squads[key]
        if q.alive then M.feed_place[key] = nil
        elseif not M.feed_place[key] then M.feed_place[key] = aliveN + 1 end
        q.place = M.feed_place[key]
        table.insert(list, q)
    end
    MRFeed.sent = true
    MRFeed.Write(OX.Json({ format = 1, id = MRFeed.Id(), map = s.map, started = os.date("!%Y-%m-%dT%H:%M:%SZ", M.started),
        elapsed_s = os.time() - M.started, bots = bots, squads = list }))
end
function MRFeed.End()
    if not MRFeed.sent then return end
    MRFeed.sent = nil
    MRFeed.Write(OX.Json({ format = 1, id = MRFeed.Id(), ended = true }))
end

local function LiveTick(gs)
    if os.clock() < LiveAt then return end
    LiveAt = os.clock() + 1.0
    pcall(MRFeed.Tick)
    if not (M and M.snapshot and M.snapshot.br) then LiveOff() return end
    local me = MyName()
    if not me then return end
    -- squads: team -> { human = bool, alive = bool, mine = bool }
    local squads, order = {}, {}
    for _, r in ipairs(M.roster or {}) do       -- built once per tick by Tick()
        local t = r.team
        if not (t ~= nil and SPECTATOR_TEAMS[t]) then
            local key = t ~= nil and tostring(t) or ("solo:" .. r.name)
            local q = squads[key]
            if not q then q = { human = false, alive = false, mine = false }; squads[key] = q; table.insert(order, key) end
            if INCLUDE_BOTS or not r.bot then q.human = true end
            if r.alive then q.alive = true end
            if r.name == me then q.mine = true end
        end
    end
    local n, alive, mine = 0, 0, nil
    for _, key in ipairs(order) do
        local q = squads[key]
        if q.human then
            n = n + 1
            if q.alive then alive = alive + 1 end
            if q.mine then mine = q end
        end
    end
    if not mine then LiveOff() return end
    M.live_n = math.max(M.live_n or 0, n)             -- squads that left still count as beaten
    n = M.live_n
    local hplace
    if mine.alive then
        hplace = math.max(1, alive)
        M.live_locked = nil
    else
        M.live_locked = M.live_locked or math.max(1, alive + 1)
        hplace = M.live_locked
    end
    local function PlaceRP(h)
        if n > 1 and h == n then return 0 end
        if PLACE_RP[h] then return PLACE_RP[h] end
        if h <= math.ceil(n / 2) then return TOP_HALF_RP end
        return 0
    end
    local function KillValue(h)
        if KILL_RP[h] then return KILL_RP[h] end
        if h <= math.ceil(n / 2) then return KILL_RP_TOP_HALF end
        return KILL_RP_REST
    end
    local kills = 0
    if TEST then
        for _, p in ipairs(M.snapshot.players) do if p.name == me then kills = p.kills_incl_bots or 0 end end
    else
        kills = (M.kd and M.kd[me] and M.kd[me].k) or 0
    end
    local r = Ratings[RKey({ name = me })]
    local rp = r and r.rating or START_RATING
    if not M.live_pos then Sorted(); M.live_pos = (r and RankPos[r.key]) or 0 end
    local idx = GameRank(rp, M.live_pos > 0 and M.live_pos or nil)
    local entry = ENTRY_COST[idx + 1] or 0
    local placeRP = PlaceRP(hplace)
    local kc = math.min(KILL_CAP, kills)
    local killRP = kc * KillValue(hplace)
    local delta = math.max(0, rp + placeRP + killRP - entry) - rp
    if r and (r.protect or 0) > 0 and rp + delta < (r.floor or 0) then delta = (r.floor or 0) - rp end
    local rated = (n >= 2) and 1 or 0
    WriteLive(string.format("live|%d|%d|%d|%d|%d|%d|%d|%d|%d|%d|%d", math.floor(rp + 0.5), M.live_pos,
        math.floor(delta + 0.5), hplace, n, kills, placeRP, killRP, entry, mine.alive and 1 or 0, rated))
end

--------------------------------------------------------------------------------
-- Match tracking
--------------------------------------------------------------------------------
local Last = nil   -- summary of the last recorded match

local function NewMatch(gs)
    M = { gs_addr = OX.Addr(gs), started = nil, was_in_progress = false, written = false,
          phases = {}, last_phase = "", snapshot = nil, team_last_alive = {} }
end

local function FinishBody(reason)
    if not M or M.written or not M.snapshot or not M.was_in_progress then return end
    M.written = true
    local s = M.snapshot
    s.early = s.br and reason ~= "match_ended"
    if s.early then                                           -- the snapshot can be 30 s old, this list is not
        s.team_last_alive = {}
        for t, v in pairs(M.team_last_alive or {}) do s.team_last_alive[t] = v end
    end
    local ended = os.time()
    local duration = M.started and (ended - M.started) or 0

    local units, isTeams, changes, breakdown = nil, nil, nil, nil
    local unfinished = false
    -- 2026-12-26: party modes (HostTools !mode) change the rules, so the match gives no RP. The host's own flag decides what is sent to the
    -- server; the chat line only stops the friends' PCs from showing points that will never come.
    local party = M.party or (OX.ShGet("OX_PARTY") or "") == tostring(M.gs_addr)
    if s.host and party then party = OX.ShGet("OX_PARTY") == tostring(M.gs_addr) end      -- a guest typing !oxparty changes nothing here
    if party and s.host then OX.ShSet("OX_PARTY", "") end
    local ladder = not party and LadderOf(s) or nil
    if party then
        units, isTeams = Placements(s)
        Log("Not rated: a party mode was on in this match.")
    elseif not s.br and (RANKED_BR_ONLY or not ladder) then
        units, isTeams = Placements(s)
        Log(s.zbr and "Not rated: Battle Royale on an Onslaught map gives places and XP, no RP." or
            "Not rated: the game gave no final score (world " .. tostring(s.world) .. ").")
    elseif not s.br then
        for _, p in ipairs(s.players) do
            local r = Ratings[RKey(p)]
            p.old_rating = r and r.rating or START_RATING
            p.old_pos = r and RankPos[r.key] or nil
        end
        units, isTeams, changes, breakdown = UpdateLadder(s, duration, reason)
    elseif s.host and Placements(s) and (s.open or 0) > 1 then
        -- the host leaving or ending it stops the match for everybody. The server can't rate a match without a winner, so neither do we
        units, isTeams = Placements(s)
        unfinished = true
        Log("Not rated: " .. (s.early and "the host left" or "the match was ended") .. " with " .. s.open .. " squads alive.")
    elseif duration >= MIN_MATCH_SECONDS then
        for _, p in ipairs(s.players) do
            local r = Ratings[RKey(p)]
            p.old_rating = r and r.rating or START_RATING
            p.old_pos = r and RankPos[r.key] or nil
        end
        units, isTeams, changes, breakdown = UpdateRatings(s)
    else
        Log("Not rated: match lasted " .. duration .. "s (< " .. MIN_MATCH_SECONDS .. "s).")
    end

    for _, p in ipairs(s.players) do
        p.rating_change = changes and changes[p.name] or nil
        p.rating_breakdown = breakdown and breakdown[p.name] or nil
    end

    local rec = {
        format = 1, reason = reason,
        started = M.started and os.date("!%Y-%m-%dT%H:%M:%SZ", M.started) or nil,
        ended = os.date("!%Y-%m-%dT%H:%M:%SZ", ended), duration_s = duration,
        map = s.map, world = s.world, battle_royale = s.br, ladder = ladder, experience = s.experience, final_match_state = s.match_state,
        reporter_is_host = s.host, mode = isTeams and "teams" or "ffa", rated = changes ~= nil,
        placements = {}, team_scores = s.team_scores, player_scores = s.player_scores,
        players = s.players, phases = M.phases,
    }
    if units then
        for _, u in ipairs(units) do
            local names = {}
            for _, p in ipairs(u.members) do table.insert(names, p.name) end
            table.insert(rec.placements, { place = u.place, unit = u.key, score = u.score, official = u.official, players = names })
        end
    end

    local safeMap = (s.map or "map"):gsub("[^%w_%-]", "_")
    local path = OUT_DIR .. os.date("%Y%m%d_%H%M%S", ended) .. "_" .. safeMap .. ".json"
    local f = io.open(path, "w")
    if f then f:write(OX.Json(rec)); f:write("\n"); f:close(); Log("Match saved: " .. path)
    else Log("ERROR: cannot write " .. path) end
    -- 2026-12-10: the match host also hands BR results to OXBrain, whose helper sends them to the shared
    -- leaderboard (the brain re-checks and computes RP itself; only PCs with a host key are accepted).
    if s.host and ladder and not unfinished then
        local fn = "outbox\\" .. os.date("%Y%m%d_%H%M%S", ended) .. "_" .. safeMap .. ".json"
        local ob = io.open((MOD_DIR:gsub("MatchReporter\\?$", "")) .. "OXBrain\\" .. fn, "w")
            or io.open(MOD_DIR .. fn, "w")                 -- 2026-12-29: the launcher sends these; it makes the folder on a PC with a host key
        if ob then ob:write(OX.Json(rec)); ob:close(); Log("Match queued for the OX brain") end
    end

    -- Short summary for !last and an end-of-match chat line.
    local summary
    if units and #units > 0 then
        local top = units[1]
        local names = {}
        for _, p in ipairs(top.members) do table.insert(names, p.name) end
        local who = table.concat(names, " + ")
        if (s.br or s.zbr) and s.nowin then
            summary = string.format("BR on %s ended without a winner (%d squads)", s.map, #units)
        elseif s.br or s.zbr then
            summary = string.format("%s won BR on %s (%d squads)", who, s.map, #units)
        elseif isTeams then
            summary = string.format("%s won on %s (%s pts)", who, s.map, tostring(top.score))
        else
            local p = top.members[1]                          -- top.score is a number made for sorting (1004500029 = 4500 pts, 29 kills)
            local pts = p.stats and tonumber(p.stats["GameStats.Player.Score"])
            summary = string.format("%s won FFA on %s (%s%d kills)", who, s.map, pts and string.format("%d pts, ", pts) or "", p.kills_incl_bots or p.kills or 0)
        end
    else
        summary = string.format("Match on %s recorded (%ds, unrated)", s.map, duration)
    end
    Last = summary
    Say((TEST and "[TEST MODE] " or "") .. summary)

    -- OX Pass feed: one line per real player. OXPass (separate mod) turns these into XP.
    -- time | match_id | name | place | squads | kills | deaths | won | br | duration_s
    -- Unrated matches (e.g. you + bots) still feed the pass; kill XP is real-player kills only.
    local feedUnits = units
    if not feedUnits then pcall(function() feedUnits = Placements(s) end) end
    if feedUnits and #feedUnits > 0 and duration >= MIN_MATCH_SECONDS then
        units = units or feedUnits
        local placeOf, fieldSize = {}, #feedUnits
        for _, u in ipairs(feedUnits) do for _, m in ipairs(u.members) do placeOf[m.name] = u.place end end
        -- places are the game's official BR numbers (bot squads included), so the field
        -- size for "top half / top 3" must count every squad, not just rated ones
        local allUnits = nil
        pcall(function() allUnits = Placements(s) end)
        if allUnits then
            fieldSize = math.max(fieldSize, #allUnits)
            for _, u in ipairs(allUnits) do if (u.place or 0) > fieldSize then fieldSize = u.place end end
        end
        local ev = io.open(MOD_DIR .. "xp_events.txt", "a")
        if ev then
            local mid = os.date("%Y%m%d_%H%M%S", ended)
            for _, p in ipairs(s.players) do
                if not p.bot and placeOf[p.name] then
                    -- pass XP: real-player kills only, even in test mode (test mode rates bot
                    -- kills for the TEST leaderboard; they must never turn into real XP)
                    local xk = p.kills or 0
                    if TEST then xk = (M and M.kd and M.kd[p.name] and M.kd[p.name].k) or 0 end
                    ev:write(string.format("%d | %s | %s | %d | %d | %d | %d | %s | %s | %d" .. string.char(10), ended, mid, Plain(p.name),
                        placeOf[p.name], fieldSize, xk, p.deaths or 0, placeOf[p.name] == 1 and not s.nowin and "1" or "0",
                        s.br and "1" or "0", duration))
                end
            end
            ev:close()
        end
    end

    -- Per-player result (placement, rating change, new tier, rank-up). Only visible
    -- while still in the match world, which is the "match_ended" path.
    if changes and units then
        local placeOf = {}
        for _, u in ipairs(units) do for _, m in ipairs(u.members) do placeOf[m.name] = u.place end end
        local pos = {}
        for i, r in ipairs(Sorted()) do pos[r.name] = i end
        local lines = {}
        for _, p in ipairs(s.players) do
            local r = Ratings[RKey(p)]
            local d = changes[p.name]
            if r and d and not p.bot then
                local newT, oldT = TierOf(r), Tier(p.old_rating or START_RATING, p.old_pos)
                local up = (newT ~= oldT) and ((r.rating > (p.old_rating or 0)) and "  RANK UP!" or "  rank down") or ""
                local b = breakdown and breakdown[p.name]
                local parts = ""
                if b then
                    parts = string.format(" (place +%d, kills +%d%s%s)", b.place, b.kills,
                        b.entry > 0 and (", entry -" .. b.entry) or "", b.protected and ", protected" or "")
                end
                table.insert(lines, { place = b and b.hplace or 99, text = string.format(
                    "%s: #%s of %s  %s%d RP%s -> %d RP %s  (LB #%d)%s", p.name, tostring(b and b.hplace or "?"),
                    tostring(b and b.n or "?"), d >= 0 and "+" or "", d, parts, math.floor(r.rating + 0.5), newT,
                    pos[r.name] or 0, up) })
            end
        end
        table.sort(lines, function(a, b) return a.place < b.place end)
        for i = 1, math.min(8, #lines) do Say(lines[i].text) end

        -- Discord feed (OXDiscord tails this): one "match" line, then one "p" line per player.
        -- match|time|map|squads|winner|test        p|time|name|place|of|delta|rp|tier|kills|move
        local ff = io.open(MOD_DIR .. "feed.txt", "a")
        if ff then
            local function clean(x) return (tostring(x or ""):gsub("[|%c]", "/")) end
            local winners = {}
            for _, u in ipairs(units) do if u.hplace == 1 then for _, m in ipairs(u.members) do table.insert(winners, m.name) end end end
            ff:write(table.concat({ "match", ended, clean(s.map .. (s.br and "" or (" (" .. (LADDER_NAME[ladder] or "?") .. ")"))), #units, clean(table.concat(winners, " + ")), TEST and 1 or 0 }, "|") .. string.char(10))
            for _, p in ipairs(s.players) do
                local r = Ratings[RKey(p)]
                local b = breakdown and breakdown[p.name]
                if r and b and not p.bot then
                    local newT, oldT = TierOf(r), Tier(p.old_rating or START_RATING, p.old_pos)
                    local move = (newT ~= oldT) and ((r.rating > (p.old_rating or 0)) and "up" or "down") or ""
                    ff:write(table.concat({ "p", ended, clean(p.name), b.hplace, b.n, changes[p.name] or 0,
                        math.floor(r.rating + 0.5), clean(newT), p.kills or 0, move }, "|") .. string.char(10))
                end
            end
            ff:close()
        end
    end
end

local function Finish(reason) pcall(MRFeed.End); MRShared.last = os.time() return WithLadder(M and LadderOf(M.snapshot), FinishBody, reason) end

-- OX Pass level + perks (latest title / badge) for the welcome line.
local function PassPerks(name)
    local f = io.open(MOD_DIR .. "../OXPass/pass.txt", "r")
    if not f then return nil end
    local want, lv = OX.Lower((name:gsub("[|%c]", "/"))), nil
    for line in f:lines() do
        local n, xp = line:match("^%s*(.-)%s*|%s*(%d+)")
        if n and line:sub(1, 1) ~= "#" and OX.Lower(n) == want then lv = math.min(50, 1 + math.floor(tonumber(xp) / 1000)) end
    end
    f:close()
    if not lv then return nil end
    local perks, all = { level = lv }, {}
    local rf = io.open(MOD_DIR .. "../OXPass/rewards.txt", "r")
    if rf then
        for line in rf:lines() do
            local rl, typ, val = line:match("^%s*(%d+)%s*|%s*(%a+)%s*|%s*(.-)%s*$")
            rl = tonumber(rl)
            if rl and rl <= lv then perks[OX.Lower(typ)] = val; all[OX.Lower(typ) .. rl] = val end
        end
        rf:close()
    end
    -- 2026-12-25: what this player chose on the OX PASS page (only our own choices are on this PC)
    local mf, cf = io.open(MOD_DIR .. "me.txt", "r"), io.open(MOD_DIR .. "../OXPass/collected.txt", "r")
    local mine = mf and OX.Lower(OX.Trim(mf:read("*a") or "")) == want
    if mf then mf:close() end
    if cf then
        for line in cf:lines() do
            local kind, at = line:match("^wear%s*|%s*(%a+)%s*|%s*(%d+)")
            at = tonumber(at)
            local v = mine and at and at <= lv and all[kind .. at]
            if v then perks[kind] = v end
        end
        cf:close()
    end
    return perks
end

local function Welcome(name)
    local r = Ratings[RKey({ name = name })]
    local pk = PassPerks(name)
    local passTxt = pk and (" | OX Pass Lv " .. pk.level) or ""
    local who = (pk and pk.badge and ("[" .. pk.badge .. "] ") or "") .. name .. (pk and pk.title and (" (" .. pk.title .. ")") or "")
    name = who
    if not r then return "Welcome " .. name .. " - unranked, play BR to get a rank" .. passTxt end
    local pos = 0
    for i, x in ipairs(Sorted()) do if x == r then pos = i break end end
    return string.format("Welcome %s - %s, %d RP (#%d)%s", name, TierOf(r), math.floor(r.rating + 0.5), pos, passTxt)
end

-- 2026-12-28 (owner: "add our discord invite link to the chat so that ppl would join"): the host's game says it twice a match, half a
-- minute in (after the welcomes) and at the end, when somebody else is there to read it. Host: !discord off. Anyone: !discord
OX_INVITE = "discord.gg/u5ZtppYxDP"
OX_INVITE_OFF = MOD_DIR .. "invite_off.txt"
function OX_InviteLine(over)
    return over and "Good game! Join the OX Discord for the next match: " .. OX_INVITE or "This match runs on OX. Join our Discord: " .. OX_INVITE
end
-- 2027-01-01 (owner: "add a custom message when they enter, for now: Welcome to OX Ranked, and have the discord link"): the host's own line,
-- once for everybody who came in the last seconds, not once per player. welcome.txt = the text or "off"; no file = the line below.
-- Host: !welcome <text>, !welcome off / on / default. The launcher writes the same file.
OX_WELCOME = { FILE = MOD_DIR .. "welcome.txt", TEXT = "Welcome to OX Ranked!", MAX = 150, WAIT = 4 }
function OX_WELCOME.Clean(t)                               -- one line, no command, not too long for the chat
    t = OX.Trim((tostring(t or ""):gsub("^\239\187\191", ""):gsub("%c+", " "))):gsub("^[!%s]+", "")
    if #t > OX_WELCOME.MAX then
        t = t:sub(1, OX_WELCOME.MAX)
        t = t:gsub("[\192-\255][\128-\191]*$", function(c) return utf8.len(c) and c or "" end)      -- no half letter at the end
    end
    return t
end
function OX_WELCOME.Read()                                 -- the host's text; nil = switched off
    local f = io.open(OX_WELCOME.FILE, "r")
    local t = f and OX_WELCOME.Clean(f:read("*a")) or ""
    if f then f:close() end
    if OX.Lower(t) == "off" then return nil end
    return t ~= "" and t or OX_WELCOME.TEXT
end
function OX_WELCOME.Line()
    local t = OX_WELCOME.Read()
    if not t then return nil end
    local f = io.open(OX_INVITE_OFF, "r")                  -- !discord off: no link here either
    if f then f:close() return t end
    return OX.Lower(t):find("discord.gg/", 1, true) and t or t .. " Join our Discord: " .. OX_INVITE
end
function OX_WELCOME.Tick(m)
    if not m.welcomeAt or os.clock() < m.welcomeAt then return end
    m.welcomeAt = nil
    local t = OX_WELCOME.Line()
    if not t then return end
    if OX.Lower(t):find("discord.gg/", 1, true) then m.invited = true end      -- the link was just said: not again half a minute later
    Say(t)
end
function OX_WELCOME.Command(rest)
    local W, w = OX_WELCOME, OX.Lower(OX.Trim(rest))
    if w == "" then Say(W.Line() and "Welcome message: " .. W.Line() or "The welcome message is off. !welcome on brings it back") return end
    if w == "on" or w == "default" or w == "reset" then
        if w ~= "on" or not W.Read() then os.remove(W.FILE) end
        Say("Welcome message: " .. W.Line()) return
    end
    local t = w == "off" and "off" or W.Clean(rest)
    if t == "" then Say("Type it like this: !welcome Welcome to my lobby") return end
    local f = io.open(W.FILE, "w")
    if not f then Say("The welcome message could not be saved") return end
    f:write(t); f:close()
    Say(t == "off" and "The welcome message is off. !welcome on brings it back" or "Welcome message saved: " .. W.Line())
end
function OX_InviteTick(m, gs, tag, inprog)
    local over = tostring(tag):find("PostGame", 1, true) ~= nil
    if over and m.invited2 or not over and (m.invited or not inprog) then return end
    m.inviteAt = m.inviteAt or os.clock() + 30
    if not over and os.clock() < m.inviteAt then return end
    if over then
        if not m.invited then m.invited2 = true return end      -- joined at the very end, or nobody was here
        m.invited2 = true
    else m.invited = true end
    local f = io.open(OX_INVITE_OFF, "r")
    if f then f:close() return end
    local n = 0
    for _, ps in ipairs(OX.PlayerStates(gs)) do if not OX.PSIsBot(ps) then n = n + 1 end end
    if n >= 2 then Say(OX_InviteLine(over)) end
end

local function Tick()
    local gs = OX.GetGameState()
    if not OX.InMatch(gs) and OX_MenuRefreshAt and os.clock() >= OX_MenuRefreshAt then
        OX_MenuRefreshAt = nil
        local changed = 0
        local ok, err = pcall(function()
            changed = OX_UpdateNewsCardWidgets() or 0     -- (no object-walk fallback any more)
        end)
        if not ok then Log("LB: auto refresh error " .. tostring(err)) end
        -- Menu may not be built yet (loading / title screen): retry every 10s, up to 12 tries.
        OX_MenuRefreshTries = (OX_MenuRefreshTries or 0) + 1
        if changed == 0 and OX_MenuRefreshTries < 12 then
            OX_MenuRefreshAt = os.clock() + 10
        else
            Log("LB: auto refresh done (changed " .. tostring(changed) .. ", tries " .. OX_MenuRefreshTries .. ")")
            OX_MenuRefreshTries = 0
        end
    end
    if not OX.InMatch(gs) then
        LiveOff()
        if M then
            Finish("left_match"); M = nil
            OX_MenuRefreshAt = os.clock() + 8
        end
        local ok, err = pcall(MRShared.Tick)
        if not ok and not MRShared.err then MRShared.err = true; Log("shared ranks ERROR: " .. tostring(err)) end
        return
    end
    if not M or M.gs_addr ~= OX.Addr(gs) then
        if M then Finish("new_match") end
        NewMatch(gs)
    end

    -- Welcome each real player once per match with their rank + OX Pass level (host only).
    if OX.IsHost(gs) then
        M.greeted = M.greeted or {}
        for _, ps in ipairs(OX.PlayerStates(gs)) do
            if not OX.PSIsBot(ps) then
                local name = OX.PSName(ps)
                if name ~= "" and not M.greeted[name] then
                    M.greeted[name] = true
                    M.welcomeAt = os.clock() + OX_WELCOME.WAIT      -- after the last one of a group
                    pcall(function() Say(Welcome(name)) end)
                end
            end
        end
    end

    local tag, ms, inprog = Phase(gs)
    local key = tag .. " | " .. ms .. " | " .. tostring(inprog)
    if key ~= M.last_phase then
        M.last_phase = key
        table.insert(M.phases, { t = os.time(), experience = tag, match_state = ms, in_progress = inprog })
        Log("Phase: " .. key)
    end
    if OX.IsHost(gs) then pcall(OX_WELCOME.Tick, M); pcall(OX_InviteTick, M, gs, tag, inprog) end

    if inprog then
        if not M.named then M.named = true; pcall(MyName) end
        if not M.was_in_progress then
            M.was_in_progress = true
            M.started = os.time()
            Log("Match started on " .. MapName(gs))
        end
        if M.zbr == nil or (not M.zbr and (M.ticks or 0) < 15) then M.zbr = not IsBR(WorldName(gs), MapName(gs)) and IsZoneBR(gs) end
        M.kd = M.kd or {}; M.alive = M.alive or {}; M.hc = M.hc or {}
        -- PERF (2026-11-29): one pass over the players per tick. Name / bot / team are read
        -- once per match per player (team refreshed every ~20 s) instead of 3x per tick.
        M.pinfo = M.pinfo or {}
        M.ticks = M.ticks or 0
        local refreshTeams = (M.ticks % 10 == 0)
        local roster = {}
        for _, ps in ipairs(OX.PlayerStates(gs)) do
            local a = OX.Addr(ps)
            local info = M.pinfo[a]
            if not info or info.name == "" then
                info = { name = OX.PSName(ps), bot = OX.PSIsBot(ps), team = OX.PSTeam(ps) }
                M.pinfo[a] = info
            elseif refreshTeams then
                info.team = OX.PSTeam(ps)
            end
            local pawn = OX.Prop(ps, "PawnPrivate")
            local hc = OX.Valid(pawn) and OX.Prop(pawn, "HealthComponent") or nil
            if OX.Valid(hc) then M.hc[a] = hc else hc = M.hc[a] end
            local ds = nil
            if OX.Valid(hc) then pcall(function() ds = hc.DeathInfo.DeathState end) end
            local alive = OX.Valid(pawn) and (ds == nil or ds == 0)
            if M.alive[a] == true and not alive and not info.bot then
                local killer = ResolveKiller(hc)
                if killer and not OX.PSIsBot(killer) and OX.Addr(killer) ~= a then
                    local kn, vn = OX.PSName(killer), info.name
                    M.kd[kn] = M.kd[kn] or { k = 0, d = 0 }; M.kd[kn].k = M.kd[kn].k + 1
                    M.kd[vn] = M.kd[vn] or { k = 0, d = 0 }; M.kd[vn].d = M.kd[vn].d + 1
                    Log("PvP kill: " .. kn .. " -> " .. vn)
                end
            end
            M.alive[a] = alive
            table.insert(roster, { ps = ps, name = info.name, bot = info.bot, team = info.team, alive = alive })
        end
        M.roster = roster
        local now = os.time()
        for _, r in ipairs(roster) do
            local t = r.team ~= nil and tostring(r.team) or ("solo:" .. r.name)
            if r.alive then M.team_last_alive[t] = now
            elseif M.team_last_alive[t] == nil then M.team_last_alive[t] = M.started or now end
        end
        M.ticks = M.ticks + 1
        -- PERF (2026-11-30): the safety snapshot read all 24 players' stats in one frame every
        -- 10 s (12-18 ms spikes, log 02:54-03:02). Now 4 players are refreshed per 2 s tick
        -- (all 24 every 12 s) and the snapshot is built from that cache. Match end: fresh read.
        M.statCache = M.statCache or {}
        local pss = OX.PlayerStates(gs)
        if #pss > 0 then
            M.statCursor = M.statCursor or 0
            for _ = 1, math.min(4, #pss) do
                M.statCursor = M.statCursor % #pss + 1
                local ps = pss[M.statCursor]
                M.statCache[OX.Addr(ps)] = ReadStats(ps)
            end
        end
        local tS = os.clock()
        -- backup snapshot every 30 s (was 10 s: 11-16 ms each, log 04:16-04:19); match end reads fresh
        -- 2026-12-20: every 60 s (was 30 s); it is only the fallback when a match ends without its normal end
        if M.snapshot == nil or M.ticks % 30 == 0 then M.snapshot = Snapshot(gs, true) end
        local tL = os.clock()
        local okl, errl = pcall(LiveTick, gs)
        local tE = os.clock()
        -- PROFILE (2026-11-30): name the slow part of a slow tick (22-26 ms every 10 s, 03:3x)
        if (tE - (M.tickStart or tS)) > 0.010 and os.clock() - (M.profAt or -100) > 30 then
            M.profAt = os.clock()
            Log(string.format("slow tick: players+kills %.1f ms, snapshot %.1f ms, live HUD %.1f ms",
                (tS - (M.tickStart or tS)) * 1000, (tL - tS) * 1000, (tE - tL) * 1000))
        end
        if not okl then Log("live HUD error: " .. tostring(errl)); LiveAt = os.clock() + 10 end
    elseif M.was_in_progress and not M.written then
        M.snapshot = Snapshot(gs)
        LiveOff()
        pcall(MRFeed.End)
        Finish("match_ended")
    end
end

--------------------------------------------------------------------------------
-- Chat commands
--------------------------------------------------------------------------------
local LastCmdTime = 0

--------------------------------------------------------------------------------
-- Staff tools (2026-11-29). Allowed: the host typing locally, or a name in admins.txt
-- (only the host's game acts, so admins must be in the host's lobby/match).
-- Every change goes to admin_log.txt (who / what / before -> after).
--   !rp add|remove|set <name> <amount>   !rpdel <name>   !rpreset <name>
--   !admin add|del <name>   !admins
--------------------------------------------------------------------------------
local ADMINS_PATH = MOD_DIR .. "admins.txt"
local AUDIT_PATH = MOD_DIR .. "admin_log.txt"
local function Admins()
    local set = {}
    local f = io.open(ADMINS_PATH, "r")
    if f then
        for line in f:lines() do
            local n = OX.Trim(line)
            if n ~= "" and n:sub(1, 1) ~= "#" then set[OX.Lower(n)] = n end
        end
        f:close()
    end
    return set
end
local function SaveAdmins(set)
    local f = io.open(ADMINS_PATH, "w")
    if not f then return end
    f:write("# OX admins: one player name per line (can use !rp / !xp staff commands in the host's game)" .. string.char(10))
    for _, n in pairs(set) do f:write(n .. string.char(10)) end
    f:close()
end
local function IsAdmin(sender, isLocal)
    if isLocal and OX.IsHost() then return true end
    return Admins()[OX.Lower(sender or "")] ~= nil and OX.IsHost()
end
local function Audit(who, what)
    local f = io.open(AUDIT_PATH, "a")
    if f then f:write(os.date("%Y-%m-%d %H:%M:%S") .. "  " .. who .. "  " .. what .. string.char(10)); f:close() end
    Log("ADMIN " .. who .. ": " .. what)
end
-- "<name with spaces> <number>" -> row, amount
local function NameAndAmount(rest)
    local name, num = OX.Trim(rest):match("^(.-)%s+(%-?%d+)$")
    if not name then return nil, nil, "Usage: <name> <amount>" end
    local list = {}
    for _, r in pairs(Ratings) do table.insert(list, r) end
    local hit, err = OX.Resolve(list, name)
    return hit, tonumber(num), err
end
local function FindRow(name)
    local list = {}
    for _, r in pairs(Ratings) do table.insert(list, r) end
    return OX.Resolve(list, name)
end

local function AdminCommand(cmd, rest, sender, isLocal)
    local who = isLocal and "host" or sender
    if cmd == "admins" then
        local names = {}
        for _, n in pairs(Admins()) do table.insert(names, n) end
        Say(#names > 0 and ("Admins: " .. table.concat(names, ", ")) or "No admins yet (host: !admin add <name>)")
        return true
    end
    if cmd == "admin" then
        if not (isLocal and OX.IsHost()) then return true end          -- only the host manages admins
        local verb, name = rest:match("^(%a+)%s+(.+)$")
        if not verb then Say("Usage: !admin add|del <name>") return true end
        local set = Admins()
        name = OX.Trim(name)
        if OX.Lower(verb) == "add" then set[OX.Lower(name)] = name else set[OX.Lower(name)] = nil end
        SaveAdmins(set)
        Audit(who, "admin " .. OX.Lower(verb) .. " " .. name)
        Say((OX.Lower(verb) == "add" and "Admin added: " or "Admin removed: ") .. name)
        return true
    end
    if cmd ~= "rp" and cmd ~= "rpdel" and cmd ~= "rpreset" then return false end
    if not IsAdmin(sender, isLocal) then return true end
    if cmd == "rp" then
        local verb, args = rest:match("^(%a+)%s+(.+)$")
        verb = OX.Lower(verb or "")
        if verb ~= "add" and verb ~= "remove" and verb ~= "set" then Say("Usage: !rp add|remove|set <name> <amount>") return true end
        local r, n, err = NameAndAmount(args)
        if not r then Say(err) return true end
        local before = math.floor(r.rating + 0.5)
        if verb == "add" then r.rating = r.rating + n
        elseif verb == "remove" then r.rating = r.rating - n
        else r.rating = n end
        r.rating = math.max(0, r.rating)
        r.peak = math.max(r.peak or r.rating, r.rating)
        SaveRatings()
        Audit(who, string.format("rp %s %s %d (%d -> %d)", verb, r.name, n, before, math.floor(r.rating + 0.5)))
        Say(string.format("%s: %d -> %d RP (%s)", r.name, before, math.floor(r.rating + 0.5), TierOf(r)))
    elseif cmd == "rpdel" then
        local r, err = FindRow(rest)
        if not r then Say(err) return true end
        Ratings[r.key] = nil
        SaveRatings()
        Audit(who, string.format("rpdel %s (had %d RP, %dW-%dL)", r.name, math.floor(r.rating + 0.5), r.wins, r.losses))
        Say(r.name .. " removed from the leaderboard")
    elseif cmd == "rpreset" then
        local r, err = FindRow(rest)
        if not r then Say(err) return true end
        local before = math.floor(r.rating + 0.5)
        r.rating, r.peak, r.matches, r.wins, r.losses, r.draws, r.kills, r.deaths = 0, 0, 0, 0, 0, 0, 0, 0
        r.streak, r.best_streak, r.top3, r.protect, r.floor = 0, 0, 0, 0, 0
        SaveRatings()
        Audit(who, string.format("rpreset %s (had %d RP)", r.name, before))
        Say(r.name .. " reset to 0 RP")
    end
    return true
end

local RankCommand
local function OnCommand(text, sender, isLocal)
    local cmd, rest = text:match("^!(%a+)%s*(.*)$")
    if not cmd then return end
    cmd = OX.Lower(cmd)
    if cmd == "discord" then
        if not OX.IsHost() then return end                    -- the host's game answers, once
        local w = OX.Lower(OX.Trim(rest))
        if isLocal and (w == "off" or w == "on") then
            if w == "off" then local f = io.open(OX_INVITE_OFF, "w"); if f then f:write("off"); f:close() end else os.remove(OX_INVITE_OFF) end
            Say(w == "off" and "The Discord invite is no longer sent by itself. !discord on brings it back" or "The Discord invite is sent twice a match again")
        elseif os.clock() >= (OX_InviteNext or 0) then OX_InviteNext = os.clock() + 10; Say("OX Discord: " .. OX_INVITE) end
        return
    end
    if cmd == "welcome" then if isLocal and OX.IsHost() then OX_WELCOME.Command(rest) end return end
    if cmd == "oxparty" then if M and not isLocal then M.party = true end return end
    if cmd == "rp" or cmd == "rpdel" or cmd == "rpreset" or cmd == "admin" or cmd == "admins" then
        if not OX.IsHost() then return end
        local ok, err = pcall(AdminCommand, cmd, rest, sender, isLocal)
        if not ok then Log("admin error: " .. tostring(err)) end
        return
    end
    if cmd == "resetstats" then
        if not isLocal or not OX.IsHost() then return end
        local stamp = os.date("%Y%m%d_%H%M%S")
        os.rename(RATINGS_PATH, MOD_DIR .. "ratings-archive-" .. stamp .. ".txt")
        Ratings = {}
        SaveRatings()
        Say("Leaderboard reset. Old stats archived (ratings-archive-" .. stamp .. ".txt)")
        return
    end
    if cmd == "lb" or cmd == "leaderboard" then
        if isLocal and OX_ShowLeaderboard then OX_ShowLeaderboard() end
        return
    end
    if cmd == "testmode" then
        if not isLocal or not OX.IsHost() then return end
        local on = OX.Lower(OX.Trim(rest)) ~= "off"
        if on then local f = io.open(TEST_FLAG, "w"); if f then f:write("on"); f:close() end
        else os.remove(TEST_FLAG) end
        ApplyTestMode(on)
        LoadRatings()
        Say(on and "TEST MODE ON: bot matches are rated into ratings-test.txt (real ranks untouched)"
            or "Test mode off: real ranked again")
        return
    end
    if cmd ~= "top" and cmd ~= "rank" and cmd ~= "last" and cmd ~= "kd" then return end
    -- Only the host answers (so there is one reply), and not more than once per 2s.
    if not OX.IsHost() and not isLocal then return end
    if os.time() - LastCmdTime < 2 then return end
    LastCmdTime = os.time()

    if cmd == "last" then Say(Last or "No match recorded yet this session.") return end

    if cmd == "kd" then                                      -- 2026-12-16: !kd = your own numbers, !kd <player> = theirs
        local list = {}
        for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do table.insert(list, { ps = ps, name = OX.PSName(ps) }) end
        local p, err = OX.Resolve(list, OX.Trim(rest) ~= "" and rest or sender)
        if not p then Say(#list == 0 and "!kd works in a match." or err) return end
        local st = ReadStats(p.ps) or {}
        local function n(k) return math.floor(tonumber(st["GameStats.Player." .. k]) or 0) end
        Say(string.format("%s: %d kills, %d deaths, %d assists, K/D %.2f, %d damage", p.name, n("Kills"), n("Deaths"), n("Assists"), n("Kills") / math.max(1, n("Deaths")), n("Damage")))
        return
    end

    -- "!top team", "!rank ffa Name"; without a word: the board of the mode being played
    local word, after = OX.Lower(rest):match("^(%a+)"), rest:match("^%s*%a+%s*(.*)$") or ""
    local ladder = LADDER_NAME[word] and word or (M and LadderOf(M.snapshot)) or "br"
    if LADDER_NAME[word] then rest = after end
    WithLadder(ladder, RankCommand, cmd, rest, sender, ladder)
end

RankCommand = function(cmd, rest, sender, ladder)
    local tag = ladder ~= "br" and ("[" .. LADDER_NAME[ladder] .. "] ") or ""
    local list = Sorted()
    if cmd == "top" then
        if #list == 0 then Say("Leaderboard is empty - finish a match first.") return end
        for i = 1, math.min(5, #list) do
            local r = list[i]
            local kd = r.deaths > 0 and r.kills / r.deaths or r.kills
            Say(tag .. string.format("%d. %s %d RP %s (%dW-%dL, K/D %.2f)", i, r.name, math.floor(r.rating + 0.5), TierOf(r),
                r.wins, r.losses, kd))
        end
        return
    end

    -- !rank [name]
    local q = OX.Trim(rest)
    if q == "" then q = sender end
    local entries = {}
    for i, r in ipairs(list) do table.insert(entries, { name = r.name, r = r, pos = i }) end
    local hit, err = OX.Resolve(entries, q)
    if not hit then Say(err) return end
    local r = hit.r
    local kd = r.deaths > 0 and r.kills / r.deaths or r.kills
    Say(tag .. string.format("%s: %d RP %s%s, #%d of %d, %dW-%dL, top3 %d, K/D %.2f (%dK %dD), peak %d, streak %d",
        r.name, math.floor(r.rating + 0.5), TierOf(r), (r.protect or 0) > 0 and (" (protected " .. r.protect .. ")") or "",
        hit.pos, #list, r.wins, r.losses, r.top3 or 0, kd, r.kills, r.deaths, math.floor((r.peak or r.rating) + 0.5),
        r.streak or 0))
end

local PollChat = OX.ChatPoller(OnCommand)

--------------------------------------------------------------------------------
-- Loop
--------------------------------------------------------------------------------
LoadRatings()

if OX.WatchLogins then OX.WatchLogins() end
OX.GameLoop(POLL_MS, function()
    local ok, err = pcall(function()
        local t0 = os.clock()
        PollChat()
        if M then M.tickStart = os.clock(); M.chatMs = (M.tickStart - t0) * 1000 end
        Tick()
    end)
    if not ok then Log("ERROR: " .. tostring(err)) end
end)

RegisterKeyBind(Key.F8, function()
    ExecuteInGameThread(function()
        local gs = OX.GetGameState()
        if not OX.InMatch(gs) then Log("F8: not in a match") return end
        Log("F8 snapshot:\n" .. OX.Json(Snapshot(gs)))
    end)
end)

local function DescribeLB(label, vm)
    if not OX.Valid(vm) then Log("  " .. label .. ": none") return end
    local n = 0
    pcall(function() n = vm.LeaderboardEntries:GetArrayNum() end)
    Log(string.format("  %s: %s entries=%d NumLeaderboardEntries=%s name='%s' local=%s", label, OX.ClassName(vm), n,
        tostring(OX.Prop(vm, "NumLeaderboardEntries")), OX.Str(OX.Prop(vm, "DisplayName")),
        tostring(OX.Valid(OX.Prop(vm, "LocalPlayerEntry")))))
    local i = 0
    OX.EachObj(OX.Prop(vm, "LeaderboardEntries"), function(e)
        i = i + 1
        if i > 5 then return end
        local spv = OX.Prop(e, "SocialPlayerVM")
        local pvm = spv and OX.Prop(spv, "PlayerVM")
        Log(string.format("    #%s %s social=%s name='%s' score=%s", tostring(OX.Prop(e, "LeaderboardPosition")),
            OX.ClassName(e), OX.ClassName(spv), OX.Str(pvm and OX.Prop(pvm, "UserName")), tostring(OX.Prop(e, "Score"))))
    end)
end

--------------------------------------------------------------------------------
-- In-game leaderboard: fill the game's own (now empty) Ranked leaderboard with
-- our ratings and open its screen (/Game/UI/MainMenu/Career/Leaderboard/WBP_S_Leaderboards).
--------------------------------------------------------------------------------

local LBCrumbs = {}
local function LBCrumb(w) if not LBCrumbs[w] then LBCrumbs[w] = true; Log("LB step: " .. w) end end

local function UnhideTabs(scene)
    local unhidden = {}
    pcall(function()
        scene.MainMenuTabs:ForEach(function(_, e)
            local tab = e:get()
            local id = OX.Str(tab.TabId)
            Log(string.format("LB: tab %s hidden=%s selectable=%s", id, tostring(tab.bHideFromNavigation), tostring(tab.bAllowSelection)))
            local low = OX.Lower(id)
            if low:find("career", 1, true) or low:find("leader", 1, true) then
                tab.bHideFromNavigation = false
                tab.bAllowSelection = true
                table.insert(unhidden, id)
            end
        end)
    end)
    return unhidden
end

-- Tabs become nav buttons when the menu is constructed, so also unhide Career on the
-- class default object: every main menu built afterwards (e.g. returning from a match)
-- gets the button.
local function UnhideCareerOnTemplate()
    local cdo = StaticFindObject("/Game/UI/MainMenu/WBP_S_MainMenu.Default__WBP_S_MainMenu_C")
    if not OX.Valid(cdo) then Log("LB: main menu template not loaded yet") return false end
    LBCrumb("unhide on template")
    local u = UnhideTabs(cdo)
    Log("LB: template unhid: " .. table.concat(u, ", "))
    return #u > 0
end
OX_UnhideCareerOnTemplate = UnhideCareerOnTemplate

-- Main-menu news tile -> live BR leaderboard. UPortalWarsUINewsfeedEntryViewModel has
-- Titles/ShortTexts/LongTexts, each FPortalWarsUINewsfeedTextData{Instance1..5}.
local function SetNewsText(entry, field, text)
    local t = FText(text)
    pcall(function()
        local d = entry[field]
        d.Instance1 = t; d.Instance2 = t; d.Instance3 = t; d.Instance4 = t; d.Instance5 = t
    end)
end

-- 2026-12-19 (owner: the news card should say "check leaderboards" and open the live page): the game's own news action,
-- type Url (EPortalWarsNewsFeedActionType 1), opens it from the news screen's button. Page: brain/src/page.js.
LB_URL = "https://ox-brain.oxclient.workers.dev/leaderboard#br"
LB_TITLE = "CHECK LEADERBOARDS"
local function SetNewsLink(entry)
    local vm = OX.Prop(entry, "NewsfeedActionVM")
    if not OX.Valid(vm) then
        local cls = StaticFindObject("/Script/PortalWarsUI.PortalWarsUINewsfeedActionViewModel")
        if OX.Valid(cls) then pcall(function() vm = StaticConstructObject(cls, entry) end) end
        if OX.Valid(vm) then pcall(function() entry.NewsfeedActionVM = vm end) end
    end
    if not OX.Valid(vm) then return false end
    local ok = pcall(function() vm.Type = 1; vm.Value = LB_URL; vm.Title = FText("OPEN LIVE LEADERBOARD") end)
    return ok
end
local function UpdateNewsLeaderboard()
    LBCrumb("find news entries")
    local entries = {}
    for _, f in ipairs(OX.FindByClassSubstring({ "portalwarsuinewsfeedentryviewmodel" })) do
        if OX.Lower(f.class) == "portalwarsuinewsfeedentryviewmodel" then table.insert(entries, f.obj) end
    end
    if #entries == 0 then Log("LB: no news tiles live (open the main menu)") return 0 end
    local list = Sorted()
    local short, long = {}, {}
    for i = 1, math.min(5, #list) do
        local r = list[i]
        local _, _, label = GameRank(r.rating, i)
        table.insert(short, string.format("%d. %s  %d", i, r.name, math.floor(r.rating + 0.5)))
        table.insert(long, string.format("%d. %s  -  %d  (%s)  %dW", i, r.name, math.floor(r.rating + 0.5), label, r.wins))
    end
    if #short == 0 then short = { "No ranked BR matches yet" }; long = { "No ranked BR matches yet" } end
    table.insert(short, "Click for the live leaderboard")
    table.insert(long, "")
    table.insert(long, "Every OX player's ranked points, live: BR, Team and FFA.")
    table.insert(long, "ox-brain.oxclient.workers.dev/leaderboard")
    LBCrumb("write news tile")
    local linked = 0
    for _, e in ipairs(entries) do
        SetNewsText(e, "Titles", LB_TITLE)
        SetNewsText(e, "ShortTexts", table.concat(short, string.char(10)))
        SetNewsText(e, "LongTexts", table.concat(long, string.char(10)))
        if SetNewsLink(e) then linked = linked + 1 end
    end
    Log("LB: wrote leaderboard into " .. #entries .. " news tile(s), " .. linked .. " open the live page")
    return #entries
end
OX_UpdateNewsLeaderboard = UpdateNewsLeaderboard

-- The card on screen doesn't re-read its view model, so rewrite its TextBlocks
-- directly. Walk each newsfeed entry widget's tree (UPanelWidget children).
local function WalkWidgets(w, fn, depth)
    depth = depth or 0
    if depth > 25 or not OX.Valid(w) then return end
    fn(w, depth)
    local n = OX.Call(w, "GetChildrenCount")
    if type(n) == "number" and n > 0 then
        for i = 0, n - 1 do WalkWidgets(OX.Call(w, "GetChildAt", i), fn, depth + 1) end
    end
    -- a nested UserWidget keeps its own tree
    local tree = OX.Prop(w, "WidgetTree")
    local root = tree and OX.Prop(tree, "RootWidget")
    if OX.Valid(root) and OX.Addr(root) ~= OX.Addr(w) then WalkWidgets(root, fn, depth + 1) end
end

-- Scan-free path to the visible news card: SceneManager -> SBP_PlayTab_C.SBP_HomeScreen
-- .NewsfeedWidget (WBP_Newsfeed_Small_C). Object scans froze/crashed the menu (05:19/05:21).
local function HomeNewsfeed()
    -- crash fix 2026-12-15: FindSceneOfClass null-reads while a match loads; main menu only (see LeaderboardUI)
    if OX.InMenuNow and not OX.InMenuNow() then return nil end
    local pc = OX.LocalPC()
    local helpers = StaticFindObject("/Script/UI1047.Default__UI1047Helpers")
    -- FindSceneOfClass only sees top-level scenes, so go main menu -> its tab stack -> 'Play'.
    local cls = StaticFindObject("/Game/UI/MainMenu/WBP_S_MainMenu.WBP_S_MainMenu_C")
    if not OX.Valid(pc) or not OX.Valid(helpers) or not OX.Valid(cls) then return nil end
    local mgr = OX.Call(helpers, "GetSceneManager", pc)
    local menu = OX.Valid(mgr) and OX.Call(mgr, "FindSceneOfClass", cls) or nil
    local stackW = OX.Valid(menu) and OX.Prop(menu, "SceneStackWidget") or nil
    local tab = nil
    if OX.Valid(stackW) then
        pcall(function()
            stackW.Tabs:ForEach(function(k, v)
                local name = ""
                pcall(function() name = k:get():ToString() end)
                if name == "Play" and not tab then
                    pcall(function()
                        v:get().Scenes:ForEach(function(_, sc)
                            local o = sc:get()
                            if OX.Valid(o) and not tab then tab = o end
                        end)
                    end)
                end
            end)
        end)
    end
    local home = OX.Valid(tab) and OX.Prop(tab, "SBP_HomeScreen") or nil
    local feed = OX.Valid(home) and OX.Prop(home, "NewsfeedWidget") or nil
    return OX.Valid(feed) and feed or nil
end

local function UpdateNewsCardWidgets()
    LBCrumb("find news card widgets")
    local cards = {}
    local feed = HomeNewsfeed()
    if feed then
        LBCrumb("news card via home screen (no scan)")
        table.insert(cards, { obj = feed, class = OX.ClassName(feed) })
    end
    -- PERF/CRASH (2026-11-29): the old fallback walked EVERY object (ForEachUObject) when the
    -- home screen wasn't built yet - a 740 ms menu freeze, and the walk that crashed earlier.
    -- No fallback: if the home screen isn't ready, the caller simply retries later.
    if #cards == 0 then return 0 end

    local list = Sorted()
    local top = {}
    for i = 1, math.min(3, #list) do
        table.insert(top, string.format("%d. %s %d %s", i, list[i].name, math.floor(list[i].rating + 0.5),
            TierOf(list[i])))
    end
    local me = MyName()
    if me and #top > 0 then
        for i, r in ipairs(list) do
            if OX.Lower(r.name) == OX.Lower(me) then
                local kd = r.deaths > 0 and r.kills / r.deaths or r.kills
                table.insert(top, string.format("You: #%d %s %d RP  %dW-%dL  K/D %.2f", i, TierOf(r),
                    math.floor(r.rating + 0.5), r.wins, r.losses, kd))
                break
            end
        end
    end
    local topLine = #list > 0 and string.format("#1. %s %d", list[1].name, math.floor(list[1].rating + 0.5))
        or "NO RANKED BR YET"
    local body = #top > 0 and table.concat(top, string.char(10)) or "Win a battle royale to get ranked"
    body = body .. string.char(10) .. "Click for the live leaderboard"
    -- Second card (the unused "Example Title" / lorem ipsum template) -> OX Pass progress,
    -- text written by the OXPass mod into Mods/OXPass/card.txt (title line, then body).
    local passTitle, passBody = nil, nil
    local pf = io.open(MOD_DIR .. "../OXPass/card.txt", "r")
    if pf then
        local all = pf:read("*a") or ""
        pf:close()
        local nl = all:find(string.char(10), 1, true)
        if nl then passTitle, passBody = OX.Trim(all:sub(1, nl - 1)), OX.Trim(all:sub(nl + 1)) end
    end
    -- The "Example Title" card may be a hidden template, so also put the pass level on the
    -- visible leaderboard card (first body line of card.txt, e.g. "Lv 2 - Recruit  650/1000 XP").
    if passBody and #top > 0 then
        local first = passBody:match("^[^" .. string.char(10) .. "]+")
        if first and first:find("^Lv ") then body = body .. string.char(10) .. "OX Pass " .. first end
    end
    local changed = 0
    for _, c in ipairs(cards) do
        Log("LB: card widget " .. c.class)
        -- 2026-12-19 (owner: "the discord link inside splitgate doesn't work"): the card still opens the game's own link.
        -- Once per game: write every setting on the card that looks like a link, so the OX invite can go there.
        if not LB_CARD_SAID then
            LB_CARD_SAID = true
            pcall(function()
                local cls, guard, out = c.obj:GetClass(), 0, {}
                while OX.Valid(cls) and guard < 8 do
                    guard = guard + 1
                    pcall(function()
                        cls:ForEachProperty(function(pr)
                            local pn = OX.Str(pr:GetFName())
                            local low = OX.Lower(pn)
                            if low:find("url") or low:find("link") or low:find("data") or low:find("entry") or low:find("news")
                                or low:find("item") or low:find("action") or low:find("button") or low:find("click") then
                                local v = "?"
                                pcall(function()
                                    local x = c.obj[pn]
                                    if type(x) == "userdata" and x.ToString then v = x:ToString()
                                    elseif OX.Valid(x) then v = OX.ClassName(x) .. " " .. x:GetFullName()
                                    else v = tostring(x) end
                                end)
                                out[#out + 1] = pn .. "=" .. string.sub(tostring(v), 1, 120)
                            end
                        end)
                    end)
                    local sup = nil
                    pcall(function() sup = cls:GetSuperStruct() end)
                    cls = sup
                end
                Log("LB: card settings: " .. (#out > 0 and table.concat(out, " | ") or "(none matched)"))
            end)
        end
        local titledHere = false
        local passHere = false
        WalkWidgets(c.obj, function(w, depth)
            local cls = OX.Lower(OX.ClassName(w))
            if cls:find("textblock", 1, true) then
                local cur = OX.Str(OX.Call(w, "GetText"))
                local up = cur:upper()
                local newText = nil
                if passTitle and (cur == "Example Title" or cur == passTitle) then
                    newText = passTitle
                    passHere = true
                elseif passHere and passBody and (cur:find("Lorem", 1, true) or cur:find("^Lv ") or
                        cur:find("^Play a match", 1)) then
                    newText = passBody
                    passHere = false
                elseif up:find("DISCORD", 1, true) or up:find("RACES", 1, true) or up:find("WHERE TO", 1, true)
                    or up == "BR LEADERBOARD" or up == LB_TITLE then
                    newText = LB_TITLE
                    titledHere = true
                elseif up == "NEWSFEED" or up:sub(1, 1) == "#" or up == "NO RANKED BR YET" then
                    newText = topLine
                elseif titledHere and (cur == "" or cur:match("^%d%. ") or cur:find("^Win a battle royale") or cur:find("live leaderboard", 1, true)) then
                    newText = body
                end
                if newText then
                    if pcall(function() w:SetText(FText(newText)) end) then changed = changed + 1 end
                end
            end
        end)
    end
    Log("LB: news card texts changed: " .. changed)
    return changed
end
OX_UpdateNewsCardWidgets = UpdateNewsCardWidgets

local function RefreshMenuLeaderboard(reason)
    ExecuteInGameThread(function()
        local ok, err = pcall(function()
            if OX.InMatch() then return end
            pcall(UpdateNewsLeaderboard)
            local n = UpdateNewsCardWidgets()
            Log("LB: auto refresh (" .. reason .. ") changed " .. tostring(n))
        end)
        if not ok then Log("LB: auto refresh error " .. tostring(err)) end
    end)
end
OX_RefreshMenuLeaderboard = RefreshMenuLeaderboard
-- NOTE: never start an object scan from ExecuteWithDelay - that deadlocked the game
-- (2026-11-28 17:27). Tick() (LoopAsync -> ExecuteInGameThread) consumes this instead.
OX_MenuRefreshAt = os.clock() + 20

local function ShowLeaderboard()
    local ok, err = pcall(function()
        -- (2026-11-29) The old leaderboard screen needed full object walks (freezes, crashes).
        -- The Career / Ranked tabs (LeaderboardUI) replaced it: !lb / F10 only refresh the card.
        local okc, errc = pcall(UpdateNewsCardWidgets)
        if not okc then Log("LB: card update error " .. tostring(errc)) end
        Say("Leaderboard: open the CAREER or RANKED tab")
    end)
    if not ok then Log("LB error: " .. tostring(err)) end
end

OX_ShowLeaderboard = ShowLeaderboard
OX.Later(8000, function() pcall(UnhideCareerOnTemplate) end)
RegisterKeyBind(Key.F10, function() ExecuteInGameThread(ShowLeaderboard) end)

local function DescribeMenuStack(label, scene)
    if not OX.Valid(scene) then Log("  " .. label .. ": none") return end
    local cfg = OX.Prop(scene, "SceneStackConfig")
    local spec = cfg and OX.Prop(cfg, "SpecializedConfig")
    Log("  " .. label .. ": stack=" .. OX.Str(cfg and OX.Prop(cfg, "StackName")) .. " specialized=" .. OX.ClassName(spec))
    if OX.Valid(spec) then
        pcall(function()
            spec.Tabs:ForEach(function(i, e) Log("    config tab " .. i .. ": " .. OX.Str(e:get().TabIdentifier)) end)
        end)
    end
    pcall(function()
        scene.InitialSceneData:ForEach(function(i, e)
            local d = e:get()
            local cls = d.SceneClass
            local spi = nil
            pcall(function() spi = d.SceneInitData.SpecializedInitData end)
            Log(string.format("    initial scene %d: %s stack=%s tab=%s", i, OX.Str(OX.Call(cls, "GetFName")),
                OX.Str(d.SceneInitData.StackName), OX.Str(spi and OX.Prop(spi, "TabName"))))
        end)
    end)
end

RegisterKeyBind(Key.F9, { ModifierKey.CONTROL, ModifierKey.ALT }, function()   -- dev inspect (object walk); F9 alone = Factions
    ExecuteInGameThread(function()
        Log("Ctrl+Alt+F9 menu stack inspect:")
        DescribeMenuStack("template", StaticFindObject("/Game/UI/MainMenu/WBP_S_MainMenu.Default__WBP_S_MainMenu_C"))
        Log("F9 leaderboard inspect:")
        local found = OX.FindByClassSubstring({ "portalwarsuileaderboardsubsystem", "leaderboardsscene",
                                                "rankedleaderboardscene", "portalwarsranksconfig" })
        for _, f in ipairs(found) do
            Log("  found " .. f.class)
            local low = OX.Lower(f.class)
            if low:find("subsystem", 1, true) or low:find("leaderboardsscene", 1, true) then
                DescribeLB("ranked", OX.Prop(f.obj, "RankedLeaderboardVM"))
                DescribeLB("stats", OX.Prop(f.obj, "StatsLeaderboardVM"))
            end
            if low:find("leaderboardsscene", 1, true) then
                Log("    current type=" .. tostring(OX.Prop(f.obj, "CurrentLeaderboardType")) ..
                    " default=" .. tostring(OX.Prop(f.obj, "DefaultLeaderboardType")))
            end
        end
        if #found == 0 then Log("  nothing found") end
    end)
end)

Log("Loaded. Ratings: " .. RATINGS_PATH .. " | !top !rank !last !resetstats | F8 scoreboard | Ctrl+Alt+F9 lb inspect | F10/!lb open leaderboard")
