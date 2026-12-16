--[[
    OXQueue (OX) v1 - serverless BR queue on top of the game's public lobby browser.

    Ctrl+Q  (with the Custom Games lobby browser open) = queue:
      1. filter the browser for lobbies named "OX QUEUE", refresh
      2. if one has room -> select it (v1: you may need to press Join)
      3. else -> create a lobby and rename it "OX QUEUE BR"; you become the host
    Hosting an "OX QUEUE" lobby: once MIN_PLAYERS are in, a countdown starts and the
    match auto-starts (or immediately at FULL_PLAYERS). Fill empty slots with bots via
    the lobby's game mode settings.
    Ctrl+Shift+Q = cancel.

    Safety (API_FINDINGS.md): scans only from keybinds / the LoopAsync tick, exact class
    names only, found objects cached.
]]

local OX = require("OXCommon")
local Log = OX.Logger("OXQueue")

local QUEUE_TAG = "OX QUEUE"
local LOBBY_NAME = "OX QUEUE BR"
local MIN_PLAYERS = 2
local FULL_PLAYERS = 8
local COUNTDOWN_S = 45
local SEARCH_WAIT_S = 4

local State = "idle"      -- idle | searching | joining | creating | hosting
local Deadline = 0
local CountdownEnd = nil

-- No object scans (ForEachUObject froze/crashed the menu, 2026-11-29). Everything is
-- reached from the scene manager:
--   browser      = FindSceneOfClass(SBP_CustomLobbyBrowser_V2_C), its VM = .DataContext
--   play button  = FindSceneOfClass(SBP_PlayTab_C).SBP_Lobby.WBP_LobbyPlayButton
local BROWSER_CLASS = "/Game/UI/Lobbies/CustomLobbyBrowser/V2/SBP_CustomLobbyBrowser_V2.SBP_CustomLobbyBrowser_V2_C"
local PLAYTAB_CLASS = "/Game/UI/MainMenu/Play/SBP_PlayTab.SBP_PlayTab_C"
local LOBBY_CLASS = "/Game/UI/Lobbies/SBP_Lobby.SBP_Lobby_C"

local function FindScene(classPath)
    -- crash fix 2026-12-15: FindSceneOfClass null-reads while a match loads; main menu only
    if OX.InMenuNow and not OX.InMenuNow() then return nil end
    local pc = OX.LocalPC()
    local helpers = StaticFindObject("/Script/UI1047.Default__UI1047Helpers")
    local cls = StaticFindObject(classPath)
    if not OX.Valid(pc) or not OX.Valid(helpers) or not OX.Valid(cls) then return nil end
    local mgr = OX.Call(helpers, "GetSceneManager", pc)
    local sc = OX.Valid(mgr) and OX.Call(mgr, "FindSceneOfClass", cls) or nil
    return OX.Valid(sc) and sc or nil
end

local function FindExact(exact)
    if exact == "sbp_customlobbybrowser_v2_c" then return FindScene(BROWSER_CLASS) end
    if exact == "portalwarsuicustomgamelobbybrowserviewmodel" then
        local b = FindScene(BROWSER_CLASS)
        local vm = b and OX.Prop(b, "DataContext")
        if OX.Valid(vm) then Log("browser VM: " .. OX.ClassName(vm)) return vm end
        return nil
    end
    if exact == "wbp_lobbyplaybutton_c" then
        local tab = FindScene(PLAYTAB_CLASS)
        local lobby = tab and OX.Prop(tab, "SBP_Lobby")
        if not OX.Valid(lobby) then lobby = FindScene(LOBBY_CLASS) end
        local btn = OX.Valid(lobby) and OX.Prop(lobby, "WBP_LobbyPlayButton") or nil
        return OX.Valid(btn) and btn or nil
    end
    Log("FindExact: unknown " .. tostring(exact))
    return nil
end

local function Say(m) OX.Say("[Queue] " .. m, Log) end

local function LobbyVM()
    local pds = OX.PDS()
    local vm = pds and OX.Prop(pds, "GameLobbyVM")
    if OX.Valid(vm) and OX.Valid(OX.Prop(vm, "LocalLobbyPlayer")) then return vm end
    return nil
end

local function LobbyName(vm)
    local cfg = OX.Prop(vm, "LobbyConfig")
    return OX.Str(cfg and OX.Prop(cfg, "LobbyName"))
end

-- 1. search
local function StartQueue()
    if LobbyVM() then Say("You're already in a lobby - leave it first.") return end
    local browser = FindExact("sbp_customlobbybrowser_v2_c")
    if not browser then Say("Open Play > Custom Games (lobby browser) first, then Ctrl+Q.") return end
    pcall(function() browser:SetFilterString(QUEUE_TAG) end)
    local ok = pcall(function() browser:RefreshCustomLobbyListAsync() end)
    State, Deadline = "searching", os.clock() + SEARCH_WAIT_S
    Log("searching for '" .. QUEUE_TAG .. "' lobbies (refresh ok=" .. tostring(ok) .. ")")
end

-- 2. pick a lobby or create one
local function FinishSearch()
    local bvm = FindExact("portalwarsuicustomgamelobbybrowserviewmodel")
    if bvm and OX.Prop(bvm, "bIsListRefreshing") == true then Deadline = os.clock() + 1 return end
    local best, bestCount = nil, -1
    if bvm then
        OX.EachObj(OX.Prop(bvm, "CustomLobbyVMs"), function(d)
            local cfg = OX.Prop(d, "CustomGameLobbyConfig")
            local name = OX.Str(cfg and OX.Prop(cfg, "LobbyName"))
            local count = OX.Prop(d, "CurrentPlayerCount") or 0
            local max = (cfg and OX.Prop(cfg, "MaxPlayerCount")) or 0
            Log(string.format("  listed: '%s' %d/%d", name, count, max))
            if name:upper():find(QUEUE_TAG, 1, true) and (max == 0 or count < max) and count > bestCount then
                best, bestCount = d, count
            end
        end)
    end
    if best then
        local ok = pcall(function() best:OnCustomLobbyDescriptionSelected() end)
        State, Deadline = "joining", os.clock() + 20
        Say("Found a queue lobby (" .. bestCount .. " players) - joining... (press Join if asked)")
        Message = "Found an OX lobby (" .. bestCount .. " players) - joining"
        Log("selected lobby ok=" .. tostring(ok))
    else
        local browser = FindExact("sbp_customlobbybrowser_v2_c")
        local ok = browser and pcall(function() browser:OpenCreateLobbyScene() end)
        State, Deadline = "creating", os.clock() + 60
        Say("No queue lobby found - creating one. Pick BR + bots, then create.")
        Message = "No OX lobby open - create one (BR), you'll host it"
        Log("open create lobby ok=" .. tostring(ok))
    end
end

-- 3. host loop
local function HostTick(vm)
    local leader = OX.Bool(OX.Prop(OX.Prop(vm, "LocalLobbyPlayer"), "bIsLobbyLeader"))
    if not leader then return end
    local name = LobbyName(vm)
    if not name:upper():find(QUEUE_TAG, 1, true) then
        local cfg = OX.Prop(vm, "LobbyConfig")
        if cfg and pcall(function() cfg:SetLobbyNameAsync(LOBBY_NAME) end) then
            Log("renamed lobby to " .. LOBBY_NAME)
        end
        return
    end
    local n = OX.Prop(vm, "PlayerCount") or 0
    if CountdownEnd then
        Message = string.format("%d/%d players - starting in %ds", n, FULL_PLAYERS, math.max(0, math.floor(CountdownEnd - os.clock())))
    else
        Message = string.format("%d/%d players - waiting for %d more", n, FULL_PLAYERS, math.max(0, MIN_PLAYERS - n))
    end
    if n >= FULL_PLAYERS or (CountdownEnd and os.clock() >= CountdownEnd) then
        local btn = FindExact("wbp_lobbyplaybutton_c")
        local ok = btn and pcall(function() btn:RequestStartGame() end)
        Log("auto-start with " .. n .. " players ok=" .. tostring(ok))
        CountdownEnd, State = nil, "idle"
    elseif n >= MIN_PLAYERS and not CountdownEnd then
        CountdownEnd = os.clock() + COUNTDOWN_S
        Log(n .. " players in queue lobby - starting in " .. COUNTDOWN_S .. "s")
    elseif n < MIN_PLAYERS and CountdownEnd then
        CountdownEnd = nil
        Log("countdown cancelled (" .. n .. " players)")
    end
end

--------------------------------------------------------------------------------
-- v2 (2026-11-29): command file + status file, so the RANKED tab button, AutoHost
-- and (later) the Discord bot all drive the same queue.
--   OXQueue\queue_cmd.txt     one line: start | cancel | create | autohost on|off
--   OXQueue\queue_status.txt  state | message | players | max | lobby name   (rewritten every second)
--------------------------------------------------------------------------------
local MOD_DIR = OX.ModDir()
local CMD_PATH = MOD_DIR .. "queue_cmd.txt"
local STATUS_PATH = MOD_DIR .. "queue_status.txt"
local Message = "Ready"
local AutoHost = false

-- Experimental: create a lobby without the Custom Games screen by making the game's own
-- "create lobby" view model and calling RequestCreateLobby().
local function TryCreateLobby()
    local pds = OX.PDS()
    local cls = StaticFindObject("/Script/PortalWarsUI.PortalWarsUICreateCustomGameLobbyButtonViewModel")
    if not OX.Valid(pds) or not OX.Valid(cls) then Log("create: missing pds/class") return false end
    local vm = StaticConstructObject(cls, pds)
    if not OX.Valid(vm) then Log("create: could not construct VM") return false end
    local lp = OX.Call(pds, "GetOuter")
    pcall(function() vm.CachedLocalPlayer = lp end)
    local ok, err = pcall(function() vm:RequestCreateLobby() end)
    Log("create: RequestCreateLobby ok=" .. tostring(ok) .. (ok and "" or (" " .. tostring(err))))
    return ok
end

local function WriteStatus()
    local vm = LobbyVM()
    local n = vm and (OX.Prop(vm, "PlayerCount") or 0) or 0
    local name = vm and LobbyName(vm) or ""
    local f = io.open(STATUS_PATH, "w")
    if f then
        f:write(table.concat({ State, Message, n, FULL_PLAYERS, name, AutoHost and "autohost" or "" }, " | "))
        f:close()
    end
end

local function QueueCmd()
    local f = io.open(CMD_PATH, "r")
    if not f then return end
    local c = OX.Lower(OX.Trim(f:read("*a") or ""))
    f:close()
    os.remove(CMD_PATH)
    Log("cmd: " .. c)
    -- the RANKED tab now sends "start <mode>"; this queue only knows Battle Royale
    if c == "start normal" then c = "start"
    elseif c:match("^start %a+$") then Message = "Team and FFA queues aren't open yet - host a custom game instead" return end
    if c == "start" then
        if State ~= "idle" then Message = "Already queueing" return end
        local browser = FindExact("sbp_customlobbybrowser_v2_c")
        if browser then
            StartQueue()
            Message = "Searching for an OX lobby..."
        elseif LobbyVM() then
            State, Message = "hosting", "In a lobby - waiting for players"
        else
            -- Creating a lobby from code doesn't work (RequestCreateLobby on a fresh view model
            -- returns ok but nothing happens, 11-29). So arm the queue: it starts by itself
            -- the moment the Custom Games browser opens.
            State, Message = "armed", "Queue armed - open Play > Custom Games"
        end
    elseif c == "cancel" then
        State, CountdownEnd, Message = "idle", nil, "Queue cancelled"
    elseif c == "create" then
        Message = TryCreateLobby() and "Create requested" or "Create failed"
    elseif c == "autohost on" or c == "autohost off" then
        AutoHost = (c == "autohost on")
        Message = AutoHost and "AutoHost ON: keeps an OX lobby open and starts matches" or "AutoHost OFF"
    end
end

-- AutoHost: hands-free host. In the main menu with no lobby -> create one; HostTick then
-- renames it, auto-starts with enough players, and after the match we're back in the lobby.
local NextAutoTry = 0
local function AutoHostTick()
    if not AutoHost or OX.InMatch() then return end
    if LobbyVM() then
        if State == "idle" then State = "hosting" end
        return
    end
    if State == "idle" and os.clock() >= NextAutoTry then
        NextAutoTry = os.clock() + 30
        if TryCreateLobby() then State, Deadline, Message = "creating", os.clock() + 60, "AutoHost: creating lobby" end
    end
end

local function Tick()
    pcall(QueueCmd)
    pcall(AutoHostTick)
    pcall(WriteStatus)
    if State == "idle" then return end
    if State == "armed" then
        if OX.InMatch() then State, Message = "idle", "Queue cancelled (in a match)" return end
        if FindExact("sbp_customlobbybrowser_v2_c") then
            State = "idle"
            StartQueue()
            Message = "Searching for an OX lobby..."
        end
        return
    end
    if State == "searching" and os.clock() >= Deadline then FinishSearch() return end
    local vm = LobbyVM()
    if (State == "joining" or State == "creating") and vm then
        State = "hosting"
        Log("in lobby '" .. LobbyName(vm) .. "'")
    elseif (State == "joining" or State == "creating") and os.clock() >= Deadline then
        Log("queue step timed out in state " .. State)
        Message = (State == "creating") and "Couldn't create a lobby - try again" or "Couldn't join - try again"
        State = "idle"
    end
    if State == "hosting" then
        if not vm then
            if OX.InMatch() then State = "idle" Log("match started - queue done") end
            return
        end
        HostTick(vm)
    end
end

OX.GameLoop(1000, function()
    local ok, err = pcall(Tick)
    if not ok then Log("ERROR: " .. tostring(err)) end
end)

RegisterKeyBind(Key.Q, { ModifierKey.CONTROL }, function()
    ExecuteInGameThread(function()
        local ok, err = pcall(StartQueue)
        if not ok then Log("ERROR: " .. tostring(err)) end
    end)
end)

RegisterKeyBind(Key.Q, { ModifierKey.CONTROL, ModifierKey.SHIFT }, function()
    ExecuteInGameThread(function() State, CountdownEnd = "idle", nil; Say("Queue cancelled.") end)
end)

Log("Loaded (v1). Ctrl+Q in the Custom Games browser = queue | Ctrl+Shift+Q = cancel")
