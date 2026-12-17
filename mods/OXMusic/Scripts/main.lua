--[[
    OXMusic (2026-12-16) - your own songs in the game, from chat. Only you hear them (Discord / OBS capture them with the game).
    Put .mp3 .wav .flac .m4a .aac .wma files in  Music\OX  in your Windows user folder (folders inside are fine), then type:
      !play            start, or go on after !stop       !mysong <name or number>   that song
      !skip  !next     another song                      !stop                    silence
      !vol 0-100       only the songs, not the game      !songs [page]            the list        !music   help
    The sound engine (oxmusic.dll, source in native/oxmusic.cpp) and the way Lua talks to it come from BetterMusic in
    Splitgate Reborn (github.com/Splitgate-Architects/Splitgate-Mods, MIT, (c) 2026 Daniel Klingel).
    Nothing is loaded until the first music command.

    LOBBY MUSIC (YouTube):  !play <song name or youtube link>  from anyone adds the song to the line for everyone with OX.
      !queue           what is next                      !skip            vote; the one who added it, or half the players
      !bansong         a vote to skip it, and it never plays on your PC again (banned_songs.txt, also in the launcher)
      !stop            only for you, !play = back on
    Every player's OX reads the same chat lines, so everybody keeps the same line without a server. The OX Launcher plays it
    in YouTube's own player: _runtime\\yt.txt (us -> launcher) "seq|video or ?name|volume|started|map or menu", yt_status.txt (launcher -> us)
    "time|seq|state|title". Without the launcher open there is no sound.
]]
local OX = require("OXCommon")
local Log = OX.Logger("OXMusic")
local MOD_DIR = OX.ModDir()
local RUN = MOD_DIR .. "_runtime\\"
local PAGE = 8

local E = { on = false, ready = false, seq = 0, id = 0, state = "stopped", fails = 0 }     -- sound engine
local Songs, Bag, Now = {}, {}, nil
local Volume = 30
local Pending = nil                 -- the command that started the engine, run once the song list is there

local function ReadAll(p)
    local f = io.open(p, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end
local function WriteAll(p, s)
    local f = io.open(p, "wb")
    if not f then return false end
    f:write(s)
    f:close()
    return true
end

-- message on this player's own screen: HostTools draws it (it owns the on-screen message), see OX_TOAST there
local Toasts = 0
local function Show(msg, secs)
    Log((msg:gsub("\n", " | ")))
    Toasts = Toasts + 1
    OX.ShSet("OX_TOAST", string.format("%.3f-%d|%d|%s", os.clock(), Toasts, secs or 4, msg))
end
local function Short(s, n)          -- never cuts inside a UTF-8 letter
    if #s <= n then return s end
    while n > 0 and (s:byte(n + 1) or 0) >= 128 and (s:byte(n + 1) or 0) < 192 do n = n - 1 end
    return s:sub(1, n) .. "..."
end

--------------------------------------------------------------------------------
-- the game's own music is silent while a song plays (Wwise state, from BetterMusic)
--------------------------------------------------------------------------------
local Quiet = false
local function GameMusic(quiet)
    if quiet == Quiet then return end
    local ok, err = pcall(function()
        local name = quiet and "Mute" or "Neutral"
        local lib = StaticFindObject("/Script/AkAudio.Default__AkGameplayStatics")
        local val = StaticFindObject("/Game/Audio/WwiseAudio/States/Default_Work_Unit/DebugMixStates/DebugMusic/DebugMusic-" .. name .. ".DebugMusic-" .. name)
        if not OX.Valid(lib) or not OX.Valid(val) then error("not loaded", 0) end
        lib:SetState(val, FName("DebugMusic"), FName(name))
    end)
    Quiet = quiet                   -- one try per change
    Log("game music " .. (quiet and "off" or "back on") .. (ok and "" or (": " .. tostring(err))))
end

--------------------------------------------------------------------------------
-- sound engine
--------------------------------------------------------------------------------
local function Send(...)
    if not E.on then return end
    E.seq = E.seq + 1
    local line = tostring(E.seq)
    for _, v in ipairs({ ... }) do line = line .. "|" .. tostring(v):gsub("[\r\n]", " ") end
    if WriteAll(RUN .. "cmd.txt", line .. "\n") and E.notify then pcall(E.notify) end
end
local function Load(name)
    local ok, fn, err = pcall(package.loadlib, MOD_DIR .. "oxmusic.dll", name)
    if ok and type(fn) == "function" then return fn end
    return nil, err or fn
end
local function Start()
    if E.on then return true end
    local start, err = Load("bm_start")
    if not start then Log("oxmusic.dll: " .. tostring(err)) return false end
    E.notify, E.news = Load("bm_notify_cmd"), Load("bm_has_status_update")
    E.seq = (tonumber((ReadAll(RUN .. "cmd.txt") or ""):match("^(%d+)|")) or 0) + 1
    E.statusAt = ReadAll(RUN .. "status.txt") or ""         -- left from the last session: not news
    local ok, e2 = pcall(start)
    if not ok then Log("sound engine: " .. tostring(e2)) return false end
    E.on, E.since = true, os.clock()
    return true
end

local function ReadSongs()
    Songs, Bag = {}, {}
    for line in (ReadAll(RUN .. "tracks.txt") or ""):gmatch("[^\r\n]+") do
        local path, name, pack = line:match("^([^\t]+)\t([^\t]*)\t([^\t]*)$")
        if path then Songs[#Songs + 1] = { path = path, name = name ~= "" and name or path, pack = pack } end
    end
end
local function Play(i)
    local s = Songs[i]
    if not s then return end
    E.id = E.id + 1
    Now = i
    E.state = "playing"
    E.startedAt = os.clock()
    Send("PLAY", E.id, string.format("%.2f", Volume / 100), 300, s.path)
    GameMusic(true)
    Show("Now playing: " .. Short(s.name, 70), 4)
end
local function Next()                                       -- every song once in random order, then again
    if #Songs == 0 then return end
    if #Bag == 0 then
        for i = 1, #Songs do if i ~= Now or #Songs == 1 then Bag[#Bag + 1] = i end end
    end
    Play(table.remove(Bag, math.random(#Bag)))
end
local function Stop()
    E.state = "stopped"
    Send("STOP", 300)
    GameMusic(false)
end

local YtWhy
local function NoSongs(cmd)
    if cmd == "play" then Show("Type a song name after it, like: !play daft punk\nLobby music is " .. YtWhy(), 7) return end
    local dir = OX.Trim(ReadAll(RUN .. "folder.txt") or "Music\\OX")
    Show("No songs yet. Put your mp3 files in\n" .. dir .. "\nthen type !play", 8)
end
local function Find(q)
    local n = tonumber(q)
    if n and Songs[math.floor(n)] then return math.floor(n) end
    q = OX.Lower(q)
    for i, s in ipairs(Songs) do if OX.Lower(s.name):find(q, 1, true) then return i end end
    for i, s in ipairs(Songs) do                            -- every word somewhere in the name
        local name, all = OX.Lower(s.name), true
        for w in q:gmatch("%S+") do if not name:find(w, 1, true) then all = false break end end
        if all then return i end
    end
    return nil
end

--------------------------------------------------------------------------------
-- commands (only the ones typed on this PC)
--------------------------------------------------------------------------------
-- LOBBY MUSIC ------------------------------------------------------------------
local MAX_LINE, MAX_EACH = 20, 3
local Y = { line = {}, now = nil, seq = os.time() % 1000000, off = false, votes = {} }
local function YtWrite()
    WriteAll(RUN .. "yt.txt", string.format("%d|%s|%d|%d|%s", Y.seq, Y.now and Y.now.id or "-", Volume, Y.now and Y.now.at or 0, Y.map and "map" or "menu"))
end
local function VideoId(text)
    for _, pat in ipairs({ "youtu%.be/([%w_%-]+)", "[?&]v=([%w_%-]+)", "youtube%.com/shorts/([%w_%-]+)", "youtube%.com/live/([%w_%-]+)", "youtube%.com/embed/([%w_%-]+)" }) do
        local id = text:match(pat)
        if id and #id >= 11 and (text:find("youtu", 1, true)) then return id:sub(1, 11) end
    end
    return nil
end
-- banned_songs.txt: words from a title, or a link. Same rule in the launcher (music.js), which checks the real title.
local function Plain(s) return " " .. OX.Lower(s):gsub("[%p%c%s]+", " ") .. " " end
local function Banned(id)
    local name = id:sub(1, 1) == "?" and Plain(id:sub(2)) or nil
    for line in (ReadAll(MOD_DIR .. "banned_songs.txt") or ""):gmatch("[^\r\n]+") do
        if not line:match("^%s*#") and line:match("%S") then
            if name and Plain(line) ~= "  " and Plain(line) ~= " " and name:find(Plain(line), 1, true) then return true end
            if not name and VideoId(line) == id then return true end
        end
    end
    return false
end
local function YtStatus()
    local at, seq, state, title = (ReadAll(RUN .. "yt_status.txt") or ""):match("^(%d+)|(%d+)|(%a+)|([^\r\n]*)")
    return at and os.time() - tonumber(at) < 8, tonumber(seq), state, title
end
-- 2026-12-17 (friends: "the music commands don't work"): says which part is missing, so nobody has to guess
YtWhy = function()
    local open, _, state = YtStatus()
    if not open then return "not connected. Keep the OX Launcher open while you play" end
    if state == "off" then return "switched off in the OX Launcher, on the Custom page" end
    if Y.off then return "off for you. Type !play to turn it back on" end
    return Y.now and "on, a song is playing" or "ready. Type !play and a song name"
end
local function YtNext()
    Y.votes, Y.said = {}, nil
    Y.now = table.remove(Y.line, 1)
    Y.seq = Y.seq + 1
    if Y.now then
        Y.now.at = os.time()
        if E.state == "playing" then Stop() end
        GameMusic(true)
    else GameMusic(false) end
    YtWrite()
end
local function YtAdd(id, who, isLocal)
    if Y.off then return end
    local open, _, state = YtStatus()
    -- 2026-12-16: an old "off" from a launcher that was closed long ago counted too, so !play did nothing and said nothing
    if open and state == "off" then
        if isLocal then Show("Lobby music is switched off. Turn it on in the OX Launcher, on the Custom page", 5) end
        return
    end
    if not open then
        Y.line, Y.now = {}, nil
        Show(who .. " added a song. To hear it, keep the OX Launcher open (version 0.3.12 or newer)", 7)
        return
    end
    if Banned(id) then Show("That song is banned", 3) return end
    local mine = 0
    for _, s in ipairs(Y.line) do
        if s.id == id then Show("That song is already in line", 3) return end
        if s.by == who then mine = mine + 1 end
    end
    if Y.now and Y.now.id == id then Show("That song is playing now", 3) return end
    if #Y.line >= MAX_LINE or mine >= MAX_EACH then Show(#Y.line >= MAX_LINE and "The line is full" or (who .. " already has " .. MAX_EACH .. " songs in line"), 3) return end
    Y.line[#Y.line + 1] = { id = id, by = who }
    if Y.now then Show(string.format("%s added a song: number %d in line", who, #Y.line), 3) else YtNext() end
end
local function YtSkip(who)
    if Y.now.by ~= who then
        Y.votes[who] = true
        local votes, players = 0, 0
        for _ in pairs(Y.votes) do votes = votes + 1 end
        for _, ps in ipairs(OX.PlayerStates()) do if not OX.PSIsBot(ps) then players = players + 1 end end
        local need = math.max(1, math.ceil(players / 2))
        if votes < need then Show(string.format("%s wants to skip: %d of %d votes. Type !skip", who, votes, need), 4) return end
    end
    YtNext()
    if not Y.now then Show("Skipped. No more songs in line", 3) end
end
local function YtOff()                                      -- this player only
    Y.off, Y.line, Y.now = true, {}, nil
    Y.seq = Y.seq + 1
    YtWrite()
    GameMusic(false)
end
local function YtLine()
    if not Y.now then Show("No songs in line. Add one with !play and a song name", 5) return end
    local t = { "Now: " .. Short(Y.title or "loading", 50) .. " (" .. Y.now.by .. ")" }
    for i, s in ipairs(Y.line) do
        if i > PAGE then t[#t + 1] = "and " .. (#Y.line - PAGE) .. " more" break end
        t[#t + 1] = i .. ". " .. (s.id:sub(1, 1) == "?" and Short(s.id:sub(2), 40) .. " (" .. s.by .. ")" or "added by " .. s.by)
    end
    Show(table.concat(t, "\n"), 7)
end
local function YtTick()
    if not Y.now then return end
    Y.half = not Y.half                                     -- once a second is enough: reading the file takes about 1.4 ms
    if Y.half then return end
    local open, seq, state, title = YtStatus()
    if not open then
        if os.time() - Y.now.at > 10 then Show("The OX Launcher was closed, so the music stopped", 4); Y.line = {}; YtNext() end
        return
    end
    if seq ~= Y.seq then return end
    if state == "playing" and Y.said ~= Y.seq then
        Y.said, Y.title = Y.seq, title
        Show("Now playing: " .. Short(title, 60) .. "\nAdded by " .. Y.now.by, 5)
    elseif state == "ended" then YtNext()
    elseif state == "off" then YtOff()
    elseif state == "notfound" then Show("Nothing found for " .. Short(Y.now.id:sub(2), 40), 4); YtNext()
    elseif state == "banned" then Show("Skipped: that song is banned", 4); YtNext()
    elseif state == "error" or state == "toolong" then
        Show(state == "toolong" and "Skipped: songs can be 15 minutes at most" or "Skipped: YouTube doesn't allow that video here", 4)
        YtNext()
    end
end

-- 2026-12-16 (owner: "make sure the music also works inside the main menu and stops whenever the user hops on the map"): music from
-- the menu or the lobby ends when a map starts, for everybody at the same moment. A !play typed on the map starts it again.
local function MapTick()
    local map = OX.InMatch(OX.GetGameState()) == true
    if map == (Y.map == true) then return end
    Y.map = map
    if map then
        Pending = nil
        if E.state == "playing" then Stop() end
        if Y.now or #Y.line > 0 then Y.line, Y.now, Y.votes = {}, nil, {}; Y.seq = Y.seq + 1 end
        GameMusic(false)
        Log("on a map: music stopped")
    end
    YtWrite()
end

local ALIAS = { bansong = "bansong", mysong = "mysong", song = "mysong", queue = "queue", yt = "play", play = "play", skip = "skip", next = "skip", stop = "stop", vol = "vol", volume = "vol", songs = "songs", music = "music" }
local function Run(cmd, rest)
    if cmd == "play" or cmd == "mysong" then
        if #Songs == 0 then NoSongs(cmd) return end
        if rest == "" then
            if E.state == "playing" and Now then Show("Now playing: " .. Short(Songs[Now].name, 70), 4) else Next() end
            return
        end
        local i = Find(rest)
        if i then Play(i) else Show("No song called " .. Short(rest, 40) .. ". Type !songs for the list", 4) end
    elseif cmd == "skip" then
        if #Songs == 0 then NoSongs() else Next() end
    elseif cmd == "songs" then
        if #Songs == 0 then NoSongs() return end
        local pages = math.ceil(#Songs / PAGE)
        local p = math.max(1, math.min(pages, math.floor(tonumber(rest) or 1)))
        local t = {}
        for i = (p - 1) * PAGE + 1, math.min(#Songs, p * PAGE) do t[#t + 1] = i .. ". " .. Short(Songs[i].name, 50) end
        if pages > 1 then t[#t + 1] = string.format("Page %d of %d: !songs %d", p, pages, p % pages + 1) end
        Show(table.concat(t, "\n"), 9)
    end
end
local function Command(text, sender, isLocal)
    local cmd, rest = text:match("^!(%a+)%s*(.-)%s*$")
    cmd = cmd and ALIAS[OX.Lower(cmd)]
    if not cmd then return end
    if cmd == "play" and rest ~= "" then                    -- a link or a name, from anyone: the line everybody hears
        local id = VideoId(rest)
        if not id and not rest:find("://", 1, true) then
            local name = OX.Trim((rest:gsub("[|%c]", " ")))
            while #name > 80 do name = name:sub(1, #name - 1) end
            if #name > 1 then id = "?" .. name end
        end
        if id then
            if isLocal then Y.off = false end
            YtAdd(id, sender ~= "" and sender or "Someone", isLocal)
        elseif isLocal then Show("That isn't a YouTube link", 3) end
        return
    end
    if cmd == "bansong" then
        if not Y.now then if isLocal then Show("No lobby song is playing", 3) end return end
        local title = Y.said == Y.seq and Y.title or ""
        if isLocal and OX.Trim(title) ~= "" then
            WriteAll(MOD_DIR .. "banned_songs.txt", (ReadAll(MOD_DIR .. "banned_songs.txt") or ""):gsub("%s*$", "") .. "\n" .. title .. "\n")
            Log("banned: " .. title)
        end
        cmd = "skip"
    end
    if cmd == "skip" and Y.now then YtSkip(sender ~= "" and sender or "Someone") return end
    if not isLocal then return end
    if cmd == "queue" then YtLine() return end
    if cmd == "play" and rest == "" and (Y.off or Y.now) then
        if Y.now then YtLine() else Y.off = false; Show("Lobby music is on again", 3) end
        return
    end
    if cmd == "music" then
        local sub, more = rest:match("^(%a+)%s*(.*)$")
        sub = sub and ALIAS[OX.Lower(sub)]
        if not sub or sub == "music" then Show("For everyone: !play and a song name or link   !queue   !skip   !bansong\nJust for you: !play   !mysong name   !songs   !stop   !vol 30\nLobby music is " .. YtWhy(), 10) return end
        cmd, rest = sub, more
    end
    if cmd == "vol" then
        local n = tonumber(rest:match("%d+"))
        if not n then Show("Music volume " .. Volume .. ". Change it with !vol and a number from 0 to 100", 4) return end
        Volume = math.max(0, math.min(100, math.floor(n)))
        WriteAll(MOD_DIR .. "volume.txt", tostring(Volume))
        if E.state == "playing" then Send("VOL", string.format("%.2f", Volume / 100), 300) end
        if Y.now then YtWrite() end
        Show("Music volume " .. Volume, 2)
        return
    end
    if cmd == "stop" then
        Pending = nil
        if Y.now then YtOff(); Show("Lobby music is off for you. Type !play to turn it back on", 4) return end
        if E.state == "playing" then Stop(); Show("Music stopped", 2) end
        return
    end
    if cmd == "mysong" and Y.now then YtOff() end             -- an own song instead of the lobby's
    if not Start() then Show("Music can't start on this PC", 4) return end
    if not E.ready then Pending = { cmd, rest } return end
    -- new files since the last look: scan first, the command runs when the list is back
    if E.state ~= "playing" or cmd == "songs" then Pending = { cmd, rest }; Send("RESCAN") return end
    Run(cmd, rest)
end

local function Status()
    if not E.on then return end
    if E.news then
        local ok, v = pcall(E.news, true)
        if ok and v ~= true then return end
    end
    local raw = ReadAll(RUN .. "status.txt") or ""
    if raw == "" or raw == E.statusAt then return end
    E.statusAt = raw
    local _, state, id, detail = raw:match("^(%d+)|(%u+)|(%-?%d+)|([^\r\n]*)")
    if state == "READY" or state == "SCANNED" then
        E.ready = true
        local was = Now and Songs[Now] and Songs[Now].path
        ReadSongs()
        Now = nil
        for i, s in ipairs(Songs) do if s.path == was then Now = i end end
        Log(#Songs .. " songs found")
        local p = Pending
        Pending = nil
        if p then Run(p[1], p[2]) end
    elseif tonumber(id) ~= E.id then return                 -- about a song that was skipped
    elseif state == "PLAYING" then E.fails = 0
    elseif state == "ENDED" then if E.state == "playing" then Next() end
    elseif state == "FAILED" then
        E.fails = E.fails + 1
        Log("can't play " .. tostring(Now and Songs[Now] and Songs[Now].name) .. ": " .. tostring(detail))
        if E.state ~= "playing" then return end
        if E.fails < 3 and #Songs > 1 then Next() else Stop(); Show("These songs can't be played", 4) end
    end
end

Volume = math.max(0, math.min(100, math.floor(tonumber(ReadAll(MOD_DIR .. "volume.txt") or "") or 30)))
math.randomseed(os.time())
YtWrite()
local Poll = OX.ChatPoller(Command)
OX.GameLoop(500, function()
    local ok, err = pcall(Poll)
    if ok then ok, err = pcall(Status) end
    if ok then ok, err = pcall(YtTick) end
    if ok then ok, err = pcall(MapTick) end
    if not ok and not E.err then E.err = true; Log("ERROR: " .. tostring(err)) end
end)
Log("Loaded. !play !skip !stop !vol !songs (volume " .. Volume .. ")")
