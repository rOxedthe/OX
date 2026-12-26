--[[
    OXComp - competitive format for OX (host-run). Part of OX.

    Chat (host types the admin commands; everyone can !ready / !claim):
      !comp                 comp mode on for this match: ready check before the start
      !ready / !unready     players mark themselves ready (pre-game)
      !forcestart           host: start now (shortens the pre-game countdown to 3s)
      !series bo3 A B       host: start a best-of series between squad/team names A and B
      !win A                host: record a game for A (also automatic from rated BR results
                            when the winner's name contains A)
      !series               show the score          !series end    stop the series
      !poi add <name> [r]   host: save a landing spot at your position (radius r, default 60m)
      !poi del <name>       host: remove it          !pois          list them
      !claim <name>         your squad claims a POI (one squad per POI)
      !claims               who claimed what         !unclaim      drop your claim
      !compinfo             rules summary
      !tpban on|off         host: no third person (F6) for anyone this match (2026-12-20, owner: "3rd person ban
                            should be there as an option in comp"); told to everyone's OXSkins as !oxtp off|on

    POI enforcement: for POI_PROTECT_SECONDS after the match starts, a player from another
    squad inside a claimed POI gets a warning, and is eliminated if still inside 10s later.
    Positions come from each pawn (K2_GetActorLocation) - no object scans.

    Files (this folder): pois.txt (name | x | y | z | radius), series.txt.
]]

local OX = require("OXCommon")
local Log = OX.Logger("OXComp")
local MOD_DIR = OX.ModDir()
local POI_PATH = MOD_DIR .. "pois.txt"
local SERIES_PATH = MOD_DIR .. "series.txt"
local FEED_PATH = (MOD_DIR:gsub("OXComp\\?$", "")) .. "MatchReporter\\feed.txt"
local NL = string.char(10)

local POI_PROTECT_SECONDS = 90
local POI_GRACE_SECONDS = 10
local UU_PER_M = 100

local function Say(m) OX.Say("[Comp] " .. m, Log) end

--------------------------------------------------------------------------------
-- POIs
--------------------------------------------------------------------------------
local POIs = {}      -- lower(name) -> { name, x, y, z, r }
local function LoadPOIs()
    POIs = {}
    local f = io.open(POI_PATH, "r")
    if not f then return end
    for line in f:lines() do
        local n, x, y, z, r = line:match("^%s*(.-)%s*|%s*(%-?[%d%.]+)%s*|%s*(%-?[%d%.]+)%s*|%s*(%-?[%d%.]+)%s*|%s*([%d%.]+)")
        if n and line:sub(1, 1) ~= "#" then
            POIs[OX.Lower(n)] = { name = n, x = tonumber(x), y = tonumber(y), z = tonumber(z), r = tonumber(r) }
        end
    end
    f:close()
end
local function SavePOIs()
    local f = io.open(POI_PATH, "w")
    if not f then return end
    f:write("# name | x | y | z | radius (Unreal units, 100 = 1 m)" .. NL)
    for _, p in pairs(POIs) do f:write(string.format("%s | %.0f | %.0f | %.0f | %.0f", p.name, p.x, p.y, p.z, p.r) .. NL) end
    f:close()
end

local function PawnOf(ps)
    local pawn = OX.Prop(ps, "PawnPrivate")
    return OX.Valid(pawn) and pawn or nil
end
local function PosOf(ps)
    local pawn = PawnOf(ps)
    if not pawn then return nil end
    local v = OX.Call(pawn, "K2_GetActorLocation")
    if v and v.X then return v.X, v.Y, v.Z end
    return nil
end
local function TeamOf(ps)
    local t = OX.PSTeam(ps)
    return t ~= nil and tostring(t) or ("solo:" .. OX.PSName(ps))
end

--------------------------------------------------------------------------------
-- state for the current match
--------------------------------------------------------------------------------
local Comp = { on = false, ready = {}, claims = {}, warned = {}, matchAddr = 0, startedAt = nil }
local function ResetMatch(addr)
    Comp.matchAddr = addr
    Comp.ready, Comp.claims, Comp.warned = {}, {}, {}
    Comp.startedAt = nil
    Comp.on = false
    Comp.tpban = false                                     -- 2026-12-26: it says "this match" but stayed on for all later ones
end

local function HumanPlayers(gs)
    local out = {}
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        if not OX.PSIsBot(ps) then table.insert(out, ps) end
    end
    return out
end

local function ReadyStatus(gs)
    local waiting = {}
    local all = HumanPlayers(gs)
    for _, ps in ipairs(all) do
        local n = OX.PSName(ps)
        if not Comp.ready[OX.Lower(n)] then table.insert(waiting, n) end
    end
    return #all - #waiting, #all, waiting
end

-- the same safe start as HostTools !start: shorten the CURRENT countdown, never skip phases
-- 2026-12-26 BUG: comp:GetCurrentTime() is the time LEFT, not the time now (HostTools measured it live 12-15: end 188, "current" 68-120), so
-- the countdown was set to a wrong moment. Now the game's server time; and HostTools, when it runs, does its own proven !start (it also
-- knows Battle Royale on Onslaught maps, where the clock must not be touched).
local function ShortenCountdown(gs)
    local cls = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
    local comp = nil
    if gs and OX.Valid(cls) then pcall(function() comp = gs:GetComponentByClass(cls) end) end
    if not OX.Valid(comp) then return false, "no BR countdown here" end
    local idx = tonumber(OX.Prop(comp, "SequenceIndex")) or -1
    if idx > 0 then return false, "match already underway" end
    local now, endT = nil, nil
    now = tonumber(OX.Call(gs, "GetServerWorldTimeSeconds"))
    pcall(function() endT = comp.TimerData.EndTime end)
    if type(now) ~= "number" or type(endT) ~= "number" or endT <= now + 3 then return false, "no countdown to shorten" end
    local ok = pcall(function() comp.TimerData.EndTime = math.floor(now) + 3 end)
    pcall(function() comp:OnRep_TimerData() end)
    return ok, ok and "starting in 3 seconds" or "could not change the countdown"
end

local function StartMatch(gs)
    local addr = tostring(OX.Addr(gs))
    if (tonumber(OX.ShGet("OX_HOST_BEAT") or "") or -99) < os.clock() - 5 then return ShortenCountdown(gs) end      -- no HostTools
    OX.ShSet("OX_START", addr)
    return true, "starting"
end

--------------------------------------------------------------------------------
-- series
--------------------------------------------------------------------------------
local Series = nil   -- { best, a, b, sa, sb }
local function LoadSeries()
    local f = io.open(SERIES_PATH, "r")
    if not f then return end
    local line = f:read("*l") or ""
    f:close()
    local best, a, b, sa, sb = line:match("^(%d+)|(.-)|(.-)|(%d+)|(%d+)$")
    if best then Series = { best = tonumber(best), a = a, b = b, sa = tonumber(sa), sb = tonumber(sb) } end
end
local function SaveSeries()
    if not Series then os.remove(SERIES_PATH) return end
    local f = io.open(SERIES_PATH, "w")
    if f then f:write(table.concat({ Series.best, Series.a, Series.b, Series.sa, Series.sb }, "|")); f:close() end
end
local function SeriesText()
    if not Series then return "No series running. Host: !series bo3 TeamA TeamB" end
    return string.format("Series (Bo%d): %s %d - %d %s", Series.best, Series.a, Series.sa, Series.sb, Series.b)
end
-- 2026-12-26 BUG: "!series bo3 A B" (our own example) gave A every win of anybody with an "a" in the name. Now: the whole word first, then
-- a part of the name from 3 letters on, and only if it fits one of the two.
local function SideOf(winner, a, b)                        -- pure: "a", "b" or nil
    local l = " " .. OX.Lower(winner or ""):gsub("[%+,]", " ") .. " "
    local function word(t) return l:find(" " .. OX.Lower(t) .. " ", 1, true) ~= nil end
    local function part(t) return #t >= 3 and l:find(OX.Lower(t), 1, true) ~= nil end
    for _, has in ipairs({ word, part }) do
        local x, y = has(a), has(b)
        if x ~= y then return x and "a" or "b" end
        if x then return nil end
    end
end
local function RecordWin(name, typed)
    if not Series then return end
    local side = SideOf(name, Series.a, Series.b)
    if side == "a" then Series.sa = Series.sa + 1
    elseif side == "b" then Series.sb = Series.sb + 1
    else
        Log("series: winner '" .. tostring(name) .. "' fits neither " .. Series.a .. " nor " .. Series.b)
        Say((typed and "That is neither " or "Series: the winner's name is neither ") .. Series.a .. " nor " .. Series.b .. ". Host: !win " .. Series.a .. " or !win " .. Series.b)
        return
    end
    local need = math.floor(Series.best / 2) + 1
    SaveSeries()
    if Series.sa >= need or Series.sb >= need then
        Say(string.format("SERIES OVER: %s wins %d - %d!", Series.sa > Series.sb and Series.a or Series.b,
            math.max(Series.sa, Series.sb), math.min(Series.sa, Series.sb)))
        Series = nil
        SaveSeries()
    else
        Say(SeriesText())
    end
end

-- auto-record from MatchReporter's feed (winner names on "match" lines)
local FeedOffset = nil
local function ReadFeed()
    local f = io.open(FEED_PATH, "rb")
    if not f then return end
    local size = f:seek("end")
    if FeedOffset == nil then FeedOffset = size end            -- ignore history
    if size < FeedOffset then FeedOffset = 0 end
    if size == FeedOffset then f:close() return end
    f:seek("set", FeedOffset)
    local data = f:read("*a") or ""
    f:close()
    local lastNL = data:match(".*()" .. NL)
    if not lastNL then return end
    FeedOffset = FeedOffset + lastNL
    for line in data:sub(1, lastNL):gmatch("[^" .. NL .. "]+") do
        local c = {}
        for x in (line:gsub("%c", "") .. "|"):gmatch("([^|]*)|") do table.insert(c, x) end
        if c[1] == "match" and c[5] and c[5] ~= "" then RecordWin(c[5]) end
    end
end

--------------------------------------------------------------------------------
-- POI enforcement (host, live match)
--------------------------------------------------------------------------------
local function Enforce(gs)
    if not Comp.startedAt or next(Comp.claims) == nil then return end
    if os.time() - Comp.startedAt > POI_PROTECT_SECONDS then return end
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local x, y = nil, nil
        if not OX.PSIsBot(ps) then x, y = PosOf(ps) end       -- bots spawn anywhere: never enforced
        if x then
            local team, name = TeamOf(ps), OX.PSName(ps)
            for key, owner in pairs(Comp.claims) do
                local p = POIs[key]
                if p and owner ~= team then
                    local dx, dy = x - p.x, y - p.y
                    if dx * dx + dy * dy <= p.r * p.r then
                        local w = Comp.warned[name]
                        if not w then
                            Comp.warned[name] = os.time()
                            Say(name .. ": " .. p.name .. " is claimed by another squad - leave within " .. POI_GRACE_SECONDS .. "s")
                        elseif os.time() - w >= POI_GRACE_SECONDS then
                            local pawn = PawnOf(ps)
                            if pawn and pcall(function() pawn:Kill(nil) end) then
                                Say(name .. " eliminated for landing in " .. p.name .. " (claimed)")
                                Comp.warned[name] = os.time() + 3600
                            end
                        end
                    end
                end
            end
        end
    end
end

--------------------------------------------------------------------------------
-- chat
--------------------------------------------------------------------------------
local INFO = "Comp: !comp then everyone !ready | !claim <poi> before landing | claimed POIs are protected for "
    .. POI_PROTECT_SECONDS .. "s | host: !forcestart !series bo3 A B !poi add <name> [m]"

local function OnCommand(text, sender, isLocal)
    local cmd, rest = text:match("^!(%a+)%s*(.*)$")
    if not cmd then return end
    cmd = OX.Lower(cmd)
    local gs = OX.GetGameState()
    local inMatch = OX.InMatch(gs)
    local host = OX.IsHost(gs)
    -- only the host's game answers (one reply per command)
    if not host then return end

    if cmd == "compinfo" then Say(INFO) return end
    if cmd == "tpban" then
        if not isLocal then return end
        local v = OX.Lower(rest or "")
        if v ~= "on" and v ~= "off" then Say("Third person ban is " .. (Comp.tpban and "ON" or "OFF") .. " - !tpban on / !tpban off") return end
        Comp.tpban = (v == "on")
        Comp.tpSaidAt = os.clock()
        pcall(OX.SayRaw, Comp.tpban and "!oxtp off" or "!oxtp on")
        Say(Comp.tpban and "Third person (F6) is OFF for everyone this match." or "Third person (F6) is allowed again.")
        return
    end
    if cmd == "comp" then
        if not isLocal then return end
        if not inMatch then Say("Use !comp in the match's pre-game area (chat doesn't show in the lobby).") return end
        Comp.on = true
        local r, n = ReadyStatus(gs)
        Say("COMP MODE: type !ready when you are set (" .. r .. "/" .. n .. "). Host can !forcestart.")
        return
    end
    if cmd == "ready" or cmd == "unready" then
        if not Comp.on then return end
        Comp.ready[OX.Lower(sender)] = (cmd == "ready") or nil
        local r, n, waiting = ReadyStatus(gs)
        if r >= n and n > 0 then
            local ok, why = StartMatch(gs)
            Say("Everyone is ready - " .. why)
        else
            Say(r .. "/" .. n .. " ready. Waiting for: " .. table.concat(waiting, ", "))
        end
        return
    end
    if cmd == "forcestart" then
        if not isLocal then return end
        local ok, why = StartMatch(gs)
        Say("Force start - " .. why)
        return
    end
    if cmd == "series" then
        local a1, a2, a3 = rest:match("^(%S+)%s*(%S*)%s*(%S*)")
        if not a1 or a1 == "" then Say(SeriesText()) return end
        if not isLocal then return end
        if OX.Lower(a1) == "end" then Series = nil SaveSeries() Say("Series ended.") return end
        local best = tonumber(OX.Lower(a1):match("^bo(%d+)$") or "")
        if not best or best < 1 or best % 2 == 0 or a2 == "" or a3 == "" then Say("Usage: !series bo3 TeamA TeamB") return end
        Series = { best = best, a = a2, b = a3, sa = 0, sb = 0 }
        SaveSeries()
        Say("Series started: " .. SeriesText())
        return
    end
    if cmd == "win" then
        if not isLocal or not Series then return end
        RecordWin(OX.Trim(rest), true)
        return
    end
    if cmd == "pois" then
        local names = {}
        for _, p in pairs(POIs) do table.insert(names, p.name .. " (" .. math.floor(p.r / UU_PER_M) .. "m)") end
        Say(#names > 0 and ("POIs: " .. table.concat(names, ", ")) or "No POIs saved. Host: stand at one and !poi add <name> [radius m]")
        return
    end
    if cmd == "poi" then
        if not isLocal then return end
        local verb, name, rad = rest:match("^(%a+)%s+(%S+)%s*(%d*)")
        if not verb then Say("Usage: !poi add <name> [radius m] | !poi del <name>") return end
        verb = OX.Lower(verb)
        if verb == "add" then
            local x, y, z = PosOf(OX.LocalPS())
            if not x then Say("Spawn in first - your position is used.") return end
            POIs[OX.Lower(name)] = { name = name, x = x, y = y, z = z, r = (tonumber(rad) or 60) * UU_PER_M }
            SavePOIs()
            Say("POI saved: " .. name .. " (" .. (tonumber(rad) or 60) .. "m)")
        elseif verb == "del" then
            POIs[OX.Lower(name)] = nil
            SavePOIs()
            Say("POI removed: " .. name)
        end
        return
    end
    if cmd == "claim" or cmd == "unclaim" or cmd == "claims" then
        if not inMatch then return end
        local ps = nil
        for _, x in ipairs(OX.PlayerStates(gs)) do if OX.Lower(OX.PSName(x)) == OX.Lower(sender) then ps = x end end
        local team = ps and TeamOf(ps)
        if cmd == "claims" then
            local out = {}
            for key, owner in pairs(Comp.claims) do table.insert(out, (POIs[key] and POIs[key].name or key) .. " = squad " .. owner) end
            Say(#out > 0 and table.concat(out, ", ") or "No claims yet. !claim <poi>")
            return
        end
        if not team then return end
        if cmd == "unclaim" then
            for key, owner in pairs(Comp.claims) do if owner == team then Comp.claims[key] = nil end end
            Say(sender .. "'s squad dropped its claim.")
            return
        end
        if Comp.startedAt then Say("Claims are locked once the match starts.") return end
        local key = OX.Lower(OX.Trim(rest))
        if not POIs[key] then Say("Unknown POI '" .. OX.Trim(rest) .. "'. !pois lists them.") return end
        if Comp.claims[key] and Comp.claims[key] ~= team then Say(POIs[key].name .. " is already claimed.") return end
        for k, owner in pairs(Comp.claims) do if owner == team then Comp.claims[k] = nil end end   -- one POI per squad
        Comp.claims[key] = team
        Say(sender .. "'s squad claimed " .. POIs[key].name)
        return
    end
end

local PollChat = OX.ChatPoller(OnCommand)

--------------------------------------------------------------------------------
LoadPOIs()
LoadSeries()
OX.GameLoop(1000, function()
    local ok, err = pcall(function()
        PollChat()
        ReadFeed()
        local gs = OX.GetGameState()
        if not OX.InMatch(gs) then if Comp.matchAddr ~= 0 then ResetMatch(0) end return end
        local addr = OX.Addr(gs)
        if addr ~= Comp.matchAddr then ResetMatch(addr) end
        if not OX.IsHost(gs) then return end
        -- third person ban: said again every 2 minutes so late joiners get it too
        if Comp.tpban and os.clock() - (Comp.tpSaidAt or 0) > 120 then
            Comp.tpSaidAt = os.clock()
            pcall(OX.SayRaw, "!oxtp off")
        end
        -- match start = BR sequence moved past the pre-game
        if not Comp.startedAt then
            local cls = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent")
            local comp = nil
            if OX.Valid(cls) then pcall(function() comp = gs:GetComponentByClass(cls) end) end
            local idx = OX.Valid(comp) and tonumber(OX.Prop(comp, "SequenceIndex")) or -1
            if idx and idx >= 1 then
                Comp.startedAt = os.time()
                if next(Comp.claims) then Say("Claimed POIs are protected for " .. POI_PROTECT_SECONDS .. "s.") end
            end
        end
        Enforce(gs)
    end)
    if not ok then Log("ERROR: " .. tostring(err)) end
end)

Log("Loaded. !compinfo for the comp rules")
