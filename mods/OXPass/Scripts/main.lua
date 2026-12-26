--[[
    OXPass - the OX battle pass. Part of OX.

    XP comes from MatchReporter\xp_events.txt (one line per real player per finished match,
    written by the host). Bots never earn XP and bot kills never count.

      finish a match      +100 (BR)  / +50 (other modes)
      real-player kill    +50 each (max 10 per match)
      win                 +300
      top 3               +150      (BR with 4+ squads)
      top half            +75
      first match of day  +200

    50 levels, 1000 XP each. Rewards: OXPass\rewards.txt (edit freely):
      level | title  | <text>              chat/leaderboard title
      level | unlock | <text in item path> unlocks matching game cosmetics (Locker) for you

    Files (in this folder):
      pass.txt          name | xp | last_day          (all players this host has seen)
      state.txt         byte offset already read from xp_events.txt
      card.txt          2 lines (title, body) shown on the main-menu news card by MatchReporter
      entitlements.txt  every cosmetic the game knows + unlocked yes/no (written in the menu)

    Chat: !pass [name]   !passtop   !rewards   (host: !passreset = archive + new season)
    No object scans of its own (ForEachUObject froze/crashed the menu); subsystem references only.
]]

local OX = require("OXCommon")
local Log = OX.Logger("OXPass")
local MOD_DIR = OX.ModDir()
local MODS_DIR = (MOD_DIR:gsub("OXPass\\?$", ""))
local EVENTS_PATH = MODS_DIR .. "MatchReporter\\xp_events.txt"
local ME_PATH = MODS_DIR .. "MatchReporter\\me.txt"
local PASS_PATH = MOD_DIR .. "pass.txt"
local STATE_PATH = MOD_DIR .. "state.txt"
local CARD_PATH = MOD_DIR .. "card.txt"
local REWARDS_PATH = MOD_DIR .. "rewards.txt"
local ENT_PATH = MOD_DIR .. "entitlements.txt"
local NL = string.char(10)

local SEASON_NAME = "OX PASS - SEASON 1"
local MAX_LEVEL = 50
local XP_PER_LEVEL = 1000
local XP = { finish_br = 100, finish_other = 50, kill = 50, kill_cap = 10, win = 300, top3 = 150,
             top_half = 75, daily = 200 }

local function Say(msg) OX.Say(msg, Log) end

--------------------------------------------------------------------------------
-- Rewards
--------------------------------------------------------------------------------
local DEFAULT_REWARDS = [[
# OX PASS - SEASON 1 reward track (one reward per level).
# level | type | value      types: title, banner, color, badge, unlock
#   title  -> shown with your name (Career page, welcome line)
#   banner -> rank banner art on your Career card (Mods\LeaderboardUIrtanners\<first word>.png)
#   color  -> your name colour on leaderboards / Career
#   badge  -> short tag shown before your name
#   unlock -> text matched against game cosmetic paths (see entitlements.txt) -> unlocked in the Locker

1  | title  | Recruit
2  | badge  | OX
3  | title  | Portal Rookie
4  | banner | Bronze Plate
5  | title  | Gate Hopper
6  | color  | Bronze
7  | badge  | S1
8  | banner | Silver Plate
9  | badge  | GRIND
10 | title  | Splitter
11 | badge  | SPLIT
12 | color  | Silver
13 | badge  | PORTAL
14 | banner | Gold Plate
15 | title  | Portal Veteran
16 | badge  | RIFT
17 | badge  | ACE
18 | color  | Gold
19 | badge  | VOID
20 | title  | Gate Crasher
21 | badge  | CLUTCH
22 | banner | Platinum Plate
23 | badge  | SNIPE
24 | badge  | WARP
25 | title  | Rift Walker
26 | color  | Teal
27 | badge  | APEX
28 | banner | Diamond Plate
29 | badge  | TITAN
30 | title  | Void Runner
31 | badge  | ECHO
32 | badge  | NOVA
33 | badge  | PULSE
34 | color  | Ice
35 | title  | Portal Master
36 | banner | Proelium Plate
37 | badge  | BLITZ
38 | badge  | OMEN
39 | badge  | SURGE
40 | title  | Gatekeeper
41 | badge  | PRIME
42 | color  | Crimson
43 | badge  | ZERO
44 | badge  | FLUX
45 | title  | Apex Splitter
46 | badge  | HAVOC
47 | badge  | LEGEND
48 | banner | Champion Plate
49 | color  | Champion
50 | title  | OX Legend
]]

local Rewards = {}
local function LoadRewards()
    Rewards = {}
    local f = io.open(REWARDS_PATH, "r")
    if not f then
        local w = io.open(REWARDS_PATH, "w")
        if w then w:write(DEFAULT_REWARDS); w:close() end
        f = io.open(REWARDS_PATH, "r")
    end
    if not f then return end
    for line in f:lines() do
        if line:sub(1, 1) ~= "#" then
            local lv, typ, val = line:match("^%s*(%d+)%s*|%s*(%a+)%s*|%s*(.-)%s*$")
            if lv then table.insert(Rewards, { level = tonumber(lv), type = OX.Lower(typ), value = val }) end
        end
    end
    f:close()
    table.sort(Rewards, function(a, b) return a.level < b.level end)
end

local function Level(xp) return math.min(MAX_LEVEL, 1 + math.floor((xp or 0) / XP_PER_LEVEL)) end

local function TitleFor(level)
    local t = nil
    for _, r in ipairs(Rewards) do if r.type == "title" and r.level <= level then t = r.value end end
    return t
end

local function RewardsAt(level)
    local out = {}
    for _, r in ipairs(Rewards) do if r.level == level then table.insert(out, r) end end
    return out
end

local function NextReward(level)
    for _, r in ipairs(Rewards) do if r.level > level then return r end end
    return nil
end

local function RewardLabel(r)
    if r.type == "title" then return "title '" .. r.value .. "'" end
    if r.type == "badge" then return "badge [" .. r.value .. "]" end
    if r.type == "banner" then return "banner " .. r.value end
    if r.type == "color" then return "name colour " .. r.value end
    if r.type == "unlock" then return "cosmetic " .. r.value end
    return r.type .. " " .. r.value
end

--------------------------------------------------------------------------------
-- Pass progress (all players this host has recorded)
--------------------------------------------------------------------------------
local Pass = {}   -- lower(name) -> { name, xp, day }

local function LoadPass()
    Pass = {}
    local f = io.open(PASS_PATH, "r")
    if not f then return end
    for line in f:lines() do
        if line:sub(1, 1) ~= "#" then
            local c = {}
            for x in (line .. "|"):gmatch("([^|]*)|") do table.insert(c, OX.Trim(x)) end
            if #c >= 2 and c[1] ~= "" then
                Pass[OX.Lower(c[1])] = { name = c[1], xp = tonumber(c[2]) or 0, day = c[3] or "" }
            end
        end
    end
    f:close()
end

local function SortedPass()
    local list = {}
    for _, p in pairs(Pass) do table.insert(list, p) end
    table.sort(list, function(a, b) return a.xp > b.xp end)
    return list
end

local function SavePass()
    local f = io.open(PASS_PATH, "w")
    if not f then Log("ERROR: cannot write " .. PASS_PATH) return end
    f:write("# name | xp | last_day   (" .. SEASON_NAME .. ")" .. NL)
    for _, p in ipairs(SortedPass()) do f:write(string.format("%s | %d | %s", p.name, p.xp, p.day or "") .. NL) end
    f:close()
end

local function MyName()
    local f = io.open(ME_PATH, "r")
    if not f then return nil end
    local n = OX.Trim(f:read("*a") or "")
    f:close()
    return n ~= "" and (n:gsub("[|%c]", "/")) or nil      -- the way it stands in the files (2026-12-26)
end

local function ProgressLine(p)
    local lv = Level(p.xp)
    local into = p.xp - (lv - 1) * XP_PER_LEVEL
    local title = TitleFor(lv)
    if lv >= MAX_LEVEL then
        return string.format("Lv %d MAX%s  (%d XP)", lv, title and (" - " .. title) or "", p.xp)
    end
    return string.format("Lv %d%s  %d/%d XP", lv, title and (" - " .. title) or "", into, XP_PER_LEVEL)
end

-- Menu card text for the local player (MatchReporter puts it on the news card).
local function WriteCard()
    local me = MyName()
    local p = me and Pass[OX.Lower(me)]
    local body
    if p then
        local lv = Level(p.xp)
        local nxt = NextReward(lv)
        body = ProgressLine(p) .. (nxt and (NL .. "Next: Lv " .. nxt.level .. " " .. RewardLabel(nxt)) or "")
    else
        body = "Play a match to start earning XP" .. NL .. "Win +300  Kill +50  Top3 +150"
    end
    local f = io.open(CARD_PATH, "w")
    if f then f:write(SEASON_NAME .. NL .. body); f:close() end
end

--------------------------------------------------------------------------------
-- XP from MatchReporter events
--------------------------------------------------------------------------------
local Offset = 0
local function LoadState()
    local f = io.open(STATE_PATH, "r")
    if f then Offset = tonumber(f:read("*l") or "0") or 0; f:close() end
end
local function SaveState()
    local f = io.open(STATE_PATH, "w")
    if f then f:write(tostring(Offset)); f:close() end
end

local function AwardLine(line)
    local c = {}
    for x in (line .. "|"):gmatch("([^|]*)|") do table.insert(c, OX.Trim(x)) end
    if #c < 10 then return nil end
    local t, name = tonumber(c[1]) or os.time(), c[3]
    local place, squads = tonumber(c[4]) or 99, tonumber(c[5]) or 0
    local kills, won, br = tonumber(c[6]) or 0, c[8] == "1", c[9] == "1"
    if name == "" then return nil end

    local key = OX.Lower(name)
    Pass[key] = Pass[key] or { name = name, xp = 0, day = "" }
    local p = Pass[key]
    p.name = name
    local parts, gain = {}, 0
    local function add(label, n) if n > 0 then gain = gain + n; table.insert(parts, label .. " +" .. n) end end
    add("match", br and XP.finish_br or XP.finish_other)
    add("kills", math.min(XP.kill_cap, kills) * XP.kill)
    if won then add("win", XP.win)
    elseif br and squads >= 4 and place <= 3 then add("top3", XP.top3)
    elseif squads >= 2 and place <= math.ceil(squads / 2) then add("top half", XP.top_half) end
    local day = os.date("%Y-%m-%d", t)
    if p.day ~= day then add("first of day", XP.daily); p.day = day end

    local before = Level(p.xp)
    p.xp = p.xp + gain
    local after = Level(p.xp)
    local msg = string.format("%s +%d XP (%s) -> %s", name, gain, table.concat(parts, ", "), ProgressLine(p))
    local unlocked = {}
    for lv = before + 1, after do
        for _, r in ipairs(RewardsAt(lv)) do table.insert(unlocked, RewardLabel(r)) end
    end
    local lvl = nil
    if after > before then
        lvl = string.format("%s reached OX Pass level %d!%s", name, after,
            #unlocked > 0 and (" Unlocked: " .. table.concat(unlocked, ", ") .. " - collect it on the OX PASS page in the menu") or "")
    end
    return msg, lvl
end

local function ReadEvents()
    -- binary mode: byte offsets must match the file exactly (text mode turns CRLF into LF)
    local f = io.open(EVENTS_PATH, "rb")
    if not f then return end
    local size = f:seek("end")
    if size < Offset then Offset = 0 end   -- file was reset
    if size == Offset then f:close() return end
    f:seek("set", Offset)
    local data = f:read("*a") or ""
    f:close()
    -- only consume complete lines
    local lastNL = data:match(".*()" .. NL)
    if not lastNL then return end
    local chunk = data:sub(1, lastNL)
    Offset = Offset + #chunk
    local msgs = {}
    for line in chunk:gmatch("([^" .. NL .. "]+)") do
        local ok, msg, lvl = pcall(AwardLine, line)
        if ok and msg then
            Log(msg)
            table.insert(msgs, msg)
            if lvl then Log(lvl); table.insert(msgs, lvl) end
        elseif not ok then Log("bad event line: " .. tostring(msg)) end
    end
    SavePass()
    SaveState()
    WriteCard()
    for i = 1, math.min(10, #msgs) do Say(msgs[i]) end
end

--------------------------------------------------------------------------------
-- Cosmetic unlocks (local player only, main menu): UPortalWarsUIEntitlementDataSubsystem
-- .InternalEntitlementVMs (AssetId -> UPortalWarsUIEntitlementViewModel{bUnlocked}).
--------------------------------------------------------------------------------
local function EntitlementSubsystem()
    local pc = OX.LocalPC()
    local lib = StaticFindObject("/Script/Engine.Default__SubsystemBlueprintLibrary")
    local cls = StaticFindObject("/Script/PortalWarsUI.PortalWarsUIEntitlementDataSubsystem")
    if not OX.Valid(pc) or not OX.Valid(lib) or not OX.Valid(cls) then return nil end
    local sub = OX.Call(lib, "GetLocalPlayerSubSystemFromPlayerController", pc, cls)
    return OX.Valid(sub) and sub or nil
end

local DumpedCount, LastUnlockSig = -1, ""
local function ApplyUnlocks()
    local sub = EntitlementSubsystem()
    if not sub then return end
    local me = MyName()
    local p = me and Pass[OX.Lower(me)]
    local lv = p and Level(p.xp) or 0
    local patterns = {}
    for _, r in ipairs(Rewards) do
        if r.type == "unlock" and r.level <= lv and r.value ~= "" then table.insert(patterns, OX.Lower(r.value)) end
    end

    local rows, n, unlockedNow, matched = {}, 0, 0, 0
    pcall(function()
        sub.InternalEntitlementVMs:ForEach(function(_, value)
            local vm = value:get()
            if OX.Valid(vm) then
                n = n + 1
                local item = OX.Prop(vm, "EntitlementItem")
                local path = OX.Valid(item) and OX.Str(OX.Call(item, "GetFullName")) or "?"
                local un = OX.Bool(OX.Prop(vm, "bUnlocked"))
                table.insert(rows, (un and "yes" or "no ") .. " | " .. path)
                local low = OX.Lower(path)
                for _, pat in ipairs(patterns) do
                    if low:find(pat, 1, true) then
                        matched = matched + 1
                        if not un then
                            pcall(function() vm.bUnlocked = true end)
                            unlockedNow = unlockedNow + 1
                        end
                        break
                    end
                end
            end
        end)
    end)
    if n ~= DumpedCount and n > 0 then
        DumpedCount = n
        table.sort(rows)
        local f = io.open(ENT_PATH, "w")
        if f then
            f:write("# unlocked | item  (" .. n .. " cosmetics; copy part of a path into rewards.txt as an unlock)" .. NL)
            for _, r in ipairs(rows) do f:write(r .. NL) end
            f:close()
        end
        Log("wrote entitlements.txt (" .. n .. " cosmetics)")
    end
    local sig = matched .. "/" .. unlockedNow .. "/" .. lv
    if sig ~= LastUnlockSig and #patterns > 0 then
        LastUnlockSig = sig
        Log(string.format("pass unlocks: level %d, %d reward patterns, %d items matched, %d newly unlocked",
            lv, #patterns, matched, unlockedNow))
    end
end

-- In a match: ask the host not to reject cosmetics we don't "own" (dead backend).
local EntCheckDoneFor = nil
local function DisableEntitlementCheck(gs)
    local a = OX.Addr(gs)
    if EntCheckDoneFor == a then return end
    EntCheckDoneFor = a
    -- Only when this player has actually earned a cosmetic unlock (untested native RPC).
    local me = MyName()
    local p = me and Pass[OX.Lower(me)]
    local lv, earned = p and Level(p.xp) or 0, false
    for _, r in ipairs(Rewards) do if r.type == "unlock" and r.level <= lv then earned = true end end
    if not earned then return end
    local pc = OX.LocalPC()
    local ok = OX.Valid(pc) and pcall(function() pc:ServerSetShouldCheckEntitlements(false) end)
    Log("ServerSetShouldCheckEntitlements(false) sent=" .. tostring(ok))
end

--------------------------------------------------------------------------------
-- Chat
--------------------------------------------------------------------------------
-- Staff XP tools (same admins + audit log as MatchReporter):
--   !xp add|remove|set <name> <amount>   !xpreset <name>
local ADMINS_PATH = MODS_DIR .. "MatchReporter\\admins.txt"
local AUDIT_PATH = MODS_DIR .. "MatchReporter\\admin_log.txt"
local function IsAdmin(sender, isLocal)
    if not OX.IsHost() then return false end
    if isLocal then return true end
    local f = io.open(ADMINS_PATH, "r")
    if not f then return false end
    local ok = false
    for line in f:lines() do if OX.Lower(OX.Trim(line)) == OX.Lower(sender or "") then ok = true end end
    f:close()
    return ok
end
local function Audit(who, what)
    local f = io.open(AUDIT_PATH, "a")
    if f then f:write(os.date("%Y-%m-%d %H:%M:%S") .. "  " .. who .. "  " .. what .. NL); f:close() end
    Log("ADMIN " .. who .. ": " .. what)
end
local function FindPass(name)
    local list = {}
    for _, p in pairs(Pass) do table.insert(list, p) end
    return OX.Resolve(list, name)
end
local function XpAdmin(cmd, rest, sender, isLocal)
    if not IsAdmin(sender, isLocal) then return end
    local who = isLocal and "host" or sender
    if cmd == "xpreset" then
        local p, err = FindPass(rest)
        if not p then Say(err) return end
        local before = p.xp
        p.xp = 0
        SavePass() WriteCard()
        Audit(who, string.format("xpreset %s (had %d XP)", p.name, before))
        Say(p.name .. "'s OX Pass reset to level 1")
        return
    end
    local verb, args = rest:match("^(%a+)%s+(.+)$")
    verb = OX.Lower(verb or "")
    local name, num = OX.Trim(args or ""):match("^(.-)%s+(%-?%d+)$")
    if (verb ~= "add" and verb ~= "remove" and verb ~= "set") or not name then
        Say("Usage: !xp add|remove|set <name> <amount>") return
    end
    local p = FindPass(name)
    if not p then
        if verb == "remove" then Say("No pass progress for " .. name) return end
        p = { name = name, xp = 0, day = "" }          -- new player: create their pass row
        Pass[OX.Lower(name)] = p
    end
    local before, n = p.xp, tonumber(num)
    if verb == "add" then p.xp = p.xp + n elseif verb == "remove" then p.xp = p.xp - n else p.xp = n end
    p.xp = math.max(0, p.xp)
    SavePass() WriteCard()
    Audit(who, string.format("xp %s %s %d (%d -> %d)", verb, p.name, n, before, p.xp))
    Say(string.format("%s: %d -> %d XP (%s)", p.name, before, p.xp, ProgressLine(p)))
end

local LastCmd = 0
local function OnCommand(text, sender, isLocal)
    local cmd, rest = text:match("^!(%a+)%s*(.*)$")
    if not cmd then return end
    cmd = OX.Lower(cmd)
    if cmd == "xp" or cmd == "xpreset" then
        local ok, err = pcall(XpAdmin, cmd, rest, sender, isLocal)
        if not ok then Log("admin error: " .. tostring(err)) end
        return
    end
    if cmd == "passreset" then
        -- host only, typed by the host: archive this season and start fresh
        if not isLocal or not OX.IsHost() then return end
        local stamp = os.date("%Y%m%d_%H%M%S")
        SavePass()
        os.rename(PASS_PATH, MOD_DIR .. "pass-archive-" .. stamp .. ".txt")
        os.rename(MOD_DIR .. "collected.txt", MOD_DIR .. "collected-archive-" .. stamp .. ".txt")      -- new season: collect again
        Pass = {}
        SavePass()
        WriteCard()
        Say("OX Pass reset - new season. Old progress archived (pass-archive-" .. stamp .. ".txt)")
        return
    end
    if cmd ~= "pass" and cmd ~= "passtop" and cmd ~= "rewards" then return end
    if not OX.IsHost() and not isLocal then return end
    if os.time() - LastCmd < 2 then return end
    LastCmd = os.time()

    if cmd == "rewards" then
        local parts = {}
        for _, r in ipairs(Rewards) do
            if #parts < 8 then table.insert(parts, "Lv" .. r.level .. " " .. RewardLabel(r)) end
        end
        Say(SEASON_NAME .. ": " .. table.concat(parts, " | "))
        return
    end
    if cmd == "passtop" then
        local list = SortedPass()
        if #list == 0 then Say("No OX Pass progress yet - finish a match.") return end
        for i = 1, math.min(5, #list) do Say(string.format("%d. %s  %s", i, list[i].name, ProgressLine(list[i]))) end
        return
    end
    local q = OX.Trim(rest)
    if q == "" then q = sender end
    local p = Pass[OX.Lower(q)]
    if not p then
        for _, x in pairs(Pass) do if OX.Lower(x.name):find(OX.Lower(q), 1, true) then p = x break end end
    end
    if not p then Say(q .. " has no OX Pass progress yet.") return end
    local nxt = NextReward(Level(p.xp))
    Say(p.name .. ": " .. ProgressLine(p) .. (nxt and ("  next: Lv" .. nxt.level .. " " .. RewardLabel(nxt)) or ""))
end

local PollChat = OX.ChatPoller(OnCommand)

--------------------------------------------------------------------------------
-- Loop (LoopAsync -> game thread; never ExecuteWithDelay)
--------------------------------------------------------------------------------
LoadRewards()
LoadPass()
LoadState()
WriteCard()

local Tick, NextMenuWork = 0, 0
OX.GameLoop(2000, function()
    local ok, err = pcall(function()
        Tick = Tick + 1
        PollChat()
        ReadEvents()
        local gs = OX.GetGameState()
        if OX.InMatch(gs) then
            DisableEntitlementCheck(gs)
        elseif os.clock() >= NextMenuWork then
            NextMenuWork = os.clock() + 15
            ApplyUnlocks()
        end
    end)
    if not ok then Log("ERROR: " .. tostring(err)) end
end)

Log(string.format("Loaded. %s, %d rewards, %d players. !pass !passtop !rewards", SEASON_NAME, #Rewards,
    #SortedPass()))
