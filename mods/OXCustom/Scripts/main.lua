--[[
    OXCustom (2026-12-15) - your own look for the game, set on the launcher's Customize page.
    OXCustom\\custom.txt, one "key = value" per line (missing = the game's default):
      framegen = off | auto | 2x | 3x | 4x     NVIDIA frame generation (RTX 40 / 50 series)
      title    = text of the game window
      icon.ico, logo.png, loading.png (or .jpg) in this folder: window icon, menu logo, loading screen picture
    Only this PC sees these. Nothing in the game's files is changed; delete a file or line to go back.
    The loading screen route (template KeyArt) comes from LoadingScreen in Splitgate Reborn
    (github.com/Splitgate-Architects/Splitgate-Mods, MIT, (c) 2026 Daniel Klingel).
]]
local OX = require("OXCommon")
local Log = OX.Logger("OXCustom")
local MOD_DIR = OX.ModDir()
local NATIVE_DIR = (MOD_DIR:gsub("OXCustom\\?$", "")) .. "HostTools\\"

local Cfg = {}
local function LoadConfig()
    Cfg = {}
    local f = io.open(MOD_DIR .. "custom.txt", "r")
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k then Cfg[OX.Lower(k)] = v end
    end
    f:close()
end
local function FileOf(name, exts)
    for _, e in ipairs(exts) do
        local p = MOD_DIR .. name .. e
        local f = io.open(p, "rb")
        if f then
            local size = f:seek("end")
            f:close()
            if size and size > 64 then return p end
        end
    end
    return nil
end
local PICTURE = { ".png", ".jpg", ".jpeg" }

--------------------------------------------------------------------------------
-- window title + icon (native: HostTools\\oxnative.dll)
--------------------------------------------------------------------------------
local WindowDone, WindowTries = false, 0
local function ApplyWindow()
    if WindowDone or WindowTries >= 5 then return end
    local title, icon = Cfg.title or "", FileOf("icon", { ".ico" }) or ""
    if title == "" and icon == "" then WindowDone = true return end
    WindowTries = WindowTries + 1
    local w = io.open(NATIVE_DIR .. "oxwindow.txt", "w")
    if not w then return end
    w:write((title:gsub("[\r\n]", " ")), "\n", icon, "\n")
    w:close()
    local ok, fn, err = pcall(package.loadlib, NATIVE_DIR .. "oxnative.dll", "ox_apply_window")
    if not ok or type(fn) ~= "function" then Log("window: native part missing (" .. tostring(err or fn) .. ")") WindowDone = true return end
    pcall(fn)
    local s = io.open(NATIVE_DIR .. "oxwindow_status.txt", "r")
    local st = s and OX.Trim(s:read("*a") or "") or "?"
    if s then s:close() end
    WindowDone = st ~= "no window yet"
    Log("window title / icon: " .. st)
end

--------------------------------------------------------------------------------
-- NVIDIA frame generation, through the game's own Streamline functions
--------------------------------------------------------------------------------
local FG = { off = 0, auto = 251, ["2x"] = 17, ["3x"] = 23, ["4x"] = 31 }
local FGWorld, FGSaid = 0, false
local function ApplyFrameGen(world)
    local want = FG[OX.Lower(Cfg.framegen or "")]
    if not want or world == FGWorld then return end
    FGWorld = world
    local lib = StaticFindObject("/Script/StreamlineDLSSGBlueprint.Default__StreamlineLibraryDLSSG")
    if not OX.Valid(lib) then Log("frame gen: not in this game build") return end
    if OX.Call(lib, "IsDLSSGSupported") ~= true then
        if not FGSaid then FGSaid = true; Log("frame gen: this PC can't use it (needs an RTX 40/50 card and Windows 'Hardware-accelerated GPU scheduling')") end
        return
    end
    if want ~= 0 and OX.Call(lib, "IsDLSSGModeSupported", want) ~= true then
        Log("frame gen: " .. Cfg.framegen .. " isn't supported by this card, using 2x")
        want = FG["2x"]
    end
    local before = tonumber(OX.Call(lib, "GetDLSSGMode"))
    if before ~= want then
        local ok, err = pcall(function() lib:SetDLSSGMode(want) end)
        Log(string.format("frame gen: %s -> %s %s (now %s)", tostring(before), Cfg.framegen, ok and "set" or ("FAILED " .. tostring(err)),
            tostring(OX.Call(lib, "GetDLSSGMode"))))
    end
end

--------------------------------------------------------------------------------
-- pictures
--------------------------------------------------------------------------------
local Tex = {}
local function LoadPicture(path)
    if OX.Valid(Tex[path]) then return Tex[path] end
    local lib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    local pc = OX.LocalPC()
    if not OX.Valid(lib) or not OX.Valid(pc) then return nil end
    local t = OX.Call(lib, "ImportFileAsTexture2D", pc, path)
    if not OX.Valid(t) then Log("could not read " .. path) return nil end
    Tex[path] = t
    return t
end

-- loading screen: the picture sits in the loading widget's TEMPLATE, so every new loading screen uses it (no searching)
local LoadingSaid = false
local function ApplyLoading()
    local path = FileOf("loading", PICTURE)
    if not path then return end
    local base = StaticFindObject("/Game/UI/Loading/WBP_LoadingContainer.WBP_LoadingContainer_C:WidgetTree.WBP_LoadingContainer_Base")
    if not OX.Valid(base) then return end
    local t = LoadPicture(path)
    if not t or OX.Addr(OX.Prop(base, "KeyArt")) == OX.Addr(t) then return end
    local ok = pcall(function() base.KeyArt = t end)
    if not LoadingSaid then LoadingSaid = true; Log("loading screen picture: " .. (ok and "set" or "FAILED")) end
end

-- menu logo: one search per menu visit, only when a logo.png exists
local LogoWorld, LogoAt = 0, nil
local function ApplyLogo(world)
    local path = FileOf("logo", PICTURE)
    if not path or not OX.InMenuNow() then return end
    if world ~= LogoWorld then LogoWorld, LogoAt = world, os.clock() + 2 end
    if not LogoAt or os.clock() < LogoAt then return end
    LogoAt = nil
    local t = LoadPicture(path)
    if not t then return end
    local n, seen, names = 0, 0, {}
    for _, cls in ipairs({ "UI1047Image", "Image" }) do
        local ok, list = pcall(FindAllOf, cls)
        for _, img in ipairs(ok and list or {}) do
            local res = OX.Valid(img) and OX.Prop(OX.Prop(img, "Brush"), "ResourceObject") or nil
            if OX.Valid(res) then
                seen = seen + 1
                local name = ""
                pcall(function() name = res:GetFullName() end)
                local short = name:match("%.([%w_]+)$") or ""
                if short:find("Logo") then names[short] = (names[short] or 0) + 1 end
                if (short:find("^T_UI_Logo_SG2") or short == "T_UI_SplitgateLogo") and pcall(function() img:SetBrushFromTexture(t, false) end) then n = n + 1 end
            end
        end
    end
    local list = {}
    for k, v in pairs(names) do table.insert(list, k .. " x" .. v) end
    Log(string.format("logo: replaced %d (looked at %d pictures; logos here: %s)", n, seen, #list > 0 and table.concat(list, ", ") or "none"))
end

LoadConfig()
OX.GameLoop(1000, function()
    local gs = OX.GetGameState()
    local world = gs and OX.Addr(gs) or 0
    if world == 0 then return end
    for _, step in ipairs({ ApplyWindow, ApplyFrameGen, ApplyLoading, ApplyLogo }) do
        local ok, err = pcall(step, world)
        if not ok and not Cfg._err then Cfg._err = true; Log("ERROR: " .. tostring(err)) end
    end
end)
local on = {}
for k, v in pairs(Cfg) do table.insert(on, k .. "=" .. v) end
Log("Loaded. " .. (#on > 0 and table.concat(on, ", ") or "nothing customized") .. " | icon " .. (FileOf("icon", { ".ico" }) and "yes" or "no")
    .. ", logo " .. (FileOf("logo", PICTURE) and "yes" or "no") .. ", loading " .. (FileOf("loading", PICTURE) and "yes" or "no"))
