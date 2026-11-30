--[[
    OXDiscord - posts OX Ranked to a Discord channel through a webhook. Part of OX.

    Setup: Discord server -> channel settings -> Integrations -> Webhooks -> New Webhook ->
    Copy Webhook URL, then paste it into Mods\OXDiscord\config.txt (webhook_url = ...).
    Nothing is sent while webhook_url is empty.

    What it posts:
      - every rated BR match (winner, map, each player's place / RP change / new tier)
      - rank-ups (and drops, if post_rank_downs = 1)
      - the top-10 leaderboard every leaderboard_hours (default 24)

    How: game mods can't make web requests, so this mod writes Discord message files into
    OXDiscord\outbox\ and a small hidden PowerShell helper (sender.ps1, started once when a
    webhook is set) posts them and deletes them. The helper exits when the game closes.
    Input: MatchReporter\feed.txt (written by MatchReporter after each rated match).
]]

local OX = require("OXCommon")
local Log = OX.Logger("OXDiscord")
local MOD_DIR = OX.ModDir()
local MODS_DIR = (MOD_DIR:gsub("OXDiscord\\?$", ""))
local FEED_PATH = MODS_DIR .. "MatchReporter\\feed.txt"
local RATINGS_PATH = MODS_DIR .. "MatchReporter\\ratings.txt"
local CONFIG_PATH = MOD_DIR .. "config.txt"
local STATE_PATH = MOD_DIR .. "state.txt"
local OUTBOX = MOD_DIR .. "outbox\\"
local SENDER = MOD_DIR .. "sender.ps1"
local HEARTBEAT = MOD_DIR .. "sender_heartbeat.txt"
local NL = string.char(10)

local DEFAULT_CONFIG = [[
# OX Discord settings. Lines are  key = value.
# Webhook: Discord channel settings -> Integrations -> Webhooks -> New Webhook -> Copy Webhook URL
webhook_url =
# name shown as the message author
bot_name = OX Ranked
post_matches = 1
post_rank_ups = 1
post_rank_downs = 0
# top-10 leaderboard post every N hours (0 = never)
leaderboard_hours = 24
# also post test-mode (bot) matches
post_test_matches = 0
]]

--------------------------------------------------------------------------------
local Cfg = {}
local function LoadConfig()
    local f = io.open(CONFIG_PATH, "r")
    if not f then
        local w = io.open(CONFIG_PATH, "w")
        if w then w:write(DEFAULT_CONFIG); w:close() end
        f = io.open(CONFIG_PATH, "r")
    end
    Cfg = {}
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k and line:sub(1, 1) ~= "#" then Cfg[OX.Lower(k)] = v end
    end
    f:close()
end
local function On(key) return Cfg[key] == "1" or OX.Lower(Cfg[key] or "") == "true" end
local function Url()
    local u = Cfg.webhook_url or ""
    if u:find("^https://discord%.com/api/webhooks/") or u:find("^https://discordapp%.com/api/webhooks/")
        or u:find("^https://ptb%.discord%.com/api/webhooks/") or u:find("^https://canary%.discord%.com/api/webhooks/") then
        return u
    end
    return nil
end

local State = { offset = 0, lastBoard = 0 }
local function LoadState()
    local f = io.open(STATE_PATH, "r")
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^(%w+)=(%-?%d+)$")
        if k then State[k] = tonumber(v) end
    end
    f:close()
end
local function SaveState()
    local f = io.open(STATE_PATH, "w")
    if f then f:write("offset=" .. State.offset .. NL .. "lastBoard=" .. State.lastBoard .. NL); f:close() end
end

--------------------------------------------------------------------------------
-- message files
--------------------------------------------------------------------------------
local TIER_HEX = { bronze = 0xD08A4E, silver = 0xC3CDD9, gold = 0xF2B632, platinum = 0x5FD3C4, diamond = 0x6AB0FF,
                   proelium = 0xE0404E, champion = 0xE67BFF }
local function TierHex(tier) return TIER_HEX[OX.Lower((tier or ""):match("^(%a+)") or "")] or 0xF2B632 end

local Seq = 0
local function Queue(payload)
    Seq = Seq + 1
    payload.username = (Cfg.bot_name and Cfg.bot_name ~= "") and Cfg.bot_name or "OX Ranked"
    local name = string.format("%s%d_%04d.json", OUTBOX, os.time(), Seq)
    local f = io.open(name, "w")
    if not f then Log("ERROR: cannot write " .. name) return end
    f:write(OX.Json(payload))
    f:close()
end

local function Embed(title, desc, color, fields)
    local e = { title = title, description = desc, color = color, fields = fields,
                footer = { text = "OX Ranked  -  Season 1" }, timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ") }
    return { embeds = { e } }
end

-- match + its player lines -> one results message (+ rank-up messages)
local function PostMatch(m, players)
    if m.test and not On("post_test_matches") then return end
    if On("post_matches") then
        table.sort(players, function(a, b) return a.place < b.place end)
        local lines = {}
        for _, p in ipairs(players) do
            local arrow = (p.move == "up") and "  **RANK UP**" or ((p.move == "down") and "  rank down" or "")
            table.insert(lines, string.format("`#%d` **%s**  %s%d RP  ->  %s  (%d RP)%s%s", p.place, p.name,
                p.delta >= 0 and "+" or "", p.delta, p.tier, p.rp, p.kills > 0 and ("  -  " .. p.kills .. " kills") or "", arrow))
        end
        local title = (m.winner ~= "" and (m.winner .. " won") or "Match finished") .. "  -  " .. m.map
        Queue(Embed(title, table.concat(lines, NL) .. NL .. NL .. m.squads .. " real squads" .. (m.test and "  -  TEST MODE" or ""),
            TierHex(players[1] and players[1].tier), nil))
    end
    for _, p in ipairs(players) do
        if (p.move == "up" and On("post_rank_ups")) or (p.move == "down" and On("post_rank_downs")) then
            Queue(Embed(p.move == "up" and (p.name .. " ranked up to " .. p.tier .. "!") or (p.name .. " dropped to " .. p.tier),
                p.rp .. " RP", TierHex(p.tier), nil))
        end
    end
end

local function ReadFeed()
    local f = io.open(FEED_PATH, "rb")
    if not f then return end
    local size = f:seek("end")
    if size < State.offset then State.offset = 0 end
    if size == State.offset then f:close() return end
    f:seek("set", State.offset)
    local data = f:read("*a") or ""
    f:close()
    local lastNL = data:match(".*()" .. NL)
    if not lastNL then return end
    local chunk = data:sub(1, lastNL)
    State.offset = State.offset + #chunk
    local m, players = nil, {}
    local function flush() if m then PostMatch(m, players) end m, players = nil, {} end
    for line in chunk:gmatch("[^" .. NL .. "]+") do
        local c = {}
        for x in (line:gsub("%c", "") .. "|"):gmatch("([^|]*)|") do table.insert(c, x) end
        if c[1] == "match" then
            flush()
            m = { time = tonumber(c[2]), map = c[3] or "?", squads = tonumber(c[4]) or 0, winner = c[5] or "", test = c[6] == "1" }
        elseif c[1] == "p" and m then
            table.insert(players, { name = c[3], place = tonumber(c[4]) or 99, of = tonumber(c[5]) or 0,
                delta = tonumber(c[6]) or 0, rp = tonumber(c[7]) or 0, tier = c[8] or "", kills = tonumber(c[9]) or 0,
                move = c[10] or "" })
        end
    end
    flush()
    SaveState()
end

-- top 10 leaderboard (same tier rules as MatchReporter RP v3)
local ROMAN = { [4] = "IV", [3] = "III", [2] = "II", [1] = "I" }
local NAMES = { "Bronze", "Silver", "Gold", "Platinum", "Diamond", "Proelium" }
local function TierLabel(rp, pos)
    if rp >= 7200 and pos <= 10 then return "Champion " .. ROMAN[4 - math.min(3, math.floor((rp - 7200) / 300))] end
    if rp >= 7200 then return "Proelium I" end
    local idx = math.min(5, math.floor(rp / 1200))
    return NAMES[idx + 1] .. " " .. ROMAN[4 - math.min(3, math.floor((rp - idx * 1200) / 300))]
end
local function PostLeaderboard()
    local f = io.open(RATINGS_PATH, "r")
    if not f then return false end
    local list = {}
    for line in f:lines() do
        if line:sub(1, 1) ~= "#" then
            local c = {}
            for x in (line .. "|"):gmatch("([^|]*)|") do table.insert(c, OX.Trim(x)) end
            if #c >= 10 and c[10] ~= "bot" then table.insert(list, { name = c[2], rp = tonumber(c[3]) or 0, wins = tonumber(c[5]) or 0 }) end
        end
    end
    f:close()
    if #list == 0 then return false end
    table.sort(list, function(a, b) return a.rp > b.rp end)
    local lines = {}
    for i = 1, math.min(10, #list) do
        local x = list[i]
        table.insert(lines, string.format("`%2d.` **%s**  -  %s  -  %d RP  -  %dW", i, x.name, TierLabel(x.rp, i), x.rp, x.wins))
    end
    Queue(Embed("OX Ranked leaderboard", table.concat(lines, NL), 0xF2B632, nil))
    return true
end

--------------------------------------------------------------------------------
-- helper process (only when a webhook is configured; one instance, via heartbeat file)
--------------------------------------------------------------------------------
local LastLaunch = -1000
local function SenderAlive()
    local f = io.open(HEARTBEAT, "r")
    if not f then return false end
    local t = tonumber(f:read("*l") or "") or 0
    f:close()
    return os.time() - t < 15
end
local function EnsureSender()
    local url = Url()
    if not url then return end
    if SenderAlive() or os.clock() - LastLaunch < 60 then return end
    LastLaunch = os.clock()
    local cmd = string.format('start "" /b powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%s" -Url "%s" -Outbox "%s" -Heartbeat "%s"',
        SENDER, url, OUTBOX, HEARTBEAT)
    local ok = pcall(os.execute, cmd)
    Log("started Discord sender (ok=" .. tostring(ok) .. ")")
end

--------------------------------------------------------------------------------
LoadConfig()
LoadState()
if State.offset == 0 then
    -- first run: don't flood Discord with every past match
    local f = io.open(FEED_PATH, "rb")
    if f then State.offset = f:seek("end"); f:close() end
    SaveState()
end
local Ticks = 0
OX.GameLoop(3000, function()
    local ok, err = pcall(function()
        Ticks = Ticks + 1
        if Ticks % 10 == 0 then LoadConfig() end          -- pick up a pasted URL without restarting
        if not Url() then return end
        ReadFeed()
        local hours = tonumber(Cfg.leaderboard_hours or "24") or 24
        if hours > 0 and os.time() - (State.lastBoard or 0) >= hours * 3600 then
            if PostLeaderboard() then State.lastBoard = os.time(); SaveState() end
        end
        if not OX.InMatch() then EnsureSender() end      -- never spawn a process mid-match
    end)
    if not ok then Log("ERROR: " .. tostring(err)) end
end)

Log("Loaded. " .. (Url() and "Webhook set - posting matches to Discord." or "No webhook yet: paste one into OXDiscord\\config.txt"))
