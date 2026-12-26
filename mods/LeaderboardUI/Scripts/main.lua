--[[
    LeaderboardUI (OX) - Career tab -> our BR leaderboard.

    - In the main menu the Career tab is un-greyed automatically (Ctrl+F12 forces it again).
    - Clicking Career (or pressing F12) opens the game's own Leaderboards screen
      (WBP_S_Leaderboards : UPortalWarsUILeaderboardsScene) filled from
      MatchReporter\ratings.txt (humans only).

    NO object scans anywhere in this mod (ForEachUObject froze/crashed the menu twice,
    2026-11-29 05:19 + 05:21). Everything is reached through references:
      SceneManager  = Default__UI1047Helpers:GetSceneManager(pc)
      main menu     = SceneManager:FindSceneOfClass(WBP_S_MainMenu_C)
      nav buttons   = menu.MenuNavigation.NavItemBox:GetAllEntries()  (DataContext = nav item VM)
      leaderboards  = Default__SubsystemBlueprintLibrary:GetLocalPlayerSubSystemFromPlayerController(pc, cls)
]]

local OX = require("OXCommon")
local Log = OX.Logger("LeaderboardUI")
local MOD_DIR = OX.ModDir()
local RATINGS_PATH = (MOD_DIR:gsub("LeaderboardUI\\?$", "")) .. "MatchReporter\\ratings.txt"

local MENU_CLASS = "/Game/UI/MainMenu/WBP_S_MainMenu.WBP_S_MainMenu_C"
local LB_PKG = "/Game/UI/MainMenu/Career/Leaderboard/WBP_S_Leaderboards"
local LB_CLASS = LB_PKG .. ".WBP_S_Leaderboards_C"
local HUB_CLASS = "/Game/UI/MainMenu/Career/WBP_S_CareerHub.WBP_S_CareerHub_C"
local CONTAINER_CLASS = "/Game/UI/MainMenu/Career/WBP_S_CareerContainer.WBP_S_CareerContainer_C"

-- shared state (declared first: used by the Career code and the open/post-open code)
local PostOpenAt, RankedVM, LastOpen = nil, nil, 0
local Crumbed = {}
local function Crumb(w) if not Crumbed[w] then Crumbed[w] = true; Log("step: " .. w) end end

--------------------------------------------------------------------------------
-- Reference helpers (no scans)
--------------------------------------------------------------------------------
-- 2026-12-19 (kup's log: "LeaderboardUI: 53 object searches, 325 ms, worst 9 ms (.../WBP_S_MainMenu_C)" every minute in the
-- menu, 8-10 ms hitches every few seconds): StaticFindObject costs ~6-10 ms even when it finds the object. Found objects
-- (class objects, defaults) stay for the whole session: look each up once and keep it.
LBFound = LBFound or {}
function LBFind(path)
    local o = LBFound[path]
    if o and OX.Valid(o) then return o end
    o = StaticFindObject(path)
    if OX.Valid(o) then LBFound[path] = o else LBFound[path] = nil end
    return o
end
local function SceneManager()
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then return nil, nil end
    local helpers = LBFind("/Script/UI1047.Default__UI1047Helpers")
    local mgr = OX.Valid(helpers) and OX.Call(helpers, "GetSceneManager", pc) or nil
    return OX.Valid(mgr) and mgr or nil, pc
end

-- PERF: scenes live until the menu is rebuilt; remember them instead of asking the
-- scene manager every 150 ms (the UI loop was ~8 ms per tick in the menu).
local SceneCache, ClassCache = {}, {}
local SceneCacheUntil = 0
local FindSceneRaw
local function FindScene(classPath)
    if classPath ~= MENU_CLASS then return FindSceneRaw(classPath) end   -- other scenes open/close
    -- the game REBUILDS the main menu after loads; an old menu stays "valid" (hidden) for a
    -- while, so the cache is only trusted for 1 s, then the scene manager is asked again
    local hit = SceneCache[classPath]
    if hit and OX.Valid(hit) and os.clock() < (SceneCacheUntil or 0) then return hit, ClassCache[classPath] end
    SceneCache[classPath] = nil
    local s, c = FindSceneRaw(classPath)
    if s then SceneCache[classPath] = s; ClassCache[classPath] = c; SceneCacheUntil = os.clock() + 1.0 end
    return s, c
end
FindSceneRaw = function(classPath)
    -- CRASH FIX (2026-12-15, crash of 12-12 17:48:56 decoded from the exe): FindSceneOfClass walks the open menu screens
    -- and reads each one's class; while a match LOADS one of them is half destroyed (null read at +0x40). The old check
    -- was only "not in a match", and a loading match isn't a match yet. Never ask outside the real main menu.
    if OX.InMenuNow and not OX.InMenuNow() then return nil end
    local mgr = SceneManager()
    local cls = LBFind(classPath)
    if not mgr or not OX.Valid(cls) then return nil, cls end
    local s = OX.Call(mgr, "FindSceneOfClass", cls)
    return OX.Valid(s) and s or nil, cls
end

local function ArrayList(arr)
    local list = {}
    if type(arr) == "table" then
        for _, x in ipairs(arr) do
            local o = (type(x) == "userdata" and x.get) and x:get() or x
            if OX.Valid(o) then table.insert(list, o) end
        end
    else OX.EachObj(arr, function(o) table.insert(list, o) end) end
    return list
end

-- Nav buttons for our pages: Career and Store (shown as RANKED).
local function OurButtons(menu)
    local out = {}
    local nav = OX.Prop(menu, "MenuNavigation")
    local box = OX.Valid(nav) and OX.Prop(nav, "NavItemBox") or nil
    if not OX.Valid(box) then return out end
    for _, w in ipairs(ArrayList(OX.Call(box, "GetAllEntries"))) do
        local vm = OX.Prop(w, "DataContext")
        local label = OX.Valid(vm) and OX.Lower(OX.Str(OX.Prop(vm, "DisplayName"))) or ""
        if label:find("career", 1, true) or label:find("store", 1, true) or label:find("ranked", 1, true)
            or label:find("pass", 1, true) or label:find("battle", 1, true) then
            table.insert(out, { w = w, vm = vm, label = label })
        end
    end
    return out
end

-- Tabs become nav buttons when a main menu is built, so edit the class default object:
-- Store -> visible, selectable, named RANKED. (Career is unhidden by MatchReporter too.)
-- 2026-12-17 (owner: "the career tab disappears whenever I go to matches"): this ran once per game start. The template can be
-- loaded fresh (after a match), and every menu built from a fresh one had only Play / Weapons / Locker. Now checked every 3 s,
-- also during matches (the menu is built from it on the way back), and only written when a tab is hidden again.
local TemplateAddr, TemplateSaid = 0, 0
-- 2026-12-18 (log: "20 object searches, 440 ms, worst 41 ms (.../Default__WBP_S_MainMenu_C)", 20 hitches in a 19-player
-- match): in a match the template usually isn't loaded and every miss walks the object table. After a miss, don't look
-- again until the world changes (it gets loaded on the way back to the menu, and the menu world checks it then).
-- 2026-12-19 (13 friend logs on 0.3.16: still 1616 searches = 51 s of 30 ms hitches): in a match the template IS loaded, and a
-- found lookup costs as much as a missed one on this build. Keep the object while it is valid; look it up at most once per world.
local TemplateObj, TemplateLookWorld = nil, nil
local function PatchTemplate()
    local w = OX.Addr(OX.GetGameState())
    -- a new world always looks once (after a match the game can load a fresh template while the old one still exists)
    local cdo = TemplateLookWorld == w and TemplateObj or nil
    if not OX.Valid(cdo) then
        if TemplateLookWorld == w then return end
        TemplateLookWorld = w
        cdo = StaticFindObject("/Game/UI/MainMenu/WBP_S_MainMenu.Default__WBP_S_MainMenu_C")
        if not OX.Valid(cdo) then TemplateObj = nil return end
        TemplateObj = cdo
    end
    local n, fixed = 0, 0
    pcall(function()
        cdo.MainMenuTabs:ForEach(function(_, e)
            local tab = e:get()
            local id = OX.Lower(OX.Str(tab.TabId))
            local name = (id == "store" and "RANKED") or (id == "battlepass" and "OX PASS") or nil
            if name or id == "career" then
                n = n + 1
                if tab.bHideFromNavigation ~= false or tab.bAllowSelection ~= true then
                    tab.bHideFromNavigation = false
                    tab.bAllowSelection = true
                    fixed = fixed + 1
                end
                if name and OX.Str(tab.DisplayName) ~= name then tab.DisplayName = FText(name) end
            end
        end)
    end)
    local a = OX.Addr(cdo)
    if (fixed > 0 or a ~= TemplateAddr) and TemplateSaid < 20 then
        TemplateSaid = TemplateSaid + 1
        Log(string.format("template: %d of %d tabs needed fixing (Career / RANKED / OX PASS)%s", fixed, n, a ~= TemplateAddr and TemplateAddr ~= 0 and ", template was loaded again" or ""))
    end
    TemplateAddr = a
end

--------------------------------------------------------------------------------
-- Career tab: un-grey (view model flag + enabled + the tab BP's own grey visuals)
--------------------------------------------------------------------------------
local FixedMenu = nil      -- address of the menu we already fixed
MissingSaid = nil
local function UngreyCareer(force)
    if OX.InMatch() then return false end
    local menu = FindScene(MENU_CLASS)
    if not menu then return false end
    if not force and FixedMenu == OX.Addr(menu) then return true end
    local btns = OurButtons(menu)
    if #btns == 0 then
        if MissingSaid ~= OX.Addr(menu) then MissingSaid = OX.Addr(menu); Log("this menu was built without Career / RANKED / OX PASS") end
        return false
    end
    for _, b in ipairs(btns) do
        pcall(function() b.vm.bAllowSelection = true end)
        if b.label:find("store", 1, true) then pcall(function() b.vm.DisplayName = FText("RANKED") end) end
        if b.label:find("battle", 1, true) then pcall(function() b.vm.DisplayName = FText("OX PASS") end) end
        pcall(function() b.w:SetIsEnabled(true) end)
        pcall(function() b.w:SetSelectableVisuals(true) end)
    end
    FixedMenu = OX.Addr(menu)
    Log("un-greyed " .. #btns .. " tab(s): Career / Ranked / OX Pass")
    return true
end

--------------------------------------------------------------------------------
-- Leaderboard data: ratings.txt -> RankedLeaderboardVM entries
--------------------------------------------------------------------------------
local GAME_RANKS = { "Bronze", "Silver", "Gold", "Platinum", "Diamond", "Proelium", "Champion" }
-- RP v3 (same rules as MatchReporter): 1200 RP per tier, 300 per division, IV -> I;
-- Champion = 7200+ RP and top 10.
local RP_TIER, RP_DIV = 1200, 300
local CHAMPION_RP, CHAMPION_TOP = 7200, 10
local ROMAN = { [4] = "IV", [3] = "III", [2] = "II", [1] = "I" }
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

local function LoadRatings()
    local list = {}
    local f = io.open(RATINGS_PATH, "r")
    if not f then Log("no ratings file at " .. RATINGS_PATH) return list end
    for line in f:lines() do
        if line:sub(1, 1) ~= "#" then
            local c = {}
            for x in (line .. "|"):gmatch("([^|]*)|") do table.insert(c, OX.Trim(x)) end
            if #c >= 10 and c[10] ~= "bot" then
                table.insert(list, { name = c[2], rating = tonumber(c[3]) or 1000 })
            end
        end
    end
    f:close()
    table.sort(list, function(a, b) return a.rating > b.rating end)
    return list
end

local function NewObj(classPath, outer)
    local cls = StaticFindObject(classPath)
    if not OX.Valid(cls) then error("class not found: " .. classPath) end
    return StaticConstructObject(cls, outer)
end

local function LeaderboardSubsystem()
    local pc = OX.LocalPC()
    local lib = StaticFindObject("/Script/Engine.Default__SubsystemBlueprintLibrary")
    local cls = StaticFindObject("/Script/PortalWarsUI.PortalWarsUILeaderboardSubsystem")
    if not OX.Valid(pc) or not OX.Valid(lib) or not OX.Valid(cls) then return nil end
    local sub = OX.Call(lib, "GetLocalPlayerSubSystemFromPlayerController", pc, cls)
    return OX.Valid(sub) and sub or nil
end

local function FillRankedVM()
    Crumb("leaderboard subsystem")
    local sub = LeaderboardSubsystem()
    if not sub then Log("leaderboard subsystem not found") return nil end
    local vm = OX.Prop(sub, "RankedLeaderboardVM")
    if not OX.Valid(vm) then Log("no RankedLeaderboardVM") return nil end
    local list = LoadRatings()
    local n = math.min(50, #list)
    local entries = vm.LeaderboardEntries
    pcall(function() entries:Empty() end)
    for i = 1, n do
        local r = list[i]
        local e = NewObj("/Script/PortalWarsUI.PortalWarsUIRankedLeaderboardEntryViewModel", vm)
        local social = NewObj("/Script/PortalWarsUI.PortalWarsUITestLeaderboardSocialPlayerViewModel", e)
        local pvm = NewObj("/Script/PortalWarsUI.PortalWarsUIPlayerViewModel", social)
        pvm.UserName = FText(r.name)
        pvm.PlatformUserName = FText(r.name)
        pvm.bIsABot = false
        social.PlayerVM = pvm
        e.SocialPlayerVM = social
        e.LeaderboardPosition = i
        local rankIdx, div, label = GameRank(r.rating, i)
        e.bHasUserRank = true
        e.UserRank.TotalRankPoints = math.floor(r.rating + 0.5)
        e.UserRank.Rank = rankIdx
        e.UserRank.Division = div
        e.RankDefinition.Rank = rankIdx
        e.RankDefinition.DivisionIndex = div
        e.RankDefinition.DisplayName = FText(label)
        e.RankDefinition.MinRankPoints = rankIdx * RP_TIER
        e.RankDefinition.MaxRankPoints = (rankIdx + 1) * RP_TIER - 1
        entries[i] = e
    end
    vm.NumLeaderboardEntries = n
    vm.DisplayName = FText("OX Battle Royale Ranked")
    Log("filled ranked leaderboard: " .. n .. " players")
    return vm
end

--------------------------------------------------------------------------------
-- Read-only diagnostic of the main menu's tabbed scene stack (no opening).
-- WBP_S_MainMenu_C is a UUI1047SceneStackContainer: SceneStackConfig.StackName,
-- InitialSceneData[] {SceneClass, SceneInitData{StackName, SpecializedData.TabName}},
-- SceneStackWidget (UUI1047SceneStack_Tabbed){ActiveTab, Tabs: TabName -> Scenes[]}.
--------------------------------------------------------------------------------
local function NameStr(n) local s = "" pcall(function() s = n:ToString() end) return s end

--------------------------------------------------------------------------------
-- Show the Career tab. The Career scene exists (stack 'MainMenu', tab 'Career' ->
-- WBP_S_CareerContainer_C, 06:17) but the game won't switch to it (native
-- IsTabSelectable). Step 1: ask GoToTab. Step 2 (if refused): swap visibility of the
-- tab scenes ourselves and undo it when another tab is picked.
--------------------------------------------------------------------------------
local VIS_VISIBLE, VIS_COLLAPSED, VIS_SELF_HIT = 0, 1, 4
local Swapped = nil      -- { career = scene, hidden = scene }

local function TabScenes(stackW)
    local out = {}
    pcall(function()
        stackW.Tabs:ForEach(function(k, v)
            local name = NameStr(k:get())
            pcall(function()
                v:get().Scenes:ForEach(function(_, sc)
                    local o = sc:get()
                    if OX.Valid(o) and not out[name] then out[name] = o end
                end)
            end)
        end)
    end)
    return out
end

local function StackParts()
    local menu = FindScene(MENU_CLASS)
    local stackW = menu and OX.Prop(menu, "SceneStackWidget")
    if not OX.Valid(stackW) then return nil end
    return menu, stackW, TabScenes(stackW)
end

-- Career container (UUI1047SceneStackContainer) has its own stack, empty because the
-- game only fills it when the tab really activates. Open WBP_S_Leaderboards there via the
-- scene manager with that stack's name. No DataContext (a wrong VM type may have been
-- part of the 05:29 crash); the ranked VM is wired after the screen exists.
local CareerStack = nil
local function LeaderboardsInCareer(career)
    local inner = OX.Prop(career, "SceneStackWidget")
    if not OX.Valid(inner) then return nil end
    local found = nil
    pcall(function()
        inner.SortedScenes:ForEach(function(_, e)
            local o = e:get()
            if OX.Valid(o) and OX.ClassName(o) == "WBP_S_Leaderboards_C" then found = o end
        end)
    end)
    return found, inner
end

-- NO new scenes here: OpenScene / OpenSceneInSameStack both crashed (05:29, 06:19).
-- Only show what exists and rewrite its text (the news-card method, never crashed).
local function Walk(w, fn, depth)
    depth = depth or 0
    if depth > 30 or not OX.Valid(w) then return end
    fn(w, depth)
    local n = OX.Call(w, "GetChildrenCount")
    if type(n) == "number" and n > 0 then
        for i = 0, n - 1 do Walk(OX.Call(w, "GetChildAt", i), fn, depth + 1) end
    end
    local tree = OX.Prop(w, "WidgetTree")
    local root = tree and OX.Prop(tree, "RootWidget")
    if OX.Valid(root) and OX.Addr(root) ~= OX.Addr(w) then Walk(root, fn, depth + 1) end
end

local NL = string.char(10)
local MODS_DIR = (MOD_DIR:gsub("LeaderboardUI\\?$", ""))

-- Names: the default UMG font has no CJK / math-script glyphs (showed as boxes, 06:24).
-- Keep ASCII + Latin-1/Latin Extended + Cyrillic; drop the rest.
local function SafeName(s)
    local out = {}
    local ok = pcall(function()
        for _, cp in utf8.codes(s) do
            if cp >= 0x1D400 and cp <= 0x1D6A3 then
                -- "fancy" math letters (bold/script/fraktur...) -> plain A-Z / a-z
                local k = (cp - 0x1D400) % 52
                table.insert(out, string.char(k < 26 and (65 + k) or (97 + k - 26)))
            elseif cp >= 0x1D7CE and cp <= 0x1D7FF then
                table.insert(out, string.char(48 + (cp - 0x1D7CE) % 10))     -- fancy digits
            elseif cp >= 0xFF01 and cp <= 0xFF5E then
                table.insert(out, string.char(cp - 0xFF01 + 33))             -- fullwidth ASCII
            elseif (cp >= 32 and cp < 127) or (cp >= 0xA0 and cp <= 0x24F) or (cp >= 0x400 and cp <= 0x4FF) then
                table.insert(out, utf8.char(cp))
            end
        end
    end)
    local r = ok and table.concat(out) or s
    r = r:gsub("^[%s_]+", ""):gsub("[%s_]+$", "")
    if r == "" then r = "?" end
    return r
end

-- Full ratings rows (MatchReporter format, 10..14 columns).
local function TestMode()
    local f = io.open(MODS_DIR .. "MatchReporter/testmode.txt", "r")
    if f then f:close() return true end
    return false
end

local function LoadAll()
    local list = {}
    local path = TestMode() and (MODS_DIR .. "MatchReporter/ratings-test.txt") or RATINGS_PATH
    local f = io.open(path, "r")
    if not f then return list end
    for line in f:lines() do
        if line:sub(1, 1) ~= "#" then
            local c = {}
            for x in (line .. "|"):gmatch("([^|]*)|") do table.insert(c, OX.Trim(x)) end
            if #c >= 10 and c[10] ~= "bot" then
                table.insert(list, { name = c[2], rating = tonumber(c[3]) or 1000, matches = tonumber(c[4]) or 0,
                    wins = tonumber(c[5]) or 0, losses = tonumber(c[6]) or 0, kills = tonumber(c[8]) or 0,
                    deaths = tonumber(c[9]) or 0, peak = tonumber(c[11]) or tonumber(c[3]) or 1000,
                    streak = tonumber(c[12]) or 0, best = tonumber(c[13]) or 0, top3 = tonumber(c[14]) or 0,
                    protect = tonumber(c[15]) or 0 })
            end
        end
    end
    f:close()
    table.sort(list, function(a, b) return a.rating > b.rating end)
    return list
end

local function ReadFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function MyName()
    local s = ReadFile(MODS_DIR .. "MatchReporter\\me.txt")
    s = s and OX.Trim(s) or ""
    return s ~= "" and s or nil
end

-- OX Pass (same numbers as the OXPass mod: 1000 XP per level, max 50).
local function PassFor(name)
    local s = ReadFile(MODS_DIR .. "OXPass\\pass.txt")
    if not s or not name then return nil end
    for line in s:gmatch("[^" .. NL .. "]+") do
        local n, xp = line:match("^%s*(.-)%s*|%s*(%d+)")
        if n and OX.Lower(n) == OX.Lower((name:gsub("[|%c]", "/"))) then
            xp = tonumber(xp)
            local lv = math.min(50, 1 + math.floor(xp / 1000))
            local title, nextR = nil, nil
            local rw = ReadFile(MODS_DIR .. "OXPass\\rewards.txt") or ""
            for l in rw:gmatch("[^" .. NL .. "]+") do
                local rl, typ, val = l:match("^%s*(%d+)%s*|%s*(%a+)%s*|%s*(.-)%s*$")
                rl = tonumber(rl)
                if rl and typ == "title" and rl <= lv then title = val end
                if rl and rl > lv and not nextR then
                    local t = OX.Lower(typ)
                    local what = (t == "title") and ("title " .. val) or ((t == "badge") and ("badge [" .. val .. "]")
                        or ((t == "banner") and ("banner " .. val) or ((t == "color") and ("name colour " .. val) or val)))
                    nextR = "Lv " .. rl .. "  " .. what
                end
            end
            return { xp = xp, level = lv, into = xp - (lv - 1) * 1000, title = title, nextR = nextR }
        end
    end
    return nil
end

local function KD(r) return r.deaths > 0 and r.kills / r.deaths or r.kills end

local function Bar(frac, width)
    local n = math.max(0, math.min(width, math.floor(frac * width + 0.5)))
    return string.rep("|", n) .. string.rep(".", width - n)
end

local function StatsText(list, me)
    if not me then return "YOUR STATS", "Play one match so OX knows your name." end
    local r, pos = nil, 0
    for i, x in ipairs(list) do if OX.Lower(x.name) == OX.Lower(me) then r, pos = x, i end end
    local lines = {}
    if r then
        local _, _, tier = GameRank(r.rating, pos)
        table.insert(lines, string.format("%s   #%d of %d", tier, pos, #list))
        table.insert(lines, string.format("Rating  %d   (peak %d)", math.floor(r.rating + 0.5), math.floor(r.peak + 0.5)))
        table.insert(lines, "")
        table.insert(lines, string.format("Matches  %d", r.matches))
        table.insert(lines, string.format("Wins  %d     Losses  %d", r.wins, r.losses))
        table.insert(lines, string.format("Win rate  %d%%", r.matches > 0 and math.floor(100 * r.wins / r.matches + 0.5) or 0))
        table.insert(lines, string.format("Top 3  %d", r.top3))
        table.insert(lines, "")
        table.insert(lines, string.format("K/D  %.2f   (%d K / %d D)", KD(r), r.kills, r.deaths))
        table.insert(lines, string.format("Win streak  %d   (best %d)", r.streak, r.best))
        if r.matches < 5 then table.insert(lines, "Provisional: " .. (5 - r.matches) .. " more match(es)") end
    else
        table.insert(lines, "Unranked - finish a BR with")
        table.insert(lines, "another real player to get a rank.")
    end
    local p = PassFor(me)
    table.insert(lines, "")
    if p then
        table.insert(lines, string.format("OX PASS  Lv %d%s", p.level, p.title and ("  " .. p.title) or ""))
        if p.level < 50 then
            table.insert(lines, string.format("[%s]  %d / 1000 XP", Bar(p.into / 1000, 20), p.into))
        end
        if p.nextR then table.insert(lines, "Next: " .. p.nextR) end
    else
        table.insert(lines, "OX PASS  Lv 1   0 / 1000 XP")
    end
    return SafeName(me):upper(), table.concat(lines, NL)
end

local COLS = { "#", "PLAYER", "RATING", "TIER", "WINS", "K/D" }
local function BoardColumns(list, me, maxRows)
    local cols = {}
    for i = 1, #COLS do cols[i] = { COLS[i] } end
    local mine = nil
    for i, r in ipairs(list) do
        local _, _, tier = GameRank(r.rating, i)
        local vals = { i .. ".", SafeName(r.name):sub(1, 20), tostring(math.floor(r.rating + 0.5)), tier,
                       tostring(r.wins), string.format("%.2f", KD(r)) }
        if i <= maxRows then for c = 1, #COLS do table.insert(cols[c], vals[c]) end end
        if me and OX.Lower(r.name) == OX.Lower(me) then
            mine = string.format("YOU   #%d   %s   %d   %s   %dW   K/D %.2f", i, SafeName(r.name),
                math.floor(r.rating + 0.5), tier, r.wins, KD(r))
        end
    end
    local out = {}
    for c = 1, #COLS do out[c] = table.concat(cols[c], NL) end
    return out, mine or (me and ("YOU   " .. SafeName(me) .. "   unranked") or "")
end

--------------------------------------------------------------------------------
-- UI v2 (2026-11-29): real widgets instead of text tricks. UMG ProgressBar bars,
-- tier colours, label/value rows, accent lines, and the user's rank emblems (PNG,
-- loaded with ImportFileAsTexture2D after checking the file exists).
-- Pages: Career (stats + leaderboard), Ranked (how it works), OX Pass.
--------------------------------------------------------------------------------
-- OX theme (2026-11-29): gunmetal + steel + the emblem gold; Supermolot headlines,
-- Chakra Petch body/numbers (both ship with the game: /Game/UI/Fonts/...).
-- UMG colours are LINEAR: convert from sRGB hex so the screen shows what we picked
-- (06:38 screenshot: "dark" panels came out mid grey).
local function HEX(h, a)
    local function c(i) return (tonumber(h:sub(i, i + 1), 16) / 255) ^ 2.2 end
    return { R = c(1), G = c(3), B = c(5), A = a or 1 }
end
local GOLD = HEX("F2B632")
local WHITE = HEX("EEF2F7")
local GREY = HEX("8A93A3")
local DIM = HEX("4E5664")
local GREEN = HEX("4BE38A")
local CLEAR = { R = 0, G = 0, B = 0, A = 0 }
local PAGE_BG = HEX("07090E")
local CARD_BG = HEX("0E121B")
local CARD_EDGE = HEX("262C38")
local TRACK = HEX("1B2130")
local ROW_HI = { R = GOLD.R, G = GOLD.G, B = GOLD.B, A = 0.16 }

-- Fonts: find the composite font, list its typeface names once (they're only known at
-- runtime), and pick a face by keywords. Any failure leaves the default font.
local FONT_PATHS = {
    display = "/Game/UI/Fonts/Supermolot/Supermolot.Supermolot",
    body = "/Game/UI/Fonts/ChakraPetch.ChakraPetch",
}
local FONT_WANT = {
    display = { "extended-black", "extended black", "black", "extended-bold", "bold" },
    heading = { "extended-bold", "extended bold", "bold", "demibold" },
    body = { "medium", "regular" },
    strong = { "semibold", "bold" },
}
local FontCache = {}
local function FontFor(style)
    if FontCache[style] ~= nil then return FontCache[style] or nil end
    local fam = (style == "display" or style == "heading") and "display" or "body"
    local obj = StaticFindObject(FONT_PATHS[fam])
    if not OX.Valid(obj) then
        pcall(function() LoadAsset(FONT_PATHS[fam]:match("^(.-)%.")) end)
        obj = StaticFindObject(FONT_PATHS[fam])
    end
    if not OX.Valid(obj) then FontCache[style] = false Log("font missing: " .. FONT_PATHS[fam]) return nil end
    local names = {}
    pcall(function()
        obj.CompositeFont.DefaultTypeface.Fonts:ForEach(function(_, e)
            local n = ""
            pcall(function() n = e:get().Name:ToString() end)
            if n ~= "" then table.insert(names, n) end
        end)
    end)
    if not FontCache["_logged_" .. fam] then
        FontCache["_logged_" .. fam] = true
        Log("font " .. fam .. " faces: " .. (#names > 0 and table.concat(names, ", ") or "(none read)"))
    end
    local face = names[1]
    for _, want in ipairs(FONT_WANT[style]) do
        local hit = nil
        for _, n in ipairs(names) do if not hit and OX.Lower(n):find(want, 1, true) then hit = n end end
        if hit then face = hit break end
    end
    FontCache[style] = { obj = obj, face = face }
    return FontCache[style]
end

local function ApplyFont(t, size, style)
    local f = FontFor(style)
    if not f then pcall(function() t.Font.Size = size end) return end
    local spacing = (style == "display") and 60 or ((style == "heading") and 140 or 0)
    local ok = pcall(function()
        t:SetFont({ FontObject = f.obj, TypefaceFontName = FName(f.face or "Default"), Size = size,
                    LetterSpacing = spacing })
    end)
    if not ok then pcall(function() t.Font.Size = size end) end
end

local TIER_COLOR = {
    bronze = HEX("D08A4E"), silver = HEX("C3CDD9"), gold = HEX("F2B632"), platinum = HEX("5FD3C4"),
    diamond = HEX("6AB0FF"), proelium = HEX("E0404E"), champion = HEX("E67BFF"),
}
local function TierKey(label) return OX.Lower((label or ""):match("^(%a+)") or "") end
local function TierColor(label) return TIER_COLOR[TierKey(label)] or WHITE end

local ART_DIR = MOD_DIR .. "art\\"

-- progress inside the current division: frac 0..1, points to next, next label
local function DivProgress(rp, pos)
    local idx, div, label = GameRank(rp, pos)
    if idx == 6 and div == 1 then return 1, 0, nil end            -- Champion I: the top
    if idx == 5 and div == 1 and rp >= CHAMPION_RP then return 1, 0, "Champion (top 10)" end
    local base = (idx == 6) and (CHAMPION_RP + (4 - div) * RP_DIV) or (idx * RP_TIER + (4 - div) * RP_DIV)
    local nextAt = base + RP_DIV
    local _, _, nextLabel = GameRank(nextAt, pos)
    return math.max(0, math.min(1, (rp - base) / RP_DIV)), math.max(1, math.ceil(nextAt - rp)), nextLabel
end

--------------------------------------------------------------------------------
-- widget toolkit
--------------------------------------------------------------------------------
local function New(path, outer)
    local cls = StaticFindObject(path)
    if not OX.Valid(cls) then error("missing class " .. path) end
    local o = StaticConstructObject(cls, outer)
    if not OX.Valid(o) then error("could not create " .. path) end
    return o
end

local function Text(tree, txt, size, color, style)
    local t = New("/Script/UMG.TextBlock", tree)
    style = style or ((size >= 30) and "display" or "body")
    if size <= 8 then pcall(function() t.Font.Size = size end) else ApplyFont(t, size, style) end
    pcall(function() t:SetText(FText(txt or "")) end)
    pcall(function() t:SetColorAndOpacity({ SpecifiedColor = color or WHITE, ColorUseRule = 0 }) end)
    return t
end

local function SetT(t, txt, color)
    if not OX.Valid(t) then return end
    pcall(function() t:SetText(FText(txt or "")) end)
    if color then pcall(function() t:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 }) end) end
end

local function Box(tree, w, h, child)
    local sb = New("/Script/UMG.SizeBox", tree)
    if w then pcall(function() sb:SetWidthOverride(w) end) end
    if h then pcall(function() sb:SetHeightOverride(h) end) end
    if child then sb:SetContent(child) end
    return sb
end

local function Fill(tree, color, child, pad)
    local b = New("/Script/UMG.Border", tree)
    pcall(function() b:SetBrushColor(color) end)
    pcall(function() b:SetPadding(pad or { Left = 0, Top = 0, Right = 0, Bottom = 0 }) end)
    if child then b:SetContent(child) end
    return b
end

-- items: { widget, padTop, hAlign(0 fill/1 left/2 centre) }
local function VBox(tree, items)
    local vb = New("/Script/UMG.VerticalBox", tree)
    for _, it in ipairs(items) do
        local s = vb:AddChildToVerticalBox(it[1])
        pcall(function() s:SetPadding({ Left = 0, Top = it[2] or 0, Right = 0, Bottom = 0 }) end)
        if it[3] then pcall(function() s:SetHorizontalAlignment(it[3]) end) end
    end
    return vb
end

-- items: { widget, padRight, vAlign(0 fill/1 top/2 centre) }
local function HBox(tree, items)
    local hb = New("/Script/UMG.HorizontalBox", tree)
    for _, it in ipairs(items) do
        local s = hb:AddChildToHorizontalBox(it[1])
        pcall(function() s:SetPadding({ Left = 0, Top = 0, Right = it[2] or 0, Bottom = 0 }) end)
        pcall(function() s:SetVerticalAlignment(it[3] or 2) end)
    end
    return hb
end

-- thin coloured line (accent on top of cards, separators)
local function Line(tree, color, h, w)
    local sp = New("/Script/UMG.Spacer", tree)
    pcall(function() sp:SetSize({ X = w or 1, Y = h or 3 }) end)
    return Fill(tree, color, sp)
end

-- progress bar: returns (widget, bar)
local function Progress(tree, frac, color, w, h)
    local pb = New("/Script/UMG.ProgressBar", tree)
    pcall(function() pb:SetPercent(frac or 0) end)
    pcall(function() pb:SetFillColorAndOpacity(color or GOLD) end)
    pcall(function() pb.WidgetStyle.BackgroundImage.TintColor = { SpecifiedColor = TRACK, ColorUseRule = 0 } end)
    return Box(tree, w or 320, h or 12, pb), pb
end
local function SetBar(pb, frac, color)
    if not OX.Valid(pb) then return end
    pcall(function() pb:SetPercent(frac or 0) end)
    if color then pcall(function() pb:SetFillColorAndOpacity(color) end) end
end

-- card: accent line + padded dark panel around content
local function Card(tree, accent, content, w)
    local inner = Fill(tree, CARD_BG, content, { Left = 30, Top = 24, Right = 30, Bottom = 26 })
    local framed = Fill(tree, CARD_EDGE, inner, { Left = 1, Top = 0, Right = 1, Bottom = 1 })
    local v = VBox(tree, { { Line(tree, accent or GOLD, 3) }, { framed } })
    if w then return Box(tree, w, nil, v) end
    return v
end

-- label/value rows: returns widget + { valueTextBlocks by key }
local function KV(tree, rows, size)
    local labels, values, refs = {}, {}, {}
    for _, r in ipairs(rows) do
        table.insert(labels, { Text(tree, r[2], size or 19, GREY), 4 })
        local v = Text(tree, r[3] or "", size or 19, r[4] or WHITE)
        refs[r[1]] = v
        table.insert(values, { v, 4, 3 })
    end
    return HBox(tree, { { VBox(tree, labels), 40, 1 }, { VBox(tree, values), 0, 1 } }), refs
end

-- textures: import once per file, only if the file exists (a missing file froze the game)
-- CRASH FIX (2026-11-29, 2 menu crashes 15-35 s after a match): Lua references do not keep
-- a texture alive. When the widget using it goes away (HUD removed at match end), the
-- engine GC frees it and a cached pointer becomes garbage -> access violation when the next
-- page reused it. The cache is now emptied at the start of every page/HUD build, so a
-- texture is only reused inside one build, while the widgets holding it are alive.
local TexCache = {}
local function FreshTextures() TexCache = {} end
local function LoadTex(path)
    if TexCache[path] and OX.Valid(TexCache[path]) then return TexCache[path] end
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:close()
    if size < 64 then return nil end
    local lib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    local pc = OX.LocalPC()
    if not OX.Valid(lib) or not OX.Valid(pc) then return nil end
    local tex = OX.Call(lib, "ImportFileAsTexture2D", pc, path)
    if OX.Valid(tex) then TexCache[path] = tex return tex end
    Log("could not import " .. path)
    return nil
end

local function Img(tree, w, h)
    local im = New("/Script/UMG.Image", tree)
    return Box(tree, w, h, im), im
end
local function SetImg(im, path)
    if not OX.Valid(im) then return false end
    local tex = LoadTex(path)
    if not tex then pcall(function() im:SetColorAndOpacity(CLEAR) end) return false end
    pcall(function() im:SetBrushFromTexture(tex, false) end)
    pcall(function() im:SetColorAndOpacity({ R = 1, G = 1, B = 1, A = 1 }) end)
    return true
end
local function EmblemPath(label)
    local tier, roman = (label or ""):match("^(%a+)%s*(%a*)$")
    local name = OX.Lower(tier or "")
    if roman and roman ~= "" then
        local p = ART_DIR .. "emblems\\" .. name .. "_" .. OX.Lower(roman) .. ".png"
        local f = io.open(p, "rb")
        if f then f:close() return p end
    end
    return ART_DIR .. "emblems\\" .. name .. ".png"
end

-- page frame: full-page backdrop (with an invisible "OX  ..." marker so RemoveOld()
-- finds it) + centred content, on the host scene's first Overlay (else CanvasPanel)
local function FindOverlay(root)
    local overlay = nil
    Walk(root, function(w, depth)
        if depth <= 6 and not overlay and OX.ClassName(w) == "Overlay" then overlay = w end
    end)
    return overlay
end

local function RemoveOld(panel)
    local n = tonumber(OX.Call(panel, "GetChildrenCount")) or 0
    local kill = {}
    for i = 0, n - 1 do
        local child = OX.Call(panel, "GetChildAt", i)
        local ours = false
        Walk(child, function(w)
            if not ours and OX.ClassName(w) == "TextBlock" then
                if OX.Str(OX.Call(w, "GetText")):sub(1, 4) == "OX  " then ours = true end
            end
        end)
        if ours then table.insert(kill, child) end
    end
    for _, k in ipairs(kill) do pcall(function() k:RemoveFromParent() end) end
    if #kill > 0 then Log("removed " .. #kill .. " old OX layer(s)") end
end

local function Mount(host, marker, content)
    local tree = OX.Prop(host, "WidgetTree")
    local root = tree and OX.Prop(tree, "RootWidget")
    if not OX.Valid(root) then return false end
    local overlay = FindOverlay(root)
    local canvas = nil
    if not overlay then
        Walk(root, function(w, d) if d <= 6 and not canvas and OX.ClassName(w) == "CanvasPanel" then canvas = w end end)
    end
    local panel = overlay or canvas
    if not panel then return false end
    RemoveOld(panel)
    local backdrop = Fill(tree, PAGE_BG, Text(tree, marker, 8, CLEAR))
    if overlay then
        local b = overlay:AddChildToOverlay(backdrop)
        pcall(function() b:SetHorizontalAlignment(0) end)
        pcall(function() b:SetVerticalAlignment(0) end)
        local c = overlay:AddChildToOverlay(content)
        pcall(function() c:SetHorizontalAlignment(2) end)
        pcall(function() c:SetVerticalAlignment(2) end)
    else
        local b = canvas:AddChildToCanvas(backdrop)
        pcall(function() b:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } }) end)
        pcall(function() b:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 }) end)
        pcall(function() b:SetZOrder(100) end)
        local c = canvas:AddChildToCanvas(content)
        pcall(function() c:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } }) end)
        pcall(function() c:SetAlignment({ X = 0.5, Y = 0.5 }) end)
        pcall(function() c:SetAutoSize(true) end)
        pcall(function() c:SetZOrder(101) end)
    end
    return true
end

local function Heading(tree, txt, color) return Text(tree, OX.Lower(txt):upper(), 14, color or GREY, "heading") end

-- pass perk helpers (used by Career and the OX PASS timeline)
local PERK_COLOR = { bronze = "bronze", silver = "silver", gold = "gold", teal = "platinum", ice = "diamond",
                     crimson = "proelium", champion = "champion" }
local TYPE_TAG = {
    title = { "TITLE", GOLD }, banner = { "BANNER", HEX("C77DFF") }, color = { "NAME COLOUR", HEX("5FD3C4") },
    badge = { "BADGE", HEX("6AB0FF") }, unlock = { "COSMETIC", GREEN },
}
local function PerkColor(value)
    local key = PERK_COLOR[OX.Lower((value or ""):match("^(%a+)") or "")]
    return key and TIER_COLOR[key] or nil
end
local function BannerPath(value)
    return ART_DIR .. "banners\\" .. OX.Lower((value or ""):match("^(%a+)") or "") .. ".png"
end

--------------------------------------------------------------------------------
-- CAREER: your stats (emblem, tier, division bar, stats, pass) + leaderboard table
--------------------------------------------------------------------------------
local C = nil
local LB_ROWS = 15
local LB_COLS = { { "#", 46 }, { "PLAYER", 290 }, { "TIER", 180 }, { "RP", 100 }, { "WINS", 80 }, { "K/D", 70 } }

local function FillCareer()
    FreshTextures()
    local list, me = LoadAll(), MyName()
    local r, pos = nil, 0
    if me then for i, x in ipairs(list) do if OX.Lower(x.name) == OX.Lower(me) then r, pos = x, i end end end
    local perks = (OX_PerksByName and OX_PerksByName()) or {}
    local mine = me and perks[OX.Lower(me)] or {}
    SetT(C.name, me and SafeName(me):upper() or "YOUR STATS", PerkColor(mine.color) or WHITE)
    local perkLine = (mine.title or "") .. ((mine.badge and mine.title) and "   " or "") .. (mine.badge and ("[" .. mine.badge .. "]") or "")
    SetT(C.perk, perkLine)
    SetImg(C.banner, mine.banner and BannerPath(mine.banner) or "")
    if r then
        local _, _, label = GameRank(r.rating, pos)
        local col = TierColor(label)
        SetT(C.tier, label, col)
        SetT(C.pos, "#" .. pos .. " of " .. #list .. "  on the leaderboard")
        SetImg(C.emblem, EmblemPath(label))
        pcall(function() C.emblem:SetRenderOpacity(1) end)
        local frac, pts, nextLabel = DivProgress(r.rating, pos)
        SetBar(C.divBar, frac, col)
        SetT(C.divText, nextLabel and (pts .. " RP to " .. nextLabel) or "Top rank")
        local winrate = r.matches > 0 and math.floor(100 * r.wins / r.matches + 0.5) or 0
        SetT(C.v.rating, tostring(math.floor(r.rating + 0.5)))
        SetT(C.v.peak, tostring(math.floor(r.peak + 0.5)))
        SetT(C.v.matches, tostring(r.matches))
        SetT(C.v.wl, r.wins .. " - " .. r.losses)
        SetT(C.v.winrate, winrate .. "%")
        SetT(C.v.top3, tostring(r.top3))
        SetT(C.v.kd, string.format("%.2f", KD(r)))
        SetT(C.v.kills, r.kills .. " / " .. r.deaths)
        SetT(C.v.streak, r.streak .. "   (best " .. r.best .. ")")
    else
        SetT(C.tier, "Unranked", GREY)
        SetT(C.pos, me and "Play a ranked BR to place" or "Play one match first")
        SetImg(C.emblem, EmblemPath("Bronze IV"))
        pcall(function() C.emblem:SetRenderOpacity(0.3) end)
        SetBar(C.divBar, 0, GREY)
        SetT(C.divText, "")
        for _, k in ipairs({ "rating", "peak", "matches", "wl", "winrate", "top3", "kd", "kills", "streak" }) do SetT(C.v[k], "-") end
    end
    local p = me and PassFor(me)
    if p and mine.title then p.title = mine.title end
    SetT(C.passLv, p and ("Level " .. p.level .. (p.title and ("   " .. p.title) or "")) or "Level 1")
    SetBar(C.passBar, p and (p.level >= 50 and 1 or p.into / 1000) or 0, GOLD)
    SetT(C.passXp, p and (p.level >= 50 and "MAX" or (p.into .. " / 1000 XP")) or "0 / 1000 XP")

    for i = 1, LB_ROWS do
        local row, x = C.rows[i], list[i]
        if x then
            local _, _, label = GameRank(x.rating, i)
            local mine = me and OX.Lower(x.name) == OX.Lower(me)
            local base = mine and GOLD or WHITE
            local pk = perks[OX.Lower(x.name)] or {}
            SetT(row.c[1], tostring(i), mine and GOLD or GREY)
            SetT(row.c[2], (pk.badge and ("[" .. pk.badge .. "] ") or "") .. SafeName(x.name):sub(1, 20),
                 PerkColor(pk.color) or base)
            SetT(row.c[3], label, TierColor(label))
            SetImg(row.icon, EmblemPath(label))
            SetT(row.c[4], tostring(math.floor(x.rating + 0.5)), base)
            SetT(row.c[5], tostring(x.wins), base)
            SetT(row.c[6], string.format("%.2f", KD(x)), base)
            pcall(function() row.bg:SetBrushColor(mine and ROW_HI or CLEAR) end)
        else
            for c = 1, #LB_COLS do SetT(row.c[c], "") end
            if i == 1 and #list == 0 then
                SetT(row.c[2], "No ranked matches yet this season", GREY)
            elseif i == 2 and #list == 0 then
                SetT(row.c[2], "Finish a BR with 2+ real-player squads", DIM)
            end
            SetImg(row.icon, "")
            pcall(function() row.bg:SetBrushColor(CLEAR) end)
        end
    end
    SetT(C.title, TestMode() and "BATTLE ROYALE RANKED   [TEST]" or "BATTLE ROYALE RANKED")
end

local function BuildBoard(host)
    if C and OX.Valid(C.name) then FillCareer() Log("career: refreshed") return end
    local tree = OX.Prop(host, "WidgetTree")
    if not OX.Valid(tree) then return end
    C = { v = {}, rows = {} }

    -- left: you
    local embBox; embBox, C.emblem = Img(tree, 132, 132)
    C.name = Text(tree, "", 30, WHITE)
    C.tier = Text(tree, "", 24, GOLD)
    C.pos = Text(tree, "", 15, GREY)
    C.perk = Text(tree, "", 16, GOLD, "body")
    local head = HBox(tree, { { embBox, 18 }, { VBox(tree, { { C.name }, { C.perk, 2 }, { C.tier, 4 }, { C.pos, 4 } }), 0, 2 } })
    local bannerBox; bannerBox, C.banner = Img(tree, 400, 64)
    local divBox; divBox, C.divBar = Progress(tree, 0, GOLD, 380, 10)
    C.divText = Text(tree, "", 15, GREY)
    local kv; kv, C.v = KV(tree, {
        { "rating", "Ranked Points" }, { "peak", "Peak RP" }, { "matches", "Matches" }, { "wl", "Wins - Losses" },
        { "winrate", "Win rate" }, { "top3", "Top 3" }, { "kd", "K/D" }, { "kills", "Kills / Deaths" },
        { "streak", "Win streak" } }, 18)
    C.passLv = Text(tree, "", 20, WHITE)
    local passBox; passBox, C.passBar = Progress(tree, 0, GOLD, 380, 10)
    C.passXp = Text(tree, "", 15, GREY)
    local you = Card(tree, GOLD, VBox(tree, {
        { bannerBox, 0 }, { head, 10 }, { divBox, 12 }, { C.divText, 4 },
        { Line(tree, DIM, 1), 12 }, { kv, 6 },
        { Line(tree, DIM, 1), 12 }, { Heading(tree, "OX PASS", GOLD), 10 }, { C.passLv, 4 }, { passBox, 6 }, { C.passXp, 4 },
    }), 460)

    -- right: leaderboard table
    local hdr = {}
    for c, col in ipairs(LB_COLS) do
        table.insert(hdr, { Box(tree, col[2] + (col[1] == "TIER" and 36 or 0), nil, Text(tree, col[1], 15, GREY, "body")), 0, 2 })
    end
    local tableItems = { { HBox(tree, hdr) }, { Line(tree, DIM, 1), 8 } }
    for i = 1, LB_ROWS do
        local cells, cols = {}, {}
        local icon = nil
        for c, col in ipairs(LB_COLS) do
            cells[c] = Text(tree, "", 19, WHITE)
            if col[1] == "TIER" then
                local ib; ib, icon = Img(tree, 28, 28)
                table.insert(cols, { Box(tree, col[2] + 36, nil, HBox(tree, { { ib, 8 }, { cells[c] } })), 0, 2 })
            else
                table.insert(cols, { Box(tree, col[2], nil, cells[c]), 0, 2 })
            end
        end
        local bg = Fill(tree, CLEAR, HBox(tree, cols), { Left = 6, Top = 2, Right = 6, Bottom = 2 })
        C.rows[i] = { c = cells, bg = bg, icon = icon }
        table.insert(tableItems, { bg, 2 })
    end
    C.title = Text(tree, "", 28, GOLD)
    local board = Card(tree, GOLD, VBox(tree, { { Heading(tree, "LEADERBOARD") }, { C.title, 4 }, { VBox(tree, tableItems), 16 } }))

    local page = HBox(tree, { { you, 26, 1 }, { board, 0, 1 } })
    if not Mount(host, "OX  CAREER", page) then Log("career: nowhere to draw") C = nil return end
    FillCareer()
    Log("career: page added")
end

--------------------------------------------------------------------------------
-- RANKED: tiers (emblem + colour + range), how rating moves, your rank
--------------------------------------------------------------------------------
local RK = nil

local function FillRanked()
    FreshTextures()
    local list, me = LoadAll(), MyName()
    local r, pos = nil, 0
    if me then for i, x in ipairs(list) do if OX.Lower(x.name) == OX.Lower(me) then r, pos = x, i end end end
    if r then
        local _, _, label = GameRank(r.rating, pos)
        local col = TierColor(label)
        SetImg(RK.emblem, EmblemPath(label))
        pcall(function() RK.emblem:SetRenderOpacity(1) end)
        SetT(RK.tier, label, col)
        SetT(RK.sub, math.floor(r.rating + 0.5) .. " RP    #" .. pos .. " of " .. #list)
        local frac, pts, nextLabel = DivProgress(r.rating, pos)
        SetBar(RK.bar, frac, col)
        SetT(RK.next, nextLabel and (pts .. " RP to " .. nextLabel) or "Top rank reached")
        local prot = (r.protect or 0) > 0 and ("    Protected " .. r.protect) or ""
        SetT(RK.extra, "Peak " .. math.floor(r.peak + 0.5) .. "    Streak " .. r.streak .. prot)
    else
        SetImg(RK.emblem, EmblemPath("Bronze IV"))
        pcall(function() RK.emblem:SetRenderOpacity(0.3) end)
        SetT(RK.tier, "Unranked", GREY)
        SetT(RK.sub, "Play a ranked BR to place")
        SetBar(RK.bar, 0, GREY)
        SetT(RK.next, "")
        SetT(RK.extra, "")
    end
end

local QUEUE_DIR = MODS_DIR .. "OXQueue\\"
local function QueueState()
    local f = io.open(QUEUE_DIR .. "queue_status.txt", "r")
    if not f then return "idle", "" end
    local line = f:read("*l") or ""
    f:close()
    local c = {}
    for x in (line .. "|"):gmatch("([^|]*)|") do table.insert(c, OX.Trim(x)) end
    return c[1] or "idle", c[2] or ""
end
-- which ladder the button queues for (2026-12-15); remembered between sessions
local QMODES = { { "normal", "BATTLE ROYALE" }, { "team", "TEAM" }, { "ffa", "FREE FOR ALL" } }
local QPick = 1
do
    local f = io.open(QUEUE_DIR .. "last_mode.txt", "r")
    if f then local m = OX.Trim(f:read("*a") or ""); f:close(); for i, q in ipairs(QMODES) do if q[1] == m then QPick = i end end end
end
local function QueueNextMode()
    if RK.busy then return end                  -- already queued: cancel first
    QPick = QPick % #QMODES + 1
    local f = io.open(QUEUE_DIR .. "last_mode.txt", "w")
    if f then f:write(QMODES[QPick][1]); f:close() end
    SetT(RK.modeText, "MODE:  " .. QMODES[QPick][2] .. "   (click to change)", WHITE)
end
local function RefreshQueueUI()
    if not RK or not OX.Valid(RK.btn) then return end
    local st, msg = QueueState()
    local busy = st ~= "idle"
    SetT(RK.btnText, busy and "CANCEL QUEUE" or "FIND RANKED MATCH", busy and WHITE or HEX("0B0D12"))
    RK.busy = busy
    pcall(function() RK.btn:SetBrushColor(busy and HEX("3A4252") or GOLD) end)
    SetT(RK.qstatus, (msg ~= "" and msg ~= "Ready") and msg or "Click to find a ranked match", busy and GOLD or GREY)
end
local NextQueueUI = 0
local function QueueToggle(why)
    -- decide from what the button is SHOWING (label "CANCEL QUEUE" = busy), so the
    -- action always matches the label the player clicked
    local busy = RK and RK.busy == true
    local cmd = busy and "cancel" or ("start " .. QMODES[QPick][1])
    local f = io.open(QUEUE_DIR .. "queue_cmd.txt", "w")
    if f then f:write(cmd); f:close() end
    Log("queue " .. why .. ": " .. cmd)
    RK.busy = not busy
    SetT(RK.btnText, RK.busy and "CANCEL QUEUE" or "FIND RANKED MATCH", RK.busy and WHITE or HEX("0B0D12"))
    pcall(function() RK.btn:SetBrushColor(RK.busy and HEX("3A4252") or GOLD) end)
    SetT(RK.qstatus, RK.busy and "Starting queue..." or "Cancelling...", RK.busy and GOLD or GREY)
    NextQueueUI = os.clock() + 1.5
end
-- called from the main 150ms loop while the Ranked page is up: hover colour + status text.
-- (a 40ms LoopAsync for this crashed UE4SS on hot reload, 11:20 - "Ref was not function")
local function QueueButtonTick()
    if not RK or not OX.Valid(RK.btn) then return end
    local hovered = OX.Call(RK.btn, "IsHovered") == true
    if hovered ~= RK.hovered then
        RK.hovered = hovered
        pcall(function() RK.btn:SetBrushColor(RK.busy and (hovered and HEX("4A5468") or HEX("3A4252"))
            or (hovered and HEX("FFD25A") or GOLD)) end)
    end
    if os.clock() >= NextQueueUI then NextQueueUI = os.clock() + 1; RefreshQueueUI() end
end
OX_QueueButtonTick = QueueButtonTick

local function BuildRanked(host)
    if RK and OX.Valid(RK.tier) then FillRanked() Log("ranked: refreshed") return end
    local tree = OX.Prop(host, "WidgetTree")
    if not OX.Valid(tree) then return end
    RK = {}

    -- tiers list: emblem, coloured name, range
    local rows = {}
    for i, t in ipairs(GAME_RANKS) do
        local lo = (i - 1) * RP_TIER
        local range = (i == #GAME_RANKS) and "7200+  top 10" or (lo .. " - " .. (lo + RP_TIER - 1))
        local eb, im = Img(tree, 44, 44)
        SetImg(im, EmblemPath(t))
        table.insert(rows, { HBox(tree, { { eb, 14 }, { Box(tree, 150, nil, Text(tree, t, 20, TierColor(t))), 10 },
                                          { Text(tree, range, 18, GREY) } }), 8 })
    end
    table.insert(rows, { Text(tree, "Divisions IV  III  II  I   (300 RP each)", 15, DIM), 12 })
    local tiers = Card(tree, GOLD, VBox(tree, { { Heading(tree, "TIERS") }, { VBox(tree, rows), 8 } }), 430)

    local function rule(head, lines)
        local items = { { Text(tree, head, 17, GOLD), 16 } }
        for _, l in ipairs(lines) do table.insert(items, { Text(tree, l, 18, WHITE), 6 }) end
        return VBox(tree, items)
    end
    local how = Card(tree, GOLD, VBox(tree, {
        { Heading(tree, "HOW RP WORKS") },
        { rule("WHAT COUNTS", { "Every mode, on 3 separate ranks: BR, Team and FFA", "Bots never count, as kills or as opponents",
                                "BR needs 2 real squads. Team and FFA need 4 real players" }) },
        { rule("EVERY MATCH", { "BR:  1st +125   2nd +95   3rd +70   4th +55   5th +45",
                                "Team:  win +60, draw +20     FFA:  +75 / +50 / +35",
                                "Kills:  BR 25 / 20 / 17 (max 6),  Team and FFA 2 (max 15)",
                                "Entry cost:  Bronze 0  to  Champion -60" }) },
        { rule("PROTECTION", { "Reach a new tier: 3 matches you can't drop out of it" }) },
        { rule("CHAT", { "!rank    !top    !top team    !rank ffa    !pass    !help" }) },
    }), 680)

    local eb; eb, RK.emblem = Img(tree, 180, 180)
    -- queue button (drives OXQueue through its command file; click = press then release while hovered)
    RK.btnText = Text(tree, "FIND RANKED MATCH", 19, HEX("0B0D12"), "body")
    -- (UMG.Button isn't in this game; a Border is the button: hover + mouse release = click)
    local inner = New("/Script/UMG.Border", tree)
    pcall(function() inner:SetBrushColor(CLEAR) end)
    pcall(function() inner:SetHorizontalAlignment(2) end)
    pcall(function() inner:SetVerticalAlignment(2) end)
    inner:SetContent(RK.btnText)
    RK.btn = Fill(tree, GOLD, inner)
    pcall(function() RK.btn:SetVisibility(0) end)          -- Visible: hit-testable for hover
    RK.btnBox = Box(tree, 300, 52, RK.btn)
    RK.qstatus = Text(tree, "", 15, GREY)
    RK.modeText = Text(tree, "MODE:  " .. QMODES[QPick][2] .. "   (click to change)", 15, WHITE)
    RK.modeBtn = Fill(tree, HEX("242A36"), RK.modeText)
    pcall(function() RK.modeBtn:SetVisibility(0) end)
    RK.modeBox = Box(tree, 300, 34, RK.modeBtn)
    RK.tier = Text(tree, "", 30, GOLD)
    RK.sub = Text(tree, "", 17, GREY)
    local bb; bb, RK.bar = Progress(tree, 0, GOLD, 300, 12)
    RK.next = Text(tree, "", 16, WHITE)
    RK.extra = Text(tree, "", 15, GREY)
    local you = Card(tree, GOLD, VBox(tree, {
        { Heading(tree, "YOUR RANK") }, { eb, 12, 2 }, { RK.tier, 10, 2 }, { RK.sub, 4, 2 },
        { RK.modeBox, 20, 2 }, { RK.btnBox, 6, 2 }, { RK.qstatus, 8, 2 },
        { bb, 18, 2 }, { RK.next, 8, 2 }, { RK.extra, 14, 2 } }), 360)

    local page = VBox(tree, {
        { Text(tree, "OX RANKED", 36, GOLD) },
        { HBox(tree, { { tiers, 22, 1 }, { how, 22, 1 }, { you, 0, 1 } }), 16 } })
    if not Mount(host, "OX  RANKED", page) then Log("ranked: nowhere to draw") RK = nil return end
    FillRanked()
    RefreshQueueUI()
    Log("ranked: page added")
end

--------------------------------------------------------------------------------
-- OX PASS v2 (2026-11-29): a side-scrolling TIMELINE of all 50 levels (UMG ScrollBox,
-- horizontal, mouse wheel), opening scrolled to your level. Each tile: level, reward,
-- state (UNLOCKED / YOU ARE HERE / locked) and a progress strip; reward levels have a
-- gold frame. Above: your level + XP bar. Below: how to earn XP + top players.
--------------------------------------------------------------------------------
local PS = nil
local PASS_LEVELS = 50
local PASS_TOP_ROWS = 6
local TILE_W, TILE_H = 180, 258
local FRAME_GOLD = HEX("F2B632")
local FRAME_DIM = HEX("232938")
local TILE_BG = HEX("0E121B")
local TILE_BG_DONE = HEX("121A26")
local TILE_BG_NOW = HEX("2A2110")

local function PassRewards()
    local out = {}
    local rw = ReadFile(MODS_DIR .. "OXPass\\rewards.txt") or ""
    for l in rw:gmatch("[^" .. NL .. "]+") do
        local lv, typ, val = l:match("^%s*(%d+)%s*|%s*(%a+)%s*|%s*(.-)%s*$")
        if lv then
            lv = tonumber(lv)
            out[lv] = out[lv] or {}
            table.insert(out[lv], { type = OX.Lower(typ), value = val })
        end
    end
    return out
end

local function PassAll()
    local list = {}
    local s = ReadFile(MODS_DIR .. "OXPass\\pass.txt") or ""
    for line in s:gmatch("[^" .. NL .. "]+") do
        local n, xp = line:match("^%s*(.-)%s*|%s*(%d+)")
        if n and line:sub(1, 1) ~= "#" then table.insert(list, { name = n, xp = tonumber(xp) }) end
    end
    table.sort(list, function(a, b) return a.xp > b.xp end)
    return list
end

-- Pass perks: the latest unlocked title / banner / name colour / badge for a level.
local function PerksFor(level, rewards)
    local k = { level = level }
    for lv = 1, math.min(level, PASS_LEVELS) do
        for _, r in ipairs(rewards[lv] or {}) do k[r.type] = r.value end
    end
    return k
end
-- COLLECTING (2026-12-25, owner: "make sure that the battle pass stuff can be collected"): until now nothing on this page could be
-- clicked, and the newest title, badge, banner and colour were always put on by themselves. Now you click a reward to collect it and wear
-- it; click a collected one to wear that. OXPass\\collected.txt, on this PC. Nothing chosen for a kind = the newest one, as before.
OX_Pass = { path = MODS_DIR .. "OXPass\\collected.txt", kinds = { title = true, badge = true, banner = true, color = true } }
function OX_Pass.Parse(text)                               -- pure: { got = { [level] = true }, wear = { title = level } }
    local S = { got = {}, wear = {} }
    for l in (text or ""):gmatch("[^\r\n]+") do
        local nums = l:match("^collected%s*|(.*)$")
        if nums then for n in nums:gmatch("%d+") do S.got[tonumber(n)] = true end end
        local kind, lv = l:match("^wear%s*|%s*(%a+)%s*|%s*(%d+)")
        if kind then S.wear[kind] = tonumber(lv) end
    end
    return S
end
function OX_Pass.Text(S)                                   -- pure: the way back
    local n, out = {}, {}
    for lv in pairs(S.got) do n[#n + 1] = lv end
    table.sort(n)
    out[1] = "collected | " .. table.concat(n, " ")
    for _, k in ipairs({ "title", "badge", "banner", "color" }) do if S.wear[k] then out[#out + 1] = "wear | " .. k .. " | " .. S.wear[k] end end
    return table.concat(out, NL) .. NL
end
function OX_Pass.Load() return OX_Pass.Parse(ReadFile(OX_Pass.path)) end
function OX_Pass.Save(S)
    local f = io.open(OX_Pass.path, "w")
    if not f then return false end
    f:write(OX_Pass.Text(S)); f:close()
    return true
end
function OX_Pass.Of(rewards, lv, kind)                     -- pure: the reward of this kind at this level
    for _, r in ipairs(rewards[lv] or {}) do if r.type == kind then return r.value end end
end
function OX_Pass.Wear(k, S, rewards)                       -- pure: my own choice on top of the newest ones (only what my level has)
    for kind, lv in pairs(S.wear) do
        local v = lv <= k.level and OX_Pass.Of(rewards, lv, kind)
        if v then k[kind] = v end
    end
    return k
end
function OX_Pass.Left(S, rewards, level)                   -- pure: levels that can be collected now
    local out = {}
    for lv = 1, math.min(level, PASS_LEVELS) do if rewards[lv] and not S.got[lv] then out[#out + 1] = lv end end
    return out
end
function OX_Pass.Take(S, rewards, list)                    -- pure: collect these levels, wear the last of each kind
    for _, lv in ipairs(list) do
        S.got[lv] = true
        for _, r in ipairs(rewards[lv] or {}) do if OX_Pass.kinds[r.type] then S.wear[r.type] = lv end end
    end
end

-- name -> { color, badge, title } for every player with pass progress
local function PerksByName()
    local rewards, out = PassRewards(), {}
    for _, x in ipairs(PassAll()) do
        local lv = math.min(PASS_LEVELS, 1 + math.floor(x.xp / 1000))
        out[OX.Lower(x.name)] = PerksFor(lv, rewards)
    end
    local me = MyName()
    local mine = me and out[OX.Lower(me)]
    if mine then OX_Pass.Wear(mine, OX_Pass.Load(), rewards) end
    return out
end
OX_PerksByName = PerksByName    -- (used by the Career page below, defined earlier in the file)

local function FillPass(stay)                               -- stay: don't scroll back to my level
    FreshTextures()
    local me = MyName()
    local p = me and PassFor(me)
    local lv = p and p.level or 1
    local into = p and p.into or 0
    SetT(PS.name, me and SafeName(me):upper() or "YOUR PASS")
    SetT(PS.level, tostring(lv), GOLD)
    local rewards, S = PassRewards(), OX_Pass.Load()
    local worn = OX_Pass.Wear(PerksFor(lv, rewards), S, rewards)
    SetT(PS.title, (worn.title or "Recruit") .. (worn.badge and ("   [" .. worn.badge .. "]") or ""), PerkColor(worn.color) or WHITE)
    SetBar(PS.bar, lv >= PASS_LEVELS and 1 or into / 1000, GOLD)
    SetT(PS.xp, lv >= PASS_LEVELS and "MAX LEVEL" or (into .. " / 1000 XP"))
    SetT(PS.next, (p and p.nextR) and ("Next reward:  " .. p.nextR) or "")
    local left = OX_Pass.Left(S, rewards, lv)
    SetT(PS.claimed, (math.min(lv, PASS_LEVELS) - #left) .. " / " .. PASS_LEVELS .. " rewards collected")
    SetT(PS.allText, #left > 0 and ("COLLECT ALL  (" .. #left .. ")") or "ALL COLLECTED", #left > 0 and HEX("0B0D12") or GREY)
    pcall(function() PS.all:SetBrushColor(#left > 0 and GOLD or HEX("242A36")) end)

    for i = 1, PASS_LEVELS do
        local t = PS.tiles[i]
        local rw = rewards[i]
        local done, now = i < lv or (i == lv and lv >= PASS_LEVELS), i == lv and lv < PASS_LEVELS
        local kind, kcol, what = "", GREY, "Pass level"
        local r = rw and rw[1]
        if r then
            local tag = TYPE_TAG[r.type] or { OX.Lower(r.type):upper(), GREY }
            kind, kcol = tag[1], tag[2]
            what = (r.type == "badge") and ("[" .. r.value .. "]") or r.value
        end
        local lit = done or now
        SetT(t.lv, tostring(i), lit and (rw and GOLD or WHITE) or DIM)
        SetT(t.kind, kind, lit and kcol or DIM)
        SetT(t.what, what, rw and (lit and WHITE or GREY) or DIM)
        -- banner thumbnail / colour swatch
        if r and r.type == "banner" then SetImg(t.thumb, BannerPath(r.value)) else SetImg(t.thumb, "") end
        pcall(function() t.thumbImg:SetRenderOpacity(lit and 1 or 0.45) end)
        local sw = (r and r.type == "color") and PerkColor(r.value) or nil
        pcall(function() t.swatch:SetBrushColor(sw or CLEAR) end)
        local on = false
        for _, x in ipairs(rw or {}) do if worn[x.type] == x.value and S.got[i] then on = true end end
        if i > lv or not rw then SetT(t.state, now and "YOU ARE HERE" or "", GOLD)
        elseif not S.got[i] then SetT(t.state, "CLICK TO COLLECT", GOLD)
        else SetT(t.state, on and "WEARING" or "COLLECTED", on and GOLD or GREEN) end
        SetBar(t.bar, done and 1 or (now and into / 1000 or 0), done and GREEN or GOLD)
        pcall(function() t.frame:SetBrushColor(now and FRAME_GOLD or (rw and (done and FRAME_GOLD or FRAME_DIM) or FRAME_DIM)) end)
        pcall(function() t.bg:SetBrushColor(now and TILE_BG_NOW or (done and TILE_BG_DONE or TILE_BG)) end)
    end
    if not stay then
        PS.scrollIdx = math.max(1, math.min(PASS_LEVELS, lv))
        PS.scrollTo = PS.tiles[PS.scrollIdx]
        PS.scrollAt = os.clock() + 0.25      -- after layout, see PassTick()
    end

    local all = PassAll()
    for i = 1, PASS_TOP_ROWS do
        local x = all[i]
        local mine = x and me and OX.Lower(x.name) == OX.Lower(me)
        SetT(PS.top[i].n, x and (i .. ".") or "", GREY)
        SetT(PS.top[i].name, x and SafeName(x.name) or "", mine and GOLD or WHITE)
        SetT(PS.top[i].lv, x and ("LV " .. math.min(PASS_LEVELS, 1 + math.floor(x.xp / 1000))) or "", mine and GOLD or GREY)
    end
end

function OX_Pass.Click()                                   -- left click while the page is open; true = it was for us
    if not PS or not OX.Valid(PS.level) then return false end
    local me = MyName()
    local p = me and PassFor(me)
    local lv, rewards, S = p and p.level or 1, PassRewards(), OX_Pass.Load()
    local function over(w) return OX.Valid(w) and OX.Call(w, "IsHovered") == true end
    local list, what = nil, nil
    if over(PS.all) then
        list = OX_Pass.Left(S, rewards, lv)
        if #list == 0 then return true end
        what = #list .. (#list == 1 and " reward collected" or " rewards collected")
    else
        for i = 1, PASS_LEVELS do
            if over(PS.tiles[i].frame) then
                if i > lv then SetT(PS.msg, "Reach level " .. i .. " to collect this", GREY) return true end
                local r = (rewards[i] or {})[1]
                if not r then return true end
                list, what = { i }, (S.got[i] and "Wearing: " or "Collected: ") .. r.value
                break
            end
        end
    end
    if not list then return false end
    OX_Pass.Take(S, rewards, list)
    if not OX_Pass.Save(S) then
        SetT(PS.msg, "Could not save it - is the game folder read-only?", GOLD); Log("pass: can't write " .. OX_Pass.path) return true
    end
    Log("pass: " .. what)
    FillPass(true)
    SetT(PS.msg, what, GREEN)
    return true
end

-- called every loop tick while the OX PASS page is showing
local function PassTick()
    if PS and PS.scrollTo and PS.scrollAt and os.clock() >= PS.scrollAt then
        local target = PS.scrollTo
        PS.scrollTo, PS.scrollAt = nil, nil
        local idx = PS.scrollIdx or 1
        local px = math.max(0, (idx - 1) * (TILE_W + 12) - (1560 / 2) + TILE_W / 2)
        pcall(function() PS.scroll:SetScrollOffset(px) end)
    end
end

local function Tile(tree, i)
    local t = {}
    t.lv = Text(tree, tostring(i), 34, DIM)
    t.kind = Text(tree, "", 13, DIM)
    t.what = Text(tree, "", 16, DIM)
    pcall(function() t.what:SetAutoWrapText(true) end)
    t.state = Text(tree, "", 13, GREEN)
    local barBox; barBox, t.bar = Progress(tree, 0, GOLD, TILE_W - 28, 8)
    local thumbBox; thumbBox, t.thumb = Img(tree, TILE_W - 28, 27)      -- banner art is 1600x300
    t.thumbImg = t.thumb
    local swSpacer = New("/Script/UMG.Spacer", tree)
    pcall(function() swSpacer:SetSize({ X = TILE_W - 28, Y = 8 }) end)
    t.swatch = Fill(tree, CLEAR, swSpacer)
    local body = VBox(tree, {
        { Text(tree, "LEVEL", 12, GREY, "heading") }, { t.lv, 0 }, { t.kind, 8 }, { Box(tree, TILE_W - 28, 60, t.what), 2 },
        { Box(tree, TILE_W - 28, 30, VBox(tree, { { thumbBox }, { t.swatch, 0 } })), 2 },
        { t.state, 4 }, { barBox, 8 } })
    t.bg = Fill(tree, TILE_BG, body, { Left = 14, Top = 12, Right = 14, Bottom = 14 })
    t.frame = Fill(tree, FRAME_DIM, t.bg, { Left = 2, Top = 2, Right = 2, Bottom = 2 })
    pcall(function() t.frame:SetVisibility(0) end)         -- Visible: the mouse can be over it (clicks: OX_Pass.Click)
    t.root = Box(tree, TILE_W, TILE_H, t.frame)
    return t
end

local function BuildPass(host)
    if PS and OX.Valid(PS.level) then FillPass() Log("pass: refreshed") return end
    local tree = OX.Prop(host, "WidgetTree")
    if not OX.Valid(tree) then return end
    PS = { tiles = {}, top = {} }

    -- header: your pass
    PS.name = Text(tree, "", 22, WHITE)
    PS.level = Text(tree, "1", 56, GOLD)
    PS.title = Text(tree, "", 20, WHITE)
    local bb; bb, PS.bar = Progress(tree, 0, GOLD, 520, 14)
    PS.xp = Text(tree, "", 16, GREY)
    PS.next = Text(tree, "", 17, WHITE)
    PS.claimed = Text(tree, "", 14, GREY, "heading")
    PS.allText = Text(tree, "COLLECT ALL", 17, HEX("0B0D12"), "body")
    local inner = New("/Script/UMG.Border", tree)          -- same button as on the RANKED page
    pcall(function() inner:SetBrushColor(CLEAR) end)
    pcall(function() inner:SetHorizontalAlignment(2) end)
    pcall(function() inner:SetVerticalAlignment(2) end)
    inner:SetContent(PS.allText)
    PS.all = Fill(tree, GOLD, inner)
    pcall(function() PS.all:SetVisibility(0) end)
    PS.msg = Text(tree, "Click a reward to collect it and wear it", 15, GREY)
    local header = HBox(tree, {
        { VBox(tree, { { Text(tree, "LEVEL", 15, GREY) }, { PS.level, 0 } }), 30, 2 },
        { VBox(tree, { { PS.name }, { PS.title, 2 }, { bb, 12 }, { PS.xp, 6 }, { PS.next, 6 }, { PS.claimed, 4 } }), 40, 2 },
        { VBox(tree, { { Box(tree, 260, 46, PS.all) }, { Box(tree, 300, 44, PS.msg), 8 } }), 0, 2 } })

    -- timeline: horizontal scroll box of 50 tiles
    local sb = New("/Script/UMG.ScrollBox", tree)
    pcall(function() sb:SetOrientation(0) end)                 -- horizontal
    pcall(function() sb:SetConsumeMouseWheel(1) end)          -- always
    pcall(function() sb:SetAnimateWheelScrolling(true) end)
    pcall(function() sb:SetWheelScrollMultiplier(2.5) end)
    pcall(function() sb:SetScrollbarThickness({ X = 6, Y = 6 }) end)
    pcall(function() sb:SetAlwaysShowScrollbar(true) end)
    for i = 1, PASS_LEVELS do
        local t = Tile(tree, i)
        PS.tiles[i] = t
        local slot = sb:AddChild(t.root)
        pcall(function() slot:SetPadding({ Left = 0, Top = 0, Right = 12, Bottom = 12 }) end)
    end
    PS.scroll = sb
    local timeline = Box(tree, 1560, TILE_H + 30, sb)

    -- top players (compact, right of the header)
    local titems = {}
    for i = 1, PASS_TOP_ROWS do
        local row = { n = Text(tree, "", 15, GREY), name = Text(tree, "", 16, WHITE), lv = Text(tree, "", 15, GREY) }
        PS.top[i] = row
        table.insert(titems, { HBox(tree, { { Box(tree, 30, nil, row.n), 0, 2 }, { Box(tree, 220, nil, row.name), 0, 2 }, { row.lv, 0, 2 } }), 2 })
    end
    local topCard = Card(tree, GOLD, VBox(tree, { { Heading(tree, "TOP PLAYERS") }, { VBox(tree, titems), 6 } }), 380)

    -- how to earn XP: one strip under the timeline
    local function chip(label, value)
        return HBox(tree, { { Text(tree, label, 15, GREY), 8, 2 }, { Text(tree, value, 16, GOLD), 26, 2 } })
    end
    local earn = HBox(tree, { { Text(tree, "EARN XP", 14, GREY, "heading"), 22, 2 },
        { chip("Finish", "+100"), 0, 2 }, { chip("Real-player kill", "+50"), 0, 2 }, { chip("Win", "+300"), 0, 2 },
        { chip("Top 3", "+150"), 0, 2 }, { chip("Top half", "+75"), 0, 2 }, { chip("First match of the day", "+200"), 0, 2 } })

    local band = HBox(tree, { { Box(tree, 1150, nil, header), 30, 1 }, { topCard, 0, 1 } })
    local page = VBox(tree, {
        { HBox(tree, { { Text(tree, "OX PASS", 34, GOLD), 16, 2 }, { Text(tree, "SEASON 1", 18, GREY), 0, 2 } }) },
        { band, 10 },
        { timeline, 16 },
        { earn, 6 },
        { Text(tree, "1000 XP per level   -   50 levels   -   bots never give kill XP   -   scroll the timeline with your mouse wheel", 13, DIM), 8 } })
    if not Mount(host, "OX  PASS", page) then Log("pass: nowhere to draw") PS = nil return end
    FillPass()
    Log("pass: timeline added")
end

local function OpenInCareer(career)
    local hub = nil
    local inner = OX.Prop(career, "SceneStackWidget")
    pcall(function()
        inner.SortedScenes:ForEach(function(_, e)
            local o = e:get()
            if OX.Valid(o) then
                pcall(function() o:SetVisibility(VIS_SELF_HIT) end)
                if OX.ClassName(o) == "WBP_S_CareerHub_C" then hub = o end
            end
        end)
    end)
    local okb, errb = pcall(BuildBoard, career)   -- container root Overlay (hub canvas not drawn, 06:23)
    if not okb then Log("career: panel error " .. tostring(errb)) C = nil end
end

local GoToTabAt, SwapCheckAt = nil, nil

-- Custom pages living in hidden main-menu tabs. The game refuses to switch to them
-- (native IsTabSelectable), so we swap scene visibility ourselves.
local PAGES = {
    career = { tab = "Career", build = function(sc) OpenInCareer(sc) end },
    ranked = { tab = "Store", build = function(sc) BuildRanked(sc) end },
    pass = { tab = "BattlePass", build = function(sc) BuildPass(sc) end },
}
local function PageFor(label)
    local l = OX.Lower(label or "")
    if l:find("career", 1, true) then return "career" end
    if l:find("ranked", 1, true) or l:find("store", 1, true) then return "ranked" end
    if l:find("pass", 1, true) or l:find("battle", 1, true) then return "pass" end
    return nil
end

local function SwapTo(key)
    local menu, stackW, scenes = StackParts()
    if not menu then Log(key .. ": menu stack not found") return end
    local tabId = PAGES[key].tab
    local target = scenes[tabId]
    if not target then Log(key .. ": no '" .. tabId .. "' scene in the menu stack") return end
    for name, sc in pairs(scenes) do
        if name ~= tabId then pcall(function() sc:SetVisibility(VIS_COLLAPSED) end) end
    end
    local ok = pcall(function() target:SetVisibility(VIS_SELF_HIT) end)
    Log(key .. ": showing " .. OX.ClassName(target) .. " visible=" .. tostring(ok))
    Swapped = { key = key }
    local okb, errb = pcall(PAGES[key].build, target)
    if not okb then Log(key .. ": build error " .. tostring(errb)) end
end

-- keep our page up while its tab stays selected (the game's tab transition re-shows others)
local function EnforcePage(key)
    local menu, stackW, scenes = StackParts()
    local tabId = PAGES[key].tab
    if not menu or not scenes[tabId] then return end
    for name, sc in pairs(scenes) do
        local want = (name == tabId) and VIS_SELF_HIT or VIS_COLLAPSED
        if OX.Call(sc, "GetVisibility") ~= want then pcall(function() sc:SetVisibility(want) end) end
    end
end

local function UndoSwap()
    if not Swapped then return end
    local menu, stackW, scenes = StackParts()
    if menu then
        local active = NameStr(OX.Prop(stackW, "ActiveTab"))
        for name, sc in pairs(scenes) do
            if name == active then pcall(function() sc:SetVisibility(VIS_SELF_HIT) end)
            elseif name == "Career" or name == "Store" or name == "BattlePass" then pcall(function() sc:SetVisibility(VIS_COLLAPSED) end) end
        end
        Log("restored tab '" .. active .. "'")
    end
    Swapped = nil
end

local function OpenLeaderboards(why)
    if OX.InMatch() then return end
    if os.clock() - LastOpen < 2 then return end
    LastOpen = os.clock()
    Log("open leaderboards (" .. why .. ")")
    RankedVM = FillRankedVM()
    if not RankedVM then return end

    -- 05:29 crash: OpenSceneInSameStack(main menu, StackName "MainMenu") -> null deref.
    -- The Career tab is WBP_S_CareerContainer_C with its OWN SceneStackWidget holding
    -- WBP_S_CareerHub_C; the leaderboards screen belongs in that stack. So the reference
    -- widget is the hub (or the container), with default init data (no stack name).
    local hub = FindScene(HUB_CLASS)
    local box = FindScene(CONTAINER_CLASS)
    Log("career container=" .. tostring(box ~= nil) .. " hub=" .. tostring(hub ~= nil))
    local ref = hub or box
    if not ref then Log("career container not open - click Career first") return end

    Crumb("leaderboards class")
    local cls = StaticFindObject(LB_CLASS)
    if not OX.Valid(cls) then
        pcall(function() LoadAsset(LB_PKG) end)
        cls = StaticFindObject(LB_CLASS)
    end
    if not OX.Valid(cls) then Log("WBP_S_Leaderboards class not found") return end

    local already = FindScene(LB_CLASS)
    if already then Log("leaderboards already open - refreshing") PostOpenAt = os.clock() return end

    Crumb("OpenSceneInSameStack(career " .. (hub and "hub" or "container") .. ")")
    local helpers = StaticFindObject("/Script/UI1047.Default__UI1047Helpers")
    local ok, err = pcall(function() helpers:OpenSceneInSameStack(ref, cls, {}) end)
    Log("open ok=" .. tostring(ok) .. (ok and "" or (" err=" .. tostring(err))))
    if ok then PostOpenAt = os.clock() + 1 end
end

local function PostOpen()
    Crumb("find opened screen")
    local scr = CareerStack and LeaderboardsInCareer(CareerStack) or nil
    if not scr then scr = FindScene(LB_CLASS) end
    if not scr then Log("leaderboards screen not found after open") return end
    pcall(function() scr.CurrentLeaderboardType = 0 end)      -- Ranked
    pcall(function() scr.RankedLeaderboardVM = RankedVM end)
    local ok, err = pcall(function() scr:UpdateWithRankedLeaderboardEntries(false) end)
    Log("screen wired, update ok=" .. tostring(ok) .. (ok and "" or (" " .. tostring(err))))
end

--------------------------------------------------------------------------------
-- Career click -> open. WBP_S_MainMenu_C overrides OnActiveTabChanged in blueprint,
-- so it goes through ProcessEvent and can be hooked once the class is loaded.
--------------------------------------------------------------------------------
-- (A RegisterHook on WBP_S_MainMenu_C:OnActiveTabChanged failed to register, 05:28.)
-- Poll instead: MenuNavigation:GetActiveItemWidget() -> DataContext name.
local OpenRequested, LastActive = nil, ""
local TabNav, TabMenuAddr, TabWidgetAddr, TabNameCache = nil, 0, 0, ""
local function ActiveTabName()
    local menu = FindScene(MENU_CLASS)
    local ma = menu and OX.Addr(menu) or 0
    if ma ~= TabMenuAddr or not OX.Valid(TabNav) then      -- new (rebuilt) menu -> new tab bar
        if TabMenuAddr ~= 0 and ma ~= TabMenuAddr and OX_LBUI_OnMenuRebuilt then OX_LBUI_OnMenuRebuilt() end
        TabMenuAddr = ma
        TabNav = menu and OX.Prop(menu, "MenuNavigation") or nil
        TabWidgetAddr = 0
    end
    local w = OX.Valid(TabNav) and OX.Call(TabNav, "GetActiveItemWidget") or nil
    if not OX.Valid(w) then return "" end
    local a = OX.Addr(w)
    if a ~= TabWidgetAddr then           -- only re-read the name when the active tab changes
        TabWidgetAddr = a
        local vm = OX.Prop(w, "DataContext")
        TabNameCache = OX.Valid(vm) and OX.Str(OX.Prop(vm, "DisplayName")) or ""
    end
    return TabNameCache
end

--------------------------------------------------------------------------------
-- Loop: everything runs on the game thread from LoopAsync (never ExecuteWithDelay).
--------------------------------------------------------------------------------
-- Debug commands (lets the UI be tested without clicking): write one line into
-- Mods\LeaderboardUI\debug.txt -> show career|ranked|pass, back, rebuild, scroll <px>.
local DEBUG_PATH = MOD_DIR .. "debug.txt"
local NextDebug = 0
local function DebugTick()
    if os.clock() < NextDebug then return end
    NextDebug = os.clock() + 0.5
    local f = io.open(DEBUG_PATH, "r")
    if not f then return end
    local cmd = OX.Trim(f:read("*a") or "")
    f:close()
    os.remove(DEBUG_PATH)
    Log("debug: " .. cmd)
    local verb, arg = cmd:match("^(%a+)%s*(.*)$")
    verb = OX.Lower(verb or "")
    if verb == "show" and PAGES[OX.Lower(arg)] then
        SwapTo(OX.Lower(arg))
    elseif verb == "back" then
        UndoSwap()
    elseif verb == "rebuild" then
        C, RK, PS = nil, nil, nil
        if Swapped then SwapTo(Swapped.key) end
    elseif verb == "scroll" and PS and PS.scroll then
        local px = tonumber(arg) or 0
        pcall(function() PS.scroll:SetScrollOffset(px) end)
    end
end

--------------------------------------------------------------------------------
-- OX SKINS in the locker (2026-12-17, owner: "it needs its own tab", no game skin covered). Only for players with an own skin
-- (OXSkins\\own_skins.txt). A click writes OXSkins\\my_skin.txt; the OXSkins mod puts it on, over whatever game skin is equipped.
--------------------------------------------------------------------------------
SKP = { open = true, next = 0 }
SKP.DIR = MODS_DIR .. "OXSkins\\"
function SKP.List()
    local me, out = OX.Lower(MyName() or ""), {}
    for line in ((ReadFile(SKP.DIR .. "own_skins.txt") or "") .. NL):gmatch("([^\r\n]*)\r?\n") do
        local who, id, name, sub, icon = line:match("^%s*([^#|][^|]-)%s*|%s*([%w_]+)%s*|%s*([^|]-)%s*|%s*([^|]-)%s*|%s*(%S+)%s*$")
        if who and me ~= "" and OX.Lower(who) == me then out[#out + 1] = { id = OX.Lower(id), name = name, sub = sub, icon = icon } end
    end
    -- the owner's PC (OXSkins\\dev.txt) also gets the others' skins to try on; only this PC sees them on the owner
    if #out > 0 and ReadFile(SKP.DIR .. "dev.txt") then
        local seen = {}
        for _, c in ipairs(out) do seen[c.id] = true end
        for line in ((ReadFile(SKP.DIR .. "own_skins.txt") or "") .. NL):gmatch("([^\r\n]*)\r?\n") do
            local who, id, name, _, icon = line:match("^%s*([^#|][^|]-)%s*|%s*([%w_]+)%s*|%s*([^|]-)%s*|%s*([^|]-)%s*|%s*(%S+)%s*$")
            if who and not seen[OX.Lower(id)] then
                seen[OX.Lower(id)] = true
                out[#out + 1] = { id = OX.Lower(id), name = name, sub = "ONLY YOU SEE IT", icon = icon, try = true }
            end
        end
    end
    if #out > 0 then out[#out + 1] = { id = "off", name = "GAME SKIN", sub = "THE ONE YOU EQUIPPED" } end
    return out
end
function SKP.Choice(list)
    local want = OX.Lower(OX.Trim((ReadFile(SKP.DIR .. "my_skin.txt") or ""):match("^[^\r\n]*") or ""))
    for _, c in ipairs(list) do if c.id == want then return want end end
    return list[1] and list[1].id or nil
end
function SKP.Paint()
    for _, c in ipairs(SKP.cards or {}) do
        local on = c.id == SKP.pick
        pcall(function() c.edge:SetBrushColor(on and GOLD or (c.hover and HEX("5A6478") or CARD_EDGE)) end)
        SetT(c.state, on and (SKP.wait and "PUTTING IT ON..." or "WEARING") or "CLICK TO WEAR", on and GOLD or (c.hover and WHITE or GREY))
    end
    if OX.Valid(SKP.body) then pcall(function() SKP.body:SetVisibility(SKP.open and VIS_SELF_HIT or VIS_COLLAPSED) end) end
    SetT(SKP.head, SKP.open and "OX SKINS   -" or "OX SKINS   +")
end
function SKP.Build(host)
    local list = SKP.List()
    SKP.none = #list == 0
    if SKP.none then return end
    local tree = OX.Prop(host, "WidgetTree")
    local root = OX.Valid(tree) and OX.Prop(tree, "RootWidget") or nil
    if not OX.Valid(root) then return end
    local overlay, canvas = FindOverlay(root), nil
    if not overlay then Walk(root, function(w, d) if d <= 6 and not canvas and OX.ClassName(w) == "CanvasPanel" then canvas = w end end) end
    local panel = overlay or canvas
    if not panel then SKP.none = true; Log("skins: no place for the panel in " .. OX.ClassName(host)) return end
    RemoveOld(panel)
    FreshTextures()
    SKP.cards, SKP.pick = {}, SKP.Choice(list)
    -- 2026-12-25 (owner: "work on the skins locker"): picture tiles, two in a row, own skins first, then the ones to try on; the game's
    -- own skin is a flat bar at the end. About 790 px high with six choices, so it stays above the locker's bottom bar.
    local rows, pair, tryHead = {}, {}, false
    local function EndRow(gap)
        if #pair > 0 then rows[#rows + 1] = { HBox(tree, pair), gap or 8, 1 }; pair = {} end
    end
    local function Edge(inside) return Fill(tree, CARD_EDGE, Fill(tree, CARD_BG, inside, { Left = 0, Top = 0, Right = 0, Bottom = 0 }), { Left = 3, Top = 3, Right = 3, Bottom = 3 }) end
    for i, c in ipairs(list) do
        local state, edge = Text(tree, "", 13, GREY, "heading"), nil
        if c.icon then
            if c.try and not tryHead then
                tryHead = true; EndRow()
                rows[#rows + 1] = { Text(tree, "TRY ON - ONLY YOU SEE THESE", 13, GREY, "heading"), 12, 1 }
            end
            local box, im = Img(tree, 140, 140)
            SetImg(im, SKP.DIR .. "models\\" .. c.icon)
            local words = { { Text(tree, c.name, 15, WHITE, "heading"), 6, 2 } }
            if not c.try then words[2] = { Text(tree, c.sub, 12, GREY), 0, 2 } end
            words[#words + 1] = { state, 2, 2 }
            edge = Edge(VBox(tree, { { box, 0, 2 }, { Box(tree, 140, c.try and 52 or 68, VBox(tree, words)), 0, 2 } }))
            pair[#pair + 1] = { edge, #pair == 0 and 8 or 0, 1 }
            if #pair == 2 then EndRow() end
        else
            EndRow()
            edge = Edge(Box(tree, 294, 50, VBox(tree, { { Text(tree, c.name, 15, WHITE, "heading"), 7, 2 }, { state, 2, 2 } })))
            rows[#rows + 1] = { edge, 12, 1 }
        end
        SKP.cards[i] = { id = c.id, name = c.name, edge = edge, state = state }
    end
    EndRow()
    SKP.head = Text(tree, "", 20, GOLD, "heading")
    SKP.bar = Fill(tree, CARD_BG, SKP.head, { Left = 16, Top = 10, Right = 16, Bottom = 10 })
    SKP.body = VBox(tree, rows)
    SKP.root = VBox(tree, { { Text(tree, "OX  SKINS", 8, CLEAR) }, { SKP.bar, 0, 0 }, { SKP.body, 0, 0 } })
    local s = overlay and overlay:AddChildToOverlay(SKP.root) or canvas:AddChildToCanvas(SKP.root)
    if overlay then
        pcall(function() s:SetHorizontalAlignment(3) end)            -- right edge, under the header
        pcall(function() s:SetVerticalAlignment(1) end)
        pcall(function() s:SetPadding({ Left = 0, Top = 170, Right = 70, Bottom = 0 }) end)
    else
        pcall(function() s:SetAnchors({ Minimum = { X = 1, Y = 0 }, Maximum = { X = 1, Y = 0 } }) end)
        pcall(function() s:SetAlignment({ X = 1, Y = 0 }) end)
        pcall(function() s:SetPosition({ X = -70, Y = 170 }) end)
        pcall(function() s:SetAutoSize(true) end)
        pcall(function() s:SetZOrder(100) end)
    end
    SKP.Paint()
    Log("skins: panel with " .. #list .. " cards in the locker, wearing " .. tostring(SKP.pick))
end
function SKP.Drop() SKP.root, SKP.bar, SKP.head, SKP.body, SKP.cards, SKP.host, SKP.none, SKP.wait = nil, nil, nil, nil, nil, nil, nil, nil end
function SKP.Tick(tab)                                       -- 150 ms, menus only
    if not OX.Lower(tab or ""):find("locker", 1, true) then SKP.up = false return end
    local now = os.clock()
    if now >= SKP.next then
        SKP.next = now + 1
        OX.ShSet("OX_LOCKER", string.format("%.2f", now))
        local _, _, scenes = StackParts()
        local host = nil
        for _, sc in pairs(scenes or {}) do if OX.ClassName(sc) == "WBP_S_LockerContainer_C" then host = sc end end
        if not host then SKP.up = false return end
        if SKP.host ~= OX.Addr(host) then SKP.Drop(); SKP.host = OX.Addr(host); SKP.Build(host) end
    end
    SKP.up = SKP.cards ~= nil and SKP.none == false
    if not SKP.up then return end
    if SKP.wait and (now - SKP.wait > 8 or (tonumber(OX.ShGet("OX_SKIN_ON") or "") or -1) >= SKP.wait) then SKP.wait = nil; SKP.Paint() end
    for _, c in ipairs(SKP.cards) do
        local h = OX.Valid(c.edge) and OX.Call(c.edge, "IsHovered") == true
        if h ~= (c.hover == true) then c.hover = h; SKP.Paint() end
    end
end
function SKP.Click()
    if not SKP.up or not SKP.cards then return false end
    if OX.Valid(SKP.bar) and OX.Call(SKP.bar, "IsHovered") == true then SKP.open = not SKP.open; SKP.Paint() return true end
    if not SKP.open then return false end
    for _, c in ipairs(SKP.cards) do
        if OX.Valid(c.edge) and OX.Call(c.edge, "IsHovered") == true then
            if c.id == SKP.pick then return true end             -- already on, or on its way
            local f = io.open(SKP.DIR .. "my_skin.txt", "w")
            if not f then Log("skins: can't save the choice") return true end
            f:write(c.id); f:close()
            SKP.pick, SKP.wait = c.id, math.floor(os.clock() * 100) / 100
            SKP.Paint()
            Log("skins: chose " .. c.id)
            return true
        end
    end
    return false
end
-- END SKP

-- click = left mouse button pressed while the queue button is hovered
RegisterKeyBind(Key.LEFT_MOUSE_BUTTON, function()
    ExecuteInGameThread(function()
        if OX.InMatch() then return end
        local okc, took = pcall(SKP.Click)
        if okc and took then return end
        if Swapped and Swapped.key == "pass" then
            local okp, errp = pcall(OX_Pass.Click)
            if not okp then Log("pass: click ERROR: " .. tostring(errp)) end
            return
        end
        if not (Swapped and Swapped.key == "ranked" and RK and OX.Valid(RK.btn)) or OX.InMatch() then return end
        local hov = OX.Call(RK.btn, "IsHovered")
        if hov ~= true and RK.modeBtn and OX.Call(RK.modeBtn, "IsHovered") == true then pcall(QueueNextMode) return end
        if hov == true then pcall(QueueToggle, "button") end      -- live hover only (clicks in other apps fire this bind too)
    end)
end)

-- (no plain Q shortcut: UE4SS hotkeys fire even when typing elsewhere)


--------------------------------------------------------------------------------
-- IN-MATCH RANK HUD (2026-11-29): rank emblem + live "+/- RP if the match ended now".
-- Data: Mods\MatchReporter\live.txt (written by MatchReporter's LiveTick).
-- Mounted on the scene manager's SceneRoot canvas (exists in matches too; no scans).
-- Position/size: LeaderboardUI\hud.txt -> "x y scale" (default 40 330 1), "off" hides.
--------------------------------------------------------------------------------
local LIVE_PATH = MODS_DIR .. "MatchReporter\\live.txt"
local HUD_CFG = MOD_DIR .. "hud.txt"
local HUD_RED = HEX("E0404E")
local Hud = nil                 -- { slot, root, emblem, tier, delta, detail, path, root_addr }
local HudNext, HudLast = 0, nil

local function HudConfig()
    local x, y, sc, off = 40, 330, 1, false
    local f = io.open(HUD_CFG, "r")
    if f then
        local line = OX.Trim(f:read("*l") or "")
        f:close()
        if OX.Lower(line) == "off" then off = true end
        local a, b, c = line:match("^(%-?%d+)%s+(%-?%d+)%s*([%d%.]*)")
        if a then x, y = tonumber(a), tonumber(b); sc = tonumber(c) or 1 end
    end
    return x, y, sc, off
end

local function ReadLive()
    local f = io.open(LIVE_PATH, "r")
    if not f then return nil end
    local line = f:read("*l") or ""
    f:close()
    if line:sub(1, 5) ~= "live|" then return nil end
    local c = {}
    for v in line:gmatch("[^|]+") do table.insert(c, v) end
    local n = function(i) return tonumber(c[i]) or 0 end
    return { rp = n(2), pos = n(3), delta = n(4), place = n(5), of = n(6), kills = n(7),
             placeRP = n(8), killRP = n(9), entry = n(10), alive = n(11) == 1, rated = n(12) == 1, raw = line }
end

local function HudRemove()
    if Hud and OX.Valid(Hud.root) then pcall(function() Hud.root:RemoveFromParent() end) end
    FreshTextures()
    Hud = nil
    HudLast = nil
end

local function HudBuild()
    FreshTextures()
    local mgr = SceneManager()
    local sceneRoot = mgr and OX.Prop(mgr, "SceneRoot")
    local canvas = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "SceneRootPanel") or nil
    local tree = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "WidgetTree") or nil
    if not OX.Valid(canvas) or not OX.Valid(tree) then return false end
    local x, y, sc = HudConfig()
    local embBox, emb = Img(tree, 64, 64)
    local tier = Text(tree, "", 15, GOLD, "heading")
    local delta = Text(tree, "", 34, WHITE, "display")
    local detail = Text(tree, "", 15, GREY)
    local col = VBox(tree, { { tier }, { delta, 0 }, { detail, 2 } })
    local row = HBox(tree, { { embBox, 16 }, { col, 0 } })
    local inner = Fill(tree, { R = CARD_BG.R, G = CARD_BG.G, B = CARD_BG.B, A = 0.82 }, row,
        { Left = 16, Top = 12, Right = 22, Bottom = 12 })
    local accent = Line(tree, GOLD, 3)
    local root = VBox(tree, { { accent }, { inner } })
    local slot = canvas:AddChildToCanvas(root)
    pcall(function() slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } }) end)
    pcall(function() slot:SetPosition({ X = x, Y = y }) end)
    pcall(function() slot:SetAutoSize(true) end)
    pcall(function() slot:SetZOrder(500) end)
    if sc ~= 1 then pcall(function() root:SetRenderScale({ X = sc, Y = sc }) end) end
    pcall(function() root:SetVisibility(4) end)        -- SelfHitTestInvisible: never eats clicks
    Hud = { root = root, slot = slot, emblem = emb, tier = tier, delta = delta, detail = detail,
            accent = accent, canvas = OX.Addr(canvas) }
    Log("in-match rank HUD mounted at " .. x .. "," .. y)
    return true
end

local function HudTick()
    if os.clock() < HudNext then return end
    HudNext = os.clock() + 0.5
    local inMatch = OX.InMatch()
    local live = inMatch and ReadLive() or nil
    local _, _, _, off = HudConfig()
    if not live or off then
        if Hud then HudRemove() end
        return
    end
    -- rebuild if missing or the SceneRoot canvas changed (map travel rebuilds the UI)
    if Hud then
        local ok = OX.Valid(Hud.root) and OX.Call(Hud.root, "GetParent") ~= nil
        if not ok then Hud = nil end
    end
    if not Hud then
        local ok, err = pcall(HudBuild)
        if not ok or not Hud then
            if not ok then Log("HUD build error: " .. tostring(err)) end
            HudNext = os.clock() + 5
            return
        end
    end
    if live.raw == HudLast then return end
    HudLast = live.raw
    local _, _, label = GameRank(live.rp, live.pos > 0 and live.pos or nil)
    local tc = TierColor(label)
    local path = EmblemPath(label)
    if path ~= Hud.path then Hud.path = path; SetImg(Hud.emblem, path) end
    SetT(Hud.tier, label:upper() .. "   " .. live.rp .. " RP", tc)
    pcall(function() Hud.accent:SetBrushColor(tc) end)
    if not live.rated then
        SetT(Hud.delta, "UNRATED", GREY)
        SetT(Hud.detail, "needs 2+ real squads", GREY)
        return
    end
    local d = live.delta
    SetT(Hud.delta, (d > 0 and "+" or (d < 0 and "-" or "")) .. math.abs(d) .. " RP",
        d > 0 and GREEN or (d < 0 and HUD_RED or WHITE))
    local kc = math.min(6, live.kills)
    local parts = {
        (live.alive and "#" or "OUT  #") .. live.place .. " of " .. live.of .. "  +" .. live.placeRP,
        kc .. " kill" .. (kc == 1 and "" or "s") .. (live.kills > kc and " (max)" or "") .. "  +" .. live.killRP,
    }
    if live.entry > 0 then table.insert(parts, "entry -" .. live.entry) end
    SetT(Hud.detail, table.concat(parts, "      "), GREY)
end

-- CRASH FIX (2026-11-29): page widgets belong to the menu that built them. When the game
-- rebuilds the menu (after every match) they are freed at the next GC; holding them and
-- touching them later (even an IsValid) crashed the game 45-95 s after returning to the menu.
-- Forget them WITHOUT touching them; pages are rebuilt on the new menu when opened.
OX_LBUI_OnMenuRebuilt = function()
    C, RK, PS, Swapped = nil, nil, nil, nil
    SKP.Drop(); SKP.up = false
    FixedMenu = nil
    LastActive = nil
    Log("menu rebuilt: dropped old page widgets")
end

local NextCheck = 0
OX.GameLoop(150, function()
    local ok, err = pcall(function()
        pcall(HudTick)
        local check = os.clock() >= NextCheck
        if check then NextCheck = os.clock() + 3; pcall(PatchTemplate) end
        if OX.InMatch() then FixedMenu = nil return end
        if check then UngreyCareer(false) end
        local act = ActiveTabName()
        local key = PageFor(act)
        local oks, errs = pcall(SKP.Tick, act)
        if not oks and SKP.err ~= errs then SKP.err = errs; Log("skins panel: " .. tostring(errs)) end
        if Swapped and act == LastActive and key and Swapped.key == key then
            pcall(EnforcePage, key)
        end
        if Swapped and Swapped.key == "pass" then pcall(PassTick) end
        if Swapped and Swapped.key == "ranked" then pcall(QueueButtonTick) end
        pcall(DebugTick)
        if act ~= LastActive then
            Log("active tab: " .. (act == "" and "?" or act))
            if key then
                local okd, errd = pcall(SwapTo, key)
                if not okd then Log(key .. " error: " .. tostring(errd)) end
            elseif Swapped then
                pcall(UndoSwap)
            end
            LastActive = act
        end
        if OpenRequested and os.clock() >= OpenRequested then
            OpenRequested = nil
            OpenLeaderboards("career tab")
        end
        if PostOpenAt and os.clock() >= PostOpenAt then
            PostOpenAt = nil
            PostOpen()
        end
    end)
    if not ok then Log("loop error: " .. tostring(err)) end
end)

-- F12 used to open WBP_S_Leaderboards as a new scene; that crashed the game twice. The plain F12 bind is gone
-- entirely (2026-12-13): F12 is Steam's screenshot key and the owner couldn't take screenshots.

RegisterKeyBind(Key.F12, { ModifierKey.CONTROL }, function()
    ExecuteInGameThread(function()
        local ok, err = pcall(UngreyCareer, true)
        if not ok then Log("career error: " .. tostring(err)) end
    end)
end)

Log("Loaded v3. Career auto un-greys; clicking Career shows the BR leaderboard on the Career page. Ratings: " .. RATINGS_PATH)

