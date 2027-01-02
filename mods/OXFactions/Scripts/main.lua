--[[
    OXFactions - bring Splitgate 2's factions (Aeros, Meridian, Sabrask) and their abilities back
    as a host game mode. Part of OX.

    Step 1 (this version): discovery + a first switch-on test.
      OXFactions\scan.now      -> writes OXFactions\factions.txt: the faction settings, every faction
                                  definition (name, ability set, loadouts) and every player's
                                  current faction
      OXFactions\on.now        -> host only: allow factions again and give YOUR player the faction named
                                  in OXFactions\pick.txt (default Aeros); logs what happened
    Host-side lobby rule: it applies to the whole lobby, never just to one player in someone else's game.
]]

local OX = require("OXCommon")
local Log = OX.Logger("OXFactions")
local MOD_DIR = OX.ModDir()
local NL = string.char(10)

local function Str(v) return OX.Str(v) end
local function Name(o)
    if not OX.Valid(o) then return "none" end
    local n = Str(OX.Call(o, "GetName"))
    return n ~= "" and n or Str(OX.Call(o, "GetFullName"))
end

local SettingsCDO, Subsystem
local Loaded = {}   -- faction definitions this mod loaded (path -> object)
local function Settings()
    if not OX.Valid(SettingsCDO) then SettingsCDO = StaticFindObject("/Script/PortalWarsCore.Default__PortalWarsFactionSettings") end
    return OX.Valid(SettingsCDO) and SettingsCDO or nil
end
local D = {}        -- research/debug helpers (one local: the file is at the 200-local limit)
function D.FactionSubsystem()
    if not OX.Valid(Subsystem) then pcall(function() Subsystem = FindFirstOf("PortalWarsFactionDefinitionSubsystem") end) end
    return OX.Valid(Subsystem) and Subsystem or nil
end

function D.Definitions()
    local out = {}
    local sub = D.FactionSubsystem()
    if sub then OX.EachObj(OX.Prop(sub, "Factions"), function(f) table.insert(out, f) end) end
    return out
end

function D.Components(ps)
    local cls = StaticFindObject("/Script/Engine.ActorComponent")
    local out = {}
    if not OX.Valid(cls) then return out end
    OX.EachObj(OX.Call(ps, "K2_GetComponentsByClass", cls), function(c)
        if OX.ClassName(c):find("Faction") then table.insert(out, c) end
    end)
    return out
end

local function Scan()
    local L = { "# OXFactions scan " .. os.date("%Y-%m-%d %H:%M:%S") }
    local st = Settings()
    if st then
        table.insert(L, "settings: GenericFactionInternalName=" .. Str(OX.Prop(st, "GenericFactionInternalName"))
            .. "  bOnlyUseGenericFaction=" .. tostring(OX.Prop(st, "bOnlyUseGenericFaction")))
    else
        table.insert(L, "settings: Default__PortalWarsFactionSettings not found")
    end
    table.insert(L, "subsystem: " .. (D.FactionSubsystem() and "found" or "NOT FOUND"))
    for _, f in ipairs(D.Definitions()) do
        table.insert(L, string.format("faction %-24s internal=%-12s name=%s  abilities=%s  loadout=%s  pawn=%s",
            Name(f), Str(OX.Prop(f, "InternalName")), Str(OX.Prop(f, "HumanReadableName")),
            Name(OX.Prop(f, "TeamGrantedAbilitySet")), Name(OX.Prop(f, "LoadoutDefinition")), Name(OX.Prop(f, "PawnData"))))
    end
    for path, obj in pairs(Loaded) do
        if OX.Valid(obj) then
            table.insert(L, string.format("loaded %s internal=%s abilities=%s pawn=%s", path, Str(OX.Prop(obj, "InternalName")),
                Name(OX.Prop(obj, "TeamGrantedAbilitySet")), Name(OX.Prop(obj, "PawnData"))))
        end
    end
    table.insert(L, "host: " .. tostring(OX.IsHost()))
    for _, ps in ipairs(OX.PlayerStates()) do
        local line = "player " .. OX.PSName(ps) .. (OX.PSIsBot(ps) and " (bot)" or "")
        for _, c in ipairs(D.Components(ps)) do
            line = line .. " | " .. OX.ClassName(c) .. " selected=" .. Name(OX.Prop(c, "SelectedFaction"))
                .. " current=" .. Name(OX.Prop(c, "CurrentFaction"))
            local avail = {}
            OX.EachObj(OX.Prop(c, "AvailableFactions"), function(f) table.insert(avail, Name(f)) end)
            if #avail > 0 then line = line .. " available=[" .. table.concat(avail, ",") .. "]" end
        end
        table.insert(L, line)
    end
    local f = io.open(MOD_DIR .. "factions.txt", "w")
    if f then f:write(table.concat(L, NL) .. NL); f:close() end
    Log("scan: " .. #D.Definitions() .. " faction definitions -> factions.txt")
end

local function Pick()
    local f = io.open(MOD_DIR .. "pick.txt", "r")
    local name = f and OX.Trim(f:read("*l") or "") or ""
    if f then f:close() end
    return name ~= "" and name or "Aeros"
end

function D.SwitchOn()
    if not OX.IsHost() then Log("on: only the host can change factions") return end
    local st = Settings()
    if st then
        local ok = pcall(function() st.bOnlyUseGenericFaction = false end)
        Log("on: bOnlyUseGenericFaction -> false (" .. tostring(ok) .. ")")
    end
    local want = Pick()
    local ps = OX.LocalPS()
    if not OX.Valid(ps) then Log("on: no player state") return end
    local done = false
    for _, c in ipairs(D.Components(ps)) do
        if OX.ClassName(c):find("FactionSelectionComponent") and not OX.ClassName(c):find("Pregame") then
            local ok, err = pcall(function() c:SelectFactionByName(FName(want)) end)
            Log("on: SelectFactionByName(" .. want .. ") on " .. OX.ClassName(c) .. " ok=" .. tostring(ok)
                .. (ok and "" or (" " .. tostring(err))) .. " now=" .. Name(OX.Prop(c, "SelectedFaction")))
            done = done or ok
        end
    end
    if not done then Log("on: no FactionSelectionComponent on your player") end
    Scan()
end

-- Try to load the three original faction definitions (Arena Reloaded never loads them).
-- Pattern from the generic one: /FCT_Generic_Definitions/Faction_Generic.Faction_Generic
D.CANDIDATES = {}
for _, n in ipairs({ "Aeros", "Meridian", "Sabrask" }) do
    for _, p in ipairs({
        "/FCT_%s_Definitions/Faction_%s.Faction_%s",
        "/FCT_%s/Faction_%s.Faction_%s",
        "/FCT_%s/Definitions/Faction_%s.Faction_%s",
        "/Game/Factions/%s/Faction_%s.Faction_%s",
        "/Game/Factions/Faction_%s.Faction_%s",
    }) do
        local path = p:gsub("%%s", n)
        table.insert(D.CANDIDATES, path)
    end
end
function D.LoadFactions()
    local found = 0
    for _, path in ipairs(D.CANDIDATES) do
        local obj
        pcall(function() obj = StaticFindObject(path) end)
        if not OX.Valid(obj) and type(LoadAsset) == "function" then pcall(function() obj = LoadAsset(path) end) end
        if OX.Valid(obj) then
            found = found + 1
            Loaded[path] = obj
            Log("load: FOUND " .. path .. " (" .. OX.ClassName(obj) .. ")")
        end
    end
    Log("load: " .. found .. " of " .. #D.CANDIDATES .. " candidate paths found")
    Scan()
end

-- Ask the Asset Manager for every faction definition it knows (exact paths, nothing guessed),
-- then load each one.
function D.ListAll(t, out)
    out = out or {}
    if type(t) ~= "table" then return out end
    for _, v in pairs(t) do
        if type(v) == "table" then D.ListAll(v, out) else table.insert(out, v) end
    end
    return out
end
function D.Registry()
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    if not OX.Valid(ksl) then Log("registry: KismetSystemLibrary missing") return end
    Log("registry: LoadAsset available = " .. tostring(type(LoadAsset) == "function"))
    for _, typeName in ipairs({ "PortalWarsFactionDefinition", "FactionDefinition", "Faction" }) do
        local ids = {}
        local ok, err = pcall(function() ksl:GetPrimaryAssetIdList({ Name = FName(typeName) }, ids) end)
        local n = 0
        for _, id in ipairs(ids) do
            n = n + 1
            local line = "registry: [" .. typeName .. "] "
            local parts = {}
            pcall(function()
                local item = (type(id) == "userdata" and id.get) and id:get() or id
                parts[1] = OX.Str(item.PrimaryAssetType.Name)
                parts[2] = OX.Str(item.PrimaryAssetName)
                local soft = ksl:GetSoftObjectReferenceFromPrimaryAssetId(item)
                parts[3] = OX.Str(ksl:Conv_SoftObjectReferenceToString(soft))
            end)
            line = line .. table.concat(parts, " | ")
            Log(line)
            if parts[3] and parts[3] ~= "" and type(LoadAsset) == "function" then
                local obj
                pcall(function() obj = LoadAsset(parts[3]) end)
                if OX.Valid(obj) then Loaded[parts[3]] = obj; Log("registry: loaded " .. parts[3]) end
            end
        end
        Log("registry: type " .. typeName .. " -> " .. n .. " ids (call ok=" .. tostring(ok) .. (ok and "" or " " .. tostring(err)) .. ")")
        if n == 0 and #D.ListAll(ids) > 0 then Log("registry: raw out-param values: " .. #D.ListAll(ids)) end
    end
    Scan()
end

-- Search the faction plugin folders for anything that survived (ability sets, abilities, effects,
-- pawn data, characters) and write it to OXFactionsssets.txt, grouped by class.
function D.SearchAssets(roots, outName, filter)
    local helpers = StaticFindObject("/Script/AssetRegistry.Default__AssetRegistryHelpers")
    if not OX.Valid(helpers) then Log("assets: AssetRegistryHelpers missing") return end
    local reg
    pcall(function() reg = helpers:GetAssetRegistry() end)
    if type(reg) == "table" then for _, v in pairs(reg) do if OX.Valid(v) then reg = v break end end end
    if not OX.Valid(reg) then Log("assets: no asset registry object") return end
    local L = { "# OXFactions asset search " .. os.date("%Y-%m-%d %H:%M:%S") }
    local total = 0
    for _, root in ipairs(roots or { "/FCT_Aeros", "/FCT_Meridian", "/FCT_Sabrask", "/FCT_Generic", "/FCT_Generic_Definitions",
                            "/Game/Factions", "/Game/GameplayAbilities", "/Game/Player" }) do
        local out = {}
        local ok, err = pcall(function() reg:GetAssetsByPath(FName(root), out, true, false) end)
        local byClass, n = {}, 0
        for _, a in ipairs(out) do
            local item = (type(a) == "userdata" and a.get) and a:get() or a
            local cls, name, pkg = "?", "?", "?"
            pcall(function() cls = OX.Str(item.AssetClassPath.AssetName) end)
            pcall(function() name = OX.Str(item.AssetName) end)
            pcall(function() pkg = OX.Str(item.PackageName) end)
            if not filter or filter(pkg, cls) then
                byClass[cls] = byClass[cls] or {}
                table.insert(byClass[cls], pkg)
                n = n + 1
            end
        end
        total = total + n
        table.insert(L, "")
        table.insert(L, string.format("== %s: %d assets (call ok=%s%s)", root, n, tostring(ok), ok and "" or " " .. tostring(err)))
        local classes = {}
        for c in pairs(byClass) do table.insert(classes, c) end
        table.sort(classes)
        for _, c in ipairs(classes) do
            local list = byClass[c]
            table.sort(list)
            table.insert(L, string.format("  %-40s %d", c, #list))
            local interesting = c:find("Ability") or c:find("Effect") or c:find("PawnData") or c:find("Loadout") or c:find("Faction")
                or c:find("Character") or c == "BlueprintGeneratedClass" or c == "Blueprint"
            if filter then interesting = true end
            if interesting then for i = 1, math.min(#list, filter and 400 or 60) do table.insert(L, "      " .. list[i]) end end
        end
    end
    -- the character you're playing right now
    local pawn
    pcall(function() local pc = OX.LocalPC(); pawn = pc and pc.Pawn end)
    table.insert(L, "")
    if OX.Valid(pawn) then
        table.insert(L, "== your pawn: " .. OX.ClassName(pawn))
        for _, k in ipairs({ "PawnData", "CharacterDefinition", "Faction", "CurrentFaction" }) do
            local v = OX.Prop(pawn, k)
            if OX.Valid(v) then table.insert(L, "  " .. k .. " = " .. OX.Str(OX.Call(v, "GetFullName"))) end
        end
    else
        table.insert(L, "== your pawn: not spawned")
    end
    local f = io.open(MOD_DIR .. (outName or "assets.txt"), "w")
    if f then f:write(table.concat(L, NL) .. NL); f:close() end
    Log("assets: " .. total .. " assets listed -> " .. (outName or "assets.txt"))
end

-- Every grenade / gadget / equipment item the game still has, in all the folders that could hold one.
D.EQUIP_WORDS = { "equip", "grenade", "gadget", "throw", "mine", "stim", "shield", "wall", "turret", "drone",
                      "decoy", "smoke", "flash", "emp", "molotov", "sensor", "beacon", "heal", "item" }
function D.SearchEquipment()
    D.SearchAssets({ "/Game", "/FCT_Aeros", "/FCT_Meridian", "/FCT_Sabrask", "/FCT_Generic", "/FCT_Generic_Definitions" },
        "equipment.txt",
        function(pkg, cls)
            local p, c = pkg:lower(), cls:lower()
            if pkg:find("^/Game/Factions/") and not (c:find("item") or c:find("equipment")) then return false end
            if c:find("texture") or c:find("material") or c:find("staticmesh") or c:find("sound") or c:find("audio") then return false end
            if c:find("itemdefinition") or c:find("equipment") or c:find("abilityset") or c:find("loadout") then return true end
            for _, w in ipairs(D.EQUIP_WORDS) do if p:find(w, 1, true) then return true end end
            return false
        end)
end

-- ============================================================ ABILITIES (rebuilt, host game mode)
-- Sabrask GROUND SLAM, rebuilt by OX: on the ground it hops you up, in the air it slams you down;
-- on landing it damages and knocks up enemies around you, with the original slam effect + camera shake.
-- Key: B (or drop slam.now). Settings: OXFactions\abilities.txt (re-read every use, no restart).
local AB = { slam_key = "B", slam_radius = 600, slam_damage = 60, slam_hop = 950, slam_down = 3200,
             slam_knock = 650, slam_cooldown = 10, slam_friendly = 0,
             rush_key = "Z", rush_screen_effect = 0, rush_time = 6, rush_cooldown = 20, rush_speed = 1.6, rush_accel = 2.2,
             rush_thruster = 2.5, rush_jump = 1.25, rush_reload = 1.5, rush_regen_delay = 0.5, abilities_pregame = 0,
             wall_key = "Q", wall_style = "smart", smart_scale = 1, smart_zscale = 2.4, smart_material = "/Game/VFX/Materials/MasterMaterials/M_Sabrask_Energy_Wall_Broken", smart_yaw = 0, smart_z = 0, wall_actor = "/Game/Creative/Asset_Library/SSL/Walls/Blueprints/BP_SMSSLCreativeWallA4x4", wall_mesh = "/Engine/BasicShapes/Cube", wall_mesh_size = 100, wall_material = "",
             wall_width = 450, wall_height = 300, wall_thick = 25, wall_distance = 250, wall_feet = 90,
             wall_time = 20, wall_cooldown = 15, wall_max = 1,
             debug = 0, factions = 1, toggle_key = "F9", classes = 1, class_key = "F8", class_screen = 1, class_screen_key = "F4", real_panel = 1, real_ability_tile = 1, ability_offset = 175, ability_offset_portal = 175, ability_raise = 0, ability_icon_scale = 0.7, select_x = 60, select_y = 90, select_bottom = 70, taskmaster = 0.75, fortitude = 0.75, wellness = 1.5, hud = 1, hud_mode = "screen", hud_style = "game", hud_emblem = 44, hud_emblem_x = 46, hud_emblem_y = 112, hud_tile = 54, hud_gap = 8, hud_right = 440, hud_bottom = 34, hud_size = 16, hud_host = "HUD", hud_y = 140, hud_classes = "WBP_HUD_FUI_C,WBP_HUD_Equipment_C",
             hack_key = "H", hack_flat = 1, hack_team = 1, hack_pp = "wallhack", hack_stencil = 16, hack_bounds = 1, hack_debug = 0, hack_pp_actor = "", hack_range = 20000, hack_angle = 75, hack_using_cue = 0, hack_time = 5, hack_scan_time = 1.0, hack_cooldown = 25, hack_mode = "powerup", hack_scan_cue = 1, loading_screen = 1, loading_time = 4.5,
             cue_all = 0, damage_tag = "SetByCaller.Damage", damage_ge = "/Game/GameplayAbilities/GameplayEffects/Damage/GE_Damage" }
local SettingsAt = -100
local function LoadAbilitySettings(key)
    -- 2026-12-17: every ability key press read this file again (10-21 ms with a virus scanner): on a key at most every 30 s
    if key and os.clock() - SettingsAt < 30 then return end
    SettingsAt = os.clock()
    local f = io.open(MOD_DIR .. "abilities.txt", "r")
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k and AB[k] ~= nil then AB[k] = tonumber(v) or v end
    end
    f:close()
end
LoadAbilitySettings()

local Lib = {}
local function CDO(path, key)
    if not OX.Valid(Lib[key]) then pcall(function() Lib[key] = StaticFindObject(path) end) end
    return OX.Valid(Lib[key]) and Lib[key] or nil
end
local ClassCache = {}
local function LoadClass(pkg)
    if ClassCache[pkg] == false then return nil end
    if OX.Valid(ClassCache[pkg]) then return ClassCache[pkg] end
    local name = pkg:match("([^/]+)$")
    local full = pkg .. "." .. name .. "_C"
    local cls
    pcall(function() cls = StaticFindObject(full) end)
    if not OX.Valid(cls) and type(LoadAsset) == "function" then
        pcall(function() LoadAsset(pkg) end)
        pcall(function() cls = StaticFindObject(full) end)
        if not OX.Valid(cls) then pcall(function() cls = LoadAsset(full) end) end
    end
    if OX.Valid(cls) then ClassCache[pkg] = cls; return cls end
    ClassCache[pkg] = false
    Log("abilities: could not load " .. full .. " (won't retry)")
end
local CueTags = {}
local function CueTag(pkg)
    if CueTags[pkg] ~= nil then return CueTags[pkg] or nil end
    CueTags[pkg] = false
    if not LoadClass(pkg) then return nil end
    local name = pkg:match("([^/]+)$")
    local cdo
    pcall(function() cdo = StaticFindObject(pkg .. ".Default__" .. name .. "_C") end)
    local tag = ""
    if OX.Valid(cdo) then pcall(function() tag = OX.Str(cdo.GameplayCueTag.TagName) end) end
    Log("abilities: cue " .. name .. " tag = '" .. tag .. "'")
    if tag ~= "" then CueTags[pkg] = tag end
    return CueTags[pkg] or nil
end

-- Abilities only while a match is actually being played: not in menus, lobby, ready-up or the
-- post-match screens. Uses the engine's MatchState; unknown states count as "not playing".
-- BR (Hangman): the zone-vote / waiting screens already report "match in progress", but the real start
-- is the drop ship (game log: "Starting sequence 0" + "Applying jump-state CVars", ~30 s after the vote).
-- Returns nil when this world is not a BR, false in the BR pre-game, true once the ship phase has begun.
-- Signals (any one): the sequence counter moves off the value it had when we arrived, reaches 1+, or our
-- pawn is the drop ship. Every change is logged so a test match shows exactly when it fired.
Lib.BR = { world = nil, at = -99 }
Lib.BRState = function(gs)
    local B = Lib.BR
    local addr = OX.Addr(gs)
    if B.world ~= addr then
        B.world, B.started, B.seq0, B.comp, B.isBR, B.logSeq, B.at = addr, false, nil, nil, nil, nil, -99
        B.first = nil
    end
    if B.isBR == false then return nil end
    if B.started then return true end
    -- 2026-12-16: this said "B.isBR and false or nil", which is always nil in Lua: the pre-game looked live between checks
    if os.clock() - B.at < 0.25 then if B.isBR then return false end return nil end
    B.at = os.clock()
    if not OX.Valid(B.comp) then
        if not OX.Valid(Lib.seqcls) then
            pcall(function() Lib.seqcls = StaticFindObject("/Script/PortalWarsHangman.PortalWarsHangmanSequenceComponent") end)
        end
        local comp
        if OX.Valid(Lib.seqcls) then pcall(function() comp = gs:GetComponentByClass(Lib.seqcls) end) end
        if not OX.Valid(comp) then
            -- the BR part can arrive a moment after the map (Glacier 2026-12-15): keep looking for 20 s before deciding "not BR"
            B.first = B.first or os.clock()
            if os.clock() - B.first > 20 then B.isBR = false end
            return nil
        end
        B.comp, B.isBR = comp, true
    end
    local seq = tonumber(OX.Prop(B.comp, "SequenceIndex")) or -1
    if B.seq0 == nil then B.seq0 = seq end
    local pc = OX.LocalPC()
    local pw = OX.Valid(pc) and OX.Prop(pc, "Pawn") or nil
    local pwName = OX.Valid(pw) and OX.ClassName(pw) or ""
    local why
    if seq ~= B.seq0 and seq >= 0 then why = "sequence " .. B.seq0 .. " -> " .. seq
    elseif seq >= 1 then why = "already at sequence " .. seq
    elseif pwName:find("HangmanShip", 1, true) then why = "in the drop ship (" .. pwName .. ")" end
    if B.logSeq ~= seq then B.logSeq = seq; Log("BR: sequence index " .. seq .. (why and "" or " (pre-game)")) end
    if why then B.started = true; Log("BR: drop phase started - " .. why) end
    return B.started
end

local LastBlockedLog = -99
local LastAllowLog
local function MatchLive()
    local gs = OX.GetGameState()
    if not OX.Valid(gs) then pcall(function() gs = FindFirstOf("GameStateBase") end) end
    if not OX.Valid(gs) then return false, "no game state" end
    local cls = OX.ClassName(gs)
    if OX.Lower(cls):find("menu", 1, true) then return false, "menu (" .. cls .. ")" end
    if Lib.BRState(gs) == false then return false, "BR pre-game (zone vote / waiting for the drop ship)" end
    -- the game's own answer first (GF1047 game states have IsMatchInProgress)
    local prog = OX.Call(gs, "IsMatchInProgress")
    if prog == true then return true, "match in progress" end
    if prog == false then return false, "match not in progress (pre-match / ended)" end
    local st = OX.Str(OX.Prop(gs, "MatchState"))
    st = st .. ""
    if st ~= "InProgress" and st ~= "" and st ~= "None" then return false, st .. " in " .. cls end
    if st == "" or st == "None" then return true, "no match state" end      -- modes without MatchState
    if st == "InProgress" then return true, st end
    return false, st
end
local function AbilitiesAllowed(label)
    if AB.factions ~= 1 then return false end                      -- Factions mode switched off
    if AB.abilities_pregame == 1 then return true end
    local ok, why = MatchLive()
    if ok and os.clock() - (LastAllowLog or -99) > 30 then
        LastAllowLog = os.clock()
        local gs = OX.GetGameState()
        Log(label .. ": allowed (" .. tostring(why) .. ", game state " .. (gs and OX.ClassName(gs) or "?") .. ")")
    end
    if not ok and os.clock() - LastBlockedLog > 5 then
        LastBlockedLog = os.clock()
        Log(label .. ": blocked until the match starts (" .. tostring(why) .. ")")
    end
    return ok
end

local Caster = nil      -- { name, pawn, pc } while the host runs an ability for another player
local function MyPawn()
    if Caster then return Caster.pawn, Caster.pc end
    local pcs = { OX.LocalPC() }
    -- 2026-12-20: FindFirstOf walks objects; only when the cheap local controller lookup found nothing
    if not OX.Valid(pcs[1]) then pcall(function() table.insert(pcs, FindFirstOf("PlayerController")) end) end
    for _, pc in ipairs(pcs) do
        if OX.Valid(pc) then
            local p = OX.Prop(pc, "Pawn")
            if not OX.Valid(p) then p = OX.Call(pc, "K2_GetPawn") end
            if OX.Valid(p) then return p, pc end
        end
    end
    return nil, pcs[1]
end
local function Loc(a) local l; pcall(function() l = a:K2_GetActorLocation() end); return l end
-- Where a character's body really is: its mesh (some practice dummies keep their actor point elsewhere
-- and only move the mesh onto the pad). Mesh origin is at the feet, so lift it to the chest.
local function BodyLoc(p)
    local m = OX.Prop(p, "Mesh")
    if OX.Valid(m) then
        local l
        pcall(function() l = m:K2_GetComponentLocation() end)
        if l then return { X = l.X, Y = l.Y, Z = l.Z + 90 } end
    end
    return Loc(p)
end
local function Falling(p)
    local mv = OX.Prop(p, "CharacterMovement")
    return OX.Valid(mv) and OX.Call(mv, "IsFalling") == true
end
local function Launch(p, x, y, z, xy, zo)
    pcall(function() p:LaunchCharacter({ X = x, Y = y, Z = z }, xy, zo) end)
end

local CueAllFailLogged = false
local function PlayCue(target, pkg, at, normal, mag)
    local tag = CueTag(pkg)
    if not tag then return false end
    -- host: play it for EVERY player through the target's ability system (a replicated multicast);
    -- otherwise (or if that fails) only on this screen
    if AB.cue_all == 1 and OX.IsHost() then
        local asl = CDO("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary", "asl")
        local okAll, errAll = pcall(function()
            local asc = asl:GetAbilitySystemComponent(target)
            if not OX.Valid(asc) then error("no ability system on " .. OX.ClassName(target)) end
            asc:NetMulticast_InvokeGameplayCueExecuted_WithParams({ TagName = FName(tag) },
                { Current = 0, Base = 0, bIsServerInitiated = true },
                { Location = at, Normal = normal or { X = 0, Y = 0, Z = 1 }, Instigator = target, EffectCauser = target,
                  RawMagnitude = mag or 0, NormalizedMagnitude = mag and 1 or 0, AbilityLevel = 1 })
        end)
        if okAll then return true end
        if not CueAllFailLogged then CueAllFailLogged = true; Log("abilities: cue for everyone failed, playing it locally: " .. tostring(errAll)) end
    end
    local lib = CDO("/Script/GameplayAbilities.Default__GameplayCueFunctionLibrary", "cue")
    if not lib then return false end
    local ok, err = pcall(function()
        lib:ExecuteGameplayCueOnActor(target, { TagName = FName(tag) },
            { Location = at, Normal = normal or { X = 0, Y = 0, Z = 1 }, Instigator = target, EffectCauser = target,
                  RawMagnitude = mag or 0, NormalizedMagnitude = mag and 1 or 0, AbilityLevel = 1 })
    end)
    if not ok then Log("abilities: cue failed " .. tostring(err)) end
    return ok
end

local function Shake(pc, pkg)
    local cls = LoadClass(pkg)
    if not cls or not OX.Valid(pc) then return end
    pcall(function() pc:ClientStartCameraShake(cls, 1.0, 0, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
end

-- Read which SetByCaller tags a GameplayEffect class actually uses (from its CDO), once per class.
local GETags = {}
local function SetByCallerTags(gePkg)
    if GETags[gePkg] then return GETags[gePkg] end
    local tags = {}
    local name = gePkg:match("([^/]+)$")
    local cdo
    pcall(function() LoadClass(gePkg); cdo = StaticFindObject(gePkg .. ".Default__" .. name .. "_C") end)
    local function grab(mag)
        pcall(function()
            local t = OX.Str(mag.SetByCallerMagnitude.DataTag.TagName)
            local n = OX.Str(mag.SetByCallerMagnitude.DataName)
            if t ~= "" and t ~= "None" then tags[#tags + 1] = "tag:" .. t end
            if n ~= "" and n ~= "None" then tags[#tags + 1] = "name:" .. n end
        end)
    end
    if OX.Valid(cdo) then
        pcall(function() cdo.Modifiers:ForEach(function(_, m) grab(m:get().ModifierMagnitude) end) end)
        pcall(function() cdo.Executions:ForEach(function(_, ex)
            ex:get().CalculationModifiers:ForEach(function(_, m) grab(m:get().ModifierMagnitude) end)
        end) end)
    end
    Log("abilities: " .. name .. " set-by-caller = [" .. table.concat(tags, ", ") .. "]" .. (OX.Valid(cdo) and "" or " (no CDO)"))
    GETags[gePkg] = tags
    return tags
end

local function DamageGE(src, target, amount)
    local asl = CDO("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary", "asl")
    local ge = LoadClass(AB.damage_ge)
    if not asl or not ge then return false, "no lib/ge" end
    return pcall(function()
        local mine = asl:GetAbilitySystemComponent(src)
        local theirs = asl:GetAbilitySystemComponent(target)
        if not OX.Valid(mine) or not OX.Valid(theirs) then error("no ability system component") end
        local ctx = mine:MakeEffectContext()
        local spec = mine:MakeOutgoingSpec(ge, 1.0, ctx)
        asl:AssignTagSetByCallerMagnitude(spec, { TagName = FName(AB.damage_tag) }, amount)
        for _, t in ipairs(SetByCallerTags(AB.damage_ge)) do      -- whatever the effect really reads
            local kind, v = t:match("^(%a+):(.+)$")
            if kind == "tag" then asl:AssignTagSetByCallerMagnitude(spec, { TagName = FName(v) }, amount)
            else asl:AssignSetByCallerMagnitude(spec, FName(v), amount) end
        end
        mine:BP_ApplyGameplayEffectSpecToTarget(spec, theirs)
    end)
end

local HealthCls
local function Health(p)
    if not OX.Valid(HealthCls) then pcall(function() HealthCls = StaticFindObject("/Script/GameFramework1047.GF1047HealthComponent") end) end
    if not OX.Valid(HealthCls) or not OX.Valid(p) then return nil end
    local hp
    pcall(function()
        local c = p:GetComponentByClass(HealthCls)
        if OX.Valid(c) then hp = c:GetTotalHealth() end
    end)
    return tonumber(hp)
end

-- The damage/heal GameplayEffects accept a spec but change nothing (their amount comes through a
-- tag that isn't in the files), so damage and healing write the health attributes directly, the
-- same way Rush writes movement attributes, and a lethal hit calls the game's own Kill().
local function HealthSet(pawn)
    local asl = CDO("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary", "asl")
    local found
    pcall(function()
        local asc = asl:GetAbilitySystemComponent(pawn)
        if OX.Valid(asc) then
            OX.EachObj(OX.Prop(asc, "SpawnedAttributes"), function(set)
                if not found and OX.ClassName(set):find("HealthAttributeSet") then found = set end
            end)
        end
    end)
    return found
end
local function AttrGet(set, name)
    local v
    pcall(function() v = set[name].CurrentValue end)
    return tonumber(v)
end
local function AttrSet(set, name, value)
    return pcall(function()
        set[name].BaseValue = value
        set[name].CurrentValue = value
    end)
end

-- returns true, "how"
local function DamageActor(src, target, amount)
    pcall(DamageGE, src, target, amount)           -- harmless; keeps "last damaged by" if the game reads it
    local set = HealthSet(target)
    if not set then return false, "no health attributes on " .. OX.ClassName(target) end
    local armor = AttrGet(set, "Armor") or 0
    local hp = AttrGet(set, "Health") or 0
    local fromArmor = math.min(armor, amount)
    if fromArmor > 0 then AttrSet(set, "Armor", armor - fromArmor) end
    local rest = amount - fromArmor
    if rest <= 0 then return true, "armor" end
    if rest >= hp then
        local ok, err = pcall(function() target:Kill(nil) end)
        if not ok then AttrSet(set, "Health", 1) return true, "kill failed, left at 1: " .. tostring(err) end
        return true, "killed"
    end
    AttrSet(set, "Health", hp - rest)
    return true, string.format("armor %.0f->%.0f, health %.0f->%.0f", armor, armor - fromArmor, hp, AttrGet(set, "Health") or -1)
end

local function HealActor(target, amount)
    local set = HealthSet(target)
    if not set then return false, "no health attributes" end
    local hp = AttrGet(set, "Health") or 0
    local max = AttrGet(set, "MaxHealth") or 100
    AttrSet(set, "Health", math.min(max, hp + amount))
    return true, "healed"
end

local P = { ClassOf = nil }   -- team passives; ClassOf(ps) is filled in by the class module
local LastPawnCount = 0
local function TeamOf(p)
    local ps = OX.Prop(p, "PlayerState")
    if not OX.Valid(ps) or not OX.PSTeam then return nil end
    local ok, t = pcall(OX.PSTeam, ps)
    return ok and t or nil
end

-- Classes present on the caster's team (caster = MyPawn: me, or the player the host runs it for).
function P.TeamClasses()
    local out = {}
    if AB.classes ~= 1 or not P.ClassOf then return out end
    local me = MyPawn()
    local myTeam = me and TeamOf(me)
    local myPS = me and OX.Prop(me, "PlayerState")
    for _, ps in ipairs(OX.PlayerStates()) do
        local same = (myPS and OX.Addr(ps) == OX.Addr(myPS))
        if not same and myTeam ~= nil and OX.PSTeam then
            local ok, t = pcall(OX.PSTeam, ps)
            same = ok and t == myTeam and t ~= -1
        end
        if same then
            local c = P.ClassOf(ps)
            if c then out[c] = true end
        end
    end
    return out
end
P.ABILITY_KINDS = { wall = true, slam = true, rush = true, hack = true }
function P.Factor(kind)
    local cls = P.TeamClasses()
    if P.ABILITY_KINDS[kind] and cls.aeros then return AB.taskmaster end
    if not P.ABILITY_KINDS[kind] and cls.sabrask then return AB.fortitude end
    return 1
end

-- Every pawn in the match: players' pawns via PlayerArray, plus any character actors (bots, dummies).
local PawnCache = { at = -99, list = nil }
local function AllPawns()
    if PawnCache.list and os.clock() - PawnCache.at < 5 then
        local live = {}
        for _, p in ipairs(PawnCache.list) do if OX.Valid(p) then live[#live + 1] = p end end
        return live
    end
    local list, seen = {}, {}
    local function add(p)
        if OX.Valid(p) and not OX.IsCDO(p) then
            local a = OX.Addr(p)
            if a and not seen[a] then seen[a] = true; list[#list + 1] = p end
        end
    end
    for _, ps in ipairs(OX.PlayerStates()) do
        add(OX.Prop(ps, "PawnPrivate"))
    end
    -- players and bots all have a player state (free to read). Practice dummies don't: those come from one
    -- object search per world, refreshed at most every 30 s (a full search is what made presses stutter)
    local gs = OX.GetGameState()
    local ga = gs and OX.Addr(gs)
    -- 2026-12-18 (Kup's BR log: 31-33 ms "line 684" every ~30 s): FindAllOf walks every object. Once per world; again every
    -- 30 s only in a world that has dummies (Training Grounds).
    if PawnCache.dummyWorld ~= ga or (#(PawnCache.dummies or {}) > 0 and os.clock() - (PawnCache.dummyAt or -99) > 120) then
        PawnCache.dummyWorld, PawnCache.dummyAt, PawnCache.dummies = ga, os.clock(), {}
        pcall(function()
            for _, d in ipairs(FindAllOf("BP_PracticeDummy_C") or {}) do
                if OX.Valid(d) and not OX.IsCDO(d) then PawnCache.dummies[#PawnCache.dummies + 1] = d end
            end
        end)
    end
    for _, d in ipairs(PawnCache.dummies or {}) do add(d) end
    PawnCache.at, PawnCache.list = os.clock(), list
    return list
end

-- keep the character list warm in the background, so a key press never pays for a search
OX.GameLoop(4000, function()
    if AB.factions == 1 and MatchLive() then PawnCache.at = -99; pcall(AllPawns) end
end)

P.Warm = { world = nil, list = nil, i = 0 }
OX.GameLoop(400, function()
    if AB.factions ~= 1 or not MatchLive() then return end
    local gs = OX.GetGameState()
    local ga = gs and OX.Addr(gs)
    if P.Warm.world ~= ga then
        P.Warm.world, P.Warm.i = ga, 0
        P.Warm.list = { "/FCT_Meridian/GameplayAbilities/GameplayCues/GCN_WallHack_Scan",
                      "/FCT_Meridian/GameplayAbilities/GameplayCues/GCN_WallHack_ScanCompleted",
                      "/FCT_Meridian/GameplayAbilities/GameplayCues/GCNL_WallHack_Hacked",
                      "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_GroundSlam",
                      "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_GroundSlam_Self",
                      "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_Sabrask_SmartWall_Create",
                      "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_Sabrask_SmartWall_Timeout",
                      "/FCT_Aeros/GameplayAbilities/GameplayCues/GCNL_AdrenalineRush_Active",
                      AB.explode_cue, AB.heal_cue }
    end
    if not P.Warm.list or P.Warm.i >= #P.Warm.list then return end
    P.Warm.i = P.Warm.i + 1
    pcall(CueTag, P.Warm.list[P.Warm.i])
end)

local function Enemies(me, at, radius)
    local out = {}
    local myTeam = TeamOf(me)
    local seen = {}
    local pawns = AllPawns()
    LastPawnCount = #pawns
    for _, p in ipairs(pawns) do
        local addr = OX.Valid(p) and OX.Addr(p)
        if addr and not seen[addr] and addr ~= OX.Addr(me) and not OX.IsCDO(p) then
            seen[addr] = true
            local l = BodyLoc(p)
            if l then
                local dx, dy, dz = l.X - at.X, l.Y - at.Y, l.Z - at.Z
                local d = math.sqrt(dx * dx + dy * dy + dz * dz)
                local team = TeamOf(p)
                local friend = myTeam ~= nil and team ~= nil and team == myTeam and team ~= -1
                if d <= radius and (AB.slam_friendly == 1 or not friend) then
                    table.insert(out, { pawn = p, dist = d, dx = dx, dy = dy })
                end
            end
        end
    end
    return out
end

local SLAM = "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_GroundSlam"
local SLAM_SELF = "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_GroundSlam_Self"
local SLAM_SHAKE = "/FCT_Sabrask/GameplayAbilities/Abilities/GroundSlam/CS_GroundSlamShake"
local SlamReadyAt, Slamming = 0, false
local CooldownLogAt = {}
local NotSpawnedLogAt

local function SlamImpact(me, pc)
    Slamming = false
    local at = Loc(me)
    if not at then return end
    PlayCue(me, SLAM, at)
    PlayCue(me, SLAM_SELF, at)
    Shake(pc, SLAM_SHAKE)
    local hits, dmgOk, why = 0, 0, ""
    for _, e in ipairs(Enemies(me, at, AB.slam_radius)) do
        hits = hits + 1
        local fall = 1 - math.min(1, e.dist / AB.slam_radius) * 0.5        -- 100% at centre, 50% at the edge
        local before = Health(e.pawn)
        local ok, err = DamageActor(me, e.pawn, AB.slam_damage * fall)
        if ok then dmgOk = dmgOk + 1 else why = tostring(err) end
        local victim, cls = e.pawn, OX.ClassName(e.pawn)
        Log(string.format("slam: %s hit for %d: %s (%s), health now %s", cls, math.floor(AB.slam_damage * fall),
            ok and "ok" or "FAILED", tostring(err), tostring(Health(victim))))
        OX.Later(250, function()
            local after = Health(victim)
            Log(string.format("slam: %s health %s -> %s (sent %d damage)", cls, tostring(before), tostring(after),
                math.floor(AB.slam_damage * fall)))
        end)
        local len = math.max(1, math.sqrt(e.dx * e.dx + e.dy * e.dy))
        Launch(e.pawn, e.dx / len * AB.slam_knock * 0.5, e.dy / len * AB.slam_knock * 0.5, AB.slam_knock, true, true)
    end
    if hits == 0 then
        local near, best = nil, 1e12
        for _, p in ipairs(AllPawns()) do
            if OX.Addr(p) ~= OX.Addr(me) then
                local l = Loc(p)
                if l then
                    local d = math.sqrt((l.X - at.X) ^ 2 + (l.Y - at.Y) ^ 2 + (l.Z - at.Z) ^ 2)
                    if d < best then best, near = d, OX.ClassName(p) end
                end
            end
        end
        Log(string.format("slam: nearest other character: %s at %d cm", tostring(near), math.floor(best)))
    end
    Log(string.format("slam: impact, %d enemies in %d cm, damage applied to %d%s", hits, AB.slam_radius, dmgOk,
        why ~= "" and (" (" .. why .. ")") or ""))
end

local function WaitLanding(me, pc, ticks)
    if not OX.Valid(me) then Slamming = false return end
    if not Falling(me) or ticks > 60 then SlamImpact(me, pc) return end
    OX.Later(25, function() WaitLanding(me, pc, ticks + 1) end)
end

local function GroundSlam()
    LoadAbilitySettings()
    if not AbilitiesAllowed("slam") then return end
    local me, pc = MyPawn()
    if not me then
        if os.clock() - (NotSpawnedLogAt or -99) > 5 then NotSpawnedLogAt = os.clock(); Log("slam: not spawned") end
        return
    end
    -- the host owns every pawn's authority; the game-state check can blink right after a reload
    if not (OX.IsHost() or OX.Call(me, "HasAuthority") == true) then
        Log("slam: abilities run on the host; join an OX-hosted Factions lobby") return
    end
    if Slamming then return end
    local now = os.clock()
    if now < SlamReadyAt then
        if now - (CooldownLogAt["slam"] or -99) > 2 then CooldownLogAt["slam"] = now; Log(string.format("slam: cooldown %.1fs", SlamReadyAt - now)) end
        return
    end
    SlamReadyAt = now + AB.slam_cooldown * P.Factor("slam")
    Slamming = true
    local function down()
        Launch(me, 0, 0, -AB.slam_down, true, true)
        OX.Later(40, function() WaitLanding(me, pc, 0) end)
    end
    if Falling(me) then down()
    else
        Launch(me, 0, 0, AB.slam_hop, false, true)
        OX.Later(330, down)
    end
    Log("slam: go")
end

-- Aeros ADRENALINE RUSH, rebuilt by OX: a burst of speed, acceleration and thruster recharge,
-- with the original rush glow (looping cue) and rush camera effect. Key: Z (rush_key in abilities.txt).
-- Uses the game's own movement attributes, which the game replicates to every player itself.
local RUSH_CUE = "/FCT_Aeros/GameplayAbilities/GameplayCues/GCNL_AdrenalineRush_Active"
local RUSH_CAM = "/FCT_Aeros/GameplayAbilities/Abilities/AdrenalineRush/CameraModifier/BP_CameraModifier_AdrenalineRush"
local RUSH_ATTRS = { MaxSpeedModifier = "rush_speed", MaxAccelerationModifier = "rush_accel",
                     ThrusterRechargeRateMultiplier = "rush_thruster", JumpZVelocityMultiplier = "rush_jump" }
local RushReadyAt, RushActive = 0, nil

local function MovementSet(pawn)
    -- 1) ask the ability system component for its attribute sets
    local asl = CDO("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary", "asl")
    local names = {}
    if asl then
        local asc
        pcall(function() asc = asl:GetAbilitySystemComponent(pawn) end)
        if OX.Valid(asc) then
            local found
            OX.EachObj(OX.Prop(asc, "SpawnedAttributes"), function(set)
                local c = OX.ClassName(set)
                names[#names + 1] = c
                if not found and c:find("Movement") then found = set end
            end)
            if found then return found end
        end
    end
    if #names > 0 then Log("rush: attribute sets on you: " .. table.concat(names, ", ")) end
    local ps = OX.Prop(pawn, "PlayerState")
    local owners = { [OX.Addr(pawn) or 0] = true }
    if OX.Valid(ps) then owners[OX.Addr(ps) or 0] = true end
    for _, set in ipairs(FindAllOf("GF1047MovementAttributeSet") or {}) do
        if OX.Valid(set) and not OX.IsCDO(set) then
            local outer
            pcall(function() outer = set:GetOuter() end)
            if OX.Valid(outer) then
                if owners[OX.Addr(outer) or -1] then return set end
                local owner2 = OX.Prop(outer, "OwnerActor")              -- outer may be the ASC
                if OX.Valid(owner2) and owners[OX.Addr(owner2) or -1] then return set end
            end
        end
    end
end

local function SetAttr(set, name, value)
    return pcall(function()
        set[name].BaseValue = value
        set[name].CurrentValue = value
    end)
end
local function GetAttr(set, name)
    local v
    pcall(function() v = set[name].CurrentValue end)
    return tonumber(v)
end

local function EndRush(r)
    r = r or RushActive
    if not r or r.ended then return end
    r.ended = true
    if RushActive == r then RushActive = nil end
    if OX.Valid(r.set) then
        for name, v in pairs(r.saved) do
            -- only undo our boost; if the game already changed the value (weapon swap etc.), leave it
            local cur, boosted = GetAttr(r.set, name), r.boosted and r.boosted[name]
            if cur and boosted and math.abs(cur - boosted) < 0.01 then SetAttr(r.set, name, v) end
        end
    end
    if r.mv and OX.Valid(r.mv) then
        for name, v in pairs(r.mvSaved) do pcall(function() r.mv[name] = v end) end
    end
    for _, e in ipairs(r.extra or {}) do
        if OX.Valid(e.set) then
            local cur = GetAttr(e.set, e.name)
            if cur and e.boosted and math.abs(cur - e.boosted) < 0.01 then SetAttr(e.set, e.name, e.base) end
        end
    end
    local lib = CDO("/Script/GameplayAbilities.Default__GameplayCueFunctionLibrary", "cue")
    local tag = CueTag(RUSH_CUE)
    if lib and tag and OX.Valid(r.pawn) then
        pcall(function() lib:RemoveGameplayCueOnActor(r.pawn, { TagName = FName(tag) }, {}) end)
    end
    if OX.Valid(r.cam) and OX.Valid(r.pcm) then pcall(function() r.pcm:RemoveCameraModifier(r.cam) end) end
    Log("rush: ended")
end

local function AdrenalineRush()
    LoadAbilitySettings()
    if not AbilitiesAllowed("rush") then return end
    local me, pc = MyPawn()
    if not me then return end
    if not (OX.IsHost() or OX.Call(me, "HasAuthority") == true) then
        Log("rush: abilities run on the host; join an OX-hosted Factions lobby") return
    end
    if RushActive then return end
    local now = os.clock()
    if now < RushReadyAt then
        if now - (CooldownLogAt["rush"] or -99) > 2 then CooldownLogAt["rush"] = now; Log(string.format("rush: cooldown %.1fs", RushReadyAt - now)) end
        return
    end
    local set = MovementSet(me)
    RushReadyAt = now + AB.rush_cooldown * P.Factor("rush")
    local r = { pawn = me, set = set, saved = {}, mvSaved = {} }
    local parts = {}
    if not set then
        -- fallback: boost the movement component itself, and keep re-applying it while the rush lasts
        local mv = OX.Prop(me, "CharacterMovement")
        if not OX.Valid(mv) then Log("rush: no movement component") return end
        r.mv = mv
        local boost = { MaxWalkSpeed = AB.rush_speed, MaxWalkSpeedCrouched = AB.rush_speed,
                        MaxAcceleration = AB.rush_accel, JumpZVelocity = AB.rush_jump }
        for name, mult in pairs(boost) do
            local base = tonumber(OX.Prop(mv, name))
            if base then
                r.mvSaved[name] = base
                pcall(function() mv[name] = base * mult end)
                table.insert(parts, string.format("%s %.0f->%.0f", name, base, tonumber(OX.Prop(mv, name)) or -1))
            end
        end
        local function hold(n)
            if r.ended or not OX.Valid(mv) or n > 200 then return end
            for name, base in pairs(r.mvSaved) do
                local want = base * boost[name]
                if math.abs((tonumber(OX.Prop(mv, name)) or want) - want) > 1 then pcall(function() mv[name] = want end) end
            end
            OX.Later(100, function() hold(n + 1) end)
        end
        OX.Later(100, function() hold(0) end)
        parts[#parts + 1] = "(movement fallback)"
    end
    for name, key in pairs(set and RUSH_ATTRS or {}) do
        local base = GetAttr(set, name)
        if base then
            r.saved[name] = base
            local ok = SetAttr(set, name, base * AB[key])
            r.boosted = r.boosted or {}
            r.boosted[name] = GetAttr(set, name)
            table.insert(parts, string.format("%s %.2f->%.2f%s", name, base, GetAttr(set, name) or -1, ok and "" or "!"))
        end
    end
    -- original Rush text: "Speed boost to movement, reload, and regen delay" - reload rate up, regen delay down
    r.extra = {}
    local asl = CDO("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary", "asl")
    pcall(function()
        local asc = asl:GetAbilitySystemComponent(me)
        OX.EachObj(OX.Prop(asc, "SpawnedAttributes"), function(aset)
            local cn = OX.ClassName(aset)
            local list = (cn:find("ItemsAttributeSet") and { { "ReloadRateMultiplier", AB.rush_reload } })
                or (cn:find("HealthAttributeSet") and { { "HealthRegenDelay", AB.rush_regen_delay } }) or {}
            for _, e in ipairs(list) do
                local base = GetAttr(aset, e[1])
                if base then
                    SetAttr(aset, e[1], base * e[2])
                    r.extra[#r.extra + 1] = { set = aset, name = e[1], base = base, boosted = GetAttr(aset, e[1]) }
                    table.insert(parts, string.format("%s %.2f->%.2f", e[1], base, GetAttr(aset, e[1]) or -1))
                end
            end
        end)
    end)
    RushActive = r
    -- original visuals
    local lib = CDO("/Script/GameplayAbilities.Default__GameplayCueFunctionLibrary", "cue")
    local tag = CueTag(RUSH_CUE)
    if lib and tag then
        pcall(function() lib:AddGameplayCueOnActor(me, { TagName = FName(tag) }, { Instigator = me, EffectCauser = me }) end)
    end
    -- 2026-12-20 (kup's logs: the game crashed 11 ms after "rush: go" twice, 12-19 07:02 and 23:44, same crash site both
    -- times, an engine call reading address -1 through UE4SS): the Aeros screen effect is a camera modifier the game runs
    -- every frame, and here it runs outside the ability it belongs to. Off unless rush_screen_effect = 1 in the settings.
    local cls = (AB.rush_screen_effect == 1) and LoadClass(RUSH_CAM) or nil
    local pcm = OX.Prop(pc, "PlayerCameraManager")
    if cls and OX.Valid(pcm) then
        pcall(function() r.cam = pcm:AddNewCameraModifier(cls) end)
        r.pcm = pcm
    end
    Log("rush: go for " .. AB.rush_time .. "s | " .. table.concat(parts, ", "))
    OX.Later(math.floor(AB.rush_time * 1000), function()
        EndRush(r)
    end)
end

-- Meridian WALL HACK, rebuilt by OX: scans in front of you and outlines every enemy it catches
-- through walls for a few seconds, using the game's own through-walls outline
-- (GF1047PlayerTeamCosmeticComponent:ShowThroughWallsForDuration) and the original scan cues.
-- Key: H (hack_key in abilities.txt). Shows on the screen of the player who used it.
local HACK_SCAN = "/FCT_Meridian/GameplayAbilities/GameplayCues/GCN_WallHack_Scan"
local HackCaught = 0
local HackCosmetics, HackCosmeticsAt = nil, -99
local HACK_DONE = "/FCT_Meridian/GameplayAbilities/GameplayCues/GCN_WallHack_ScanCompleted"
local HACK_USING = "/FCT_Meridian/GameplayAbilities/GameplayCues/GCNL_WallHack_Using"
local HACK_HACKED = "/FCT_Meridian/GameplayAbilities/GameplayCues/GCNL_WallHack_Hacked"
local HackReadyAt = 0
local TeamCosCls

local function CosmeticComps(actor)
    if not OX.Valid(TeamCosCls) then
        pcall(function() TeamCosCls = StaticFindObject("/Script/GameFramework1047.GF1047PlayerTeamCosmeticComponent") end)
    end
    local out = {}
    if not OX.Valid(TeamCosCls) or not OX.Valid(actor) then return out end
    pcall(function()
        OX.EachObj(actor:K2_GetComponentsByClass(TeamCosCls), function(c) table.insert(out, c) end)
    end)
    return out
end

-- Fallback outline: put the enemy's meshes on the game's "enemy through walls" stencil value, which the
-- outline post-process already draws; restore the old values afterwards.
local function ThroughWallsStencil()
    if tonumber(AB.hack_stencil) and AB.hack_stencil > 0 then return AB.hack_stencil end
    local cfg = CDO("/Script/GameFramework1047.Default__GF1047TeamDataConfig", "teamcfg")
    local v
    if cfg then pcall(function() v = cfg.EnemyData.ThroughWallsStencilValue end) end
    return tonumber(v)
end
-- The level's post-process volume only draws through-wall outlines when they are switched on;
-- the deleted ability used its WallhackOnlyOutlines() switch. Kept on while any reveal is running.
local WallHackPP
local PPRefs, PPUntil = 0, 0
local function OutlinesFor(seconds)
    local gs = OX.GetGameState()
    local ga = gs and OX.Addr(gs)
    if PPRefs == 0 and P.VolsWorld ~= ga then
        P.VolsWorld, P.Vols = ga, {}
        pcall(function() for _, v in ipairs(FindAllOf("BP_PostProcessVolume_C") or {}) do if OX.Valid(v) and not OX.IsCDO(v) then P.Vols[#P.Vols + 1] = v end end end)
    end
    local vols = P.Vols or {}
    local mode = AB.hack_pp or "wallhack"
    local n = 0
    for _, v in ipairs(vols) do
        local ok = pcall(function()
            if mode == "all" then v:EnableOutlines() else v:WallhackOnlyOutlines() end
        end)
        if ok then n = n + 1 end
    end
    PPRefs = PPRefs + 1
    PPUntil = math.max(PPUntil, os.clock() + seconds)
    OX.Later(math.floor(seconds * 1000) + 100, function()
        PPRefs = PPRefs - 1
        if PPRefs > 0 or os.clock() < PPUntil then return end
        for _, v in ipairs(vols) do
            if OX.Valid(v) then pcall(function() if mode == "all" then v:DisableOutlines() else v:DisableWallhackOnlyOutlines() end end) end
        end
    end)
    return n, #vols
end

-- The Meridian scan's own post-process (draws the hacked outlines). Spawned on this screen only, for
-- the reveal time; one at a time.
local PPActor, PPActorUntil = nil, 0
local TeamCfgLogged = false
WallHackPP = function(seconds)
    if not TeamCfgLogged then
        TeamCfgLogged = true
        local cfg = CDO("/Script/GameFramework1047.Default__GF1047TeamDataConfig", "teamcfg")
        pcall(function()
            local parts = {}
            for _, k in ipairs({ "AllyData", "EnemyData", "LocalPlayerData", "NeutralData" }) do
                pcall(function() parts[#parts + 1] = string.format("%s stencil %s / walls %s", k, tostring(cfg[k].StencilValue), tostring(cfg[k].ThroughWallsStencilValue)) end)
            end
            Log("hack: team outline config: " .. table.concat(parts, "; "))
        end)
    end
    if AB.hack_pp_actor == "" then return "off" end
    local now = os.clock()
    PPActorUntil = math.max(PPActorUntil, now + seconds)
    if OX.Valid(PPActor) then return "already up" end
    local cls = LoadClass(AB.hack_pp_actor)
    local me = MyPawn()
    if not cls or not me then return "class not loaded" end
    local gsl = CDO("/Script/Engine.Default__GameplayStatics", "gsl")
    local at = Loc(me) or { X = 0, Y = 0, Z = 0 }
    local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = at, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local ok, err = pcall(function()
        PPActor = gsl:BeginDeferredActorSpawnFromClass(me, cls, xf, 1, me, 0)
        gsl:FinishSpawningActor(PPActor, xf, 0)
    end)
    if not ok or not OX.Valid(PPActor) then PPActor = nil return "spawn failed " .. tostring(err) end
    local function check()
        if not OX.Valid(PPActor) then PPActor = nil return end
        if os.clock() < PPActorUntil then OX.Later(250, check) return end
        pcall(function() PPActor:K2_DestroyActor() end)
        PPActor = nil
    end
    OX.Later(math.floor(seconds * 1000), check)
    return "up (" .. OX.ClassName(PPActor) .. ")"
end

local PrimCls
local function StencilReveal(victim, seconds)
    local value = ThroughWallsStencil()
    if not value or value <= 0 then return 0, "no stencil value" end
    if not OX.Valid(PrimCls) then pcall(function() PrimCls = StaticFindObject("/Script/Engine.PrimitiveComponent") end) end
    if not OX.Valid(PrimCls) then return 0, "no PrimitiveComponent class" end
    local actors = { victim }
    pcall(function() OX.EachObj(victim:GetAttachedActors({}, true), function(a) actors[#actors + 1] = a end) end)
    local saved, seen = {}, {}
    local function take(c)
        if not OX.Valid(c) then return end
        local a = OX.Addr(c)
        if not a or seen[a] or not OX.ClassName(c):find("Mesh") then return end
        seen[a] = true
        saved[#saved + 1] = { c = c, on = OX.Bool(OX.Prop(c, "bRenderCustomDepth")), v = tonumber(OX.Prop(c, "CustomDepthStencilValue")) or 0,
                              bs = tonumber(OX.Prop(c, "BoundsScale")) or 1 }
        -- huge bounds so the engine never decides the mesh is hidden behind a wall (hidden meshes are
        -- skipped before the outline pass); the tiny move makes it recompute the bounds now
        if AB.hack_bounds > 1 then
            pcall(function() c.BoundsScale = AB.hack_bounds end)
            pcall(function() c:K2_AddRelativeLocation({ X = 0, Y = 0, Z = 0.01 }, false, {}, false) end)
            pcall(function() c:K2_AddRelativeLocation({ X = 0, Y = 0, Z = -0.01 }, false, {}, false) end)
        end
        pcall(function() c:SetRenderCustomDepth(true); c:SetCustomDepthStencilValue(value) end)
    end
    -- the character mesh and everything attached under it (skin parts sit there)
    local root = OX.Prop(victim, "Mesh")
    take(root)
    if OX.Valid(root) then
        pcall(function()
            local kids = {}
            root:GetChildrenComponents(true, kids)
            OX.EachObj(kids, take)
            for _, k in ipairs(kids) do take((type(k) == "userdata" and k.get) and k:get() or k) end
        end)
    end
    for _, act in ipairs(actors) do
        pcall(function()
            OX.EachObj(act:K2_GetComponentsByClass(PrimCls), take)
        end)
    end
    OX.Later(math.floor(seconds * 1000), function()
        for _, sv in ipairs(saved) do
            if OX.Valid(sv.c) then
                pcall(function() sv.c:SetCustomDepthStencilValue(sv.v); sv.c:SetRenderCustomDepth(sv.on) end)
                if AB.hack_bounds > 1 then
                    pcall(function() sv.c.BoundsScale = sv.bs end)
                    pcall(function() sv.c:K2_AddRelativeLocation({ X = 0, Y = 0, Z = 0.01 }, false, {}, false) end)
                    pcall(function() sv.c:K2_AddRelativeLocation({ X = 0, Y = 0, Z = -0.01 }, false, {}, false) end)
                end
            end
        end
    end)
    local on, total = OutlinesFor(seconds)
    local pp = WallHackPP(seconds)
    return #saved, string.format("stencil %d, outline switch on in %d of %d post-process volumes, Meridian scan post-process: %s",
        value, on, total, pp)
end

-- Reveal one character through walls on THIS screen (used for teammates' Hypersight)
function P.RevealVictim(victim, secs)
    if not OX.Valid(victim) then return end
    local comps = CosmeticComps(victim)
    local ps = OX.Prop(victim, "PlayerState")
    if #comps == 0 and OX.Valid(ps) then comps = CosmeticComps(ps) end
    if #comps == 0 then
        if not HackCosmetics or os.clock() - HackCosmeticsAt > 2 then
            HackCosmetics, HackCosmeticsAt = FindAllOf("GF1047PlayerTeamCosmeticComponent") or {}, os.clock()
        end
        local psA, vA = OX.Valid(ps) and OX.Addr(ps), OX.Addr(victim)
        for _, c in ipairs(HackCosmetics) do
            if OX.Valid(c) and not OX.IsCDO(c) then
                local own, owner = OX.Prop(c, "OwningPS"), OX.Call(c, "GetOwner")
                if (psA and OX.Valid(own) and OX.Addr(own) == psA) or (OX.Valid(owner) and OX.Addr(owner) == vA) then comps[#comps + 1] = c end
            end
        end
    end
    for _, c in ipairs(comps) do pcall(function() c:ShowThroughWallsForDuration(secs) end) end
    StencilReveal(victim, secs)
end

local function CueLoop(target, pkg, on)
    local lib = CDO("/Script/GameplayAbilities.Default__GameplayCueFunctionLibrary", "cue")
    local tag = CueTag(pkg)
    if not lib or not tag or not OX.Valid(target) then return end
    pcall(function()
        if on then lib:AddGameplayCueOnActor(target, { TagName = FName(tag) }, { Instigator = target, EffectCauser = target })
        else lib:RemoveGameplayCueOnActor(target, { TagName = FName(tag) }, {}) end
    end)
end

local function Forward(actor)
    local f
    pcall(function() f = actor:GetActorForwardVector() end)
    return f
end

-- Wall Hack through 1047's own code (found 2026-12-05 via the Aug 2025 build's parts list):
--   hack_mode = powerup : attach the Arena Reloaded Wall Hack power-up scanner
--                         (PortalWarsWallHackPowerUpScanComponent) to you for hack_time seconds
--   hack_mode = native  : give + fire the original Meridian C++ ability (PortalWarsMeridianGameplayAbility_WallHack)
--   hack_mode = ox      : the hand-built OX scan below
function P.RealWallHack(me, mode)
    if mode == "native" then
        local cls
        pcall(function() cls = StaticFindObject("/Script/PortalWarsMeridian.PortalWarsMeridianGameplayAbility_WallHack") end)
        if not OX.Valid(cls) then return false, "native Meridian ability class missing" end
        local asl = CDO("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary", "asl")
        local asc
        pcall(function() asc = asl:GetAbilitySystemComponent(me) end)
        if not OX.Valid(asc) then return false, "no ability system on your character" end
        local cdo
        pcall(function() cdo = StaticFindObject("/Script/PortalWarsMeridian.Default__PortalWarsMeridianGameplayAbility_WallHack") end)
        if OX.Valid(cdo) then
            pcall(function()
                local si = cdo.ScanInfo
                Log(string.format("hack: native ScanInfo length %s, half angle %s, speed %s, duration %s, preset %s, hack GE %s, user GE %s",
                    tostring(si.ScanLength.Value), tostring(si.ScanHalfAngle.Value), tostring(si.ScanSpeed.Value), tostring(si.HackDuration.Value),
                    OX.Valid(si.TargetingPreset) and OX.ClassName(si.TargetingPreset) or "none",
                    OX.Valid(si.HackEffect) and OX.Str(OX.Call(si.HackEffect, "GetFullName")) or "none",
                    OX.Valid(cdo.UserEffect) and OX.Str(OX.Call(cdo.UserEffect, "GetFullName")) or "none"))
            end)
        end
        local ok, err = pcall(function() asc:K2_GiveAbilityAndActivateOnce(cls, 1, -1) end)
        return ok, ok and "native ability given + activated" or ("give failed " .. tostring(err))
    end
    local cls
    pcall(function() cls = StaticFindObject("/Script/PortalWarsWallHackPowerUp.PortalWarsWallHackPowerUpScanComponent") end)
    if not OX.Valid(cls) then return false, "power-up scanner class missing" end
    local addr = OX.Addr(me)
    if OX.Valid(P.HackComp) and P.HackCompOwner == addr then pcall(function() P.HackComp:K2_DestroyComponent(P.HackComp) end) end
    P.HackComp = nil
    local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local comp
    local ok, err = pcall(function() comp = me:AddComponentByClass(cls, true, xf, true) end)
    if not ok or not OX.Valid(comp) then return false, "could not add the scanner: " .. tostring(err) end
    local before = "?"
    pcall(function() before = string.format("%s x row '%s'", tostring(comp.ScanRadius.Value), OX.Str(comp.ScanRadius.Curve.RowName)) end)
    if tonumber(AB.hack_range) and AB.hack_range > 0 then
        pcall(function() comp.ScanRadius.Value = AB.hack_range end)
        pcall(function() comp.ScanRadius.Curve.RowName = FName("None") end)
    end
    pcall(function() comp.bRevealToAllies = (AB.hack_team == 1) end)
    local tag = CueTag(HACK_HACKED)
    local ncue = 0
    pcall(function() ncue = comp.GameplayCuesToApply:GetArrayNum() end)
    if tag and ncue == 0 then
        pcall(function() comp.GameplayCuesToApply[1] = { GameplayCueTag = { TagName = FName(tag) } } end)
        pcall(function() ncue = comp.GameplayCuesToApply:GetArrayNum() end)
    end
    pcall(function() me:FinishAddComponent(comp, true, xf) end)
    P.HackComp, P.HackCompOwner = comp, addr
    OX.Later(math.floor(AB.hack_time * 1000), function()
        if P.HackComp ~= comp then return end
        P.HackComp = nil
        -- only remove it from the SAME living character (never touch a pawn the game is destroying)
        local p = MyPawn()
        if p and OX.Addr(p) == addr and OX.Valid(comp) then pcall(function() comp:K2_DestroyComponent(comp) end) end
    end)
    return true, string.format("power-up scanner on for %ss (radius default %s -> %s, reveal to allies %s, cues %d)",
        tostring(AB.hack_time), before, tostring(AB.hack_range), tostring(AB.hack_team == 1), ncue)
end

local SendAck   -- set further down (network layer)
local function WallHack(visualOnly)
    LoadAbilitySettings()
    if not visualOnly and not AbilitiesAllowed("hack") then return end
    local me = MyPawn()
    if not me then return end
    if Caster and not visualOnly then
        -- host side for another player: enforce the cooldown; the outline shows on THEIR screen
        local now = os.clock()
        if now < HackReadyAt then return end
        HackReadyAt = now + AB.hack_cooldown * P.Factor("hack")
        if SendAck then SendAck("hack", Caster.name) end
        Log("hack: confirmed for " .. Caster.name)
        return
    end
    if visualOnly then HackReadyAt = 0 end
    if not visualOnly and not (OX.IsHost() or OX.Call(me, "HasAuthority") == true) then
        Log("hack: abilities run on the host; join an OX-hosted Factions lobby") return
    end
    local now = os.clock()
    if now < HackReadyAt then
        if now - (CooldownLogAt.hack or -99) > 2 then CooldownLogAt.hack = now; Log(string.format("hack: cooldown %.1fs", HackReadyAt - now)) end
        return
    end
    HackReadyAt = now + AB.hack_cooldown * P.Factor("hack")
    local T0 = os.clock()
    local at, fwd = Loc(me), Forward(me)
    if not at then return end
    -- "in front" = where the camera looks (the body can face elsewhere)
    pcall(function()
        local r = me:GetBaseAimRotation()
        local y = math.rad(r.Yaw)
        fwd = { X = math.cos(y), Y = math.sin(y), Z = 0 }
    end)
    -- the scan wave travels along the camera's aim, so the cue gets that direction as its normal
    local aimRot
    pcall(function() aimRot = me:GetBaseAimRotation() end)
    local ap, ay = math.rad(aimRot and aimRot.Pitch or 0), math.rad(aimRot and aimRot.Yaw or 0)
    local aim = { X = math.cos(ap) * math.cos(ay), Y = math.cos(ap) * math.sin(ay), Z = math.sin(ap) }
    if AB.hack_flat == 1 then aim = { X = math.cos(ay), Y = math.sin(ay), Z = 0 } end
    local eye = { X = at.X, Y = at.Y, Z = at.Z + 60 }
    local mode = tostring(AB.hack_mode or "powerup")
    if mode ~= "ox" then
        local ok, how = P.RealWallHack(me, mode)
        Log("hack: " .. mode .. ": " .. tostring(how))
        if ok then
            if AB.hack_scan_cue == 1 then PlayCue(me, HACK_SCAN, eye, aim) end
            return
        end
        Log("hack: falling back to the OX scan")
    end
    local T1 = os.clock()
    PlayCue(me, HACK_SCAN, eye, aim)
    local T2 = os.clock()
    if AB.hack_using_cue == 1 then CueLoop(me, HACK_USING, true) end
    OX.Later(math.floor(AB.hack_scan_time * 1000), function()
        if AB.hack_using_cue == 1 then CueLoop(me, HACK_USING, false) end
        PlayCue(me, HACK_DONE, Loc(me) or at, aim, HackCaught)      -- the count the scan banner shows
    end)
    -- who does the scan catch? everyone within range inside the scan cone (hack_angle = half angle, degrees)
    local cosLimit = math.cos(math.rad(AB.hack_angle))
    local caught, outlined = 0, 0
    for _, e in ipairs(Enemies(me, at, AB.hack_range)) do
        local inCone = true
        if fwd and AB.hack_angle < 180 then
            local len = math.max(1, math.sqrt(e.dx * e.dx + e.dy * e.dy))
            inCone = (e.dx * fwd.X + e.dy * fwd.Y) / len >= cosLimit
        end
        if inCone then
            caught = caught + 1
            local victim = e.pawn
            -- reveal a bit after the wave passes them, like the original scan
            local delay = math.floor(math.min(AB.hack_scan_time, e.dist / math.max(1, AB.hack_range) * AB.hack_scan_time) * 1000)
            OX.Later(math.max(1, delay), function()
                if not OX.Valid(victim) then return end
                local comps = CosmeticComps(victim)
                local ps = OX.Prop(victim, "PlayerState")
                if #comps == 0 and OX.Valid(ps) then comps = CosmeticComps(ps) end
                if #comps == 0 then
                    -- the outline component can sit on another actor (skin / cosmetic actor): match by owner
                    local psA, vA = OX.Valid(ps) and OX.Addr(ps), OX.Addr(victim)
                    local total = 0
                    if not HackCosmetics or os.clock() - HackCosmeticsAt > 2 then
                        HackCosmetics, HackCosmeticsAt = FindAllOf("GF1047PlayerTeamCosmeticComponent") or {}, os.clock()
                    end
                    for _, c in ipairs(HackCosmetics) do
                        if OX.Valid(c) and not OX.IsCDO(c) then
                            total = total + 1
                            local own = OX.Prop(c, "OwningPS")
                            local owner = OX.Call(c, "GetOwner")
                            local ownerOwner = OX.Valid(owner) and OX.Call(owner, "GetOwner")
                            local ownerPawn = OX.Valid(owner) and OX.Prop(owner, "Instigator")
                            if (psA and OX.Valid(own) and OX.Addr(own) == psA)
                                or (OX.Valid(owner) and OX.Addr(owner) == vA)
                                or (OX.Valid(ownerOwner) and OX.Addr(ownerOwner) == vA)
                                or (OX.Valid(ownerPawn) and OX.Addr(ownerPawn) == vA) then
                                comps[#comps + 1] = c
                            end
                        end
                    end
                    if #comps == 0 then Log("hack: " .. total .. " outline components in the match, none matched this player") end
                end
                for _, c in ipairs(comps) do
                    if pcall(function() c:ShowThroughWallsForDuration(AB.hack_time) end) then outlined = outlined + 1 end
                end
                local nMesh, how = StencilReveal(victim, AB.hack_time)
                Log("hack: stencil outline on " .. nMesh .. " meshes (" .. tostring(how) .. ")")
                CueLoop(victim, HACK_HACKED, true)
                OX.Later(math.floor(AB.hack_time * 1000), function() CueLoop(victim, HACK_HACKED, false) end)
                Log(string.format("hack: revealed %s for %ss (%d outline component%s)", OX.ClassName(victim), tostring(AB.hack_time),
                    #comps, #comps == 1 and "" or "s"))
            end)
        end
    end
    if AB.debug == 1 and (caught == 0 or AB.hack_debug == 1) then
        local ar, cr, br
        pcall(function() ar = me:GetBaseAimRotation() end)
        pcall(function() local _, pc = MyPawn(); cr = pc:GetControlRotation() end)
        pcall(function() br = me:K2_GetActorRotation() end)
        Log(string.format("hack:   my yaw: aim %s, control %s, body %s, forward used (%.2f, %.2f)",
            tostring(ar and ar.Yaw), tostring(cr and cr.Yaw), tostring(br and br.Yaw), fwd and fwd.X or 0, fwd and fwd.Y or 0))
        -- why nobody: every other character with distance, team, cone and alive state
        local myTeam = TeamOf(me)
        for _, p in ipairs(AllPawns()) do
            if OX.Addr(p) ~= OX.Addr(me) then
                local l = BodyLoc(p)
                if l then
                    local dx, dy = l.X - at.X, l.Y - at.Y
                    local d = math.sqrt(dx * dx + dy * dy + (l.Z - at.Z) ^ 2)
                    local cosA = fwd and ((dx * fwd.X + dy * fwd.Y) / math.max(1, math.sqrt(dx * dx + dy * dy))) or 1
                    local hc = Health(p)
                    Log(string.format("hack:   %s %.0f cm, angle %.0f deg (bearing %.0f), team %s (mine %s), health %s", OX.ClassName(p), d,
                        math.deg(math.acos(math.max(-1, math.min(1, cosA)))), math.deg(dx == 0 and (dy >= 0 and math.pi / 2 or -math.pi / 2) or (math.atan(dy / dx) + (dx < 0 and (dy >= 0 and math.pi or -math.pi) or 0))), tostring(TeamOf(p)), tostring(myTeam), tostring(hc)))
                end
            end
        end
    end
    HackCaught = caught
    -- original: "reveals enemies through walls for you and teammates" - tell teammates' OX who was caught
    if AB.hack_team == 1 and caught > 0 and not visualOnly then
        local names = {}
        for _, e in ipairs(Enemies(me, at, AB.hack_range)) do
            local len = math.max(1, math.sqrt(e.dx * e.dx + e.dy * e.dy))
            local inCone = not fwd or AB.hack_angle >= 180 or (e.dx * fwd.X + e.dy * fwd.Y) / len >= cosLimit
            local vps = OX.Prop(e.pawn, "PlayerState")
            if inCone and OX.Valid(vps) then names[#names + 1] = OX.PSName(vps) end
        end
        local myTeam = TeamOf(me)
        if #names > 0 and myTeam ~= nil and P.HackShare then
            pcall(P.HackShare, string.format("!oxrev %d %d %s", myTeam, math.floor(AB.hack_time), table.concat(names, "|")))
        end
    end
    if AB.debug == 1 then
        Log(string.format("hack: timing ms: setup %.1f, scan effect %.1f, finding targets %.1f",
            (T1 - T0) * 1000, (T2 - T1) * 1000, (os.clock() - T2) * 1000))
    end
    Log(string.format("hack: scan go, %d enemies caught in %d cm / %d deg (%d characters in the match, my team %s)",
        caught, AB.hack_range, AB.hack_angle, LastPawnCount, tostring(TeamOf(me))))
end

-- Sabrask BARRIER WALL, rebuilt by OX: drops a solid wall in front of you that blocks players and
-- shots, then breaks after a while, with the original Sabrask wall create / destroy / timeout cues.
-- Key: Q (wall_key). Spawned on the host and replicated, so everyone in the lobby gets the same wall.
-- Shape: wall_mesh (any static mesh path) scaled to wall_width x wall_height x wall_thick (cm).
local WALL_CREATE = "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_Sabrask_SmartWall_Create"
local WALL_DESTROY = "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_Sabrask_SmartWall_Destroy"
local WALL_TIMEOUT = "/FCT_Sabrask/GameplayAbilities/GameplayCues/GCN_Sabrask_SmartWall_Timeout"
local WallReadyAt = 0
local Walls = {}

P.ObjCache = {}
local function LoadObject(path)
    local hit = P.ObjCache[path]
    if hit == false then return nil end
    if hit and OX.Valid(hit) then return hit end
    local obj
    pcall(function() obj = StaticFindObject(path) end)
    if not OX.Valid(obj) and type(LoadAsset) == "function" then
        pcall(function() obj = LoadAsset(path) end)
        if not OX.Valid(obj) then pcall(function() obj = StaticFindObject(path) end) end
    end
    P.ObjCache[path] = OX.Valid(obj) and obj or false
    return OX.Valid(obj) and obj or nil
end

local function FullPath(p)
    if p:find("%.") then return p end
    return p .. "." .. p:match("([^/]+)$")
end

-- Remove a wall for sure: destroy it; if it is somehow still there, hide it and drop its collision
-- (still replicated, so everyone loses it) and let its life span finish it.
local function KillWall(a)
    if not OX.Valid(a) then return end
    pcall(function() a:K2_DestroyActor() end)
    OX.Later(200, function()
        if OX.Valid(a) and OX.Call(a, "IsActorBeingDestroyed") ~= true then
            pcall(function() a:SetActorHiddenInGame(true) end)
            pcall(function() a:SetActorEnableCollision(false) end)
            pcall(function() a:SetLifeSpan(0.1) end)
            Log("wall: destroy didn't take, hid it and switched its collision off")
        end
    end)
end

local function RemoveWall(w, timedOut)
    if not w or w.gone then return end
    w.gone = true
    if OX.Valid(w.actor) then
        local at = Loc(w.actor)
        if at then PlayCue(w.owner, timedOut and WALL_TIMEOUT or WALL_DESTROY, at) end
        KillWall(w.actor)
        for _, c in ipairs(w.cells or {}) do KillWall(c) end
    end
end

-- Wall look: any actor class (default: the game's own Creative-mode wall) sized to the wall settings.
-- The class is measured once (spawned far below the map, bounds read, removed), then every wall is
-- spawned with the right scale and turn in its spawn transform, which is what clients receive.
local WallShape = {}
local function MeasureActor(me, cls, key)
    if WallShape[key] ~= nil then return WallShape[key] or nil end
    WallShape[key] = false
    local gsl = CDO("/Script/Engine.Default__GameplayStatics", "gsl")
    local base = { X = 0, Y = 0, Z = -200000 }
    local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = base, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local a
    local ok, err = pcall(function()
        a = gsl:BeginDeferredActorSpawnFromClass(me, cls, xf, 1, me, 0)
        gsl:FinishSpawningActor(a, xf, 0)
    end)
    if not ok or not OX.Valid(a) then Log("wall: could not measure " .. key .. ": " .. tostring(err)) return nil end
    local origin, extent = {}, {}
    pcall(function() a:GetActorBounds(false, origin, extent, false) end)
    local l = Loc(a) or base
    pcall(function() a:K2_DestroyActor() end)
    local ex, ey, ez = tonumber(extent.X) or 0, tonumber(extent.Y) or 0, tonumber(extent.Z) or 0
    if ex <= 0 or ey <= 0 or ez <= 0 then Log("wall: " .. key .. " has no size (bounds " .. ex .. "," .. ey .. "," .. ez .. ")") return nil end
    local shape = { ex = ex, ey = ey, ez = ez,
                    ox = (tonumber(origin.X) or l.X) - l.X, oy = (tonumber(origin.Y) or l.Y) - l.Y, oz = (tonumber(origin.Z) or l.Z) - l.Z }
    WallShape[key] = shape
    Log(string.format("wall: %s measures %.0f x %.0f x %.0f cm (centre offset %.0f, %.0f, %.0f)",
        key:match("([^/]+)$"), ex * 2, ey * 2, ez * 2, shape.ox, shape.oy, shape.oz))
    return shape
end

-- Returns the spawned actor, or nil (then the caller uses the plain cube wall).
local SMART_CELLS = {
    "SM_SBK_Barrier_Broken_BarrierWall_cell", "SM_SBK_Barrier_Broken_BarrierWall_cell_001_cell",
    "SM_SBK_Barrier_Broken_BarrierWall_cell_001_cell_001", "SM_SBK_Barrier_Broken_BarrierWall_cell_001_cell_002",
    "SM_SBK_Barrier_Broken_BarrierWall_cell_001_cell_004", "SM_SBK_Barrier_Broken_BarrierWall_cell_002",
    "SM_SBK_Barrier_Broken_BarrierWall_cell_003", "SM_SBK_Barrier_Broken_BarrierWall_cell_004" }
-- returns the list of cell actors (the wall), or nil
local function SmartWallCells(me, centre, yaw)
    local cls = LoadObject("/Script/Engine.StaticMeshActor")
    local gsl = CDO("/Script/Engine.Default__GameplayStatics", "gsl")
    if not cls or not gsl then return nil end
    local r = math.rad(yaw + AB.smart_yaw)
    local pos = { X = centre.X, Y = centre.Y, Z = centre.Z - AB.wall_height / 2 + AB.smart_z }
    local xf = { Rotation = { X = 0, Y = 0, Z = math.sin(r / 2), W = math.cos(r / 2) }, Translation = pos,
                 Scale3D = { X = AB.smart_scale, Y = AB.smart_scale, Z = AB.smart_scale * AB.smart_zscale } }
    local cells = {}
    local mat = AB.smart_material ~= "" and LoadObject(FullPath(AB.smart_material)) or nil
    for _, name in ipairs(SMART_CELLS) do
        local mesh = LoadObject("/FCT_Sabrask/GameplayAbilities/Abilities/BarrierWall/VFX/" .. name .. "." .. name)
        if mesh then
            local a
            local ok = pcall(function()
                a = gsl:BeginDeferredActorSpawnFromClass(me, cls, xf, 1, me, 0)
                local smc = a.StaticMeshComponent
                smc:SetMobility(2)
                smc:SetStaticMesh(mesh)
                if mat then
                    local n = 1
                    pcall(function() n = math.max(1, smc:GetNumMaterials()) end)
                    for i = 0, n - 1 do pcall(function() smc:SetMaterial(i, mat) end) end
                end
                smc:SetCollisionProfileName(FName("BlockAll"), true)
                gsl:FinishSpawningActor(a, xf, 0)
                a:SetReplicates(true)
                a:SetReplicateMovement(true)
                a:SetLifeSpan(AB.wall_time + 0.5)
            end)
            if ok and OX.Valid(a) then cells[#cells + 1] = a end
        end
    end
    if #cells == 0 then return nil end
    local origin, extent = {}, {}
    pcall(function() cells[1]:GetActorBounds(false, origin, extent, false) end)
    Log(string.format("wall: smart wall from %d original cells (first cell bounds %.0f x %.0f x %.0f cm)", #cells,
        (tonumber(extent.X) or 0) * 2, (tonumber(extent.Y) or 0) * 2, (tonumber(extent.Z) or 0) * 2))
    return cells
end

local function ActorWall(me, centre, yaw)
    if not AB.wall_actor or AB.wall_actor == "" then return nil end
    local cls = LoadClass(AB.wall_actor)
    if not cls then return nil end
    local s = MeasureActor(me, cls, AB.wall_actor)
    if not s then return nil end
    -- the thin side of the mesh faces the player; the long side becomes the width
    local thinX = s.ex <= s.ey
    local eW, eT = (thinX and s.ey or s.ex), (thinX and s.ex or s.ey)
    local sW = AB.wall_width / (2 * eW)
    local sT = math.max(0.05, AB.wall_thick / (2 * eT))
    local sZ = AB.wall_height / (2 * s.ez)
    local sx, sy = (thinX and sT or sW), (thinX and sW or sT)
    local turn = yaw + (thinX and 0 or 90)
    local r = math.rad(turn)
    -- put the scaled, turned bounds centre exactly on the wanted centre
    local ox, oy, oz = s.ox * sx, s.oy * sy, s.oz * sZ
    local wx, wy = ox * math.cos(r) - oy * math.sin(r), ox * math.sin(r) + oy * math.cos(r)
    local pos = { X = centre.X - wx, Y = centre.Y - wy, Z = centre.Z - oz }
    local gsl = CDO("/Script/Engine.Default__GameplayStatics", "gsl")
    local xf = { Rotation = { X = 0, Y = 0, Z = math.sin(r / 2), W = math.cos(r / 2) }, Translation = pos,
                 Scale3D = { X = sx, Y = sy, Z = sZ } }
    local actor
    local ok, err = pcall(function()
        actor = gsl:BeginDeferredActorSpawnFromClass(me, cls, xf, 1, me, 0)
        gsl:FinishSpawningActor(actor, xf, 0)
        actor:SetReplicates(true)
        actor:SetReplicateMovement(true)
    end)
    if not ok or not OX.Valid(actor) then Log("wall: " .. AB.wall_actor .. " spawn failed (" .. tostring(err) .. "), using the cube") return nil end
    return actor
end

-- Backup timer: walls past their time go even if their own timer was lost (a mod reload drops timers).
OX.GameLoop(1000, function()
    local now = os.clock()
    for _, w in ipairs(Walls) do
        if not w.gone and w.expires and now >= w.expires then RemoveWall(w, true) end
    end
end)
-- My wall that is up right now: seconds left, or nil.
local function MyWallLeft()
    local now, best = os.clock(), nil
    for _, w in ipairs(Walls) do
        if not w.gone and w.mine and w.expires and OX.Valid(w.actor) then
            local left = w.expires - now
            if left > 0 and (not best or left > best) then best = left end
        end
    end
    return best
end
-- On load: walls a previous copy of this mod spawned (owned by a character; the map's own walls
-- have no owner) lost their timers, so they go now.
OX.Later(3000, function()
    local n = 0
    for _, cls in ipairs({ "BP_SMSSLCreativeWallA4x4_C", "StaticMeshActor" }) do
        pcall(function()
            for _, a in ipairs(FindAllOf(cls) or {}) do
                if OX.Valid(a) and not OX.IsCDO(a) then
                    local owner = OX.Call(a, "GetOwner")
                    local tagged = false
                    pcall(function() tagged = a:ActorHasTag(FName("OXWall")) end)
                    local isWall = OX.ClassName(a):find("CreativeWall") ~= nil
                    if tagged or (OX.Valid(owner) and (isWall or OX.ClassName(owner):find("Character"))) then
                        local mine = false
                        for _, w in ipairs(Walls) do if OX.Addr(w.actor) == OX.Addr(a) then mine = true end end
                        if not mine then KillWall(a); n = n + 1 end
                    end
                end
            end
        end)
    end
    if n > 0 then Log("wall: removed " .. n .. " leftover wall(s) from before the reload") end
end)

local function BarrierWall()
    LoadAbilitySettings()
    if not AbilitiesAllowed("wall") then return end
    local me = MyPawn()
    if not me then return end
    if not (OX.IsHost() or OX.Call(me, "HasAuthority") == true) then
        Log("wall: abilities run on the host; join an OX-hosted Factions lobby") return
    end
    local now = os.clock()
    if now < WallReadyAt then
        if now - (CooldownLogAt.wall or -99) > 2 then CooldownLogAt.wall = now; Log(string.format("wall: cooldown %.1fs", WallReadyAt - now)) end
        return
    end
    local gsl = CDO("/Script/Engine.Default__GameplayStatics", "gsl")
    local cls = LoadObject("/Script/Engine.StaticMeshActor")
    local mesh = LoadObject(FullPath(AB.wall_mesh))
    if not gsl or not cls or not mesh then
        Log("wall: missing " .. (not gsl and "GameplayStatics " or "") .. (not cls and "StaticMeshActor " or "") .. (not mesh and ("mesh " .. AB.wall_mesh) or ""))
        return
    end
    WallReadyAt = now + AB.wall_cooldown * P.Factor("wall")

    -- place it wall_distance in front of you, standing on the floor, facing you
    local at = Loc(me)
    local yaw = 0
    pcall(function() yaw = me:K2_GetActorRotation().Yaw end)
    local r = math.rad(yaw)
    local fx, fy = math.cos(r), math.sin(r)
    local feet = at.Z - (AB.wall_feet or 90)
    local pos = { X = at.X + fx * AB.wall_distance, Y = at.Y + fy * AB.wall_distance, Z = feet + AB.wall_height / 2 }
    local half = r / 2
    local mb = AB.wall_mesh_size
    local xf = {
        Rotation = { X = 0, Y = 0, Z = math.sin(half), W = math.cos(half) },
        Translation = pos,
        Scale3D = { X = AB.wall_thick / mb, Y = AB.wall_width / mb, Z = AB.wall_height / mb },
    }
    local cells = (AB.wall_style == "smart") and SmartWallCells(me, pos, yaw) or nil
    local actor = cells and cells[1] or ActorWall(me, pos, yaw)
    local ok, err = true, nil
    if not actor then ok, err = pcall(function()
        actor = gsl:BeginDeferredActorSpawnFromClass(me, cls, xf, 1, me, 0)
        local smc = actor.StaticMeshComponent
        smc:SetMobility(2)
        smc:SetStaticMesh(mesh)
        smc:SetCollisionProfileName(FName("BlockAll"), true)
        if AB.wall_material ~= "" then
            local mat = LoadObject(FullPath(AB.wall_material))
            if mat then smc:SetMaterial(0, mat) end
        end
        gsl:FinishSpawningActor(actor, xf, 0)
        actor:SetReplicates(true)
        actor:SetReplicateMovement(true)
    end) end
    if not ok or not OX.Valid(actor) then Log("wall: spawn failed " .. tostring(err)) return end
    pcall(function() actor:SetLifeSpan(AB.wall_time + 0.5) end)       -- the engine removes it even if this mod reloads
    pcall(function() actor.Tags:Add(FName("OXWall")) end)
    local w = { actor = actor, owner = me, expires = os.clock() + AB.wall_time, mine = Caster == nil, cells = cells }
    table.insert(Walls, w)
    PlayCue(me, WALL_CREATE, pos)
    Log(string.format("wall: up for %ds, %dx%d cm, %d cm in front (%s)", AB.wall_time, AB.wall_width, AB.wall_height, AB.wall_distance, OX.ClassName(actor)))
    OX.Later(math.floor(AB.wall_time * 1000), function() RemoveWall(w, true) end)
    -- only wall_max walls at once: the oldest goes
    local live = {}
    for _, x in ipairs(Walls) do if not x.gone then live[#live + 1] = x end end
    while #live > AB.wall_max do RemoveWall(table.remove(live, 1), false) end
    Walls = live
end

-- What the Sabrask files still hold for the wall: static meshes + materials (to pick a better look)
-- and the original stat table rows. Writes OXFactions\wall_probe.txt.
function D.WallProbe()
    local helpers = CDO("/Script/AssetRegistry.Default__AssetRegistryHelpers", "arh")
    local reg
    if helpers then pcall(function() reg = helpers:GetAssetRegistry() end) end
    if type(reg) == "table" then for _, v in pairs(reg) do if OX.Valid(v) then reg = v break end end end
    local L = { "# wall probe " .. os.date("%H:%M:%S") }
    if OX.Valid(reg) then
        for _, root in ipairs({ "/FCT_Sabrask", "/Engine/BasicShapes" }) do
            local out = {}
            pcall(function() reg:GetAssetsByPath(FName(root), out, true, false) end)
            for _, a in ipairs(out) do
                local item = (type(a) == "userdata" and a.get) and a:get() or a
                local cls, pkg = "?", "?"
                pcall(function() cls = OX.Str(item.AssetClassPath.AssetName) end)
                pcall(function() pkg = OX.Str(item.PackageName) end)
                if cls == "StaticMesh" or cls:find("Material") then L[#L + 1] = cls .. "  " .. pkg end
            end
        end
    end
    local dtl = CDO("/Script/Engine.Default__DataTableFunctionLibrary", "dtl")
    for _, ct in ipairs({ "/FCT_Sabrask/Data/Abilities/CT_Ability_Sabrask_BarrierWall",
                          "/FCT_Sabrask/Data/Equipment/CT_Equipment_Sabrask_BarrierWall" }) do
        local t = LoadObject(FullPath(ct))
        L[#L + 1] = "table " .. ct .. (t and " loaded" or " NOT loaded")
        if t and dtl then
            for _, row in ipairs({ "Duration", "Health", "MaxHealth", "Width", "Height", "Length", "Cooldown", "Charges",
                                   "Lifetime", "LifeSpan", "Range", "Distance", "Size", "Scale" }) do
                local res, val = {}, {}
                pcall(function() dtl:EvaluateCurveTableRow(t, FName(row), 1.0, res, val, "OX") end)
                local v = val.OutXY or val[1]
                if v ~= nil then L[#L + 1] = "  " .. row .. " = " .. tostring(v) .. " (result " .. tostring(res.OutResult or res[1]) .. ")" end
            end
        end
    end
    local f = io.open(MOD_DIR .. "wall_probe.txt", "w")
    if f then f:write(table.concat(L, NL) .. NL); f:close() end
    Log("wall probe: " .. (#L - 1) .. " lines -> wall_probe.txt")
end

-- ============================================================ EQUIPMENT (rebuilt by OX)
-- The faction equipment items were deleted from the game; these are OX rebuilds. Each grenade is a
-- small physics ball the host throws from the player's aim (replicated, so everyone sees it fly),
-- then on its fuse:
--   FRAG  (Sabrask)  explosion: damage + knockback to enemies in range, falling off with distance
--   SMOKE (Sabrask)  a smoke cloud (the game's Creative smoke actor) for smoke_time seconds
--   HEAL  (Meridian) heals you and teammates in range
--   STIM  (Aeros)    instant self heal, no throw
-- Numbers and keys: OXFactions\abilities.txt. Paths to effects are settings too, so a better-looking
-- effect can be swapped in without code.
local EQUIP_DEFAULTS = {
    frag_key = "G", frag_sticky = 1, sticky_reach = 130, frag_damage = 90, frag_radius = 450, frag_fuse = 2.2, frag_cooldown = 12, frag_knock = 450,
    smoke_key = "T", smoke_time = 12, smoke_fuse = 1.5, smoke_scale = 4, smoke_count = 5, smoke_radius = 220, smoke_size = 450, smoke_shade = 0.82, smoke_style = "wall", smoke_wall_clouds = 5, smoke_wall_width = 1200, smoke_density = 8, smoke_puffs = 24, smoke_refresh = 3, smoke_fx_scale = 3, smoke_cooldown = 20,
    heal_key = "Y", heal_amount = 50, heal_radius = 400, heal_fuse = 1.2, heal_cooldown = 20,
    stim_key = "U", stim_amount = 40, stim_cooldown = 15,
    throw_speed = 1500, throw_up = 250, grenade_drag = 1.2, grenade_size = 14, grenade_mesh = "/Engine/BasicShapes/Sphere",
    heal_ge = "/Game/GameplayAbilities/GameplayEffects/Healing/GE_Healing", heal_tag = "SetByCaller.Healing",
    explode_cue = "/Game/GameplayAbilities/GameplayCues/GCN_Explosion_Canister_EMP",
    explode_fx = "/Game/VFX/NiagaraSystems/EMP/NS_EMPGrenade_Explosion",
    smoke_actor = "/Game/Creative/Asset_Library/Effects/VFX/Fire_Smoke/BP_NSCreativeSmoke01",
    smoke_fx = "/Game/VFX/NiagaraSystems/Smoke/NS_RisingGroundSmoke_01",
    heal_actor = "/Game/Creative/Asset_Library/Effects/VFX/Fire_Smoke/BP_NSCreativeSparksSmall01",
    heal_cue = "/Game/GameplayAbilities/GameplayCues/GCNL_HealthRegen",
}
for k, v in pairs(EQUIP_DEFAULTS) do if AB[k] == nil then AB[k] = v end end
LoadAbilitySettings()

-- cooldowns per player: "@me" for this PC's player, the chat name for players the host runs it for
local EquipReady = {}
local function EquipCooldown(kind)
    local who = Caster and Caster.name or "@me"
    local t = EquipReady[who] or {}
    EquipReady[who] = t
    local now = os.clock()
    if now < (t[kind] or 0) then
        if now - (CooldownLogAt[kind] or -99) > 2 then
            CooldownLogAt[kind] = now
            Log(string.format("%s: cooldown %.1fs", kind, t[kind] - now))
        end
        return false
    end
    t[kind] = now + (tonumber(AB[kind .. "_cooldown"]) or 10) * P.Factor(kind)
    return true
end
local function MyEquipReady(kind) local t = EquipReady["@me"]; return t and t[kind] or 0 end

local function AimDir(me, pc)
    local rot
    pcall(function() rot = me:GetBaseAimRotation() end)
    if not rot and OX.Valid(pc) then pcall(function() rot = pc:GetControlRotation() end) end
    if not rot then pcall(function() rot = me:K2_GetActorRotation() end) end
    local p, y = math.rad(rot and rot.Pitch or 0), math.rad(rot and rot.Yaw or 0)
    return { X = math.cos(p) * math.cos(y), Y = math.cos(p) * math.sin(y), Z = math.sin(p) }
end

-- Spawn any actor class on the host, replicated. Returns the actor or nil, reason.
local function SpawnActor(me, cls, pos, scale, setup)
    local gsl = CDO("/Script/Engine.Default__GameplayStatics", "gsl")
    if not gsl or not cls then return nil, "missing GameplayStatics or class" end
    local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = pos, Scale3D = { X = scale, Y = scale, Z = scale } }
    local actor
    local ok, err = pcall(function()
        actor = gsl:BeginDeferredActorSpawnFromClass(me, cls, xf, 1, me, 0)
        if setup then setup(actor) end
        gsl:FinishSpawningActor(actor, xf, 0)
        actor:SetReplicates(true)
        actor:SetReplicateMovement(true)
    end)
    if not ok or not OX.Valid(actor) then return nil, tostring(err) end
    return actor
end

local function Destroy(a) if OX.Valid(a) then pcall(function() a:K2_DestroyActor() end) end end

local FxCache = {}
local function SpawnFx(path, at, scale)
    if not path or path == "" then return false end
    local nfl = CDO("/Script/Niagara.Default__NiagaraFunctionLibrary", "nfl")
    local sys = FxCache[path] or LoadObject(FullPath(path))
    FxCache[path] = sys
    local me = MyPawn()
    if not nfl or not sys or not me then return false end
    local s = scale or 1
    return pcall(function()
        nfl:SpawnSystemAtLocation(me, sys, at, { Pitch = 0, Yaw = 0, Roll = 0 }, { X = s, Y = s, Z = s }, true, true, 0, false)
    end)
end

-- Throw a grenade ball from the player's eyes along their aim. Calls onFuse(me, at) after fuse seconds.
local function Throw(kind, fuse, onFuse, sticky)
    local me, pc = MyPawn()
    if not me then return end
    local cls = LoadObject("/Script/Engine.StaticMeshActor")
    local mesh = LoadObject(FullPath(AB.grenade_mesh))
    local at = Loc(me)
    if not cls or not mesh or not at then Log(kind .. ": missing StaticMeshActor or mesh " .. tostring(AB.grenade_mesh)) return end
    local dir = AimDir(me, pc)
    local start = { X = at.X + dir.X * 90, Y = at.Y + dir.Y * 90, Z = at.Z + 60 + dir.Z * 90 }
    local ball, err = SpawnActor(me, cls, start, AB.grenade_size / 100, function(a)
        local smc = a.StaticMeshComponent
        smc:SetMobility(2)
        smc:SetStaticMesh(mesh)
    end)
    if not ball then Log(kind .. ": throw failed " .. tostring(err)) return end
    pcall(function()
        local smc = ball.StaticMeshComponent
        smc:SetCollisionProfileName(FName("PhysicsActor"), true)
        pcall(function() smc:IgnoreActorWhenMoving(me, true) end)
        smc:SetSimulatePhysics(true)
        pcall(function() smc:SetLinearDamping(AB.grenade_drag) end)       -- stops it rolling forever
        pcall(function() smc:SetAngularDamping(2.0) end)
        local v = { X = dir.X * AB.throw_speed, Y = dir.Y * AB.throw_speed, Z = dir.Z * AB.throw_speed + AB.throw_up }
        smc:SetPhysicsLinearVelocity(v, false, FName("None"))
    end)
    local who = Caster and Caster.name or "me"
    Log(string.format("%s: thrown by %s (fuse %.1fs)%s", kind, who, fuse, sticky and " [sticky]" or ""))
    -- sticky (Sabrask's original equipment): on the first impact it stops dead, or sticks to the player it hit
    if sticky then
        local t0, lastSpeed, stuck = os.clock(), nil, false
        local function watch()
            if stuck or not OX.Valid(ball) or os.clock() - t0 > fuse then return end
            local speed
            pcall(function()
                local v = ball.StaticMeshComponent:GetPhysicsLinearVelocity(FName("None"))
                speed = math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
            end)
            if speed and lastSpeed and os.clock() - t0 > 0.1 and (speed < lastSpeed * 0.55 or speed < 120) then
                stuck = true
                local at2 = Loc(ball)
                local target, best = nil, AB.sticky_reach
                for _, p2 in ipairs(AllPawns()) do
                    if OX.Addr(p2) ~= OX.Addr(me) then
                        local l2 = BodyLoc(p2)
                        if l2 and at2 then
                            local d2 = math.sqrt((l2.X - at2.X) ^ 2 + (l2.Y - at2.Y) ^ 2 + (l2.Z - at2.Z) ^ 2)
                            if d2 < best then best, target = d2, p2 end
                        end
                    end
                end
                pcall(function() ball.StaticMeshComponent:SetSimulatePhysics(false) end)
                pcall(function() ball.StaticMeshComponent:SetCollisionEnabled(0) end)
                if target then
                    pcall(function() ball:K2_AttachToActor(target, FName("None"), 1, 1, 1, false) end)
                    Log(kind .. ": stuck to " .. OX.ClassName(target))
                else
                    Log(kind .. ": stuck to a surface")
                end
                return
            end
            lastSpeed = speed or lastSpeed
            OX.Later(40, watch)
        end
        OX.Later(40, watch)
    end
    OX.Later(math.floor(fuse * 1000), function()
        local where = (OX.Valid(ball) and Loc(ball)) or start
        Destroy(ball)
        if not OX.Valid(me) then return end
        local ok, e = pcall(onFuse, me, where)
        if not ok then Log(kind .. ": error " .. tostring(e)) end
    end)
end

local function EquipStart(kind)
    LoadAbilitySettings()
    if not AbilitiesAllowed(kind) then return false end
    local me = MyPawn()
    if not me then return false end
    if not (OX.IsHost() or OX.Call(me, "HasAuthority") == true) then
        Log(kind .. ": equipment runs on the host; join an OX-hosted Factions lobby") return false
    end
    return EquipCooldown(kind)
end

local function FragGrenade()
    if not EquipStart("frag") then return end
    Throw("frag", AB.frag_fuse, function(me, at)
        PlayCue(me, AB.explode_cue, at)
        SpawnFx(AB.explode_fx, at, 1.5)
        local hits = {}
        for _, e in ipairs(Enemies(me, at, AB.frag_radius)) do
            local d = math.max(1, e.dist)
            local dmg = math.floor(AB.frag_damage * (1 - 0.6 * math.min(1, d / AB.frag_radius)))
            local before = Health(e.pawn)
            local ok = DamageActor(me, e.pawn, dmg)
            Launch(e.pawn, e.dx / d * AB.frag_knock, e.dy / d * AB.frag_knock, 250, false, false)
            local after = Health(e.pawn)
            hits[#hits + 1] = string.format("%s %d dmg %s (%s->%s)", OX.ClassName(e.pawn), dmg, ok and "ok" or "FAILED",
                tostring(before), tostring(after))
        end
        local near = 1e9
        for _, e in ipairs(Enemies(me, at, 1e7)) do near = math.min(near, e.dist) end
        local from = Loc(me)
        local thrown = from and math.sqrt((at.X - from.X) ^ 2 + (at.Y - from.Y) ^ 2) or -1
        Log(string.format("frag: boom %.0f cm from you, nearest target %.0f cm away, %d hit%s %s", thrown, near, #hits,
            #hits == 1 and "" or "s", table.concat(hits, "; ")))
    end, AB.frag_sticky == 1)
end

-- One smoke puff: an engine sphere, no collision, light smoke grey, removed by the engine itself.
local function SmokePuff(me, pos, scale, seconds)
    local cls = LoadObject("/Script/Engine.StaticMeshActor")
    local mesh = LoadObject(FullPath("/Engine/BasicShapes/Sphere"))
    if not cls or not mesh then return nil end
    local ball = SpawnActor(me, cls, pos, scale, function(a)
        local smc = a.StaticMeshComponent
        smc:SetMobility(2)
        smc:SetStaticMesh(mesh)
    end)
    if not ball then return nil end
    pcall(function()
        local smc = ball.StaticMeshComponent
        smc:SetCollisionEnabled(0)
        smc:SetCastShadow(false)
        local mat = LoadObject(FullPath("/Engine/BasicShapes/BasicShapeMaterial"))
        local mid = smc:CreateDynamicMaterialInstance(0, mat, FName("OXSmoke"))
        if OX.Valid(mid) then
            mid:SetVectorParameterValue(FName("Color"), { R = AB.smoke_shade, G = AB.smoke_shade, B = AB.smoke_shade * 1.04, A = 1 })
        end
    end)
    pcall(function() ball:SetLifeSpan(seconds + 0.5) end)
    return ball
end

-- Volumetric smoke: the engine's Local Fog Volume (a soft fog sphere), dense enough to hide in.
local function FogCloud(me, at)
    local cls = LoadObject("/Script/Engine.LocalFogVolume")
    if not cls then return nil, "no LocalFogVolume class" end
    local sc = AB.smoke_size / 1000                     -- fog volume: scale 1 = 10 m across
    local fog, err = SpawnActor(me, cls, { X = at.X, Y = at.Y, Z = at.Z + AB.smoke_size * 0.3 }, sc, function(a)
        local c = a.LocalFogVolumeVolume
        pcall(function() c.RadialFogExtinction = AB.smoke_density end)
        pcall(function() c.HeightFogExtinction = 0 end)
        pcall(function() c.FogAlbedo = { R = AB.smoke_shade, G = AB.smoke_shade, B = AB.smoke_shade, A = 1 } end)
        pcall(function() c.FogPhaseG = 0.2 end)
    end)
    if not fog then return nil, err end
    pcall(function()
        local c = fog.LocalFogVolumeVolume
        c:SetRadialFogExtinction(AB.smoke_density)
        c:SetHeightFogExtinction(0)
        c:SetFogAlbedo({ R = AB.smoke_shade, G = AB.smoke_shade, B = AB.smoke_shade, A = 1 })
    end)
    pcall(function() fog:SetLifeSpan(AB.smoke_time + 0.5) end)
    return fog
end

-- Puff cloud: lots of the game's rising-smoke emitters packed into a volume, refreshed every few
-- seconds so it stays thick. Effects are per screen, so every OX player draws it (host tells them).
local function PuffCloud(at, seconds)
    local nfl = CDO("/Script/Niagara.Default__NiagaraFunctionLibrary", "nfl")
    local sys = LoadObject(FullPath(AB.smoke_fx))
    local me = MyPawn()
    if not nfl or not sys or not me then return false end
    local comps = {}
    local function burst()
        for _ = 1, math.floor(AB.smoke_puffs) do
            local a, r = math.random() * math.pi * 2, math.sqrt(math.random()) * AB.smoke_size * 0.5
            local pos = { X = at.X + math.cos(a) * r, Y = at.Y + math.sin(a) * r, Z = at.Z + math.random() * AB.smoke_size * 0.55 }
            pcall(function()
                local c = nfl:SpawnSystemAtLocation(me, sys, pos, { Pitch = 0, Yaw = 0, Roll = 0 },
                    { X = AB.smoke_fx_scale, Y = AB.smoke_fx_scale, Z = AB.smoke_fx_scale }, true, true, 0, false)
                if OX.Valid(c) then comps[#comps + 1] = c end
            end)
        end
    end
    local untilT = os.clock() + seconds
    local function tick()
        if os.clock() >= untilT then return end
        burst()
        OX.Later(math.floor(AB.smoke_refresh * 1000), tick)
    end
    tick()
    OX.Later(math.floor(seconds * 1000) + 200, function()
        for _, c in ipairs(comps) do if OX.Valid(c) then pcall(function() c:Deactivate() end) end end
    end)
    return true
end

-- Bangalore-style smoke wall: a line of overlapping solid smoke clouds across the throw direction.
local function SmokeWall(me, at)
    local from = Loc(me) or at
    local dx, dy = at.X - from.X, at.Y - from.Y
    local len = math.max(1, math.sqrt(dx * dx + dy * dy))
    local sx, sy = -dy / len, dx / len                  -- across the lane
    local n = math.max(2, math.floor(AB.smoke_wall_clouds))
    local width = AB.smoke_wall_width
    local size = AB.smoke_size / 100
    local puffs = {}
    for i = 1, n do
        local t = (i - 1) / (n - 1) - 0.5
        local cx, cy = at.X + sx * width * t, at.Y + sy * width * t
        -- each cloud: a big low ball plus a smaller one on top, slightly jittered
        for k = 1, 2 do
            local sc = size * (k == 1 and (0.9 + math.random() * 0.2) or (0.6 + math.random() * 0.2))
            local jx, jy = (math.random() - 0.5) * 120, (math.random() - 0.5) * 120
            local z = at.Z + (k == 1 and sc * 100 * 0.35 or sc * 100 * 0.95)
            local b = SmokePuff(me, { X = cx + jx, Y = cy + jy, Z = z }, sc, AB.smoke_time)
            if b then puffs[#puffs + 1] = b end
        end
    end
    -- a few slow puffs drifting off the top, no sparkle spam
    for i = 1, 3 do
        local t = (i - 2) * 0.4
        SpawnFx("/Game/VFX/NiagaraSystems/Smoke/NS_RisingGroundSmoke_01",
            { X = at.X + sx * width * t, Y = at.Y + sy * width * t, Z = at.Z + size * 100 }, 2)
    end
    Log(string.format("smoke: wall of %d clouds (%d pieces), %d m wide, up for %ds", n, #puffs, math.floor(width / 100), AB.smoke_time))
    OX.Later(math.floor(AB.smoke_time * 1000), function() for _, b in ipairs(puffs) do KillWall(b) end end)
end

local function SmokeCloud(me, at)
    if AB.smoke_style == "wall" then SmokeWall(me, at) return end
    if AB.smoke_style == "puffs" then
        PuffCloud(at, AB.smoke_time)
        if OX.IsHost() and OX.SayRaw then
            pcall(OX.SayRaw, string.format("!oxfx smoke %d %d %d %d", math.floor(at.X), math.floor(at.Y), math.floor(at.Z), math.floor(AB.smoke_time)))
        end
        Log(string.format("smoke: puff cloud up for %ds (%d emitters every %ss)", AB.smoke_time, AB.smoke_puffs, tostring(AB.smoke_refresh)))
        return
    end
    if AB.smoke_style == "fog" then
        local fog, err = FogCloud(me, at)
        if fog then
            SpawnFx("/Game/VFX/NiagaraSystems/Smoke/NS_RisingGroundSmoke_01", at, 3)
            Log(string.format("smoke: fog cloud up for %ds (%d cm, density %s)", AB.smoke_time, AB.smoke_size, tostring(AB.smoke_density)))
            OX.Later(math.floor(AB.smoke_time * 1000), function() KillWall(fog) end)
            return
        end
        Log("smoke: fog volume failed (" .. tostring(err) .. "), using puffs")
    end
        -- a puffy cloud: overlapping spheres of different sizes around the landing point
        local puffs = {}
        local n = math.max(1, math.floor(AB.smoke_count))
        local base = AB.smoke_size / 100                      -- sphere mesh is 100 cm across
        for i = 1, n do
            local ang = (i - 1) / n * math.pi * 2 + math.random() * 0.6
            local dist = (i == 1) and 0 or AB.smoke_radius * (0.5 + math.random() * 0.5)
            local sc = base * ((i == 1) and 1.0 or (0.65 + math.random() * 0.3))
            local pos = { X = at.X + math.cos(ang) * dist, Y = at.Y + math.sin(ang) * dist,
                          Z = at.Z + sc * 100 * 0.35 + math.random() * 60 }
            local b = SmokePuff(me, pos, sc, AB.smoke_time)
            if b then puffs[#puffs + 1] = b end
        end
        -- rising smoke on top so it looks alive (this screen)
        SpawnFx("/Game/VFX/NiagaraSystems/Smoke/NS_RisingGroundSmoke_01", at, 3)
        Log(string.format("smoke: cloud of %d puffs up for %ds", #puffs, AB.smoke_time))
        OX.Later(math.floor(AB.smoke_time * 1000), function()
            for _, b in ipairs(puffs) do KillWall(b) end
        end)
end

local function SmokeGrenade()
    if not EquipStart("smoke") then return end
    Throw("smoke", AB.smoke_fuse, SmokeCloud)
end

local function Allies(me, at, radius)
    local out = {}
    local myTeam = TeamOf(me)
    for _, p in ipairs(AllPawns()) do
        local l = BodyLoc(p)
        if l then
            local dx, dy, dz = l.X - at.X, l.Y - at.Y, l.Z - at.Z
            local d = math.sqrt(dx * dx + dy * dy + dz * dz)
            local team = TeamOf(p)
            local mate = OX.Addr(p) == OX.Addr(me) or (myTeam ~= nil and team == myTeam and team ~= -1)
            if mate and d <= radius then out[#out + 1] = p end
        end
    end
    return out
end

local function HealPawn(src, p, amount)
    local before = Health(p)
    local ok, err = HealActor(p, amount)
    CueLoop(p, AB.heal_cue, true)
    OX.Later(1500, function() if OX.Valid(p) then CueLoop(p, AB.heal_cue, false) end end)
    return string.format("%s %s->%s%s", OX.ClassName(p), tostring(before), tostring(Health(p)), ok and "" or (" FAILED " .. tostring(err)))
end

local function HealGrenade()
    if not EquipStart("heal") then return end
    Throw("heal", AB.heal_fuse, function(me, at)
        local cls = LoadClass(AB.heal_actor)
        local fx = cls and SpawnActor(me, cls, at, 2)
        if fx then OX.Later(2500, function() Destroy(fx) end) end
        local list = {}
        for _, p in ipairs(Allies(me, at, AB.heal_radius)) do list[#list + 1] = HealPawn(me, p, AB.heal_amount) end
        Log(string.format("heal: %d healed: %s", #list, table.concat(list, "; ")))
    end)
end

local function StimShot()
    if not EquipStart("stim") then return end
    local me = MyPawn()
    Log("stim: " .. HealPawn(me, me, AB.stim_amount))
end

local K = {}        -- class mode state (one local: the file is at the 200-local limit)
-- ============================================================ K.CLASSES (faction select)
-- Each player picks a faction; only that faction's kit works. Kits follow the original stat tables:
-- Sabrask = Barrier Wall (+ Ground Slam) with Frag/Smoke, Meridian = Wall Hack with Heal grenade,
-- Aeros = Adrenaline Rush with Stim. class_key (F8) cycles the class; the pick is saved in class.txt and
-- sent to the host ("!oxclass <name>"), who only runs abilities that belong to the sender's class.
K.CLASS_ORDER = { "sabrask", "meridian", "aeros" }
K.CLASSES = {
    sabrask = { name = "SABRASK", kit = { wall = true, slam = true, frag = true, smoke = true }, ability = "wall", equip = "frag", extra = { "slam", "smoke" },
                emblem = "/FCT_Sabrask/UI/Textures/T_UI_Icon_Sabrask_Emblem_Small", logo = "/FCT_Sabrask/UI/Textures/T_UI_Icon_Sabrask_Text",
                color = { R = 0.95, G = 0.42, B = 0.18, A = 1 }, line = "SMART WALL   |   FORTITUDE   |   FRAG  /  SMOKE",
                lore = "To honor their Martian homeland, Sabrask Aces defend their teams with strength and explosive force.",
                ab = { name = "SMART WALL", desc = "Transparent barrier wall that you can shoot through but enemy team cannot.", icon = "/FCT_Sabrask/UI/Textures/T_UI_Icon_Sabrask_Emblem_Small" },
                passive = { name = "FORTITUDE", desc = "Equipment recharges faster for you and your teammates.", icon = "/Game/UI/HUD/Health/Armor/T_UI_Icon_Armor" } },
    meridian = { name = "MERIDIAN", kit = { hack = true, heal = true }, ability = "hack", equip = "heal", extra = {},
                 emblem = "/FCT_Meridian/UI/Textures/T_UI_Icon_Meridian_Emblem_Small", logo = "/FCT_Meridian/UI/Textures/T_UI_Icon_Meridian_Text",
                 color = { R = 0.62, G = 0.50, B = 1.0, A = 1 }, line = "HYPERSIGHT   |   WELLNESS   |   HEAL GRENADE",
                 lore = "Meridian Aces support their teams with healing technology, energy-based weaponry, and even the power to manipulate time.",
                 ab = { name = "HYPERSIGHT", desc = "Briefly reveals enemies through walls for you and teammates.", icon = "/FCT_Meridian/GameplayAbilities/Abilities/WallHack/UI/Textures/T_UI_Icon_Ability_Hypersight_Meridian" },
                 passive = { name = "WELLNESS", desc = "Faster health regeneration for you and your teammates.", icon = "/Game/UI/HUD/Icons/T_UI_Cross" } },
    aeros = { name = "AEROS", kit = { rush = true, stim = true }, ability = "rush", equip = "stim", extra = {},
              emblem = "/FCT_Aeros/UI/Textures/T_UI_Icon_Aeros_Emblem_Small", logo = "/FCT_Aeros/UI/Textures/T_UI_Icon_Aeros_Text",
              color = { R = 1.0, G = 0.35, B = 0.50, A = 1 }, line = "RUSH   |   TASKMASTER   |   STIM SHOT",
              lore = "Fast and agile, Aeros Aces use their master portal skills to control any arena.",
              ab = { name = "RUSH", desc = "Speed boost to movement, reload, and regen delay.", icon = "/Game/UI/HUD/Crosshair/T_UI_Icon_Sprint" },
              passive = { name = "TASKMASTER", desc = "Faster ability cooldown for you and your teammates.", icon = "/Game/UI/HUD/Indicators/Incoming/T_UI_Icon_HourGlass_Exterior" } },
}
K.KEY_TO_ABILITY = { wall_key = "wall", slam_key = "slam", rush_key = "rush", hack_key = "hack",
                         frag_key = "frag", smoke_key = "smoke", heal_key = "heal", stim_key = "stim" }
K.PlayerClass = {}       -- host: chat name -> class id

function K.ReadMyClass()
    local f = io.open(MOD_DIR .. "class.txt", "r")
    if f then
        local v = OX.Lower(OX.Trim(f:read("*l") or ""))
        f:close()
        if K.CLASSES[v] then return v end
    end
    return "sabrask"
end
K.MyClass = K.ReadMyClass()

function K.ClassAllows(class, ability)
    if AB.classes ~= 1 then return true end
    local c = K.CLASSES[class or ""]
    if not c then return true end           -- unknown class (older OX): don't block
    return c.kit[ability] == true
end
P.ClassOf = function(ps)
    local mine = OX.LocalPS()
    if mine and OX.Addr(ps) == OX.Addr(mine) then return K.MyClass end
    return K.PlayerClass[OX.PSName(ps)]
end
-- Wellness (Meridian on the team): faster health regen, host side, refreshed every 2 s
P.RegenBase = {}
OX.GameLoop(2000, function()
    -- 2027-01-02 (a host's log: 19 hitches of 8-16 ms here with Factions OFF): only with Factions on; switched off = one more pass puts it back.
    -- It also wrote the normal regen back every 2 s, against Super Vampire's boost.
    if AB.classes ~= 1 or AB.factions ~= 1 and not P.RegenOn or not OX.IsHost() or not MatchLive() then return end
    P.RegenOn = AB.factions == 1
    local teams = {}
    for _, ps in ipairs(OX.PlayerStates()) do
        local ok, t = pcall(OX.PSTeam, ps)
        if ok and t ~= nil and P.ClassOf(ps) == "meridian" then teams[t] = true end
    end
    for _, ps in ipairs(OX.PlayerStates()) do
        local pawn = OX.Prop(ps, "PawnPrivate")
        local set = OX.Valid(pawn) and HealthSet(pawn)
        if set then
            local a = OX.Addr(set)
            local cur = AttrGet(set, "HealthRegenRate")
            if cur then
                local ok, t = pcall(OX.PSTeam, ps)
                local want = P.RegenOn and ok and teams[t]
                if not P.RegenBase[a] then P.RegenBase[a] = cur end
                local target = want and P.RegenBase[a] * AB.wellness or P.RegenBase[a]
                if math.abs(cur - target) > 0.001 then AttrSet(set, "HealthRegenRate", target) end
            end
        end
    end
end)

function K.MyClassAllows(ability) return K.ClassAllows(K.MyClass, ability) end

K.ClassSentAt = -99
function K.AnnounceClass(force)
    if AB.classes ~= 1 then return end
    if OX.IsHost() then return end
    local gs = OX.GetGameState()
    if K.OXHostGS ~= (gs and OX.Addr(gs)) then return end      -- only to an OX host
    local now = os.clock()
    if not force and now - K.ClassSentAt < 20 then return end
    K.ClassSentAt = now
    if K.SendChatRef then
        local ok = K.SendChatRef("!oxclass " .. K.MyClass)
        Log("class: told the host I'm " .. K.MyClass .. (ok and "" or " (chat send failed)"))
    end
end

-- ============================================================ NETWORK (other players' abilities)
-- A player who isn't the host presses a key -> their OX sends "!oxa <ability>" in lobby chat ->
-- the host's OX finds that player's character and runs the ability on it (so everyone sees it).
-- Wall hack is personal: the host checks the cooldown and answers "!oxack hack <name>", and only
-- that player's OX draws the outline on their own screen.
-- Loopback test (no second player needed): drop net_<ability>.now (e.g. net_wall.now) in the
-- OXFactions folder while hosting a live match. Your OX sends the request through chat exactly like
-- a friend's would, and the host side picks up its own message once.
local ABILITY_FN = { wall = BarrierWall, slam = GroundSlam, rush = AdrenalineRush, hack = WallHack,
                     frag = FragGrenade, smoke = SmokeGrenade, heal = HealGrenade, stim = StimShot }
local Players = {}      -- name -> saved cooldown state
local SentAt = {}
local LoopbackUntil = 0 -- while > os.clock(), the host also accepts its own "!oxa" messages (test)

local function Norm(s) return (OX.Lower(OX.Trim(tostring(s or ""))):gsub("%s+", " ")) end

-- Find the player who sent a chat line. Chat names can differ from in-game names (platform name,
-- clan tag, trimmed), so: exact, then case-insensitive, then one containing the other, then
-- "the only other human in the match".
local function PawnOfName(name)
    local want = Norm(name)
    local exact, loose, others = nil, nil, {}
    local myPS = OX.LocalPS()
    for _, ps in ipairs(OX.PlayerStates()) do
        local n = OX.PSName(ps)
        local pawn = OX.Prop(ps, "PawnPrivate")
        local pc = OX.Call(ps, "GetOwner")
        local entry = { ps = ps, pawn = pawn, pc = (OX.Valid(pc) and pc or nil), name = n }
        if OX.Valid(pawn) then
            if n == name then exact = entry
            elseif Norm(n) == want then exact = exact or entry
            elseif want ~= "" and (Norm(n):find(want, 1, true) or want:find(Norm(n), 1, true)) and Norm(n) ~= "" then loose = loose or entry end
            if not OX.PSIsBot(ps) and not (myPS and OX.Addr(ps) == OX.Addr(myPS)) then others[#others + 1] = entry end
        end
    end
    local hit = exact or loose or (#others == 1 and others[1]) or nil
    if hit then return hit.pawn, hit.pc, hit.name end
    local names = {}
    for _, ps in ipairs(OX.PlayerStates()) do names[#names + 1] = "'" .. OX.PSName(ps) .. "'" end
    Log("net: no character for chat name '" .. tostring(name) .. "' (players: " .. table.concat(names, ", ") .. ")")
end

-- Run fn as another player: their own cooldowns are swapped in and out around the call.
local function RunAs(name, pawn, pc, fn)
    local st = Players[name] or { slam = 0, rush = 0, hack = 0, wall = 0 }
    if st.rushObj and st.rushObj.ended then st.rushObj = nil end
    local mine = { SlamReadyAt, RushReadyAt, HackReadyAt, WallReadyAt, RushActive, Slamming }
    SlamReadyAt, RushReadyAt, HackReadyAt, WallReadyAt = st.slam, st.rush, st.hack, st.wall
    RushActive, Slamming = st.rushObj, false
    Caster = { name = name, pawn = pawn, pc = pc }
    local ok, err = pcall(fn)
    Caster = nil
    st.slam, st.rush, st.hack, st.wall, st.rushObj = SlamReadyAt, RushReadyAt, HackReadyAt, WallReadyAt, RushActive
    Players[name] = st
    SlamReadyAt, RushReadyAt, HackReadyAt, WallReadyAt = mine[1], mine[2], mine[3], mine[4]
    RushActive, Slamming = mine[5], mine[6]
    if not ok then Log("remote " .. name .. " error: " .. tostring(err)) end
end

P.HackShare = function(line)
    if OX.IsHost() then return OX.SayRaw and OX.SayRaw(line) end
    local gs = OX.GetGameState()
    if K.OXHostGS ~= (gs and OX.Addr(gs)) then return end          -- only in OX-hosted lobbies
    return K.SendChatRef and K.SendChatRef(line)
end

SendAck = function(what, name)
    if OX.SayRaw then pcall(OX.SayRaw, "!oxack " .. what .. " " .. name) end
end

-- The chat box(es) the game made. The match one is preferred (visible, owned by us); every other
-- one is a fallback, because the main-menu chat widget can outlive the menu.
local function ChatWidgets()
    local list, seen = {}, {}
    for _, cls in ipairs({ "WBP_TextChat_C", "PortalWarsUITextChatWidget" }) do
        pcall(function()
            for _, w in ipairs(FindAllOf(cls) or {}) do
                local a = OX.Valid(w) and not OX.IsCDO(w) and OX.Addr(w)
                if a and not seen[a] then
                    seen[a] = true
                    local score = 0
                    if OX.Call(w, "IsVisible") == true then score = score + 2 end
                    if OX.Call(w, "IsInViewport") == true then score = score + 1 end
                    list[#list + 1] = { w = w, score = score }
                end
            end
        end)
    end
    table.sort(list, function(x, y) return x.score > y.score end)
    return list
end

local GoodChat   -- address of the widget whose message came back last time
local function SendChat(text)
    local list = ChatWidgets()
    if #list == 0 then return false, "no chat box in the game yet (open the chat once)" end
    if GoodChat then
        for i, e in ipairs(list) do if OX.Addr(e.w) == GoodChat then table.insert(list, 1, table.remove(list, i)) break end end
    end
    local e = list[1]
    local ok, err = pcall(function() e.w:SendMessage(FText(text)) end)
    if not ok then return false, "SendMessage failed: " .. tostring(err) end
    return true, string.format("%s (%d chat boxes, picked score %d)", OX.ClassName(e.w), #list, e.score), e.w
end

K.SendChatRef = function(t) local ok = SendChat(t) return ok end
local Pending = {}  -- text -> { at, widget } sent but not yet seen coming back
local function RequestFromHost(ability, why)
    -- only talk in lobbies whose host runs OX (it says "!oxhost" when the match starts); never in public games
    local gs = OX.GetGameState()
    if why ~= "loopback test" and K.OXHostGS ~= (gs and OX.Addr(gs)) then
        if os.clock() - (K.NoHostLogAt or -99) > 10 then
            K.NoHostLogAt = os.clock()
            Log("net: " .. ability .. " pressed, but this lobby's host isn't running OX Factions (nothing sent)")
        end
        return
    end
    local now = os.clock()
    if now - (SentAt[ability] or -99) < 1.0 then return end      -- no spam
    SentAt[ability] = now
    local text = "!oxa " .. ability
    local ok, info, w = SendChat(text)
    Log("net: " .. ability .. " (" .. (why or "key") .. ") -> " .. (ok and ("sent '" .. text .. "' via " .. info) or ("NOT sent: " .. tostring(info))))
    if ok then Pending[text] = { at = now, w = w and OX.Addr(w) } end
end

local NetPoll = OX.ChatPoller(function(text, sender, isLocal)
    local rteam, rsecs, rnames = text:match("^!oxrev%s+(%-?%d+)%s+(%d+)%s+(.+)$")
    if rteam then
        if isLocal then return end
        local mine = OX.LocalPS()
        local ok, myTeam = pcall(OX.PSTeam, mine)
        if ok and tonumber(rteam) == myTeam then
            local n = 0
            for name in rnames:gmatch("[^|]+") do
                local pawn = PawnOfName(name)
                if pawn then P.RevealVictim(pawn, tonumber(rsecs) or 5); n = n + 1 end
            end
            Log("hack: teammate " .. sender .. "'s Hypersight revealed " .. n .. " enemies here")
        end
        return
    end
    if text:match("^!oxhost") then
        if not isLocal and not OX.IsHost() then
            local gs = OX.GetGameState()
            local first = K.OXHostGS ~= (gs and OX.Addr(gs))
            K.OXHostGS = gs and OX.Addr(gs)
            if first then Log("net: host runs OX Factions, abilities go through it"); K.AnnounceClass(true) end
        end
        return
    end
    local cls = text:match("^!oxclass%s+(%a+)")
    if cls then
        cls = OX.Lower(cls)
        if OX.IsHost() and not isLocal and K.CLASSES[cls] then
            if K.PlayerClass[sender] ~= cls then Log("class: " .. sender .. " is " .. K.CLASSES[cls].name) end
            K.PlayerClass[sender] = cls
        end
        return
    end
    local ability = text:match("^!oxa%s+(%a+)")
    if ability then
        local p = Pending[OX.Trim(text)]
        if isLocal and p then
            Pending[OX.Trim(text)] = nil
            GoodChat = p.w or GoodChat
            Log(string.format("net: my '%s' reached lobby chat after %.1fs", OX.Trim(text), os.clock() - p.at))
        end
        local loop = isLocal and os.clock() < LoopbackUntil
        if (isLocal and not loop) or not OX.IsHost() then return end
        if loop then LoopbackUntil = 0 end
        LoadAbilitySettings()
        if AB.factions ~= 1 then Log("net: " .. sender .. " asked for " .. ability .. " but Factions mode is OFF (F9)") return end
        local fn = ABILITY_FN[ability]
        if not fn then Log("net: " .. sender .. " asked for unknown ability '" .. ability .. "'") return end
        if not loop and not K.ClassAllows(K.PlayerClass[sender], ability) then
            Log("net: " .. sender .. " asked for " .. ability .. ", not in their class (" .. tostring(K.PlayerClass[sender]) .. ")")
            return
        end
        local pawn, pc, who
        if loop then pawn, pc = MyPawn(); who = sender
        else pawn, pc, who = PawnOfName(sender) end
        if not pawn then return end
        Log("net: " .. sender .. (who and who ~= sender and (" (player '" .. who .. "')") or "") .. " -> " .. ability .. (loop and " [loopback test]" or ""))
        RunAs(who or sender, pawn, pc, fn)
        return
    end
    -- host's smoke cloud: every OX player draws it on their own screen
    local fx, sx, sy, sz, st = text:match("^!oxfx%s+(%a+)%s+(-?%d+)%s+(-?%d+)%s+(-?%d+)%s+(%d+)")
    if fx == "smoke" and not OX.IsHost() then
        LoadAbilitySettings()
        PuffCloud({ X = tonumber(sx), Y = tonumber(sy), Z = tonumber(sz) }, tonumber(st))
        return
    end
    local what, who = text:match("^!oxack%s+(%a+)%s+(.+)$")
    if what == "hack" and not OX.IsHost() then
        local ps = OX.LocalPS()
        local mine = ps and OX.PSName(ps)
        if mine and Norm(who) == Norm(mine) then WallHack(true) end
    end
end)
K.ClassToldGS = nil
OX.GameLoop(500, function()
    if not MatchLive() then return end
    local gs = OX.GetGameState()
    local ga = gs and OX.Addr(gs)
    if ga and ga ~= K.ClassToldGS then
        K.ClassToldGS = ga
        if OX.IsHost() and AB.factions == 1 and OX.SayRaw then pcall(OX.SayRaw, "!oxhost") end
    end
    NetPoll()
    local now = os.clock()
    for t, p in pairs(Pending) do
        if now - p.at > 6 then
            Pending[t] = nil
            Log("net: '" .. t .. "' never showed up in chat here (wrong chat channel? chat muted?)")
        end
    end
end)

-- Test without a second player: send the request through chat and let our own host side take it.
local function LoopbackTest(ability)
    if not OX.IsHost() then Log("net test: you are not the host; this test is for the host") end
    LoopbackUntil = os.clock() + 8
    SentAt[ability] = nil
    RequestFromHost(ability, "loopback test")
end

local function BindAbility(label, keySetting, fn)
    local keyName = tostring(AB[keySetting]):upper()
    if not Key[keyName] then Log("abilities: unknown key '" .. keyName .. "' for " .. label) return end
    local ability
    for k, f in pairs(ABILITY_FN) do if f == fn then ability = k end end
    RegisterKeyBind(Key[keyName], function()
        ExecuteInGameThread(function()
            local tk, step = os.clock(), "settings"
            local ok, err = pcall(function()
                LoadAbilitySettings(true)
                step = "class"
                local ability, fn = ability, fn
                -- class mode: Q is your faction's ability, G your faction's equipment (like the original HUD)
                local cdef = AB.classes == 1 and K.CLASSES[K.MyClass]
                if cdef then
                    local slot = (keySetting == "wall_key" and cdef.ability) or (keySetting == "frag_key" and cdef.equip) or nil
                    if slot and ABILITY_FN[slot] then ability, fn = slot, ABILITY_FN[slot] end
                end
                if ability and not K.MyClassAllows(ability) then
                    if os.clock() - (CooldownLogAt["class_" .. ability] or -99) > 3 then
                        CooldownLogAt["class_" .. ability] = os.clock()
                        Log("class: " .. ability .. " isn't in the " .. K.CLASSES[K.MyClass].name .. " kit (F8 to change class)")
                    end
                    return
                end
                step = "who is host"
                local me = MyPawn()
                local host = OX.IsHost()
                if host or not ability or (me and OX.Call(me, "HasAuthority") == true) then step = "ability " .. tostring(ability); fn() return end
                -- not the host: ask the host's OX to run it for us
                -- 2026-12-18 (Kup's BR log: 31-33 ms per Z press, "host isn't running OX Factions (nothing sent)"): the match-live
                -- check ran before the cheap "does this host run OX" check. Ask that first; RequestFromHost logs and returns.
                local gs0 = OX.GetGameState()
                if K.OXHostGS ~= (gs0 and OX.Addr(gs0)) then step = "no OX host"; RequestFromHost(ability) return end
                step = "match live"
                if AB.factions ~= 1 then Log("net: " .. ability .. " pressed, Factions mode is off on this PC (factions = 0 in abilities.txt)") return end
                local live, why = MatchLive()
                if not live then
                    if os.clock() - (CooldownLogAt["net_" .. ability] or -99) > 3 then
                        CooldownLogAt["net_" .. ability] = os.clock()
                        Log("net: " .. ability .. " pressed but the match isn't live yet (" .. tostring(why) .. ")")
                    end
                    return
                end
                step = "send"
                RequestFromHost(ability)
            end)
            if not ok then Log(label .. " error: " .. tostring(err)) end
            local ms = (os.clock() - tk) * 1000
            if ms >= 8 then
                K.keySlowN = (K.keySlowN or 0) + 1
                if K.keySlowN <= 20 then Log(string.format("key slow: %s %.0f ms (last step: %s)", label, ms, step)) end
            end
        end)
    end)
    Log("abilities: " .. label .. " on key " .. keyName)
end

local function SetFactionsSetting(on)
    local path = MOD_DIR .. "abilities.txt"
    local lines, found = {}, false
    local f = io.open(path, "r")
    if f then
        for raw in f:lines() do
            local line = raw
            if line:match("^%s*factions%s*=") then line = "factions = " .. (on and 1 or 0); found = true end
            lines[#lines + 1] = line
        end
        f:close()
    end
    if not found then lines[#lines + 1] = "factions = " .. (on and 1 or 0) end
    local w = io.open(path, "w")
    if w then w:write(table.concat(lines, NL) .. NL); w:close() end
    AB.factions = on and 1 or 0
end
local function ToggleFactions()
    LoadAbilitySettings()
    local on = AB.factions ~= 1
    if on and not OX.IsHost() then Log("factions: only the host can switch Factions mode") return end
    SetFactionsSetting(on)
    local msg = on and "OX FACTIONS ON: Q wall, B slam, Z rush, H wall hack, G frag, T smoke, Y heal, U stim" or "OX FACTIONS OFF: abilities disabled"
    Log("factions: " .. (on and "ON" or "OFF"))
    if OX.Say then pcall(OX.Say, msg) end
end
do
    local keyName = tostring(AB.toggle_key):upper()
    if Key[keyName] then
        RegisterKeyBind(Key[keyName], function()
            ExecuteInGameThread(function()
                local ok, err = pcall(ToggleFactions)
                if not ok then Log("toggle error: " .. tostring(err)) end
            end)
        end)
        Log("factions: " .. keyName .. " switches Factions mode on/off (now " .. (AB.factions == 1 and "ON" or "OFF") .. ")")
    end
end
BindAbility("Ground Slam", "slam_key", GroundSlam)
BindAbility("Adrenaline Rush", "rush_key", AdrenalineRush)
BindAbility("Wall Hack", "hack_key", WallHack)
BindAbility("Barrier Wall", "wall_key", BarrierWall)
BindAbility("Frag Grenade", "frag_key", FragGrenade)
BindAbility("Smoke Grenade", "smoke_key", SmokeGrenade)
BindAbility("Heal Grenade", "heal_key", HealGrenade)
BindAbility("Stim Shot", "stim_key", StimShot)

-- ============================================================ ABILITY BAR (HUD)
-- A small bar at the bottom of the screen: one entry per ability with its key and READY / cooldown.
-- Mounted into the game's own match HUD widget (found by class name), refreshed 5x a second.
-- Crash rules: only touched while the match is live; when the match ends or the HUD changes, the
-- references are forgotten, never removed by hand (the game tears its HUD down itself).
local Hud = { host = nil, slots = nil, tried = 0 }
local HUD_ORDER = {
    { key = "wall_key", name = "WALL", ready = function() return WallReadyAt end, up = MyWallLeft },
    { key = "slam_key", name = "SLAM", ready = function() return SlamReadyAt end },
    { key = "rush_key", name = "RUSH", ready = function() return RushReadyAt end, active = function() return RushActive ~= nil end },
    { key = "hack_key", name = "HACK", ready = function() return HackReadyAt end },
    { key = "frag_key", name = "FRAG", ready = function() return MyEquipReady("frag") end },
    { key = "smoke_key", name = "SMOKE", ready = function() return MyEquipReady("smoke") end },
    { key = "heal_key", name = "HEAL", ready = function() return MyEquipReady("heal") end },
    { key = "stim_key", name = "STIM", ready = function() return MyEquipReady("stim") end },
}
local function C(r, g, b, a) return { R = r, G = g, B = b, A = a or 1 } end
local HUD_READY, HUD_WAIT, HUD_ACTIVE, HUD_KEY = C(0.30, 0.85, 0.45), C(0.55, 0.58, 0.64), C(0.95, 0.70, 0.15), C(1, 1, 1)
local HUD_BG = C(0, 0, 0, 0.45)

local function UNew(path, outer)
    local cls = StaticFindObject(path)
    if not OX.Valid(cls) then error("missing " .. path) end
    local o = StaticConstructObject(cls, outer)
    if not OX.Valid(o) then error("could not create " .. path) end
    return o
end
local function UText(tree, txt, size, color)
    local t = UNew("/Script/UMG.TextBlock", tree)
    pcall(function() t.Font.Size = size end)
    pcall(function() t:SetText(FText(txt)) end)
    pcall(function() t:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 }) end)
    return t
end

local function HudIsMine(w)
    local _, pc = MyPawn()
    local owner = OX.Call(w, "GetOwningPlayer")
    return not OX.Valid(pc) or not OX.Valid(owner) or OX.Addr(owner) == OX.Addr(pc)
end

local function TopWidgets()
    local out, seen = {}, {}
    -- the match HUD by name first (exact classes), then anything the widget library reports
    for cls in tostring(AB.hud_classes):gmatch("[^,%s]+") do
        pcall(function()
            for _, w in ipairs(FindAllOf(cls) or {}) do
                local a = OX.Valid(w) and not OX.IsCDO(w) and OX.Addr(w)
                if a and not seen[a] and OX.Call(w, "IsVisible") == true and HudIsMine(w) then seen[a] = true; out[#out + 1] = w end
            end
        end)
    end
    local wbl = CDO("/Script/UMG.Default__WidgetBlueprintLibrary", "wbl")
    local uw = StaticFindObject("/Script/UMG.UserWidget")
    local me, pc = MyPawn()
    if not wbl or not OX.Valid(uw) or not pc then return out end
    if #out > 0 then return out end
    local found = {}
    pcall(function() wbl:GetAllWidgetsOfClass(pc, found, uw, true) end)
    OX.EachObj(found, function(w) local a = OX.Addr(w); if a and not seen[a] then seen[a] = true; out[#out + 1] = w end end)
    return out
end

local function FindCanvas(w, depth)
    if not OX.Valid(w) or depth > 9 then return nil end
    local cn = OX.ClassName(w)
    if cn == "CanvasPanel" or cn == "Overlay" then return w end
    local n = tonumber(OX.Call(w, "GetChildrenCount")) or 0
    for i = 0, math.min(n, 30) - 1 do
        local c = FindCanvas(OX.Call(w, "GetChildAt", i), depth + 1)
        if c then return c end
    end
    local content = OX.Call(w, "GetContent")
    if OX.Valid(content) then return FindCanvas(content, depth + 1) end
end

-- The bar as OX's own widget, straight on the screen (the game's HUD widgets can be hidden copies).
local function MakeRow(tree)
    local row = UNew("/Script/UMG.HorizontalBox", tree)
    local slots = {}
    for _, a in ipairs(HUD_ORDER) do
        local keyT = UText(tree, "[" .. tostring(AB[a.key]):upper() .. "]", AB.hud_size, HUD_KEY)
        local nameT = UText(tree, " " .. a.name .. " ", AB.hud_size, HUD_WAIT)
        local stT = UText(tree, "READY", AB.hud_size, HUD_READY)
        local cell = UNew("/Script/UMG.HorizontalBox", tree)
        cell:AddChildToHorizontalBox(keyT); cell:AddChildToHorizontalBox(nameT); cell:AddChildToHorizontalBox(stT)
        local bg = UNew("/Script/UMG.Border", tree)
        pcall(function() bg:SetBrushColor(HUD_BG) end)
        pcall(function() bg:SetPadding({ Left = 10, Top = 4, Right = 10, Bottom = 4 }) end)
        bg:SetContent(cell)
        local hs = row:AddChildToHorizontalBox(bg)
        pcall(function() hs:SetPadding({ Left = 4, Top = 0, Right = 4, Bottom = 0 }) end)
        slots[#slots + 1] = { a = a, st = stT, name = nameT }
    end
    return row, slots
end

-- ============================================================ GAME-STYLE ABILITY TILES
-- Looks like the game's own portal/ability slot next to the weapon: dark square tile, white icon from
-- the game files, cooldown number in the game's Supermolot font over a dimmed icon, key in a small
-- badge underneath. Sits bottom-right, left of the weapon panel.
local TILE_ICONS = {
    wall_key = "/FCT_Sabrask/UI/Textures/T_UI_Icon_Sabrask_Emblem_Small",
    slam_key = "/Game/UI/HUD/Icons/T_UI_Icon_Melee",
    rush_key = "/Game/UI/HUD/Crosshair/T_UI_Icon_Sprint",
    hack_key = "/FCT_Meridian/GameplayAbilities/Abilities/WallHack/UI/Textures/T_UI_Icon_Ability_Hypersight_Meridian",
    frag_key = "/Game/UI/HUD/Icons/T_UI_Icon_Flame",
    smoke_key = "/Game/UI/HUD/Icons/T_UI_Icon_Gamemode_Zone",
    heal_key = "/Game/UI/HUD/Health/Armor/T_UI_Icon_Armor",
    stim_key = "/Game/UI/HUD/Icons/T_UI_Cross",
}
local TILE_BG = C(0.035, 0.045, 0.11, 0.78)
local TILE_DIM = C(0, 0, 0, 0.62)
local BADGE_BG = C(0.10, 0.12, 0.22, 0.92)
local ICON_READY, ICON_WAIT, ICON_ACTIVE = C(1, 1, 1, 1), C(0.55, 0.58, 0.68, 0.55), C(1.0, 0.72, 0.20, 1)

local GameFonts = {}
local function GameFont(fam)
    if GameFonts[fam] ~= nil then return GameFonts[fam] or nil end
    GameFonts[fam] = false
    local path = fam == "display" and "/Game/UI/Fonts/Supermolot/Supermolot.Supermolot" or "/Game/UI/Fonts/ChakraPetch.ChakraPetch"
    local obj = LoadObject(path)
    if not obj then return nil end
    local names = {}
    pcall(function()
        obj.CompositeFont.DefaultTypeface.Fonts:ForEach(function(_, e)
            local n = ""
            pcall(function() n = e:get().Name:ToString() end)
            if n ~= "" then names[#names + 1] = n end
        end)
    end)
    local want = fam == "display" and { "extended-bold", "extended bold", "bold", "black" } or { "semibold", "bold", "medium" }
    local face = names[1]
    for _, w in ipairs(want) do
        local hit
        for _, n in ipairs(names) do if not hit and OX.Lower(n):find(w, 1, true) then hit = n end end
        if hit then face = hit break end
    end
    GameFonts[fam] = { obj = obj, face = face }
    return GameFonts[fam]
end
local function GText(tree, txt, size, color, fam)
    local t = UNew("/Script/UMG.TextBlock", tree)
    local f = GameFont(fam or "body")
    local ok = f and pcall(function()
        t:SetFont({ FontObject = f.obj, TypefaceFontName = FName(f.face or "Default"), Size = size, LetterSpacing = 40 })
    end)
    if not ok then pcall(function() t.Font.Size = size end) end
    pcall(function() t:SetText(FText(txt)) end)
    pcall(function() t:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 }) end)
    pcall(function() t:SetJustification(1) end)                   -- centre
    return t
end
local function Sized(tree, w, h, child)
    local sb = UNew("/Script/UMG.SizeBox", tree)
    pcall(function() sb:SetWidthOverride(w) end)
    pcall(function() sb:SetHeightOverride(h) end)
    if child then sb:SetContent(child) end
    return sb
end
local function Centered(slot)
    pcall(function() slot:SetHorizontalAlignment(2) end)
    pcall(function() slot:SetVerticalAlignment(2) end)
end
local function Fill(slot)
    pcall(function() slot:SetHorizontalAlignment(0) end)
    pcall(function() slot:SetVerticalAlignment(0) end)
end

-- OX widgets carry a tag (render opacity 0.9973) so cleanup only ever touches OUR widgets, never the game's
local OX_TAG = 0.9973
function P.Tag(w) pcall(function() w:SetRenderOpacity(OX_TAG) end) return w end
function P.IsOurs(w)
    local o = OX.Call(w, "GetRenderOpacity")
    return o ~= nil and math.abs(o - OX_TAG) < 0.00005
end
local function MakeTiles(tree)
    local row = UNew("/Script/UMG.HorizontalBox", tree)
    local slots = {}
    local size = AB.hud_tile
    -- which tiles: class mode = [Q] faction ability, [G] equipment, then the class extras
    local order = {}
    local cdef = AB.classes == 1 and K.CLASSES[K.MyClass]
    if cdef then
        local byAb = {}
        for _, a in ipairs(HUD_ORDER) do byAb[K.KEY_TO_ABILITY[a.key]] = a end
        local function add(ab, label, hero) if byAb[ab] then order[#order + 1] = { a = byAb[ab], label = label, hero = hero } end end
        add(cdef.ability, tostring(AB.wall_key):upper(), true)
        add(cdef.equip, tostring(AB.frag_key):upper(), false)
        for _, ab in ipairs(cdef.extra or {}) do add(ab, nil, false) end
    else
        for _, a in ipairs(HUD_ORDER) do order[#order + 1] = { a = a } end
    end
    for _, o in ipairs(order) do
      local a = o.a
      do
        local ov = UNew("/Script/UMG.Overlay", tree)
        -- dark tile
        local bg = UNew("/Script/UMG.Border", tree)
        local bgColor = TILE_BG
        if o.hero and cdef then bgColor = { R = cdef.color.R * 0.55, G = cdef.color.G * 0.55, B = cdef.color.B * 0.55, A = 0.92 } end
        pcall(function() bg:SetBrushColor(bgColor) end)
        Fill(ov:AddChildToOverlay(bg))
        -- icon from the game, or the ability's first letter if the texture won't load
        local icon
        local tex = LoadObject(FullPath(TILE_ICONS[a.key] or ""))
        if tex then
            icon = UNew("/Script/UMG.Image", tree)
            pcall(function() icon:SetBrushFromTexture(tex, false) end)
            pcall(function() icon:SetColorAndOpacity(ICON_READY) end)
            Centered(ov:AddChildToOverlay(Sized(tree, size * 0.62, size * 0.62, icon)))
        else
            icon = GText(tree, a.name:sub(1, 1), math.floor(size * 0.45), ICON_READY, "display")
            Centered(ov:AddChildToOverlay(icon))
        end
        -- cooldown dim + number
        local dim = UNew("/Script/UMG.Border", tree)
        pcall(function() dim:SetBrushColor(TILE_DIM) end)
        pcall(function() dim:SetVisibility(1) end)
        Fill(ov:AddChildToOverlay(dim))
        local cd = GText(tree, "", math.floor(size * 0.40), C(1, 1, 1, 1), "display")
        Centered(ov:AddChildToOverlay(cd))
        -- active bar along the bottom edge (rush running, wall standing)
        local bar = UNew("/Script/UMG.Border", tree)
        pcall(function() bar:SetBrushColor(ICON_ACTIVE) end)
        pcall(function() bar:SetVisibility(1) end)
        local bs = ov:AddChildToOverlay(Sized(tree, size, 3, bar))
        pcall(function() bs:SetHorizontalAlignment(0) end)
        pcall(function() bs:SetVerticalAlignment(3) end)              -- bottom

        -- key badge under the tile, like the game's "G"
        local badge = UNew("/Script/UMG.Border", tree)
        pcall(function() badge:SetBrushColor(BADGE_BG) end)
        pcall(function() badge:SetPadding({ Left = 6, Top = 1, Right = 6, Bottom = 1 }) end)
        badge:SetContent(GText(tree, o.label or tostring(AB[a.key]):upper(), math.floor(size * 0.26), C(0.85, 0.88, 0.95, 1), "body"))

        local col = UNew("/Script/UMG.VerticalBox", tree)
        local s1 = col:AddChildToVerticalBox(Sized(tree, size, size, ov))
        Centered(s1)
        local s2 = col:AddChildToVerticalBox(badge)
        pcall(function() s2:SetHorizontalAlignment(2) end)
        pcall(function() s2:SetPadding({ Left = 0, Top = 5, Right = 0, Bottom = 0 }) end)
        local hs = row:AddChildToHorizontalBox(col)
        pcall(function() hs:SetPadding({ Left = 0, Top = 0, Right = AB.hud_gap, Bottom = 0 }) end)
        slots[#slots + 1] = { a = a, tile = true, icon = icon, dim = dim, cd = cd, bar = bar, last = nil }
      end
    end
    return row, slots
end

-- state: "ready" | "wait" (n seconds) | "active" (n seconds left)
local function SetTile(s, state, n)
    local key = state .. (n and tostring(n) or "")
    if s.last == key then return end
    s.last = key
    local iconColor = state == "ready" and ICON_READY or (state == "active" and ICON_ACTIVE or ICON_WAIT)
    pcall(function() s.icon:SetColorAndOpacity(iconColor) end)
    pcall(function() s.dim:SetVisibility(state == "wait" and 4 or 1) end)
    pcall(function() s.bar:SetVisibility(state == "active" and 4 or 1) end)
    local txt = (state ~= "ready" and n) and tostring(n) or ""
    pcall(function() s.cd:SetText(FText(txt)) end)
    pcall(function() s.cd:SetColorAndOpacity({ SpecifiedColor = state == "active" and ICON_ACTIVE or C(1, 1, 1, 1), ColorUseRule = 0 }) end)
end

-- Mounted on the game's UI scene root canvas (UI1047Helpers.GetSceneManager -> SceneRoot.SceneRootPanel),
-- the same place LeaderboardUI's in-match rank HUD lives. Building our own UserWidget crashed the game.
local function BuildViewportHud()
    local _, pc = MyPawn()
    if not OX.Valid(pc) then return false, "no player controller" end
    local helpers = CDO("/Script/UI1047.Default__UI1047Helpers", "ui1047")
    local mgr = helpers and OX.Call(helpers, "GetSceneManager", pc)
    local sceneRoot = OX.Valid(mgr) and OX.Prop(mgr, "SceneRoot") or nil
    local canvas = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "SceneRootPanel") or nil
    local tree = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "WidgetTree") or nil
    if not OX.Valid(canvas) or not OX.Valid(tree) then return false, "no UI scene root yet" end
    -- old bars from before a mod reload: our bar is the only HorizontalBox placed straight on this canvas
    local old = {}
    local nKids = tonumber(OX.Call(canvas, "GetChildrenCount")) or 0
    for i = 0, nKids - 1 do
        local c = OX.Call(canvas, "GetChildAt", i)
        if OX.Valid(c) and OX.ClassName(c) == "HorizontalBox" and P.IsOurs(c) and c ~= (Hud.emblem) then old[#old + 1] = c end
    end
    for _, c in ipairs(old) do pcall(function() c:RemoveFromParent() end) end
    if #old > 0 then Log("hud: removed " .. #old .. " old ability bar(s)") end
    local row, slots
    local game = AB.hud_style == "game"
    if game then row, slots = MakeTiles(tree) else row, slots = MakeRow(tree) end
    P.Tag(row)
    local cs = canvas:AddChildToCanvas(row)
    if game then
        -- bottom-right, left of the weapon panel
        pcall(function() cs:SetAnchors({ Minimum = { X = 1, Y = 1 }, Maximum = { X = 1, Y = 1 } }) end)
        pcall(function() cs:SetAlignment({ X = 1, Y = 1 }) end)
        pcall(function() cs:SetPosition({ X = -AB.hud_right, Y = -AB.hud_bottom }) end)
    else
        pcall(function() cs:SetAnchors({ Minimum = { X = 0.5, Y = 1 }, Maximum = { X = 0.5, Y = 1 } }) end)
        pcall(function() cs:SetAlignment({ X = 0.5, Y = 1 }) end)
        pcall(function() cs:SetPosition({ X = 0, Y = -AB.hud_y }) end)
    end
    pcall(function() cs:SetAutoSize(true) end)
    pcall(function() cs:SetZOrder(500) end)
    local cdef = AB.classes == 1 and K.CLASSES[K.MyClass]
    local tex = cdef and LoadObject(FullPath(cdef.emblem))
    if tex then
        local holder = UNew("/Script/UMG.HorizontalBox", tree)
        local bgE = UNew("/Script/UMG.Border", tree)
        pcall(function() bgE:SetBrushColor(TILE_BG) end)
        pcall(function() bgE:SetPadding({ Left = 6, Top = 6, Right = 6, Bottom = 6 }) end)
        local img = UNew("/Script/UMG.Image", tree)
        pcall(function() img:SetBrushFromTexture(tex, false) end)
        bgE:SetContent(Sized(tree, AB.hud_emblem, AB.hud_emblem, img))
        holder:AddChildToHorizontalBox(bgE)
        P.Tag(holder)
        local es = canvas:AddChildToCanvas(holder)
        pcall(function() es:SetAnchors({ Minimum = { X = 0, Y = 1 }, Maximum = { X = 0, Y = 1 } }) end)
        pcall(function() es:SetAlignment({ X = 0, Y = 1 }) end)
        pcall(function() es:SetAutoSize(true) end)
        pcall(function() es:SetPosition({ X = AB.hud_emblem_x, Y = -AB.hud_emblem_y }) end)
        pcall(function() holder:SetVisibility(4) end)
        Hud.emblem = holder
    end
    pcall(function() row:SetVisibility(4) end)          -- never takes clicks
    Hud.host, Hud.slots, Hud.row, Hud.own = row, slots, row, true
    Log("hud: ability bar mounted on the UI scene root")
    return true
end

local function BuildHud()
    if AB.hud_mode ~= "game" then
        local ok, why = BuildViewportHud()
        if ok then return true end
        if Hud.tried <= 3 then Log("hud: own widget failed (" .. tostring(why) .. "), trying the game HUD") end
    end
    local list = TopWidgets()
    local names = {}
    for _, w in ipairs(list) do
        local cn = OX.ClassName(w)
        names[#names + 1] = cn
        if cn:find(AB.hud_host) then
            local tree = OX.Prop(w, "WidgetTree")
            local canvas = tree and FindCanvas(OX.Prop(tree, "RootWidget"), 0)
            if canvas then
                local row = UNew("/Script/UMG.HorizontalBox", tree)
                local slots = {}
                for _, a in ipairs(HUD_ORDER) do
                    local keyT = UText(tree, "[" .. tostring(AB[a.key]):upper() .. "]", 14, HUD_KEY)
                    local nameT = UText(tree, " " .. a.name .. " ", 14, HUD_WAIT)
                    local stT = UText(tree, "READY", 14, HUD_READY)
                    local cell = UNew("/Script/UMG.HorizontalBox", tree)
                    cell:AddChildToHorizontalBox(keyT); cell:AddChildToHorizontalBox(nameT); cell:AddChildToHorizontalBox(stT)
                    local bg = UNew("/Script/UMG.Border", tree)
                    pcall(function() bg:SetBrushColor(HUD_BG) end)
                    pcall(function() bg:SetPadding({ Left = 10, Top = 4, Right = 10, Bottom = 4 }) end)
                    bg:SetContent(cell)
                    local hs = row:AddChildToHorizontalBox(bg)
                    pcall(function() hs:SetPadding({ Left = 6, Top = 0, Right = 6, Bottom = 0 }) end)
                    slots[#slots + 1] = { a = a, st = stT, name = nameT }
                end
                if OX.ClassName(canvas) == "Overlay" then
                    local os_ = canvas:AddChildToOverlay(row)
                    pcall(function() os_:SetHorizontalAlignment(2) end)       -- centre
                    pcall(function() os_:SetVerticalAlignment(2) end)         -- bottom
                    pcall(function() os_:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = AB.hud_y }) end)
                else
                    local cs = canvas:AddChildToCanvas(row)
                    pcall(function() cs:SetAnchors({ Minimum = { X = 0.5, Y = 1 }, Maximum = { X = 0.5, Y = 1 } }) end)
                    pcall(function() cs:SetAlignment({ X = 0.5, Y = 1 }) end)
                    pcall(function() cs:SetAutoSize(true) end)
                    pcall(function() cs:SetPosition({ X = 0, Y = -AB.hud_y }) end)
                    pcall(function() cs:SetZOrder(50) end)
                end
                Hud.host, Hud.slots, Hud.row = w, slots, row
                Log("hud: ability bar added to " .. cn)
                return true
            end
        end
    end
    if Hud.tried <= 3 then Log("hud: no place to attach yet; HUD widgets in view: " .. #names .. " (" .. (names[1] or "none") .. ")") end
    return false
end

local function SetSlot(s, txt, color)
    pcall(function() s.st:SetText(FText(txt)) end)
    pcall(function() s.st:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 }) end)
end

OX.GameLoop(200, function()
    if AB.hud ~= 1 then return end
    if AB.factions ~= 1 then
        if Hud.row and OX.Valid(Hud.row) and MatchLive() then pcall(function() Hud.row:SetVisibility(1) end) end  -- 1 = Collapsed
        Hud.hidden = true
        return
    end
    if Hud.hidden and Hud.row and OX.Valid(Hud.row) then pcall(function() Hud.row:SetVisibility(4) end) end      -- 4 = HitTestInvisible
    Hud.hidden = false
    local live = MatchLive()
    if not live then
        if Hud.own and Hud.host and OX.Valid(Hud.host) then pcall(function() Hud.host:RemoveFromParent() end) end
        if Hud.emblem and OX.Valid(Hud.emblem) then pcall(function() Hud.emblem:RemoveFromParent() end) end
        Hud.emblem = nil
        Hud.host, Hud.slots, Hud.row, Hud.tried, Hud.own = nil, nil, nil, 0, nil
        return
    end
    if Hud.own and Hud.row and OX.Valid(Hud.row) and OX.Call(Hud.row, "GetParent") == nil then Hud.host = nil end
    if not (Hud.host and OX.Valid(Hud.host) and OX.Valid(Hud.row)) then
        Hud.host, Hud.slots, Hud.row = nil, nil, nil
        Hud.tried = Hud.tried + 1
        if Hud.tried % 10 == 1 then pcall(BuildHud) end      -- try about every 2 s
        return
    end
    local now = os.clock()
    for _, s in ipairs(Hud.slots) do
        local readyAt = s.a.ready() or 0
        local upLeft = s.a.up and s.a.up()
        if s.tile then
            if upLeft then SetTile(s, "active", math.ceil(upLeft))
            elseif s.a.active and s.a.active() then SetTile(s, "active", nil)
            elseif now < readyAt then SetTile(s, "wait", math.ceil(readyAt - now))
            else SetTile(s, "ready") end
        elseif upLeft then SetSlot(s, string.format("UP %ds", math.ceil(upLeft)), HUD_ACTIVE)
        elseif s.a.active and s.a.active() then SetSlot(s, "ACTIVE", HUD_ACTIVE)
        elseif now < readyAt then SetSlot(s, string.format("%ds", math.ceil(readyAt - now)), HUD_WAIT)
        else SetSlot(s, "READY", HUD_READY) end
    end
end)


do -- class card + class key (own scope: the file is at the 200-local limit)
-- Class card: emblem + name + kit in the middle of the screen for a few seconds.
local Card
local function ShowClassCard()
    if AB.hud ~= 1 then return end
    local _, pc = MyPawn()
    local helpers = CDO("/Script/UI1047.Default__UI1047Helpers", "ui1047")
    local mgr = helpers and OX.Valid(pc) and OX.Call(helpers, "GetSceneManager", pc)
    local sceneRoot = OX.Valid(mgr) and OX.Prop(mgr, "SceneRoot") or nil
    local canvas = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "SceneRootPanel") or nil
    local tree = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "WidgetTree") or nil
    if not OX.Valid(canvas) or not OX.Valid(tree) then return end
    if Card and OX.Valid(Card) then pcall(function() Card:RemoveFromParent() end) end
    local c = K.CLASSES[K.MyClass]
    local box = UNew("/Script/UMG.Border", tree)
    pcall(function() box:SetBrushColor({ R = 0.03, G = 0.04, B = 0.10, A = 0.85 }) end)
    pcall(function() box:SetPadding({ Left = 26, Top = 16, Right = 30, Bottom = 16 }) end)
    local row = UNew("/Script/UMG.HorizontalBox", tree)
    local tex = LoadObject(FullPath(c.emblem))
    if tex then
        local img = UNew("/Script/UMG.Image", tree)
        pcall(function() img:SetBrushFromTexture(tex, false) end)
        local s0 = row:AddChildToHorizontalBox(Sized(tree, 84, 84, img))
        pcall(function() s0:SetPadding({ Left = 0, Top = 0, Right = 22, Bottom = 0 }) end)
        pcall(function() s0:SetVerticalAlignment(2) end)
    end
    local col = UNew("/Script/UMG.VerticalBox", tree)
    col:AddChildToVerticalBox(GText(tree, "CLASS", 14, { R = 0.7, G = 0.74, B = 0.85, A = 1 }, "body"))
    col:AddChildToVerticalBox(GText(tree, c.name, 40, c.color, "display"))
    col:AddChildToVerticalBox(GText(tree, c.line, 16, { R = 0.92, G = 0.94, B = 1, A = 1 }, "body"))
    local s1 = row:AddChildToHorizontalBox(col)
    pcall(function() s1:SetVerticalAlignment(2) end)
    box:SetContent(row)
    local cs = canvas:AddChildToCanvas(box)
    pcall(function() cs:SetAnchors({ Minimum = { X = 0.5, Y = 0.72 }, Maximum = { X = 0.5, Y = 0.72 } }) end)
    pcall(function() cs:SetAlignment({ X = 0.5, Y = 0.5 }) end)
    pcall(function() cs:SetAutoSize(true) end)
    pcall(function() cs:SetZOrder(600) end)
    pcall(function() box:SetVisibility(4) end)
    Card = box
    local mine = box
    OX.Later(3500, function() if Card == mine and OX.Valid(mine) then pcall(function() mine:RemoveFromParent() end); Card = nil end end)
end

local function CycleClass()
    LoadAbilitySettings()
    if AB.classes ~= 1 then Log("class: class mode is off (classes = 0)") return end
    local idx = 1
    for i, id in ipairs(K.CLASS_ORDER) do if id == K.MyClass then idx = i end end
    K.MyClass = K.CLASS_ORDER[idx % #K.CLASS_ORDER + 1]
    local f = io.open(MOD_DIR .. "class.txt", "w")
    if f then f:write(K.MyClass .. NL); f:close() end
    Log("class: now " .. K.CLASSES[K.MyClass].name)
    K.AnnounceClass(true)
    -- rebuild the ability tiles for the new kit
    if Hud.row and OX.Valid(Hud.row) then pcall(function() Hud.row:RemoveFromParent() end) end
    if Hud.emblem and OX.Valid(Hud.emblem) then pcall(function() Hud.emblem:RemoveFromParent() end) end
    Hud.host, Hud.slots, Hud.row, Hud.tried, Hud.emblem = nil, nil, nil, 0, nil
    pcall(ShowClassCard)
end
do
    local keyName = tostring(AB.class_key):upper()
    if Key[keyName] then
        RegisterKeyBind(Key[keyName], function()
            ExecuteInGameThread(function()
                local ok, err = pcall(CycleClass)
                if not ok then Log("class error: " .. tostring(err)) end
            end)
        end)
        Log("class: " .. keyName .. " changes class (now " .. K.CLASSES[K.MyClass].name .. ")")
    end
end

end

do -- ============================================================ CLASS SELECT SCREEN (pre-match)
-- Matches the original Splitgate 2 select: faction block top-left (emblem + name, lore, ability row with
-- Q badge, passive row), three faction cards bottom-left (click one, or F8), hidden once the match is live.
local Sel = { parts = nil, class = nil, pressed = {} }
local CARD_BG = { R = 0.55, G = 0.86, B = 0.95, A = 0.92 }
local CARD_SEL = { R = 1.0, G = 0.80, B = 0.25, A = 1 }
local DARK = { R = 0.05, G = 0.07, B = 0.16, A = 1 }
local WHITE = { R = 1, G = 1, B = 1, A = 1 }
local GREY = { R = 0.72, G = 0.76, B = 0.86, A = 1 }

local function Canvas()
    local _, pc = MyPawn()
    if not OX.Valid(pc) then pcall(function() pc = OX.LocalPC() end) end
    local helpers = CDO("/Script/UI1047.Default__UI1047Helpers", "ui1047")
    local mgr = helpers and OX.Valid(pc) and OX.Call(helpers, "GetSceneManager", pc)
    local sceneRoot = OX.Valid(mgr) and OX.Prop(mgr, "SceneRoot") or nil
    local canvas = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "SceneRootPanel") or nil
    local tree = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "WidgetTree") or nil
    if OX.Valid(canvas) and OX.Valid(tree) then return canvas, tree end
end

local function Img(tree, path, w, h, color)
    local tex = path and LoadObject(FullPath(path))
    local img = UNew("/Script/UMG.Image", tree)
    if tex then pcall(function() img:SetBrushFromTexture(tex, false) end) end
    if color then pcall(function() img:SetColorAndOpacity(color) end) end
    return Sized(tree, w, h, img)
end

local function Wrap(t, width)
    pcall(function() t:SetAutoWrapText(true) end)
    pcall(function() t.WrapTextAt = width end)
    pcall(function() t:SetJustification(0) end)
    return t
end

-- one ability/passive row: white icon tile with a badge under it, then name / ABILITY / description
local function Row(tree, info, badge)
    local row = UNew("/Script/UMG.HorizontalBox", tree)
    local left = UNew("/Script/UMG.VerticalBox", tree)
    local tile = UNew("/Script/UMG.Border", tree)
    pcall(function() tile:SetBrushColor({ R = 0.95, G = 0.96, B = 1, A = 1 }) end)
    pcall(function() tile:SetPadding({ Left = 7, Top = 7, Right = 7, Bottom = 7 }) end)
    tile:SetContent(Img(tree, info.icon, 38, 38, DARK))
    left:AddChildToVerticalBox(tile)
    local b = UNew("/Script/UMG.Border", tree)
    pcall(function() b:SetBrushColor({ R = 0.08, G = 0.10, B = 0.20, A = 0.9 }) end)
    pcall(function() b:SetPadding({ Left = 6, Top = 1, Right = 6, Bottom = 1 }) end)
    b:SetContent(GText(tree, badge, 12, GREY, "body"))
    local bs = left:AddChildToVerticalBox(b)
    pcall(function() bs:SetHorizontalAlignment(2) end)
    pcall(function() bs:SetPadding({ Left = 0, Top = 4, Right = 0, Bottom = 0 }) end)
    local ls = row:AddChildToHorizontalBox(left)
    pcall(function() ls:SetPadding({ Left = 0, Top = 0, Right = 14, Bottom = 0 }) end)
    local right = UNew("/Script/UMG.VerticalBox", tree)
    local name = GText(tree, info.name, 24, WHITE, "display"); pcall(function() name:SetJustification(0) end)
    right:AddChildToVerticalBox(name)
    local kind = GText(tree, "ABILITY", 12, GREY, "body"); pcall(function() kind:SetJustification(0) end)
    right:AddChildToVerticalBox(kind)
    right:AddChildToVerticalBox(Wrap(GText(tree, info.desc, 14, WHITE, "body"), 330))
    row:AddChildToHorizontalBox(right)
    return row
end

local function Build()
    local canvas, tree = Canvas()
    if not canvas then
        if Sel.lastErr ~= "no canvas" then Sel.lastErr = "no canvas"; Log("select: no UI root to draw on yet") end
        return false
    end
    local c = K.CLASSES[K.MyClass]
    local parts = {}
    -- faction block (top-left)
    local holder = UNew("/Script/UMG.HorizontalBox", tree)
    local panel = UNew("/Script/UMG.Border", tree)
    pcall(function() panel:SetBrushColor({ R = 0.02, G = 0.03, B = 0.09, A = 0.62 }) end)
    pcall(function() panel:SetPadding({ Left = 18, Top = 14, Right = 22, Bottom = 16 }) end)
    local col = UNew("/Script/UMG.VerticalBox", tree)
    local head = UNew("/Script/UMG.HorizontalBox", tree)
    local hs = head:AddChildToHorizontalBox(Img(tree, c.emblem, 26, 26))
    pcall(function() hs:SetPadding({ Left = 0, Top = 0, Right = 8, Bottom = 0 }) end)
    local nm = GText(tree, c.name, 20, c.color, "display"); pcall(function() nm:SetJustification(0) end)
    local ns = head:AddChildToHorizontalBox(nm)
    pcall(function() ns:SetVerticalAlignment(2) end)
    col:AddChildToVerticalBox(head)
    local lore = col:AddChildToVerticalBox(Wrap(GText(tree, c.lore, 14, WHITE, "body"), 400))
    pcall(function() lore:SetPadding({ Left = 0, Top = 4, Right = 0, Bottom = 14 }) end)
    local r1 = col:AddChildToVerticalBox(Row(tree, c.ab, tostring(AB.wall_key):upper()))
    pcall(function() r1:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 14 }) end)
    col:AddChildToVerticalBox(Row(tree, c.passive, "Passive"))
    panel:SetContent(col)
    holder:AddChildToHorizontalBox(panel)
    local s1 = canvas:AddChildToCanvas(holder)
    pcall(function() s1:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } }) end)
    pcall(function() s1:SetAutoSize(true) end)
    pcall(function() s1:SetPosition({ X = AB.select_x, Y = AB.select_y }) end)
    pcall(function() s1:SetZOrder(550) end)
    pcall(function() holder:SetVisibility(4) end)
    parts[#parts + 1] = holder

    -- faction cards (bottom-left)
    local cards = UNew("/Script/UMG.HorizontalBox", tree)
    local buttons = {}
    for _, id in ipairs(K.CLASS_ORDER) do
        local cd = K.CLASSES[id]
        local outline = UNew("/Script/UMG.Border", tree)
        pcall(function() outline:SetBrushColor(id == K.MyClass and CARD_SEL or { R = 0, G = 0, B = 0, A = 0 }) end)
        pcall(function() outline:SetPadding({ Left = 3, Top = 3, Right = 3, Bottom = 3 }) end)
        local btn = UNew("/Script/UMG.Button", tree)
        pcall(function() btn:SetBackgroundColor(CARD_BG) end)
        local inner = UNew("/Script/UMG.VerticalBox", tree)
        local es = inner:AddChildToVerticalBox(Img(tree, cd.emblem, 70, 70))
        pcall(function() es:SetHorizontalAlignment(2) end)
        pcall(function() es:SetPadding({ Left = 0, Top = 6, Right = 0, Bottom = 6 }) end)
        local tn = inner:AddChildToVerticalBox(GText(tree, cd.name, 16, DARK, "display"))
        pcall(function() tn:SetHorizontalAlignment(2) end)
        btn:SetContent(Sized(tree, 128, 110, inner))
        outline:SetContent(btn)
        local cs = cards:AddChildToHorizontalBox(outline)
        pcall(function() cs:SetPadding({ Left = 0, Top = 0, Right = 8, Bottom = 0 }) end)
        buttons[#buttons + 1] = { id = id, btn = btn }
    end
    local wrapCol = UNew("/Script/UMG.VerticalBox", tree)
    wrapCol:AddChildToVerticalBox(cards)
    local hintText = (Sel.auto or Sel.forced) and ("CLICK A CLASS TO DEPLOY   |   " .. tostring(AB.class_screen_key):upper() .. " TO KEEP " .. c.name)
        or ("CLICK A CLASS   |   " .. tostring(AB.class_key):upper() .. " TO CYCLE")
    local hint = wrapCol:AddChildToVerticalBox(GText(tree, hintText, 13, WHITE, "body"))
    pcall(function() hint:SetHorizontalAlignment(0) end)
    pcall(function() hint:SetPadding({ Left = 2, Top = 8, Right = 0, Bottom = 0 }) end)
    local cardHolder = UNew("/Script/UMG.HorizontalBox", tree)
    cardHolder:AddChildToHorizontalBox(wrapCol)
    local s2 = canvas:AddChildToCanvas(cardHolder)
    pcall(function() s2:SetAnchors({ Minimum = { X = 0, Y = 1 }, Maximum = { X = 0, Y = 1 } }) end)
    pcall(function() s2:SetAlignment({ X = 0, Y = 1 }) end)
    pcall(function() s2:SetAutoSize(true) end)
    pcall(function() s2:SetPosition({ X = AB.select_x, Y = -AB.select_bottom }) end)
    pcall(function() s2:SetZOrder(550) end)
    parts[#parts + 1] = cardHolder

    Sel.parts, Sel.buttons, Sel.class, Sel.pressed = parts, buttons, K.MyClass, {}
    Log("select: class screen up (" .. c.name .. ")")
    return true
end

local function Remove()
    if Sel.parts then
        for _, p in ipairs(Sel.parts) do if OX.Valid(p) then pcall(function() p:RemoveFromParent() end) end end
    end
    Sel.parts, Sel.buttons = nil, nil
end

-- pre-match: in a match world (not the menu), match not live yet
local function InPregame()
    if AB.classes ~= 1 or AB.class_screen ~= 1 then return false end
    local gs = OX.GetGameState()
    if not OX.Valid(gs) then return false end
    if Sel.auto and Sel.world ~= OX.Addr(gs) then Sel.auto = false end    -- left that world
    if Sel.auto or Sel.forced then return true end    -- opened on arrival, or by hand (class_screen_key)
    if OX.Lower(OX.ClassName(gs)):find("menu", 1, true) then return false end
    local live = MatchLive()
    return not live
end

-- mouse cursor on while the picker is open, so the cards can be clicked in a live world
local function Cursor(on)
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then return end
    pcall(function() pc.bShowMouseCursor = on end)
    local wbl = CDO("/Script/UMG.Default__WidgetBlueprintLibrary", "wbl")
    if wbl then
        if on then pcall(function() wbl:SetInputMode_GameAndUIEx(pc, nil, 0, false, false) end)
        else pcall(function() wbl:SetInputMode_GameOnly(pc, false) end) end
    end
    Sel.cursor = on
end

-- a world that is live from the start (range, normal modes joined late): open the picker on arrival;
-- picking a class (or the key) closes it and plays the SSL screen, so it reads select -> loading -> game
K.OpenSelect = function(why)
    LoadAbilitySettings()
    if AB.classes ~= 1 or AB.class_screen ~= 1 then return false end
    local gs = OX.GetGameState()
    Sel.auto, Sel.world = true, OX.Addr(gs)
    Log("select: opened on arrival (" .. tostring(why) .. ")")
    return true
end
K.CloseSelect = function(why)
    local wasAuto = Sel.auto
    Sel.auto, Sel.forced = false, false
    Remove()
    if Sel.cursor then Cursor(false) end
    Log("select: closed (" .. tostring(why) .. ")")
    if wasAuto and K.ShowLoading then K.ShowLoading("class picked") end
end

-- class_screen_key (F4) opens / closes the select screen anytime
do
    local keyName = tostring(AB.class_screen_key):upper()
    if Key[keyName] then
        RegisterKeyBind(Key[keyName], function()
            ExecuteInGameThread(function()
                LoadAbilitySettings()
                if AB.class_screen ~= 1 then Log("select: class_screen = 0 in abilities.txt, set it to 1") return end
                if Sel.auto or Sel.forced then K.CloseSelect(keyName) return end
                Sel.forced = true
                Log("select: screen opened by hand")
            end)
        end)
    else
        Log("select: unknown class_screen_key " .. keyName)
    end
end

K.Pick = function(id)
    if not K.CLASSES[id] or id == K.MyClass then return end
    K.MyClass = id
    local f = io.open(MOD_DIR .. "class.txt", "w")
    if f then f:write(id .. NL); f:close() end
    Log("class: picked " .. K.CLASSES[id].name)
    K.AnnounceClass(true)
end

OX.GameLoop(500, function()
    if AB.class_screen ~= 1 and not Sel.parts then return end
    local want = InPregame()
    if not want then
        if Sel.parts then Remove() end
        if Sel.cursor then Cursor(false) end
        return
    end
    local needCursor = (Sel.auto or Sel.forced) and true or false
    if needCursor ~= (Sel.cursor or false) then Cursor(needCursor) end
    -- built, still attached, same class?
    if Sel.parts then
        local alive = true
        for _, p in ipairs(Sel.parts) do if not OX.Valid(p) or OX.Call(p, "GetParent") == nil then alive = false end end
        if not alive or Sel.class ~= K.MyClass then Remove() end
    end
    if not Sel.parts then
        Sel.next = Sel.next or 0
        if os.clock() < Sel.next then return end
        Sel.next = os.clock() + 1
        local ok, err = pcall(Build)
        if not ok and Sel.lastErr ~= tostring(err) then Sel.lastErr = tostring(err); Log("select: build failed: " .. tostring(err)) end
        return
    end
    -- clicks: a card that was pressed and is now released picks that class
    for _, b in ipairs(Sel.buttons or {}) do
        local down = OX.Valid(b.btn) and OX.Call(b.btn, "IsPressed") == true
        if Sel.pressed[b.id] and not down then
            K.Pick(b.id)
            if Sel.auto or Sel.forced then K.CloseSelect("picked " .. K.CLASSES[b.id].name) return end
        end
        Sel.pressed[b.id] = down
    end
end)
end

do -- ============================================================ SSL LOADING SCREEN
-- Rebuilt from the Splitgate 2 BR transition (stream ref ~16:23): pink/purple/cyan gradient with a diagonal
-- ribbon and the SSL logo flashing between outlined and solid, ~4.5 s, then a fade into the game.
-- Plays when the pre-match (class select) ends and the match goes live, when you arrive in a world that is
-- already live (training range, joining late), and on loading.now. loading_screen = 0 turns it off.
-- Art: OXFactions/loading/bg.png, logo_outline.png, logo_solid.png (made by art/loading/make_loading.py).
local LS = { parts = nil, tex = {}, world = nil, wasLive = nil, token = 0 }
local function Tex(name)
    if LS.tex[name] and OX.Valid(LS.tex[name]) then return LS.tex[name] end
    local path = MOD_DIR .. "loading\\" .. name
    local f = io.open(path, "rb")
    if not f then Log("loading: missing " .. path) return nil end
    local size = f:seek("end"); f:close()
    if size < 64 then return nil end
    local lib = CDO("/Script/Engine.Default__KismetRenderingLibrary", "krl")
    local pc = OX.LocalPC()
    if not lib or not OX.Valid(pc) then return nil end
    local t = OX.Call(lib, "ImportFileAsTexture2D", pc, path)
    if OX.Valid(t) then LS.tex[name] = t else Log("loading: could not import " .. name) end
    return OX.Valid(t) and t or nil
end
local function Clear()
    for _, p in ipairs(LS.parts or {}) do if OX.Valid(p) then pcall(function() p:RemoveFromParent() end) end end
    LS.parts = nil
end
K.ShowLoading = function(reason)
    LoadAbilitySettings()
    if AB.loading_screen ~= 1 then return end
    local pc = OX.LocalPC()
    local helpers = CDO("/Script/UI1047.Default__UI1047Helpers", "ui1047")
    local mgr = helpers and OX.Valid(pc) and OX.Call(helpers, "GetSceneManager", pc)
    local sceneRoot = OX.Valid(mgr) and OX.Prop(mgr, "SceneRoot") or nil
    local canvas = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "SceneRootPanel") or nil
    local tree = OX.Valid(sceneRoot) and OX.Prop(sceneRoot, "WidgetTree") or nil
    if not OX.Valid(canvas) or not OX.Valid(tree) then Log("loading: no UI root yet (" .. tostring(reason) .. ")") return end
    local bg, outline, solid = Tex("bg.png"), Tex("logo_outline.png"), Tex("logo_solid.png")
    if not bg then return end
    Clear()
    local parts = {}
    local function full(tex, z)
        if not tex then return nil end
        local img = UNew("/Script/UMG.Image", tree)
        if not OX.Valid(img) then return nil end
        pcall(function() img:SetBrushFromTexture(tex, false) end)
        local slot = canvas:AddChildToCanvas(img)
        pcall(function() slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } }) end)
        pcall(function() slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 }) end)
        pcall(function() slot:SetZOrder(z) end)
        pcall(function() img:SetVisibility(3) end)
        parts[#parts + 1] = img
        return img
    end
    full(bg, 5000)
    full(outline, 5001)
    local solidImg = full(solid, 5002)
    if solidImg then pcall(function() solidImg:SetVisibility(2) end) end
    LS.parts = parts
    LS.token = LS.token + 1
    local token = LS.token
    local total = math.floor((tonumber(AB.loading_time) or 4.5) * 1000)
    local function at(ms, fn) OX.Later(math.max(1, ms), function() if LS.token == token and LS.parts == parts then fn() end end) end
    local function solidOn(on) if OX.Valid(solidImg) then pcall(function() solidImg:SetVisibility(on and 3 or 2) end) end end
    -- the logo flashes solid twice, like the original
    at(500, function() solidOn(true) end)
    at(900, function() solidOn(false) end)
    at(total - 1200, function() solidOn(true) end)
    at(total - 800, function() solidOn(false) end)
    for i = 1, 6 do
        at(total + i * 50, function()
            for _, p in ipairs(parts) do if OX.Valid(p) then pcall(function() p:SetRenderOpacity(1 - i / 6) end) end end
        end)
    end
    at(total + 360, Clear)
    Log("loading: SSL screen (" .. tostring(reason) .. ")")
end

-- triggers: new live world (range / late join), or pre-match -> live (after the class select)
OX.GameLoop(300, function()
    local gs = OX.GetGameState()
    if not OX.Valid(gs) then LS.world = nil return end
    local addr = OX.Addr(gs)
    if OX.Lower(OX.ClassName(gs)):find("menu", 1, true) then LS.seen, LS.world, LS.wasLive = true, addr, nil return end
    local live = MatchLive() and true or false
    if LS.world ~= addr then
        local first = not LS.seen          -- first look after the mod (re)loaded: we did not see the arrival
        LS.seen, LS.world, LS.wasLive = true, addr, live
        if live and not first then
            -- BR joined after the drop: straight to the SSL screen; anything else: pick a class first
            if Lib.BRState(gs) == nil and K.OpenSelect and K.OpenSelect("arrived in a live match") then return end
            K.ShowLoading("arrived in a live match")
        end
        return
    end
    if LS.wasLive == false and live then K.ShowLoading("match is live") end
    LS.wasLive = live
end)
OX.GameLoop(1000, function()
    local f = io.open(MOD_DIR .. "loading.now", "r")
    if f then f:close(); os.remove(MOD_DIR .. "loading.now"); K.ShowLoading("loading.now") end
end)
end

do -- ============================================================ REAL FACTION DEFINITIONS (experimental)
-- The three faction data assets were deleted; the game's own UI/pregame code still reads
-- UPortalWarsFactionDefinitionSubsystem.Factions. factiondefs.now = read-only report,
-- makefactions.now = create Sabrask/Meridian/Aeros at runtime from Generic's working parts.
local FD = {}

local function Subsystem()
    local ss
    pcall(function()
        for _, o in ipairs(FindAllOf("PortalWarsFactionDefinitionSubsystem") or {}) do
            if OX.Valid(o) and not OX.IsCDO(o) then ss = o end
        end
    end)
    return ss
end
local function Settings()
    local cdo
    pcall(function() cdo = StaticFindObject("/Script/PortalWarsCore.Default__PortalWarsFactionSettings") end)
    return OX.Valid(cdo) and cdo or nil
end
local function Txt(v) local t = "" pcall(function() t = v:ToString() end) return t end
local function SoftPath(sp)
    local t = ""
    pcall(function() t = OX.Str(sp.ObjectPtr and sp:ToSoftObjectPath() or "") end)
    if t == "" then pcall(function() t = sp:ToString() end) end
    return t
end

local function Describe(def, L)
    L[#L + 1] = "  " .. OX.Str(OX.Call(def, "GetFullName"))
    pcall(function() L[#L + 1] = "    InternalName=" .. OX.Str(def.InternalName) .. " Priority=" .. tostring(def.Priority) end)
    pcall(function() L[#L + 1] = "    Name='" .. Txt(def.HumanReadableName) .. "' Sub='" .. Txt(def.HumanReadableSubtitle) .. "'" end)
    pcall(function() L[#L + 1] = "    Desc='" .. Txt(def.HumanReadableDescription) .. "'" end)
    for _, k in ipairs({ "PawnData", "LoadoutDefinition", "CustomLoadoutDefinition", "TeamGrantedAbilitySet" }) do
        pcall(function() local v = def[k]; L[#L + 1] = "    " .. k .. "=" .. (OX.Valid(v) and OX.Str(OX.Call(v, "GetFullName")) or "none") end)
    end
    pcall(function() L[#L + 1] = "    ItemTag=" .. OX.Str(def.ItemTag.TagName) end)
    pcall(function() L[#L + 1] = "    DefaultLoadouts=" .. tostring(#def.DefaultLoadouts) end)
    pcall(function() L[#L + 1] = "    Passive='" .. Txt(def.PassiveAbilityDisplayDetails.Title) .. "' Team='" .. Txt(def.TeamPassiveAbilityDisplayDetails.Title) .. "'" end)
    pcall(function() L[#L + 1] = "    Brand=" .. SoftPath(def.BrandDefinition) end)
    pcall(function() local c = def.UIColor; L[#L + 1] = string.format("    UIColor=%.2f,%.2f,%.2f", c.R, c.G, c.B) end)
end

FD.Report = function()
    local L = { "# faction definitions " .. os.date("%H:%M:%S") }
    local st = Settings()
    L[#L + 1] = "settings: " .. (st and ("bOnlyUseGenericFaction=" .. tostring(st.bOnlyUseGenericFaction) .. " generic=" .. OX.Str(st.GenericFactionInternalName)) or "NOT found")
    local ss = Subsystem()
    L[#L + 1] = "subsystem: " .. (ss and "found" or "NOT found")
    -- every faction definition object loaded anywhere (assets, not just the subsystem list)
    local nd = 0
    pcall(function()
        for _, d in ipairs(FindAllOf("PortalWarsFactionDefinition") or {}) do
            if OX.Valid(d) and not OX.IsCDO(d) then nd = nd + 1; Describe(d, L) end
        end
    end)
    L[#L + 1] = "faction definition objects loaded: " .. nd
    -- which world subsystems / game-state components exist (to see what a match brings)
    for _, cls in ipairs({ "PortalWarsUIPregameLoadoutWrapperAssignmentComponent", "PortalWarsHangmanPregameInputComponent",
                           "PortalWarsUILoadoutFactionSelectionViewModel", "PortalWarsUIFactionViewModel" }) do
        local n = 0
        pcall(function() for _, o in ipairs(FindAllOf(cls) or {}) do if OX.Valid(o) and not OX.IsCDO(o) then n = n + 1 end end end)
        L[#L + 1] = cls .. ": " .. n
    end
    if ss then
        local n = 0
        pcall(function() ss.Factions:ForEach(function(_, e) n = n + 1; Describe(e:get(), L) end) end)
        L[#L + 1] = "Factions in subsystem: " .. n
    end
    -- selection components on player states
    for _, cls in ipairs({ "PortalWarsFactionSelectionComponent", "PortalWarsFactionPregameSelectionComponent" }) do
        local n = 0
        pcall(function()
            for _, c in ipairs(FindAllOf(cls) or {}) do
                if OX.Valid(c) and not OX.IsCDO(c) then
                    n = n + 1
                    local avail, sel = 0, "none"
                    pcall(function() avail = #c.AvailableFactions end)
                    pcall(function() sel = OX.Valid(c.SelectedFaction) and OX.Str(c.SelectedFaction.InternalName) or "none" end)
                    L[#L + 1] = string.format("%s #%d available=%d selected=%s", cls, n, avail, sel)
                end
            end
        end)
        if n == 0 then L[#L + 1] = cls .. ": none" end
    end
    local f = io.open(MOD_DIR .. "factiondefs.txt", "w")
    if f then f:write(table.concat(L, NL) .. NL); f:close() end
    Log("factiondefs: " .. #L .. " lines -> factiondefs.txt")
end

-- data for the three factions (text from the original select screen)
local MAKE = {
    { id = "Sabrask", color = { R = 0.95, G = 0.42, B = 0.18, A = 1 }, prio = 3,
      sub = "SABRASK", desc = "To honor their Martian homeland, Sabrask Aces defend their teams with strength and explosive force.",
      passive = { "FORTITUDE", "Equipment recharges faster for you and your teammates." } },
    { id = "Meridian", color = { R = 0.62, G = 0.50, B = 1.0, A = 1 }, prio = 2,
      sub = "MERIDIAN", desc = "Meridian Aces support their teams with healing technology, energy-based weaponry, and even the power to manipulate time.",
      passive = { "WELLNESS", "Faster health regeneration for you and your teammates." } },
    { id = "Aeros", color = { R = 1.0, G = 0.35, B = 0.50, A = 1 }, prio = 1,
      sub = "AEROS", desc = "Fast and agile, Aeros Aces use their master portal skills to control any arena.",
      passive = { "TASKMASTER", "Faster ability cooldown for you and your teammates." } },
}

FD.Make = function()
    local ss = Subsystem()
    if not ss then Log("makefactions: no faction subsystem in this world (training grounds has none; try a custom match)") return end
    local generic
    pcall(function() ss.Factions:ForEach(function(_, e) if not generic then generic = e:get() end end) end)
    if not OX.Valid(generic) then Log("makefactions: no Generic faction to copy from") return end
    local cls
    pcall(function() cls = StaticFindObject("/Script/PortalWarsCore.PortalWarsFactionDefinition") end)
    if not OX.Valid(cls) then Log("makefactions: faction definition class not found") return end
    local made = 0
    for _, m in ipairs(MAKE) do
        local exists = false
        pcall(function() ss.Factions:ForEach(function(_, e) if OX.Str(e:get().InternalName) == m.id then exists = true end end) end)
        if not exists then
            local def
            local ok, err = pcall(function()
                def = StaticConstructObject(cls, ss, FName("OX_Faction_" .. m.id))
                -- working parts copied from Generic (character, loadouts, ability set)
                for _, k in ipairs({ "PawnData", "LoadoutDefinition", "CustomLoadoutDefinition", "TeamGrantedAbilitySet" }) do
                    pcall(function() def[k] = generic[k] end)
                end
                pcall(function() def.ItemTag = generic.ItemTag end)
                def.InternalName = FName(m.id)
                def.Priority = m.prio
                def.HumanReadableName = FText(m.sub)
                def.HumanReadableSubtitle = FText(m.sub)
                def.HumanReadableDescription = FText(m.desc)
                def.UIColor = m.color
                pcall(function()
                    def.PassiveAbilityDisplayDetails.Title = FText(m.passive[1])
                    def.PassiveAbilityDisplayDetails.Description = FText(m.passive[2])
                    def.TeamPassiveAbilityDisplayDetails.Title = FText(m.passive[1])
                    def.TeamPassiveAbilityDisplayDetails.Description = FText(m.passive[2])
                end)
                local n = #ss.Factions
                ss.Factions[n + 1] = def                -- held by the subsystem (keeps it alive)
            end)
            if ok and OX.Valid(def) then made = made + 1 else Log("makefactions: " .. m.id .. " failed: " .. tostring(err)) end
        end
    end
    local st = Settings()
    if st then pcall(function() st.bOnlyUseGenericFaction = false end) end
    Log("makefactions: created " .. made .. " faction definition(s); generic-only switched off: " .. tostring(st and st.bOnlyUseGenericFaction == false))
    FD.Report()
end

K.FD = FD
end

-- NATIVE FACTION EQUIP TEST (2026-12-09, "pull the old code"): the original selector is native C++ that still ships:
-- UPortalWarsPlayerLoadoutSubsystem:EquipFaction(def). One-shot, file triggered (native_<faction>.now), main menu only.
-- Writes nativeequip.txt: the faction assets, every live faction definition, the call result, what the game reports after.
function K.NativeEquip(want)
    local L, NL = {}, string.char(10)
    local function add(x) L[#L + 1] = x end
    local function fname(o) local r = "?"; pcall(function() r = o:GetFullName() end); return r end
    local function str(v) local r = tostring(v); pcall(function() r = v:ToString() end); return r end
    add("# native equip test " .. os.date("%H:%M:%S") .. " want=" .. want)
    if MatchLive() then add("match live: skipped (menu only)") end
    for _, n in ipairs({ "Aeros", "Meridian", "Sabrask" }) do
        local o = LoadObject("/FCT_" .. n .. "/FCT_" .. n .. ".FCT_" .. n)
        add("asset FCT_" .. n .. ": " .. (o and fname(o) or "missing"))
    end
    local pick
    for _, d in ipairs(FindAllOf("PortalWarsFactionDefinition") or {}) do
        if OX.Valid(d) and not OX.IsCDO(d) then
            local iname = "?"; pcall(function() iname = str(d.InternalName) end)
            local fn = fname(d)
            add("def " .. iname .. " = " .. fn)
            local ours = fn:find("OX_Faction_", 1, true) ~= nil
            if iname:lower() == want:lower() and (not pick or (pick.ours and not ours)) then pick = { d = d, ours = ours } end
        end
    end
    local subs = {}
    for _, cls in ipairs({ "PortalWarsPlayerLoadoutSubsystem", "PortalWarsFactionDefinitionSubsystem" }) do
        for _, x in ipairs(FindAllOf(cls) or {}) do
            if OX.Valid(x) and not OX.IsCDO(x) then subs[#subs + 1] = x; add("subsystem " .. cls .. ": " .. fname(x)) end
        end
    end
    if not pick then add("no definition named " .. want) end
    if pick and not MatchLive() then
        add("using " .. (pick.ours and "OX-made" or "REAL") .. " definition " .. fname(pick.d))
        for _, sub in ipairs(subs) do
            if OX.ClassName(sub) == "PortalWarsPlayerLoadoutSubsystem" then
                local ok, err = pcall(function() sub:EquipFaction(pick.d) end)
                add("EquipFaction -> " .. (ok and "ok" or ("error: " .. tostring(err))))
                for _, getter in ipairs({ "GetEquippedFaction", "GetCurrentFaction", "GetSelectedFaction", "GetFaction" }) do
                    local okg, r = pcall(function() return sub[getter](sub) end)
                    if okg and r ~= nil then add(getter .. " -> " .. (OX.Valid(r) and fname(r) or tostring(r))) end
                end
            end
        end
    end
    local f = io.open(MOD_DIR .. "nativeequip.txt", "w")
    if f then f:write(table.concat(L, NL) .. NL); f:close() end
    Log("native equip: " .. #L .. " lines -> nativeequip.txt")
end

do -- ============================================================ REAL FACTION PANEL (game widget, fed by OX)
-- The game's own WBP_Loadout_FactionDescription lives (collapsed) inside the Change Loadout screen. This switches it
-- visible and fills its own slots with the picked class: logo + name, lore, Ability row, Trait row.
local RP = { shown = {} }
local function SetT(w, txt)
    if OX.Valid(w) then pcall(function() w:SetText(FText(txt)) end) end
end
local function SetImg(w, path)
    if not OX.Valid(w) then return end
    local tex = LoadObject(FullPath(path))
    if tex then pcall(function() w:SetBrushFromTexture(tex, false) end) end
end
local function Show(w)
    if OX.Valid(w) then pcall(function() w:SetVisibility(4) end) end      -- SelfHitTestInvisible
end
local function FillAbility(ad, info, keyText, passive)
    if not OX.Valid(ad) then return end
    Show(ad)
    SetT(OX.Prop(ad, "TXT_AbilityTitle"), info.name)
    SetT(OX.Prop(ad, "TXT_Title"), info.name)
    SetT(OX.Prop(ad, "TXT_AbilityDescription"), info.desc)
    SetImg(OX.Prop(ad, "IMG_AbilityIcon"), info.icon)
    local pas = OX.Prop(ad, "Passive")
    if OX.Valid(pas) then pcall(function() pas:SetVisibility(passive and 4 or 1) end) end
    SetT(OX.Prop(ad, "TXT_Passive"), passive and "Passive" or keyText)
end

RP.LOADOUT = "/Game/UI/MainMenu/Loadout/WBP_S_LoadoutSelection_V2.WBP_S_LoadoutSelection_V2_C"
RP.LoadoutOpen = function()
    if not OX.Valid(RP.loadoutCls) then
        RP.loadoutCls = nil
        if os.clock() < (RP.clsAt or 0) then return false end
        RP.clsAt = os.clock() + 30                      -- a missing class costs 20-40 ms to look up: not more than every 30 s
        local c = StaticFindObject(RP.LOADOUT)
        if not OX.Valid(c) then return false end
        RP.loadoutCls = c
    end
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then return false end
    if not OX.Valid(RP.helpers) then RP.helpers = StaticFindObject("/Script/UI1047.Default__UI1047Helpers") end
    local mgr = OX.Valid(RP.helpers) and OX.Call(RP.helpers, "GetSceneManager", pc) or nil
    local scene = OX.Valid(mgr) and OX.Call(mgr, "FindSceneOfClass", RP.loadoutCls) or nil
    local open = OX.Valid(scene)
    if open ~= RP.wasOpen then RP.wasOpen = open; Log("realpanel: Change Loadout screen " .. (open and "open" or "closed")) end
    return open
end
RP.Fill = function(force)
    if AB.classes ~= 1 then return 0 end
    local c = K.CLASSES[K.MyClass]
    if not c then return 0 end
    local n = 0
    for _, fd in ipairs(FindAllOf("WBP_Loadout_FactionDescription_C") or {}) do
        if OX.Valid(fd) and not OX.IsCDO(fd) then
            n = n + 1
            Show(fd)
            RP.shown[OX.Addr(fd)] = fd
            pcall(function() fd:SetTitleInfo(FText(c.name), FText(c.lore)) end)
            SetImg(OX.Prop(fd, "BigFactionIcon"), c.emblem)
            local logos = OX.Prop(fd, "WBP_Common_FactionHorizontalLogos")
            if OX.Valid(logos) then
                Show(logos)
                SetT(OX.Prop(logos, "TXT_FactionName"), c.name)
                SetImg(OX.Prop(logos, "IMG_FactionIcon"), c.emblem)
                SetImg(OX.Prop(logos, "IMG_FactionIcon_BIG"), c.emblem)
            end
            FillAbility(OX.Prop(fd, "Ability"), c.ab, tostring(AB.wall_key):upper(), false)
            FillAbility(OX.Prop(fd, "Trait"), c.passive, "", true)
            FillAbility(OX.Prop(fd, "TeamTrait"), c.passive, "", true)
            -- the three rich text blocks under the title: lore lines
            SetT(OX.Prop(fd, "UI1047RichTextBlock"), c.lore)
        end
    end
    if force or n > 0 then Log("realpanel: filled " .. n .. " real faction panel(s) with " .. c.name) end
    return n
end

-- keep it filled while the loadout screen is open (the game re-hides / re-binds it)
local last = 0
OX.GameLoop(2000, function()
    if AB.classes ~= 1 or AB.real_panel ~= 1 then return end
    -- BUG 1 (2026-12-09, Takedown): the game reuses the loadout screen for the respawn picker (PREV/NEXT/CONFIRM).
    -- The faction panel we switched visible stayed visible there as a dark slab over half the screen.
    -- In a match: put back every panel we showed (Collapsed), no searches.
    if MatchLive() then
        if next(RP.shown) then
            for k, fd in pairs(RP.shown) do
                if OX.Valid(fd) then pcall(function() fd:SetVisibility(1) end) end
                RP.shown[k] = nil
            end
            Log("realpanel: match live - faction panel hidden again (respawn picker stays clean)")
        end
        return
    end
    if AB.factions ~= 1 then return end       -- 2026-12-16: a 10 ms widget search every 2 s in menus, for a mode that is off
    -- 2026-12-18 (Kup's BR log: 26-27 frames a minute of ~30 ms, "line 3685"): in a BR pre-game the match isn't "live", so this
    -- searched every object every 2 s in the drop ship. The loadout screen with the faction panel is a menu: search only there.
    if OX.InMatch() or MyPawn() then return end
    -- 2026-12-19 (kup's logs: 29-30 ms here every 2 s in menus): the search below walked every object whatever screen was up.
    -- Ask the game's screen manager first whether the Change Loadout screen is open (one cheap call); search only then.
    if not RP.LoadoutOpen() then RP.fdList = nil return end
    -- 2026-12-20 (Kup's 0.3.19 logs: 13-15 ms here every 2 s for minutes in menus): the screen manager keeps the loadout
    -- screen listed, so this widget search ran every 2 s. Search once per opening (and at most every 20 s), reuse the list.
    local fresh = RP.fdList and #RP.fdList > 0
    if fresh then for _, fd in ipairs(RP.fdList) do if not OX.Valid(fd) then fresh = false break end end end
    if not fresh then
        if os.clock() < (RP.fdAt or 0) then return end
        RP.fdAt = os.clock() + 20
        RP.fdList = {}
        pcall(function() for _, fd in ipairs(FindAllOf("WBP_Loadout_FactionDescription_C") or {}) do table.insert(RP.fdList, fd) end end)
    end
    local any = false
    pcall(function()
        for _, fd in ipairs(RP.fdList) do
            if OX.Valid(fd) and not OX.IsCDO(fd) then
                -- only while its screen is actually up
                local p = OX.Call(fd, "GetParent")
                if OX.Valid(p) and OX.Call(p, "IsVisible") == true then any = true end
            end
        end
    end)
    if any and os.clock() - last > 1.5 then last = os.clock(); pcall(RP.Fill, false) end
end)
K.RP = RP
end

do -- ============================================================ REAL Q ABILITY TILE (game widget WBP_HUD_Ability)
-- Arena Reloaded never creates the original ability tile. OX creates the game's own WBP_HUD_Ability and puts it
-- in the HUD's equipment strip (left of G), then drives its own parts: AbilityIcon, TXT_Cooldown, NOTREADY.
local RA = { w = nil, slotParent = nil, last = nil }
local ABILITY_READY = { wall = function() return WallReadyAt end, slam = function() return SlamReadyAt end,
                        rush = function() return RushReadyAt end, hack = function() return HackReadyAt end }

-- the HUD's equipment strip container: the parent of the equipment widget that holds the visible ability background
local function StripContainer(onlyG, second)                -- onlyG: just the G tile | second: just the portal launcher
    -- the equipment widget itself (the G slot); its parent is the HUD strip it sits in
    for _, eq in ipairs(not second and FindAllOf("WBP_HUD_Equipment_C") or {}) do
        if OX.Valid(eq) and not OX.IsCDO(eq) and OX.Call(eq, "IsVisible") == true then
            local container = OX.Call(eq, "GetParent")
            if OX.Valid(container) then return container, eq end
        end
    end
    if onlyG then return nil end                           -- 2026-12-25: half of the 37-62 ms after a drop, and its answer was thrown away
    -- some HUD layouts have no separate equipment widget: anchor on the portal launcher (Right Ctrl) instead
    for _, pl in ipairs(FindAllOf("WBP_HUD_PortalLauncher_C") or {}) do
        if OX.Valid(pl) and not OX.IsCDO(pl) and OX.Call(pl, "IsVisible") == true then
            local container = OX.Call(pl, "GetParent")
            if OX.Valid(container) then return container, pl end
        end
    end
end

local function Part(name)
    if not OX.Valid(RA.w) then return nil end
    local v = OX.Prop(RA.w, name)
    if OX.Valid(v) then return v end
    local tree = OX.Prop(RA.w, "WidgetTree")
    local found
    if OX.Valid(tree) then pcall(function() found = tree:FindWidget(FName(name)) end) end
    return OX.Valid(found) and found or nil
end

local function Install()
    -- 2026-12-25 (dubl: 65-73 ms in one frame, twice a match): two searches through all objects, now half a second apart
    local second = RA.second == true
    RA.second = nil
    local container, equip = StripContainer(not second, second)
    if not container and not second then RA.second = true; return false, "second search" end
    -- our tile anywhere else (e.g. next to the portal launcher from an older placement): take it out
    -- 2026-12-16: each of these searches costs 20-30 ms in a full match, so this one runs once per match
    local here = OX.Addr(OX.GetGameState())
    -- 2026-12-25 (Plaiz + Dubl: 81-100 ms on maps without a slot): nothing to tidy next to a slot that isn't there
    -- 2026-12-26 (owner's drop: 127 ms in one frame): this search runs a second later, on its own; the tile just placed sits in the right place
    if container and RA.tidied ~= here then RA.tidied = here; OX.Later(1000, function() pcall(function()
        if not OX.Valid(container) or OX.Addr(OX.GetGameState()) ~= here then return end
        local all = FindAllOf("WBP_HUD_Ability_C") or {}
        if #all > 0 then Log("realability: " .. #all .. " Q tile(s) exist; equipment slot " .. (container and "found" or "not found")) end
        for _, w in ipairs(all) do
            if OX.Valid(w) and not OX.IsCDO(w) then
                local par = OX.Call(w, "GetParent")
                if OX.Valid(par) and (not container or OX.Addr(par) ~= OX.Addr(container)) then
                    pcall(function() w:RemoveFromParent() end)
                    Log("realability: removed a Q tile from the wrong place (" .. OX.ClassName(par) .. ")")
                end
            end
        end
    end) end) end
    if not container then return false, "no equipment slot in this HUD (the Q tile waits for one)" end
    -- already there (e.g. after a mod reload)? reuse, never duplicate
    local n = tonumber(OX.Call(container, "GetChildrenCount")) or 0
    for i = 0, n - 1 do
        local c = OX.Call(container, "GetChildAt", i)
        if OX.Valid(c) and OX.ClassName(c) == "WBP_HUD_Ability_C" then RA.w, RA.slotParent, RA.equip = c, container, equip; RA.Place(c, equip) return true, "reused" end
    end
    local cls = LoadClass("/Game/UI/HUD/Ability/WBP_HUD_Ability")
    local _, pc = MyPawn()
    if not OX.Valid(pc) then pc = OX.LocalPC() end
    local wbl = CDO("/Script/UMG.Default__WidgetBlueprintLibrary", "wbl")
    local w
    pcall(function() w = wbl:Create(pc, cls, pc) end)
    if not OX.Valid(w) then return false, "could not create WBP_HUD_Ability" end
    local ok = pcall(function() container:InsertChildAt(0, w) end)
    if not ok then ok = pcall(function() container:AddChild(w) end) end
    if not ok then return false, "could not add to " .. OX.ClassName(container) end
    RA.equip = equip
    RA.Place(w, equip)
    RA.w, RA.slotParent, RA.last = w, container, nil
    Log("realability: original Q ability tile placed in " .. OX.ClassName(container) .. " (next to " .. OX.ClassName(equip) .. ")")
    return true
end

-- in an overlay both tiles would stack: copy the equipment tile's alignment and sit one tile to its left
function RA.Place(w, equip)
    if not OX.Valid(w) or not OX.Valid(equip) then return end
    local offset = OX.ClassName(equip):find("PortalLauncher") and AB.ability_offset_portal or AB.ability_offset
    RA.placedOffset = AB.ability_offset
    pcall(function()
        local mine, theirs = w.Slot, equip.Slot
        if OX.Valid(mine) and OX.Valid(theirs) then
            local h, v = 3, 3
            pcall(function() h = theirs.HorizontalAlignment end)
            pcall(function() v = theirs.VerticalAlignment end)
            pcall(function() mine:SetHorizontalAlignment(h) end)
            pcall(function() mine:SetVerticalAlignment(v) end)
            local pad = { Left = 0, Top = 0, Right = 0, Bottom = 0 }
            pcall(function() local tp = theirs.Padding; pad = { Left = tp.Left, Top = tp.Top, Right = tp.Right, Bottom = tp.Bottom } end)
            pad.Right = (pad.Right or 0) + offset
            pad.Bottom = (pad.Bottom or 0) + AB.ability_raise
            pcall(function() mine:SetPadding(pad) end)
        end
    end)
end

local function Update()
    local c = K.CLASSES[K.MyClass]
    if not c then return end
    local ready = ABILITY_READY[c.ability]
    local left = ready and (ready() - os.clock()) or 0
    local secs = left > 0 and math.ceil(left) or 0
    local key = K.MyClass .. ":" .. secs
    if RA.last == key then return end
    local classChanged = not RA.last or RA.last:match("^(%a+)") ~= K.MyClass or RA.iconScale ~= AB.ability_icon_scale
    RA.iconScale = AB.ability_icon_scale
    RA.last = key
    if classChanged then
        -- the tile's "ready" flash lines are driven by an animation we don't play: keep them hidden
        for _, nm in ipairs({ "FlyingLines", "FlyingLines2", "FlyingStroke", "FlyingLines_1" }) do
            local fx = Part(nm)
            if fx then pcall(function() fx:SetVisibility(1) end) end
        end
        local icon = Part("AbilityIcon")
        local tex = LoadObject(FullPath(c.ab.icon))
        if icon and tex then pcall(function() icon:SetBrushFromTexture(tex, false) end) end
        if icon then pcall(function() icon:SetRenderScale({ X = AB.ability_icon_scale, Y = AB.ability_icon_scale }) end) end
        local sw = Part("IconSwitcher")
        if sw then pcall(function() sw:SetActiveWidgetIndex(0) end) end
    end
    local cd = Part("TXT_Cooldown")
    if cd then
        pcall(function() cd:SetText(FText(secs > 0 and tostring(secs) or "")) end)
        pcall(function() cd:SetVisibility(secs > 0 and 4 or 1) end)
    end
    local nr = Part("NOTREADY")
    if nr then pcall(function() nr:SetVisibility(secs > 0 and 4 or 1) end) end
end

OX.GameLoop(200, function()
    if AB.classes ~= 1 or AB.real_ability_tile ~= 1 then return end
    -- 2026-12-19 (13 friend logs: 388 hitches at this loop, only ~21 named by the step timers): time the match check too
    local tM = os.clock()
    local liveNow, liveWhy = MatchLive()
    RA.Slow("match check", tM, tostring(liveWhy))
    if not liveNow then
        RA.w, RA.slotParent, RA.last = nil, nil, nil                  -- forget, never touch
        -- 2026-12-10: the retry back-off reset here too, and in a BR "live" flips during the drop, so Install
        -- (a 45 ms HUD search) ran ~every second (22 hitches a minute). Back-off now resets only in menus.
        if OX.Lower(OX.ClassName(OX.GetGameState())):find("menu", 1, true) then RA.fails, RA.next, RA.installs = 0, 0, 0 end
        return
    end
    -- 2026-12-15: placed before the G tile was on screen, it sat on top of the Right Ctrl tile. As soon as the G tile is there
    -- (looked for after the BR drop, then every 15 s, at most 4 times), put it in its normal place.
    if RA.w and OX.Valid(RA.w) and OX.Valid(RA.equip) and OX.ClassName(RA.equip):find("PortalLauncher", 1, true) then
        local w = OX.Addr(OX.GetGameState())
        if RA.moveWorld ~= w then RA.moveWorld, RA.moves, RA.moveAt = w, 0, os.clock() + 10 end
        if RA.moves < 2 and os.clock() > RA.moveAt then     -- 2026-12-19: was 4; kup's logs: all 4 (45-70 ms each) came back empty
            RA.moves, RA.moveAt = RA.moves + 1, os.clock() + 15
            local tS = os.clock()
            local _, eq = StripContainer(true)
            RA.Slow("G tile search", tS, "move " .. tostring(RA.moves))
            if OX.Valid(eq) and not OX.ClassName(eq):find("PortalLauncher", 1, true) then
                pcall(function() RA.w:RemoveFromParent() end)
                RA.w, RA.slotParent, RA.last, RA.next, RA.fails = nil, nil, nil, 0, 0
                RA.installs = math.min(RA.installs or 0, 3)
                Log("realability: G tile is up, moving the Q tile next to it")
            end
        end
    end
    if not (RA.w and OX.Valid(RA.w) and OX.Call(RA.w, "GetParent") ~= nil) then
        RA.w = nil
        RA.next = RA.next or 0
        -- 2026-12-15 (Glacier): both tries were used up in the first 10 s, before the HUD was there, and the tile never came.
        -- No body = no HUD slot yet: don't spend a try. And once more from zero when the BR drop has started.
        local bd = Lib.BR.started and Lib.BR.world or nil
        if bd and RA.dropWorld ~= bd then RA.dropWorld = bd; RA.fails, RA.installs, RA.next = 0, 0, os.clock() + 8 end
        if os.clock() < RA.next then return end
        if not MyPawn() then RA.next = os.clock() + 2 return end
        -- 2026-12-20 (Kup's 0.3.19 logs: 52 tries of 68-190 ms, always "no equipment slot", 2 per match): a map whose HUD
        -- had no slot twice won't grow one next match either. Remember it per map for this game session.
        local mapKey = ""
        pcall(function() mapKey = OX.GetGameState():GetFullName():match("%s(/[^%.]+)") or "" end)
        RA.noSlotMap = RA.noSlotMap or {}
        if mapKey ~= "" and RA.noSlotMap[mapKey] then RA.next = os.clock() + 1e9 return end
        -- 2026-12-09 STUTTER: Install() scans three widget classes (20-30 ms). Every 10 s with no equipment slot
        -- (Training Grounds) that was a hitch every 10 s. Back off: 10, 20, 40 ... up to 5 min, reset per match.
        RA.fails = RA.fails or 0
        RA.next = os.clock() + math.min(300, 10 * 2 ^ RA.fails)
        local tI = os.clock()
        local ok, why = Install()
        if why == "second search" then RA.Slow("install", tI, why); RA.next = os.clock() + 0.5 return end
        RA.Slow("install", tI, tostring(why) .. " (try " .. tostring((RA.installs or 0) + 1) .. ", fails " .. tostring(RA.fails) .. ")")
        RA.installs = (RA.installs or 0) + 1
        if ok and RA.installs < 4 then RA.fails = 0 else RA.fails = RA.fails + 1 end   -- placed but keeps vanishing: back off too
        -- 2026-12-10: modes with no equipment slot never get one; 2 misses -> stop trying until the next match
        -- (each try is a 20-50 ms hitch). RA.next resets to 0 when the match ends.
        -- 2026-12-12: the give-up never fired - Install's message is "no equipment slot in this HUD", not "slot not found"
        if not ok and RA.fails >= 2 and (tostring(why):find("slot not found", 1, true) or tostring(why):find("no equipment slot", 1, true)) then
            RA.next = os.clock() + 1e9
            if mapKey ~= "" and not RA.noSlotMap[mapKey] then RA.noSlotMap[mapKey] = true; Log("realability: no Q slot on " .. mapKey .. " - not searching there again this session") end
        end
        -- 2026-12-11 BR test: the tile was placed, vanished, and was searched for again about once a minute
        -- (35-60 ms each). After 5 searches in one match, stop until the next menu.
        if RA.installs >= 5 then RA.next = os.clock() + 1e9 end
        if not ok and RA.loggedWhy ~= why then RA.loggedWhy = why; Log("realability: " .. tostring(why)) end
        return
    end
    if RA.placedOffset ~= AB.ability_offset or RA.placedRaise ~= AB.ability_raise then
        RA.placedRaise = AB.ability_raise
        RA.Place(RA.w, RA.equip)
    end
    local tU = os.clock()
    pcall(Update)
    RA.Slow("tile update", tU, "")
end)
-- 2026-12-18 (logs: "OXFactions spike: 15-19 ms (line 3849)" about every 10 s in a 19-player match, cause unknown): say which
-- step of this loop was slow. At most 15 lines per world.
function RA.Slow(what, t0, detail)
    local ms = (os.clock() - t0) * 1000
    if ms < 8 then return end
    local w = OX.Addr(OX.GetGameState())
    if RA.slowWorld ~= w then RA.slowWorld, RA.slowN = w, 0 end
    RA.slowN = RA.slowN + 1
    if RA.slowN <= 15 then Log(string.format("realability slow: %s %.0f ms %s | live %s, tile %s", what, ms, detail or "",
        tostring(MatchLive()), tostring(RA.w ~= nil))) end
end
K.RA = RA
end

OX.GameLoop(2000, function()
    for _, t in ipairs({ { "scan.now", Scan }, { "on.now", D.SwitchOn }, { "load.now", D.LoadFactions }, { "registry.now", D.Registry }, { "assets.now", function() D.SearchAssets() end }, { "equip.now", D.SearchEquipment }, { "slam.now", GroundSlam }, { "rush.now", AdrenalineRush }, { "hack.now", WallHack }, { "wall.now", BarrierWall }, { "wallprobe.now", D.WallProbe }, { "on_factions.now", function() SetFactionsSetting(true); Log("factions: ON") end },
        { "off_factions.now", function() SetFactionsSetting(false); Log("factions: OFF") end },
        { "net_wall.now", function() LoopbackTest("wall") end }, { "net_slam.now", function() LoopbackTest("slam") end },
        { "net_rush.now", function() LoopbackTest("rush") end }, { "net_hack.now", function() LoopbackTest("hack") end },
        { "frag.now", FragGrenade }, { "smoke.now", SmokeGrenade }, { "heal.now", HealGrenade }, { "stim.now", StimShot },
        { "net_frag.now", function() LoopbackTest("frag") end }, { "strip.now", function()
            local L = {}
            for _, cls in ipairs({ "WBP_HUD_Ability_C", "WBP_HUD_Equipment_C", "WBP_HUD_PortalLauncher_C", "WBP_HUDAbilitiesBackground_C" }) do
                local n = 0
                for _, w in ipairs(FindAllOf(cls) or {}) do
                    if OX.Valid(w) and not OX.IsCDO(w) then
                        n = n + 1
                        local chain, p = {}, w
                        for _ = 1, 4 do p = OX.Call(p, "GetParent"); if not OX.Valid(p) then break end; local nm = ""; pcall(function() nm = OX.Str(p:GetFName()) end); chain[#chain + 1] = OX.ClassName(p) .. ":" .. nm end
                        local owner = ""
                        pcall(function() owner = OX.ClassName(w:GetOuter():GetOuter()) end)
                        L[#L + 1] = string.format("%s #%d visible=%s vis=%s owner=%s parents=%s", cls, n, tostring(OX.Call(w, "IsVisible")),
                            tostring(OX.Call(w, "GetVisibility")), owner, table.concat(chain, " < "))
                    end
                end
                if n == 0 then L[#L + 1] = cls .. ": none" end
            end
            for _, l in ipairs(L) do Log("strip: " .. l) end
        end }, { "makeability.now", function()
            local L = {}
            local cls = LoadClass("/Game/UI/HUD/Ability/WBP_HUD_Ability")
            L[#L + 1] = "class: " .. (cls and OX.Str(OX.Call(cls, "GetFullName")) or "NOT loaded")
            local _, pc = MyPawn()
            if not OX.Valid(pc) then pc = OX.LocalPC() end
            local w
            local wbl = CDO("/Script/UMG.Default__WidgetBlueprintLibrary", "wbl")
            local ok, err = pcall(function() w = wbl:Create(pc, cls, pc) end)
            L[#L + 1] = "WidgetBlueprintLibrary.Create: ok=" .. tostring(ok) .. " widget=" .. tostring(OX.Valid(w)) .. " err=" .. tostring(err)
            if not OX.Valid(w) then
                local ok2, err2 = pcall(function() w = StaticConstructObject(cls, pc) end)
                L[#L + 1] = "StaticConstructObject: ok=" .. tostring(ok2) .. " widget=" .. tostring(OX.Valid(w)) .. " err=" .. tostring(err2)
            end
            if OX.Valid(w) then
                K.AbilityWidget = w
                local function walk(x, depth)
                    if not OX.Valid(x) or depth > 7 then return end
                    local nm = ""
                    pcall(function() nm = OX.Str(x:GetFName()) end)
                    L[#L + 1] = string.rep("  ", depth) .. OX.ClassName(x) .. " " .. nm
                    local n = tonumber(OX.Call(x, "GetChildrenCount")) or 0
                    for i = 0, math.min(n, 30) - 1 do walk(OX.Call(x, "GetChildAt", i), depth + 1) end
                    local c = OX.Call(x, "GetContent")
                    if OX.Valid(c) then walk(c, depth + 1) end
                end
                local tree = OX.Prop(w, "WidgetTree")
                L[#L + 1] = "tree: " .. tostring(OX.Valid(tree))
                if OX.Valid(tree) then walk(OX.Prop(tree, "RootWidget"), 1) end
            end
            -- the abilities strip: parents of the visible ability background
            for _, bg in ipairs(FindAllOf("WBP_HUDAbilitiesBackground_C") or {}) do
                if OX.Valid(bg) and not OX.IsCDO(bg) and OX.Call(bg, "IsVisible") == true then
                    local p = bg
                    for i = 1, 8 do
                        p = OX.Call(p, "GetParent")
                        if not OX.Valid(p) then break end
                        local nm = ""
                        pcall(function() nm = OX.Str(p:GetFName()) end)
                        local kids = {}
                        local n = tonumber(OX.Call(p, "GetChildrenCount")) or 0
                        for k = 0, math.min(n, 12) - 1 do
                            local c = OX.Call(p, "GetChildAt", k)
                            local cn = ""
                            pcall(function() cn = OX.Str(c:GetFName()) end)
                            kids[#kids + 1] = OX.ClassName(c) .. ":" .. cn
                        end
                        L[#L + 1] = "strip parent " .. i .. ": " .. OX.ClassName(p) .. ":" .. nm .. " kids=[" .. table.concat(kids, ", ") .. "]"
                    end
                end
            end
            local f = io.open(MOD_DIR .. "makeability.txt", "w")
            if f then f:write(table.concat(L, NL) .. NL); f:close() end
            Log("makeability: " .. #L .. " lines -> makeability.txt")
        end }, { "abilityhud.now", function()
            local L = {}
            local function walk(w, depth)
                if not OX.Valid(w) or depth > 7 then return end
                local name = ""
                pcall(function() name = OX.Str(w:GetFName()) end)
                local cn = OX.ClassName(w)
                local extra = ""
                if cn:find("Text") then pcall(function() extra = " text='" .. OX.Str(w:GetText()) .. "'" end) end
                L[#L + 1] = string.rep("  ", depth) .. cn .. " " .. name .. " vis=" .. tostring(OX.Call(w, "GetVisibility")) .. extra
                local n = tonumber(OX.Call(w, "GetChildrenCount")) or 0
                for i = 0, math.min(n, 30) - 1 do walk(OX.Call(w, "GetChildAt", i), depth + 1) end
                local content = OX.Call(w, "GetContent")
                if OX.Valid(content) then walk(content, depth + 1) end
                if depth > 0 and cn:find("^WBP_") then
                    local tree = OX.Prop(w, "WidgetTree")
                    if OX.Valid(tree) then walk(OX.Prop(tree, "RootWidget"), depth + 1) end
                end
            end
            for _, cls in ipairs({ "WBP_HUD_Ability_C", "WBP_HUDAbilitiesBackground_C", "WBP_HUD_Equipment_C", "WBP_CommonHUD_Slots_C" }) do
                local n = 0
                for _, w in ipairs(FindAllOf(cls) or {}) do
                    if OX.Valid(w) and not OX.IsCDO(w) then
                        n = n + 1
                        local chain, p = {}, w
                        for _ = 1, 5 do p = OX.Call(p, "GetParent"); if not OX.Valid(p) then break end; local nm = ""; pcall(function() nm = OX.Str(p:GetFName()) end); chain[#chain + 1] = OX.ClassName(p) .. ":" .. nm end
                        L[#L + 1] = "== " .. cls .. " #" .. n .. " visible=" .. tostring(OX.Call(w, "IsVisible")) .. " vis=" .. tostring(OX.Call(w, "GetVisibility")) .. " parents=" .. table.concat(chain, " < ")
                        if cls ~= "WBP_CommonHUD_Slots_C" then
                            local tree = OX.Prop(w, "WidgetTree")
                            if OX.Valid(tree) then walk(OX.Prop(tree, "RootWidget"), 1) end
                        end
                    end
                end
                if n == 0 then L[#L + 1] = "== " .. cls .. ": none in the HUD" end
            end
            local f = io.open(MOD_DIR .. "abilityhud.txt", "w")
            if f then f:write(table.concat(L, NL) .. NL); f:close() end
            Log("abilityhud: " .. #L .. " lines -> abilityhud.txt")
        end }, { "realpanel.now", function() K.RP.Fill(true) end },
        { "native_aeros.now", function() K.NativeEquip("Aeros") end }, { "native_meridian.now", function() K.NativeEquip("Meridian") end },
        { "native_sabrask.now", function() K.NativeEquip("Sabrask") end }, { "factiondefs.now", function() K.FD.Report() end }, { "makefactions.now", function() K.FD.Make() end }, { "realui.now", function()
            -- find the game's real faction/loadout widgets: where they are, visible or not, who holds them
            local L = {}
            for _, cls in ipairs({ "WBP_S_LoadoutSelection_V2_C", "WBP_Loadout_FactionDescription_C", "WBP_AbilityDescription_C",
                                   "WBP_Common_FactionHorizontalLogos_C", "WBP_Common_FactionDisplay_C", "WBP_LoadoutGrid_V2_C",
                                   "WBP_LoadoutLevelProgress_Faction_C", "WBP_HUD_Health_PortraitBG_C", "WBP_HUD_PlayerHealth_Main_C",
                                   "WBP_HUD_Equipment_C", "WBP_HUD_EquippedWeapon_C", "WBP_Input_FactionAbilityChord_C" }) do
                local n = 0
                for _, w in ipairs(FindAllOf(cls) or {}) do
                    if OX.Valid(w) and not OX.IsCDO(w) then
                        n = n + 1
                        local chain, p = {}, w
                        for _ = 1, 6 do
                            p = OX.Call(p, "GetParent")
                            if not OX.Valid(p) then break end
                            chain[#chain + 1] = OX.ClassName(p)
                        end
                        local outer = ""
                        pcall(function() outer = OX.ClassName(w:GetOuter()) end)
                        L[#L + 1] = string.format("%s #%d visible=%s vis=%s outer=%s parents=%s", cls, n, tostring(OX.Call(w, "IsVisible")),
                            tostring(OX.Call(w, "GetVisibility")), outer, table.concat(chain, " < "))
                    end
                end
                if n == 0 then L[#L + 1] = cls .. ": none" end
            end
            local f = io.open(MOD_DIR .. "realui.txt", "w")
            if f then f:write(table.concat(L, NL) .. NL); f:close() end
            Log("realui: " .. #L .. " lines -> realui.txt")
        end }, { "clearwalls.now", function()
            local n, seen = 0, 0
            pcall(function()
                for _, a in ipairs(FindAllOf("BP_SMSSLCreativeWallA4x4_C") or {}) do
                    if OX.Valid(a) and not OX.IsCDO(a) then
                        seen = seen + 1
                        local owner = OX.Call(a, "GetOwner")
                        Log("clearwalls: " .. OX.ClassName(a) .. " owner " .. (OX.Valid(owner) and OX.ClassName(owner) or "none"))
                        KillWall(a); n = n + 1
                    end
                end
            end)
            for _, w in ipairs(Walls) do w.gone = true end
            Walls = {}
            Log("clearwalls: removed " .. n .. " of " .. seen .. " walls")
        end }, { "selftest.now", function()
            -- damage then heal my own character, logging health each step (tests both effects)
            local me = MyPawn()
            if not me then Log("selftest: no character") return end
            local h0 = Health(me)
            local ok, err = DamageActor(me, me, 20)
            Log(string.format("selftest: damage 20 -> %s (%s), health %s -> %s", ok and "applied" or "FAILED", tostring(err), tostring(h0), tostring(Health(me))))
            OX.Later(600, function()
                Log("selftest: health 0.6s later " .. tostring(Health(me)))
                local h1 = Health(me)
                local ok2, err2 = HealActor(me, 15)
                Log(string.format("selftest: heal 15 -> %s (%s), health %s -> %s", ok2 and "applied" or "FAILED", tostring(err2), tostring(h1), tostring(Health(me))))
            end)
        end } }) do
        local f = io.open(MOD_DIR .. t[1], "r")
        if f then
            f:close(); os.remove(MOD_DIR .. t[1])
            local ok, err = pcall(t[2])
            if not ok then Log(t[1] .. " error: " .. tostring(err)) end
            return
        end
    end
end)

Log("Loaded. Drop scan.now or on.now in the OXFactions folder.")
