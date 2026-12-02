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
local function FactionSubsystem()
    if not OX.Valid(Subsystem) then pcall(function() Subsystem = FindFirstOf("PortalWarsFactionDefinitionSubsystem") end) end
    return OX.Valid(Subsystem) and Subsystem or nil
end

local function Definitions()
    local out = {}
    local sub = FactionSubsystem()
    if sub then OX.EachObj(OX.Prop(sub, "Factions"), function(f) table.insert(out, f) end) end
    return out
end

local function Components(ps)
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
    table.insert(L, "subsystem: " .. (FactionSubsystem() and "found" or "NOT FOUND"))
    for _, f in ipairs(Definitions()) do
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
        for _, c in ipairs(Components(ps)) do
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
    Log("scan: " .. #Definitions() .. " faction definitions -> factions.txt")
end

local function Pick()
    local f = io.open(MOD_DIR .. "pick.txt", "r")
    local name = f and OX.Trim(f:read("*l") or "") or ""
    if f then f:close() end
    return name ~= "" and name or "Aeros"
end

local function SwitchOn()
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
    for _, c in ipairs(Components(ps)) do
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
local CANDIDATES = {}
for _, n in ipairs({ "Aeros", "Meridian", "Sabrask" }) do
    for _, p in ipairs({
        "/FCT_%s_Definitions/Faction_%s.Faction_%s",
        "/FCT_%s/Faction_%s.Faction_%s",
        "/FCT_%s/Definitions/Faction_%s.Faction_%s",
        "/Game/Factions/%s/Faction_%s.Faction_%s",
        "/Game/Factions/Faction_%s.Faction_%s",
    }) do
        local path = p:gsub("%%s", n)
        table.insert(CANDIDATES, path)
    end
end
local function LoadFactions()
    local found = 0
    for _, path in ipairs(CANDIDATES) do
        local obj
        pcall(function() obj = StaticFindObject(path) end)
        if not OX.Valid(obj) and type(LoadAsset) == "function" then pcall(function() obj = LoadAsset(path) end) end
        if OX.Valid(obj) then
            found = found + 1
            Loaded[path] = obj
            Log("load: FOUND " .. path .. " (" .. OX.ClassName(obj) .. ")")
        end
    end
    Log("load: " .. found .. " of " .. #CANDIDATES .. " candidate paths found")
    Scan()
end

-- Ask the Asset Manager for every faction definition it knows (exact paths, nothing guessed),
-- then load each one.
local function ListAll(t, out)
    out = out or {}
    if type(t) ~= "table" then return out end
    for _, v in pairs(t) do
        if type(v) == "table" then ListAll(v, out) else table.insert(out, v) end
    end
    return out
end
local function Registry()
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
        if n == 0 and #ListAll(ids) > 0 then Log("registry: raw out-param values: " .. #ListAll(ids)) end
    end
    Scan()
end

-- Search the faction plugin folders for anything that survived (ability sets, abilities, effects,
-- pawn data, characters) and write it to OXFactionsssets.txt, grouped by class.
local function SearchAssets(roots, outName, filter)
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
local EQUIP_WORDS = { "equip", "grenade", "gadget", "throw", "mine", "stim", "shield", "wall", "turret", "drone",
                      "decoy", "smoke", "flash", "emp", "molotov", "sensor", "beacon", "heal", "item" }
local function SearchEquipment()
    SearchAssets({ "/Game", "/FCT_Aeros", "/FCT_Meridian", "/FCT_Sabrask", "/FCT_Generic", "/FCT_Generic_Definitions" },
        "equipment.txt",
        function(pkg, cls)
            local p, c = pkg:lower(), cls:lower()
            if pkg:find("^/Game/Factions/") and not (c:find("item") or c:find("equipment")) then return false end
            if c:find("texture") or c:find("material") or c:find("staticmesh") or c:find("sound") or c:find("audio") then return false end
            if c:find("itemdefinition") or c:find("equipment") or c:find("abilityset") or c:find("loadout") then return true end
            for _, w in ipairs(EQUIP_WORDS) do if p:find(w, 1, true) then return true end end
            return false
        end)
end

-- ============================================================ ABILITIES (rebuilt, host game mode)
-- Sabrask GROUND SLAM, rebuilt by OX: on the ground it hops you up, in the air it slams you down;
-- on landing it damages and knocks up enemies around you, with the original slam effect + camera shake.
-- Key: B (or drop slam.now). Settings: OXFactions\abilities.txt (re-read every use, no restart).
local AB = { slam_key = "B", slam_radius = 600, slam_damage = 60, slam_hop = 950, slam_down = 3200,
             slam_knock = 650, slam_cooldown = 10, slam_friendly = 0,
             rush_key = "Z", rush_time = 6, rush_cooldown = 20, rush_speed = 1.6, rush_accel = 2.2,
             rush_thruster = 2.5, rush_jump = 1.25, abilities_pregame = 0,
             wall_key = "Q", wall_mesh = "/Engine/BasicShapes/Cube", wall_mesh_size = 100, wall_material = "",
             wall_width = 450, wall_height = 300, wall_thick = 25, wall_distance = 250, wall_feet = 90,
             wall_time = 20, wall_cooldown = 15, wall_max = 1,
             factions = 1, toggle_key = "F7", hud = 1, hud_host = "HUD", hud_y = 140, hud_classes = "WBP_HUD_FUI_C,WBP_HUD_Equipment_C",
             hack_key = "H", hack_range = 6000, hack_angle = 75, hack_using_cue = 0, hack_time = 5, hack_scan_time = 1.2, hack_cooldown = 25,
             damage_tag = "SetByCaller.Damage", damage_ge = "/Game/GameplayAbilities/GameplayEffects/Damage/GE_Damage" }
local function LoadAbilitySettings()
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
    Log("abilities: could not load " .. full)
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
local LastBlockedLog = -99
local LastAllowLog
local function MatchLive()
    local gs = OX.GetGameState()
    if not OX.Valid(gs) then pcall(function() gs = FindFirstOf("GameStateBase") end) end
    if not OX.Valid(gs) then return false, "no game state" end
    local cls = OX.ClassName(gs)
    if OX.Lower(cls):find("menu", 1, true) then return false, "menu (" .. cls .. ")" end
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
    pcall(function() table.insert(pcs, FindFirstOf("PlayerController")) end)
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
local function Falling(p)
    local mv = OX.Prop(p, "CharacterMovement")
    return OX.Valid(mv) and OX.Call(mv, "IsFalling") == true
end
local function Launch(p, x, y, z, xy, zo)
    pcall(function() p:LaunchCharacter({ X = x, Y = y, Z = z }, xy, zo) end)
end

local function PlayCue(target, pkg, at)
    local tag = CueTag(pkg)
    local lib = CDO("/Script/GameplayAbilities.Default__GameplayCueFunctionLibrary", "cue")
    if not tag or not lib then return false end
    local ok, err = pcall(function()
        lib:ExecuteGameplayCueOnActor(target, { TagName = FName(tag) },
            { Location = at, Normal = { X = 0, Y = 0, Z = 1 }, Instigator = target, EffectCauser = target })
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

local function DamageActor(src, target, amount)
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

local LastPawnCount = 0
local function TeamOf(p)
    local ps = OX.Prop(p, "PlayerState")
    if not OX.Valid(ps) or not OX.PSTeam then return nil end
    local ok, t = pcall(OX.PSTeam, ps)
    return ok and t or nil
end

-- Every pawn in the match: players' pawns via PlayerArray, plus any character actors (bots, dummies).
local function AllPawns()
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
    for _, cls in ipairs({ "BP_Character_Base_C", "PortalWarsCharacter", "GF1047Character", "Character", "BP_PracticeDummy_C" }) do
        pcall(function() for _, p in ipairs(FindAllOf(cls) or {}) do add(p) end end)
    end
    return list
end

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
            local l = Loc(p)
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
        Log(string.format("slam: %s health right after hit: %s", cls, tostring(Health(victim))))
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
    SlamReadyAt = now + AB.slam_cooldown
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
    RushReadyAt = now + AB.rush_cooldown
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
    RushActive = r
    -- original visuals
    local lib = CDO("/Script/GameplayAbilities.Default__GameplayCueFunctionLibrary", "cue")
    local tag = CueTag(RUSH_CUE)
    if lib and tag then
        pcall(function() lib:AddGameplayCueOnActor(me, { TagName = FName(tag) }, { Instigator = me, EffectCauser = me }) end)
    end
    local cls = LoadClass(RUSH_CAM)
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
    local cfg = CDO("/Script/GameFramework1047.Default__GF1047TeamDataConfig", "teamcfg")
    local v
    if cfg then pcall(function() v = cfg.EnemyData.ThroughWallsStencilValue end) end
    return tonumber(v)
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
        saved[#saved + 1] = { c = c, on = OX.Bool(OX.Prop(c, "bRenderCustomDepth")), v = tonumber(OX.Prop(c, "CustomDepthStencilValue")) or 0 }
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
            if OX.Valid(sv.c) then pcall(function() sv.c:SetCustomDepthStencilValue(sv.v); sv.c:SetRenderCustomDepth(sv.on) end) end
        end
    end)
    return #saved, "stencil " .. value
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
        HackReadyAt = now + AB.hack_cooldown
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
    HackReadyAt = now + AB.hack_cooldown
    local at, fwd = Loc(me), Forward(me)
    if not at then return end
    PlayCue(me, HACK_SCAN, at)
    if AB.hack_using_cue == 1 then CueLoop(me, HACK_USING, true) end
    OX.Later(math.floor(AB.hack_scan_time * 1000), function()
        if AB.hack_using_cue == 1 then CueLoop(me, HACK_USING, false) end
        PlayCue(me, HACK_DONE, Loc(me) or at)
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
                    for _, c in ipairs(FindAllOf("GF1047PlayerTeamCosmeticComponent") or {}) do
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

local function LoadObject(path)
    local obj
    pcall(function() obj = StaticFindObject(path) end)
    if not OX.Valid(obj) and type(LoadAsset) == "function" then
        pcall(function() obj = LoadAsset(path) end)
        if not OX.Valid(obj) then pcall(function() obj = StaticFindObject(path) end) end
    end
    return OX.Valid(obj) and obj or nil
end

local function FullPath(p)
    if p:find("%.") then return p end
    return p .. "." .. p:match("([^/]+)$")
end

local function RemoveWall(w, timedOut)
    if not w or w.gone then return end
    w.gone = true
    if OX.Valid(w.actor) then
        local at = Loc(w.actor)
        if at then PlayCue(w.owner, timedOut and WALL_TIMEOUT or WALL_DESTROY, at) end
        pcall(function() w.actor:K2_DestroyActor() end)
    end
end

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
    WallReadyAt = now + AB.wall_cooldown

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
    local actor
    local ok, err = pcall(function()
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
    end)
    if not ok or not OX.Valid(actor) then Log("wall: spawn failed " .. tostring(err)) return end
    local w = { actor = actor, owner = me }
    table.insert(Walls, w)
    PlayCue(me, WALL_CREATE, pos)
    Log(string.format("wall: up for %ds, %dx%d cm, %d cm in front", AB.wall_time, AB.wall_width, AB.wall_height, AB.wall_distance))
    OX.Later(math.floor(AB.wall_time * 1000), function() RemoveWall(w, true) end)
    -- only wall_max walls at once: the oldest goes
    local live = {}
    for _, x in ipairs(Walls) do if not x.gone then live[#live + 1] = x end end
    while #live > AB.wall_max do RemoveWall(table.remove(live, 1), false) end
    Walls = live
end

-- What the Sabrask files still hold for the wall: static meshes + materials (to pick a better look)
-- and the original stat table rows. Writes OXFactions\wall_probe.txt.
local function WallProbe()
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

-- ============================================================ NETWORK (other players' abilities)
-- A player who isn't the host presses a key -> their OX sends "!oxa <ability>" in lobby chat ->
-- the host's OX finds that player's character and runs the ability on it (so everyone sees it).
-- Wall hack is personal: the host checks the cooldown and answers "!oxack hack <name>", and only
-- that player's OX draws the outline on their own screen.
local ABILITY_FN = { wall = BarrierWall, slam = GroundSlam, rush = AdrenalineRush, hack = WallHack }
local Players = {}      -- name -> saved cooldown state
local SentAt = {}

local function PawnOfName(name)
    for _, ps in ipairs(OX.PlayerStates()) do
        if OX.PSName(ps) == name then
            local pawn = OX.Prop(ps, "PawnPrivate")
            local pc = OX.Call(ps, "GetOwner")
            if OX.Valid(pawn) then return pawn, (OX.Valid(pc) and pc or nil) end
        end
    end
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

SendAck = function(what, name)
    if OX.SayRaw then pcall(OX.SayRaw, "!oxack " .. what .. " " .. name) end
end

local ChatWidget
local function SendChat(text)
    if not OX.Valid(ChatWidget) then
        ChatWidget = nil
        for _, cls in ipairs({ "WBP_TextChat_C", "PortalWarsUITextChatWidget" }) do
            pcall(function()
                for _, w in ipairs(FindAllOf(cls) or {}) do
                    if not ChatWidget and OX.Valid(w) and not OX.IsCDO(w) then ChatWidget = w end
                end
            end)
        end
    end
    if not ChatWidget then Log("net: no chat box found to send '" .. text .. "'") return false end
    local ok = pcall(function() ChatWidget:SendMessage(FText(text)) end)
    if not ok then ChatWidget = nil end
    return ok
end

local function RequestFromHost(ability)
    local now = os.clock()
    if now - (SentAt[ability] or -99) < 1.0 then return end      -- no spam
    SentAt[ability] = now
    if SendChat("!oxa " .. ability) then Log("net: asked the host for " .. ability) end
end

local NetPoll = OX.ChatPoller(function(text, sender, isLocal)
    local ability = text:match("^!oxa%s+(%a+)")
    if ability then
        if isLocal or not OX.IsHost() then return end
        LoadAbilitySettings()
        if AB.factions ~= 1 then return end
        local fn = ABILITY_FN[ability]
        local pawn, pc = PawnOfName(sender)
        if not fn or not pawn then
            Log("net: " .. sender .. " asked for " .. ability .. " (" .. (fn and "no character" or "unknown") .. ")")
            return
        end
        Log("net: " .. sender .. " -> " .. ability)
        RunAs(sender, pawn, pc, fn)
        return
    end
    local what, who = text:match("^!oxack%s+(%a+)%s+(.+)$")
    if what == "hack" and not OX.IsHost() then
        local ps = OX.LocalPS()
        local mine = ps and OX.PSName(ps)
        if mine and OX.Trim(who) == mine then WallHack(true) end
    end
end)
OX.GameLoop(500, function() if MatchLive() then NetPoll() end end)

local function BindAbility(label, keySetting, fn)
    local keyName = tostring(AB[keySetting]):upper()
    if not Key[keyName] then Log("abilities: unknown key '" .. keyName .. "' for " .. label) return end
    local ability
    for k, f in pairs(ABILITY_FN) do if f == fn then ability = k end end
    RegisterKeyBind(Key[keyName], function()
        ExecuteInGameThread(function()
            local ok, err = pcall(function()
                local me = MyPawn()
                if OX.IsHost() or not ability or (me and OX.Call(me, "HasAuthority") == true) then fn() return end
                -- not the host: ask the host's OX to run it for us
                LoadAbilitySettings()
                if AB.factions ~= 1 or not MatchLive() then return end
                RequestFromHost(ability)
            end)
            if not ok then Log(label .. " error: " .. tostring(err)) end
        end)
    end)
    Log("abilities: " .. label .. " on key " .. keyName)
end

local function SetFactionsSetting(on)
    local path = MOD_DIR .. "abilities.txt"
    local lines, found = {}, false
    local f = io.open(path, "r")
    if f then
        for line in f:lines() do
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
    local msg = on and "OX FACTIONS ON: Q wall, B slam, Z rush, H wall hack" or "OX FACTIONS OFF: abilities disabled"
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

-- ============================================================ ABILITY BAR (HUD)
-- A small bar at the bottom of the screen: one entry per ability with its key and READY / cooldown.
-- Mounted into the game's own match HUD widget (found by class name), refreshed 5x a second.
-- Crash rules: only touched while the match is live; when the match ends or the HUD changes, the
-- references are forgotten, never removed by hand (the game tears its HUD down itself).
local Hud = { host = nil, slots = nil, tried = 0 }
local HUD_ORDER = {
    { key = "wall_key", name = "WALL", ready = function() return WallReadyAt end },
    { key = "slam_key", name = "SLAM", ready = function() return SlamReadyAt end },
    { key = "rush_key", name = "RUSH", ready = function() return RushReadyAt end, active = function() return RushActive ~= nil end },
    { key = "hack_key", name = "HACK", ready = function() return HackReadyAt end },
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

local function BuildHud()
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
    if not live then Hud.host, Hud.slots, Hud.row, Hud.tried = nil, nil, nil, 0 return end  -- forget, never touch
    if not (Hud.host and OX.Valid(Hud.host) and OX.Valid(Hud.row)) then
        Hud.host, Hud.slots, Hud.row = nil, nil, nil
        Hud.tried = Hud.tried + 1
        if Hud.tried % 10 == 1 then pcall(BuildHud) end      -- try about every 2 s
        return
    end
    local now = os.clock()
    for _, s in ipairs(Hud.slots) do
        local readyAt = s.a.ready() or 0
        if s.a.active and s.a.active() then SetSlot(s, "ACTIVE", HUD_ACTIVE)
        elseif now < readyAt then SetSlot(s, string.format("%ds", math.ceil(readyAt - now)), HUD_WAIT)
        else SetSlot(s, "READY", HUD_READY) end
    end
end)


OX.GameLoop(2000, function()
    for _, t in ipairs({ { "scan.now", Scan }, { "on.now", SwitchOn }, { "load.now", LoadFactions }, { "registry.now", Registry }, { "assets.now", function() SearchAssets() end }, { "equip.now", SearchEquipment }, { "slam.now", GroundSlam }, { "rush.now", AdrenalineRush }, { "hack.now", WallHack }, { "wall.now", BarrierWall }, { "wallprobe.now", WallProbe }, { "on_factions.now", function() SetFactionsSetting(true); Log("factions: ON") end },
        { "off_factions.now", function() SetFactionsSetting(false); Log("factions: OFF") end } }) do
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
