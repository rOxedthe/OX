--[[
    OXSkins - custom looks on top of existing skins. Part of OX. Client-side: you (and
    other OX players later) see it; players without the mod see the normal skin.

    In a match (on your own character):
      Ctrl+F8          inspect: writes every mesh, material and material parameter on
                       your character + gun to OXSkins\inspect.txt (needed to target
                       colors / textures precisely)
      Ctrl+F9          apply the "valk" preset (navy / black / orange / gold)
      Ctrl+Shift+F9    revert to the normal skin

    Presets live in OXSkins\presets.txt (rules: text in parameter name -> color, or a PNG).
    No object scans: everything comes from your pawn's own components.
]]

local OX = require("OXCommon")
local ShortMat            -- defined further down; used by a function above its definition
local Log = OX.Logger("OXSkins")
local MOD_DIR = OX.ModDir()
-- 2026-12-18 (owner: "we can't see each other's skins in the game"): in some matches the game shows names with a tag in front,
-- "[5] kup", "[1] Oxed", so players.txt / own_skins.txt ("kup", "oxed") matched nobody. Strip leading [..] tags (this mod only).
OX.SkinName = function(n) n = tostring(n or ""); for _ = 1, 3 do local m = n:gsub("^%s*%[[^%]]*%]%s*", "") if m == n then break end n = m end return n end
do local raw = OX.PSName; OX.PSName = function(ps) return OX.SkinName(raw(ps)) end end
-- 2026-12-08: dev.txt in the OXSkins folder = the owner's PC: Valk tools, hotkeys (F6/F7 third person,
-- Ctrl+F8-F10), file triggers, auto-apply/auto-capture, models and locker previews. Without it (everyone
-- who installs OX through the launcher) only players.txt runs: per-player skins like "kup | maps".
local DEV = false
-- 2026-12-10: this mod keeps the Valk geometry in memory (hundreds of thousands of small tables). A full Lua GC
-- cycle walked all of it at once - 90-143 ms hitches landing in whatever loop ran (the 33 ms pack animation).
-- Generational mode mostly collects young garbage; the old geometry is rarely walked. pcall: Lua 5.3 lacks it.
local okgc = pcall(collectgarbage, "generational")
do local f = io.open(MOD_DIR .. "dev.txt", "r"); if f then f:close(); DEV = true end end
local NL = string.char(10)

--------------------------------------------------------------------------------
-- Presets: preset | match | value
--   match = text found in a material parameter name (case-insensitive), "*" = any color
--   value = r,g,b[,a] (0..1 linear)  or  png:<file in OXSkins\skins\>  or  scalar:<n>
-- First matching rule wins (top to bottom).
--------------------------------------------------------------------------------
local DEFAULT_PRESETS = [[
# preset | text in parameter name | value
# Colors are linear 0..1: r,g,b[,a]. Textures: png:<file in Mods\OXSkins\skins\>.
# Run Ctrl+F8 in a match, open inspect.txt, and replace these guesses with real names.
valk | emissive  | 1.0,0.35,0.02,1
valk | glow      | 1.0,0.35,0.02,1
valk | accent    | 1.0,0.42,0.05,1
valk | tertiary  | 0.95,0.65,0.12,1
valk | trim      | 0.95,0.65,0.12,1
valk | detail    | 0.95,0.65,0.12,1
valk | secondary | 0.02,0.02,0.03,1
valk | primary   | 0.02,0.05,0.18,1
valk | base      | 0.02,0.05,0.18,1
valk | tint      | 0.02,0.05,0.18,1
valk | color     | 0.02,0.05,0.18,1
]]

local function LoadPresets()
    local path = MOD_DIR .. "presets.txt"
    local f = io.open(path, "r")
    if not f then
        local w = io.open(path, "w")
        if w then w:write(DEFAULT_PRESETS); w:close() end
        f = io.open(path, "r")
    end
    local presets = {}
    -- 2026-12-18 (owner: "my Valk skin isn't showing"): an OX install replaces presets.txt with the public one, which has no Valk.
    -- presets_mine.txt is the owner's own file: never shipped, never overwritten, read after presets.txt (same name = its lines win).
    local function read(fh)
        local mine = {}
        for line in fh:lines() do
            if line:sub(1, 1) ~= "#" then
                local name, match, value = line:match("^%s*([%w_]+)%s*|%s*(.-)%s*|%s*(.-)%s*$")
                if name then
                    if not mine[name] then mine[name] = true; presets[name] = {} end
                    table.insert(presets[name], { match = OX.Lower(match), value = value })
                end
            end
        end
        fh:close()
    end
    if f then read(f) end
    local m = io.open(MOD_DIR .. "presets_mine.txt", "r")
    if m then read(m) end
    return presets
end

--------------------------------------------------------------------------------
-- Pawn + mesh components (no scans)
--------------------------------------------------------------------------------
local function MyPawn()
    local pc = OX.LocalPC()
    local pawn = pc and OX.Prop(pc, "Pawn")
    if not OX.Valid(pawn) then
        local ps = OX.LocalPS()
        pawn = ps and OX.Prop(ps, "PawnPrivate")
    end
    return OX.Valid(pawn) and pawn or nil, pc
end

local function List(arr)
    local out = {}
    if type(arr) == "table" then
        for _, x in ipairs(arr) do
            local o = (type(x) == "userdata" and x.get) and x:get() or x
            if OX.Valid(o) then table.insert(out, o) end
        end
    else OX.EachObj(arr, function(o) table.insert(out, o) end) end
    return out
end

local MeshCls   -- StaticFindObject walks every object on this build: look it up once
local function MeshComponents(actor)
    if not OX.Valid(MeshCls) then MeshCls = StaticFindObject("/Script/Engine.MeshComponent") end
    local cls = MeshCls
    if not OX.Valid(cls) then return {} end
    return List(OX.Call(actor, "K2_GetComponentsByClass", cls))
end

-- Your character's mesh components (or another player's, players.txt).
local function Targets(forPawn)
    local pawn = forPawn or MyPawn()
    if not pawn then return {} end
    -- 06:40 inspect: the pawn's own meshes were placeholders (WorldGrid). The visible
    -- cosmetics live on attached actors / child components, so include attached actors.
    local actors = { pawn }
    local seen = { [OX.Addr(pawn)] = true }
    local function addAttached(a, depth)
        if depth > 3 then return end
        local got = {}
        pcall(function() a:GetAttachedActors(got, true, true) end)
        local list = List(got)
        for _, x in ipairs(list) do
            local k = OX.Addr(x)
            if not seen[k] then seen[k] = true; table.insert(actors, x); addAttached(x, depth + 1) end
        end
    end
    addAttached(pawn, 0)
    local out = {}
    for _, a in ipairs(actors) do
        for _, c in ipairs(MeshComponents(a)) do table.insert(out, { actor = a, comp = c }) end
    end
    return out
end

local function ParamName(v)
    local n = ""
    pcall(function() n = v.ParameterInfo.Name:ToString() end)
    return n
end

-- Parameters exposed anywhere in the chain MID -> MaterialInstanceConstant -> ... (06:41:
-- the MIDs only carried "1p"; the colors live on the parent MI_AER_*_Arms/Torso/Legs).
local function ChainParams(m)
    local out = { vector = {}, scalar = {}, texture = {}, order = {} }
    local seen = {}
    local cur, depth = m, 0
    while OX.Valid(cur) and depth < 6 do
        for _, kind in ipairs({ "vector", "scalar", "texture" }) do
            local field = ({ vector = "VectorParameterValues", scalar = "ScalarParameterValues",
                             texture = "TextureParameterValues" })[kind]
            pcall(function()
                cur[field]:ForEach(function(_, e)
                    local v = e:get()
                    local n = ParamName(v)
                    if n ~= "" and not seen[kind .. n] then
                        seen[kind .. n] = true
                        local val = ""
                        pcall(function()
                            if kind == "vector" then
                                local c = v.ParameterValue
                                val = string.format("%.3f,%.3f,%.3f,%.3f", c.R, c.G, c.B, c.A)
                            elseif kind == "scalar" then val = string.format("%.3f", v.ParameterValue)
                            else
                                local t = v.ParameterValue
                                val = OX.Valid(t) and OX.Str(OX.Call(t, "GetName")) or "none"
                            end
                        end)
                        table.insert(out[kind], n)
                        table.insert(out.order, string.format("    %-7s %-34s %s   (level %d)", kind, n, val, depth))
                    end
                end)
            end)
        end
        cur = OX.Prop(cur, "Parent")
        depth = depth + 1
    end
    return out
end

--------------------------------------------------------------------------------
-- Inspect
--------------------------------------------------------------------------------
local function Inspect()
    local t = Targets()
    if #t == 0 then Log("inspect: no pawn (spawn in first)") return end
    local lines = { "# OXSkins inspect " .. os.date("%Y-%m-%d %H:%M:%S") }
    local pawn = MyPawn()
    local actorsSeen = {}
    for _, x in ipairs(t) do actorsSeen[OX.Addr(x.actor)] = x.actor end
    if pawn then actorsSeen[OX.Addr(pawn)] = pawn end
    local scCls = StaticFindObject("/Script/Engine.ActorComponent")
    for _, a in pairs(actorsSeen) do
        table.insert(lines, "ACTOR " .. OX.Str(OX.Call(a, "GetFullName")))
        for _, c in ipairs(List(OX.Call(a, "K2_GetComponentsByClass", scCls))) do
            table.insert(lines, "  component " .. OX.ClassName(c) .. "  " .. OX.Str(OX.Call(c, "GetName")))
        end
    end
    for _, x in ipairs(t) do
        table.insert(lines, "")
        table.insert(lines, "ACTOR " .. OX.ClassName(x.actor) .. "  COMPONENT " .. OX.Str(OX.Call(x.comp, "GetName"))
            .. " (" .. OX.ClassName(x.comp) .. ")")
        local n = tonumber(OX.Call(x.comp, "GetNumMaterials")) or 0
        for i = 0, n - 1 do
            local m = OX.Call(x.comp, "GetMaterial", i)
            table.insert(lines, string.format("  slot %d: %s", i, OX.Valid(m) and OX.Str(OX.Call(m, "GetFullName")) or "none"))
            if OX.Valid(m) then
                local parent = OX.Prop(m, "Parent")
                if OX.Valid(parent) then table.insert(lines, "    parent: " .. OX.Str(OX.Call(parent, "GetFullName"))) end
                for _, l in ipairs(ChainParams(m).order) do table.insert(lines, l) end
            end
        end
    end
    local path = MOD_DIR .. "inspect.txt"
    local f = io.open(path, "w")
    if f then f:write(table.concat(lines, NL) .. NL); f:close() end
    Log("inspect: " .. #t .. " mesh components -> " .. path)
end

--------------------------------------------------------------------------------
-- Apply / revert
--------------------------------------------------------------------------------
local Originals = {}   -- { comp, slot, material }
local TexCache = {}
local MissingTex = {}

local function FileSize(path)
    local f = io.open(path, "rb")
    if not f then return 0 end
    local s = f:seek("end"); f:close()
    return s or 0
end

local function LoadPng(file)
    -- 2026-12-11: the texture re-warm passes full paths (models\valk_wing_r.png); don't put skins\ in front
    local full = file:find("^%a:[\\/]") and file or (MOD_DIR .. "skins\\" .. file)
    local probe = io.open(full, "rb")
    local stamp = file
    if probe then stamp = file .. ":" .. tostring(probe:seek("end")); probe:close() end
    if TexCache[stamp] and OX.Valid(TexCache[stamp]) then return TexCache[stamp] end
    local lib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    local pc = OX.LocalPC()
    if not OX.Valid(lib) or not OX.Valid(pc) then return nil end
    local path = full
    -- 06:45 freeze: Ctrl+F9 asked the engine to import a PNG that didn't exist. Check first.
    local chk = io.open(path, "rb")
    if not chk then
        -- 2026-12-10: valk.png was missing and this logged 27 times on every respawn; say it once per file
        if not MissingTex[file] then MissingTex[file] = true; Log("no file " .. path .. " - skipped (said once)") end
        return nil
    end
    local size = chk:seek("end")
    chk:close()
    if size < 64 then Log("file too small " .. path .. " - skipped") return nil end
    local tex = OX.Call(lib, "ImportFileAsTexture2D", pc, path)
    if OX.Valid(tex) then TexCache[stamp] = tex; Log("loaded " .. path) else Log("could not load " .. path) end
    -- 2026-12-12: hold every imported texture for the map, whatever loaded it (the Valk legs texture took a path
    -- that skipped the pin and was still re-imported after each death)
    if OX.Valid(tex) and PinTexHook then pcall(PinTexHook, tex) end
    return OX.Valid(tex) and tex or nil
end

-- 2026-12-10: while you're dead the engine's garbage collector frees our imported textures (nothing uses them
-- with your body gone), and the spawn re-imported them mid-fight (130-160 ms). Now: while dead in a match,
-- re-import one freed texture per tick, so the hitch lands on the death screen and the spawn finds them ready.
-- 2026-12-11 BR: eliminated = dead for the rest of the match; the engine frees the textures again about every
-- minute and this re-imported them each time (50-106 ms hitch a minute while spectating). Now each texture is
-- re-warmed at most once per death; the list clears when you're alive again.
local RewarmedThisDeath = {}
local function RewarmOneTexture()
    for stamp, tex in pairs(TexCache) do
        if not OX.Valid(tex) and not RewarmedThisDeath[stamp] then
            RewarmedThisDeath[stamp] = true
            TexCache[stamp] = nil
            LoadPng(stamp:match("^(.*):%d+$") or stamp)
            return
        end
    end
end
OX.GameLoop(1500, function()
    if MyPawn() then
        if next(RewarmedThisDeath) ~= nil then RewarmedThisDeath = {} end
        return
    end
    if next(TexCache) ~= nil and OX.InMatch() then pcall(RewarmOneTexture) end
end)

-- kind: "v" vector / "s" scalar / "t" texture. A rule only matches parameters of its own kind
-- (2026-12-05: "metal | scalar:0" and "metal | png:black.png" can sit side by side for the maps skin).
local function RuleKind(v)
    if v:find("^scalar:") then return "s" elseif v:find("^png:") then return "t" elseif v:find(",") then return "v" end
    return nil
end
local function RuleFor(rules, name, kind)
    local low = OX.Lower(name)
    for _, r in ipairs(rules) do
        if (r.match == "*" or low:find(r.match, 1, true)) and (not kind or RuleKind(r.value) == kind) then return r end
    end
    return nil
end

-- 2026-12-04: while our own body replaces the Splitgate one (models.txt hidebody), recolouring must not
-- touch the third-person skin: its slots hold the invisible material. Only the first-person arms get recoloured.
local BodyReplaced = false
local function SkipForBody(comp)
    if not BodyReplaced or not OX.Valid(comp) then return false end
    local owner = OX.Call(comp, "GetOwner")
    return OX.Valid(owner) and OX.ClassName(owner):find("^SkinBP_.*_TP_.*C$") ~= nil
end

local ApplyGen = 0        -- bumped by Revert: staged slots of an older Apply stop
local StyledComps = {}    -- mesh component address -> true once one of its slots got our material
-- 2026-12-11 test: our materials don't keep the "OX_" name we ask for, so the gun check thought every styled gun
-- had lost its look and re-styled it every 3 s for 30 s (the "minor lag"). Remember our materials by address.
local OurMIDs = {}
local function Revert()
    ApplyGen = ApplyGen + 1
    local n = 0
    local keep = {}
    for _, o in ipairs(Originals) do
        if SkipForBody(o.comp) then table.insert(keep, o)
        elseif OX.Valid(o.comp) and pcall(function() o.comp:SetMaterial(o.slot, o.material) end) then n = n + 1 end
    end
    Originals = keep
    Log("reverted " .. n .. " material slot(s)")
end

local BaseMissLogged = {}
-- 2026-12-18 (Dubl's sent log: a 162 ms freeze when "maps" went on kup's Fray): each missing base material cost a failed
-- StaticFindObject + LoadAsset (~100 ms) the first time in every game. Misses are kept in base_missing.txt across games.
do
    local f = io.open(MOD_DIR .. "base_missing.txt", "r")
    if f then for line in f:lines() do local t = line:match("^%s*(/%S+)") if t then BaseMissLogged[t] = true end end f:close() end
end
-- 2026-12-11 (kup's maps skin: the Trailblazer's main body kept its own gun skin): a gun part's worn material
-- is its skin's version (MI_AER_AssaultRifle_Base_Platinum01_UpReceiver), and those skins drown our texture.
-- Every gun part also has a plain version (MI_AER_AssaultRifle_Base_UpReceiver) - presets with "@base" build
-- on that one, the same way characters use the plain Fray material. Looked up once per material, cached.
local PlainGunCache = {}
local function PlainGunBase(m)
    local cur = m
    for _ = 1, 4 do
        if not OX.Valid(cur) then return nil end
        local full = OX.Str(OX.Call(cur, "GetFullName"))
        local path = full:match("%s(/WEP_%S+)$")
        if path then
            local hit = PlainGunCache[path]
            if hit ~= nil then return hit or nil end
            local dir, short = path:match("^(.*)/([%w_]+)%.[%w_]+$")
            local plain = short and short:gsub("^(MI_%u+_[%w]+_Base)_[%w]+_([%w]+)$", "%1_%2")
            local b = false
            if plain and plain ~= short then
                local ppath = dir .. "/" .. plain .. "." .. plain
                -- 2026-12-11 BR: LoadAsset on a name that doesn't exist (the Default shotgun skin) cost ~65 ms per
                -- part = a hitch per frame. Only use plain materials the game already has loaded (no disk load).
                pcall(function() b = StaticFindObject(ppath) end)
                if not OX.Valid(b) then
                    b = false
                    -- not loaded: keep the worn material (no retry, no log spam)
                end
            end
            PlainGunCache[path] = b
            return b or nil
        end
        cur = OX.Prop(cur, "Parent")
    end
    return nil
end

-- KEEP-ALIVE (2026-12-11, BR test: kup's look reloaded maps.png + the Fray base material on every respawn,
-- 70-200 ms on every PC that sees him). The engine throws away textures/materials nobody uses, e.g. while kup
-- is dead. Each look's material (base + textures) is copied once per map onto a map scenery mesh, in an extra
-- slot past its last section: that slot is never drawn, but it keeps the pieces loaded until the map changes.
-- Only in matches, at most 24 per map. Never on characters (they die), never polls (one search per map).
local Keep = { world = nil, comp = nil, keys = {}, n = 0, tried = false, base = 0 }
local function KeepComp()
    local gs = OX.GetGameState()
    if not OX.Valid(gs) then return nil end
    local w
    pcall(function() w = gs:GetFullName():match("([%w_]+)%.[%w_]+:PersistentLevel") end)
    if not w then return nil end
    if Keep.world ~= w then Keep.world, Keep.comp, Keep.keys, Keep.n, Keep.tried = w, nil, {}, 0, false end
    if Keep.comp and OX.Valid(Keep.comp) then return Keep.comp end
    if Keep.tried then return nil end          -- one search per map
    Keep.tried = true
    local a
    pcall(function() a = FindFirstOf("StaticMeshActor") end)
    if not OX.Valid(a) or OX.IsCDO(a) then return nil end
    if not OX.Str(OX.Call(a, "GetFullName")):find(w .. ":PersistentLevel", 1, true) then
        Log("keep-alive: no scenery mesh in this map's level - off for this map")
        return nil
    end
    local c = OX.Prop(a, "StaticMeshComponent")
    if not OX.Valid(c) then return nil end
    Keep.comp = c
    Keep.base = (tonumber(OX.Call(c, "GetNumMaterials")) or 0) + 4   -- well past the mesh's own sections
    return c
end
local function KeepAlive(src, texs, swapped)
    if #texs == 0 or not OX.Valid(src) or not OX.InMatch() then return end
    -- what needs holding: the textures (the big reloads) and, when the look swapped in a plain base material,
    -- that material. A pin is made only if one of them isn't held yet, so gun parts don't use up the 24.
    local tkey = "t"
    for _, t in ipairs(texs) do tkey = tkey .. ":" .. tostring(OX.Addr(t[2])) end
    local skey = swapped and ("s" .. tostring(OX.Addr(src))) or nil
    local c = KeepComp()                         -- also notices a new map and clears the old keys
    if not c or Keep.n >= 64 then return end   -- 2026-12-12: 24 -> 64; the Valk alone has 32 slots + its model textures
    if Keep.keys[tkey] and (not skey or Keep.keys[skey]) then return end
    Keep.keys[tkey] = true                       -- even if it fails: never retry the same look in this map
    if skey then Keep.keys[skey] = true end
    local mid = OX.Call(c, "CreateDynamicMaterialInstance", Keep.base + Keep.n, src, FName("OX_keep"))
    if not OX.Valid(mid) then return end
    Keep.n = Keep.n + 1
    for _, t in ipairs(texs) do pcall(function() mid:SetTextureParameterValue(FName(t[1]), t[2]) end) end
    if Keep.n == 1 then Log("keep-alive: holding looks on a scenery mesh in " .. tostring(Keep.world)) end
end

local function Apply(presetName, targets)
    local presets = LoadPresets()
    local rules = presets[presetName]
    if not rules then Log("no preset '" .. presetName .. "' in presets.txt") return end
    if not targets and #Originals > 0 then Revert() end
    local t = {}
    for _, x in ipairs(targets or Targets()) do
        if not SkipForBody(x.comp) then table.insert(t, x) end
    end
    if #t == 0 then Log("apply: no pawn (spawn in first)") return end
    -- 2026-12-11 (owner: "fix those hitches before we push"): styling a whole gun or character at once froze the
    -- game 100-490 ms (about 15 ms per material slot). Now slots are styled within ~4 ms per frame: the first ones
    -- right away (callers check Originals at once), the rest one frame at a time. Before each later slot the
    -- mesh and its actor are re-checked: never touch a dying character (bTearOff) - that crashes.
    local jobs = {}
    for _, x in ipairs(t) do
        local n = tonumber(OX.Call(x.comp, "GetNumMaterials")) or 0
        for i = 0, n - 1 do table.insert(jobs, { x = x, i = i }) end
    end
    local st = { orig = Originals, slots = 0, colors = 0, scalars = 0, textures = 0, gen = ApplyGen }
    local function Alive(x)
        if not OX.Valid(x.comp) or not OX.Valid(x.actor) then return false end
        if OX.Bool(OX.Prop(x.actor, "bTearOff")) then return false end
        local o = OX.Prop(x.actor, "Owner")
        if OX.Valid(o) and OX.Bool(OX.Prop(o, "bTearOff")) then return false end
        return true
    end
    local function DoSlot(x, i)
        local m = OX.Call(x.comp, "GetMaterial", i)
        if OX.Valid(m) then
            -- 2026-12-08 "@base | mat:<path with {part}>": build on another material instead of the worn one.
            -- Platinum/camo skins grey out their Diffuse (colour comes from overlay tints), so the maps wrap
            -- looked grey chrome; the plain skin material shows the texture in full colour.
            local src = m
            local baseRule
            for _, r in ipairs(rules) do if r.match == "@base" then baseRule = r end end
            if baseRule and baseRule.value:find("^mat:") then
                local part = (ShortMat(m) or ""):match("_(%a+)$")
                local gunBase = PlainGunBase(m)
                if gunBase then src = gunBase
                elseif part then
                    local path = baseRule.value:sub(5):gsub("{part}", part)
                    -- 2026-12-19 (13 friend logs: MI_SBK_Fray_Torso looked up 93 times, Arms 67, Legs 40 = ~4 s of 20 ms hitches): a
                    -- FOUND lookup costs as much as a miss on this build. Keep found ones while they're valid.
                    BaseFound = BaseFound or {}
                    local b = BaseFound[path]
                    if b ~= nil and not OX.Valid(b) then b = nil; BaseFound[path] = nil end
                    -- known missing (this game or an earlier one): don't search again
                    if not OX.Valid(b) and not BaseMissLogged[path] then pcall(function() b = StaticFindObject(path) end) end
                    -- 2026-12-11: a failed LoadAsset costs ~70 ms and kup's Fray retried two missing ones
                    -- (_grey, _PortalGun) every respawn (186 ms). Remember misses for the session.
                    if not OX.Valid(b) and not BaseMissLogged[path] then pcall(function() b = LoadAsset(path) end) end
                    if OX.Valid(b) then src = b; BaseFound[path] = b
                    elseif not BaseMissLogged[path] then
                        BaseMissLogged[path] = true; Log("apply: base material not found: " .. path)
                        local w = io.open(MOD_DIR .. "base_missing.txt", "a")
                        if w then w:write(path .. "\n"); w:close() end
                    end
                end
            end
            -- which parameters does this material expose?
            local cp = ChainParams(src)
            local vec, sca, tex = cp.vector, cp.scalar, cp.texture
            local todo = {}
            for _, p in ipairs(vec) do local r = RuleFor(rules, p, "v"); if r then table.insert(todo, { "v", p, r.value }) end end
            for _, p in ipairs(sca) do local r = RuleFor(rules, p, "s"); if r then table.insert(todo, { "s", p, r.value }) end end
            for _, p in ipairs(tex) do local r = RuleFor(rules, p, "t"); if r then table.insert(todo, { "t", p, r.value }) end end
            if #todo > 0 then
                -- 2026-12-11 (kup: "his hand is grabbing nothing, the gun is on the side"): first-person arms and guns
                -- are drawn with the game's first-person correction, the "1p" scalar the game sets on the worn
                -- material. Our plain base (the third-person Fray / plain gun material) has 1p = 0, so the arms were
                -- drawn without it and no longer lined up with the gun. Read it from the worn material first.
                local onep
                if src ~= m then
                    local okp, v = pcall(function() return m:K2_GetScalarParameterValue(FName("1p")) end)
                    if okp and type(v) == "number" then onep = v end
                end
                local mid = OX.Call(x.comp, "CreateDynamicMaterialInstance", i, src, FName("OX_" .. presetName))
                if OX.Valid(mid) then
                    local keepTex = {}
                    if onep and onep ~= 0 then pcall(function() mid:SetScalarParameterValue(FName("1p"), onep) end) end
                    table.insert(st.orig, { comp = x.comp, slot = i, material = m })
                    StyledComps[OX.Addr(x.comp)] = true
                OurMIDs[OX.Addr(mid)] = true
                    st.slots = st.slots + 1
                    for _, d in ipairs(todo) do
                        local kind, p, val = d[1], d[2], d[3]
                        if kind == "v" then
                            local r, g, b, a = val:match("([%d%.]+)%s*,%s*([%d%.]+)%s*,%s*([%d%.]+)%s*,?%s*([%d%.]*)")
                            if r then
                                local ok = pcall(function()
                                    mid:SetVectorParameterValue(FName(p), { R = tonumber(r), G = tonumber(g), B = tonumber(b),
                                                                             A = tonumber(a) or 1 })
                                end)
                                if ok then st.colors = st.colors + 1 end
                            end
                        elseif kind == "s" then
                            local num = tonumber(val:sub(8))
                            if num and pcall(function() mid:SetScalarParameterValue(FName(p), num) end) then st.scalars = st.scalars + 1 end
                        else
                            local file = val:sub(5)
                            if file == "auto" then
                                -- per-part texture if made, else one shared <preset>.png (the maps skin)
                                file = ShortMat(m) .. "_" .. presetName .. ".png"
                                if FileSize(MOD_DIR .. "skins\\" .. file) < 64 then file = presetName .. ".png" end
                            end
                            local texObj = LoadPng(file)
                            if texObj then table.insert(keepTex, { p, texObj }) end
                            if texObj and pcall(function() mid:SetTextureParameterValue(FName(p), texObj) end) then
                                st.textures = st.textures + 1
                            end
                        end
                    end
                    pcall(KeepAlive, src, keepTex, src ~= m)
                end
            end
        end
    end
    local function Done()
        Log(string.format("applied '%s': %d material slot(s), %d colors, %d scalars, %d textures", presetName,
            st.slots, st.colors, st.scalars, st.textures))
        if st.slots == 0 then Log("nothing matched - press Ctrl+F8 and send inspect.txt so the preset can use real names") end
    end
    local k = 1
    local function Run(first)
        local t0 = os.clock()
        while k <= #jobs do
            if st.gen ~= ApplyGen then return end              -- reverted meanwhile
            local j = jobs[k]
            k = k + 1
            if first or Alive(j.x) then pcall(DoSlot, j.x, j.i) end
            -- the first call keeps going until one slot is ours, so callers see Originals filled at once
            if os.clock() - t0 > 0.004 and not (first and st.slots == 0) then break end
        end
        if k <= #jobs then OX.Later(1, function() Run(false) end) else Done() end
    end
    Run(true)
end

--------------------------------------------------------------------------------
-- Texture pipeline: Ctrl+F10 exports each skin part's Diffuse texture to
-- OXSkins\export\<material>.png; recoloured copies go in OXSkins\skins\<material>_valk.png
-- and Ctrl+F9 (preset rule "diffuse | png:auto") loads them onto your skin.
--------------------------------------------------------------------------------
local function NameOf(o)
    local n = ""
    if not OX.Valid(o) then return n end   -- GetFName on a null object crashes UE4SS
    pcall(function() n = o:GetFName():ToString() end)
    -- 2026-11-29 export wrote "export\.png": GetFName gave "" here, so fall back to GetName
    if n == "" then n = OX.Str(OX.Call(o, "GetName")) end
    if n == "" then n = (OX.Str(OX.Call(o, "GetFullName")):match("([%w_]+)$") or "") end
    return n
end

ShortMat = function(m)   -- forward-declared near the top (selene, 2026-11-30)
    -- MID_MI_AER_CocoChaosUltra_Arms_2147377... -> parent MI_AER_CocoChaosUltra_Arms
    local cur = m
    for _ = 1, 4 do
        if not OX.Valid(cur) then break end
        local n = NameOf(cur)
        if n:sub(1, 3) == "MI_" then return n end
        cur = OX.Prop(cur, "Parent")
    end
    return NameOf(m)
end

local function FindTexture(m, want)
    local cur, depth, found = m, 0, nil
    while OX.Valid(cur) and depth < 6 and not found do
        pcall(function()
            cur.TextureParameterValues:ForEach(function(_, e)
                local v = e:get()
                if not found and OX.Lower(ParamName(v)) == want then
                    local t = v.ParameterValue
                    if OX.Valid(t) then found = t end
                end
            end)
        end)
        cur = OX.Prop(cur, "Parent")
        depth = depth + 1
    end
    return found
end

-- UE4SS hands out-params back inside the table we pass. Find the first live UObject in it.
local function FirstObject(t)
    if type(t) ~= "table" then return OX.Valid(t) and t or nil end
    for k, v in pairs(t) do
        if OX.Valid(v) then return v end
        if type(v) == "table" then local o = FirstObject(v); if o then return o end end
        Log("  out-param field " .. tostring(k) .. " = " .. type(v))
    end
    return nil
end

local function CaptureTexture(lib, pc, tex, dir, file)
    local w = tonumber(OX.Call(tex, "Blueprint_GetSizeX")) or 0
    local h = tonumber(OX.Call(tex, "Blueprint_GetSizeY")) or 0
    if w <= 0 or h <= 0 then w, h = 2048, 2048 end
    while w > 2048 or h > 2048 do w, h = math.floor(w / 2), math.floor(h / 2) end
    -- RTF_RGBA8_SRGB = 3: colour textures come out the way they look in game
    local rt = OX.Call(lib, "CreateRenderTarget2D", pc, w, h, 3, { R = 0, G = 0, B = 0, A = 1 }, false, false)
    if not OX.Valid(rt) then Log("capture " .. file .. ": couldn't create a render target") return 0 end
    local canvasOut, sizeOut, ctx = {}, {}, {}
    local ok, err = pcall(function() lib:BeginDrawCanvasToRenderTarget(pc, rt, canvasOut, sizeOut, ctx) end)
    if not ok then Log("capture " .. file .. ": begin failed " .. tostring(err)) return 0 end
    local canvas = FirstObject(canvasOut)
    local drew = false
    if canvas then
        drew = pcall(function()
            canvas:K2_DrawTexture(tex, { X = 0, Y = 0 }, { X = w, Y = h }, { X = 0, Y = 0 }, { X = 1, Y = 1 },
                { R = 1, G = 1, B = 1, A = 1 }, 0, 0, { X = 0.5, Y = 0.5 })
        end)
    else
        Log("capture " .. file .. ": no canvas came back from BeginDrawCanvasToRenderTarget")
    end
    pcall(function() lib:EndDrawCanvasToRenderTarget(pc, ctx) end)   -- always close the draw
    if not drew then Log("capture " .. file .. ": draw failed") return 0 end
    pcall(function() lib:ExportRenderTarget(pc, rt, dir, file) end)
    local size = FileSize(dir .. "\\" .. file)
    Log(string.format("capture %s: %dx%d -> %d bytes", file, w, h, size))
    return size
end

local function IsSkinActor(a)
    local c = OX.ClassName(a)
    return c:find("^SkinBP_") ~= nil
end

local RenderLib
local function FindRenderLib()
    if OX.Valid(RenderLib) then return RenderLib end
    local lib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    if not OX.Valid(lib) then
        local cls = StaticFindObject("/Script/Engine.KismetRenderingLibrary")
        if OX.Valid(cls) then pcall(function() lib = cls:GetCDO() end) end
    end
    if not OX.Valid(lib) then pcall(function() lib = FindFirstOf("KismetRenderingLibrary") end) end
    if OX.Valid(lib) then RenderLib = lib end
    return OX.Valid(lib) and lib or nil
end

local function ExportSkin()
    local lib = FindRenderLib()
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then pcall(function() pc = FindFirstOf("PlayerController") end) end
    if not OX.Valid(lib) or not OX.Valid(pc) then
        Log("export: rendering library " .. (OX.Valid(lib) and "ok" or "MISSING") .. ", player controller " .. (OX.Valid(pc) and "ok" or "MISSING"))
        return
    end
    local dir = MOD_DIR .. "export"
    os.execute('mkdir "' .. dir .. '" 2>nul')
    local done, seen = 0, {}
    for _, x in ipairs(Targets()) do
        if IsSkinActor(x.actor) then
            local n = tonumber(OX.Call(x.comp, "GetNumMaterials")) or 0
            for i = 0, n - 1 do
                local m = OX.Call(x.comp, "GetMaterial", i)
                local name = OX.Valid(m) and ShortMat(m) or nil
                if name and not seen[name] then
                    seen[name] = true
                    local tex = FindTexture(m, "diffuse")
                    if tex then
                        -- Cooked textures have no CPU copy, so ExportTexture2D writes 0 bytes (2026-11-29).
                        -- Instead draw the texture onto a render target with a canvas and export that.
                        local size = CaptureTexture(lib, pc, tex, dir, name .. ".png")
                        if size > 0 then done = done + 1 end
                    else
                        Log("export " .. name .. ": no Diffuse texture")
                    end
                end
            end
        end
    end
    Log("export: " .. done .. " texture(s) written to " .. dir)
end

--------------------------------------------------------------------------------
-- Keys (game thread)
--------------------------------------------------------------------------------
local function Run(name, fn, ...)
    local args = { ... }
    ExecuteInGameThread(function()
        local ok, err = pcall(fn, table.unpack(args))
        if not ok then Log(name .. " error: " .. tostring(err)) end
    end)
end

if DEV then RegisterKeyBind(Key.F8, { ModifierKey.CONTROL }, function() Run("inspect", Inspect) end) end
if DEV then RegisterKeyBind(Key.F9, { ModifierKey.CONTROL }, function() Run("apply", Apply, "valk") end) end
if DEV then RegisterKeyBind(Key.F10, { ModifierKey.CONTROL }, function() Run("export", ExportSkin) end) end
if DEV then RegisterKeyBind(Key.F9, { ModifierKey.CONTROL, ModifierKey.SHIFT }, function() Run("revert", Revert) end) end

--------------------------------------------------------------------------------
-- Photo mode: the game's own third-person camera (the one emotes use), to look at your skin.
-- Solo only (Training Grounds or bots-only): in a match with other real players third person
-- would be an unfair advantage, so it refuses.
--------------------------------------------------------------------------------
local ThirdPerson = false
local TPClass
local function RealPlayers()
    local n = 0
    for _, ps in ipairs(OX.PlayerStates()) do if not OX.PSIsBot(ps) then n = n + 1 end end
    return n
end
local function TogglePhoto()
    local pawn = MyPawn()
    if not pawn then Log("photo mode: spawn in first") return end
    if ThirdPerson then
        pcall(function() pawn:RestoreCameraMode() end)
        ThirdPerson = false
        Log("photo mode off")
        return
    end
    local humans = RealPlayers()
    if humans > 1 then Log("photo mode: only in solo / Training Grounds (" .. humans .. " real players here)") return end
    if not OX.Valid(TPClass) then TPClass = StaticFindObject("/Script/GameFramework1047.GF1047CameraMode_ThirdPerson") end
    if not OX.Valid(TPClass) then Log("photo mode: third-person camera class not found") return end
    local ok, err = pcall(function() pawn:SetCameraMode(TPClass, false) end)
    ThirdPerson = ok
    Log(ok and "photo mode on (third person)" or ("photo mode failed: " .. tostring(err)))
end
-- 2026-12-02: SetCameraMode(GF1047CameraMode_ThirdPerson) crashed the game. Disabled until fixed.
local PHOTO_ENABLED = false

--------------------------------------------------------------------------------
-- Horns: real new geometry built at runtime with ProceduralMeshComponent (ships with the game),
-- attached to the third-person skin's head bone. No game files are touched.
-- Coloured by pointing every vertex at a crimson patch of the Valk legs texture, so the horns
-- use the skin's own (lit) material.
--------------------------------------------------------------------------------
local HORN = { u = 0.258, v = 0.113, slot = 2,           -- crimson spot on MI_..._Legs_valk.png
               base = { x = -1.0, y = 5.5, z = 13.0 },    -- cm from the head bone, actor space
               len = 11.0, back = 6.0, out = 2.5, radius = 1.9, rings = 12, sides = 10 }
local HornComps = {}
local lastNoSee          -- first-person visibility state for horns and models
local AutoTriesPawn, AutoTries = 0, 0
local HornMesh          -- the skin mesh the horns are attached to

-- horns.txt (optional, re-read on every build): key = number, e.g.  len = 16
local function LoadHornSettings()
    local f = io.open(MOD_DIR .. "horns.txt", "r")
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_%.]+)%s*=%s*([%-%d%.]+)")
        if k and tonumber(v) then
            local top, sub = k:match("^(%w+)%.(%w+)$")
            if top and type(HORN[top]) == "table" then HORN[top][sub] = tonumber(v) elseif HORN[k] ~= nil then HORN[k] = tonumber(v) end
        end
    end
    f:close()
end

local function HornGeometry(side)
    local V, T, N, UV = {}, {}, {}, {}
    local h = HORN
    for i = 0, h.rings do
        local t = i / h.rings
        local cx = h.base.x - h.back * t * t              -- sweeps back
        local cy = side * (h.base.y + h.out * t)          -- a little outward
        local cz = h.base.z + h.len * t                   -- up
        local r = h.radius * (1 - t) + 0.12
        for j = 0, h.sides - 1 do
            local a = j / h.sides * 2 * math.pi
            local nx, ny = math.cos(a), math.sin(a)
            table.insert(V, { X = cx + r * nx, Y = cy + r * ny, Z = cz })
            table.insert(N, { X = nx, Y = ny, Z = 0.25 })
            table.insert(UV, { X = h.u, Y = h.v })
        end
    end
    -- cap the base (centre vertex after all rings), both windings
    local centre = #V
    table.insert(V, { X = h.base.x, Y = side * h.base.y, Z = h.base.z })
    table.insert(N, { X = 0, Y = 0, Z = -1 })
    table.insert(UV, { X = h.u, Y = h.v })
    for j = 0, h.sides - 1 do
        local a, b = j, (j + 1) % h.sides
        for _, k in ipairs({ centre, a, b, centre, b, a }) do table.insert(T, k) end
    end
    for i = 0, h.rings - 1 do
        for j = 0, h.sides - 1 do
            local a = i * h.sides + j
            local b = i * h.sides + (j + 1) % h.sides
            local c, d = a + h.sides, b + h.sides
            -- both windings, so the horn shows from every side whatever the engine's facing rule
            for _, tri in ipairs({ { a, c, b }, { b, c, d }, { a, b, c }, { b, d, c } }) do
                for _, k in ipairs(tri) do table.insert(T, k) end
            end
        end
    end
    return V, T, N, UV
end

local function RemoveHorns()
    for _, c in ipairs(HornComps) do
        if OX.Valid(c) then pcall(function() c:K2_DestroyComponent(c) end) end
    end
    HornComps = {}
end

local function AddHorns()
    RemoveHorns()
    lastNoSee = nil
    LoadHornSettings()
    local target
    for _, x in ipairs(Targets()) do
        if OX.ClassName(x.actor):find("_TP_C$") and OX.ClassName(x.comp):find("SkeletalMesh") then target = x break end
    end
    if not target then Log("horns: no third-person skin mesh found") return end
    local mesh, actor = target.comp, target.actor
    HornMesh = mesh
    local sock
    for _, n in ipairs({ "head", "Head", "head_socket", "HeadSocket", "neck_02", "neck_01" }) do
        if OX.Call(mesh, "DoesSocketExist", FName(n)) == true then sock = n break end
    end
    if not sock then Log("horns: no head bone/socket on the skin mesh") return end
    local cls = StaticFindObject("/Script/ProceduralMeshComponent.ProceduralMeshComponent")
    if not OX.Valid(cls) then Log("horns: ProceduralMeshComponent class missing") return end
    local loc = OX.Call(mesh, "GetSocketLocation", FName(sock))
    local rot = OX.Call(actor, "K2_GetActorRotation")
    if not loc or not rot then Log("horns: couldn't read head position") return end
    local mat = OX.Call(mesh, "GetMaterial", HORN.slot)
    local made = 0
    for _, side in ipairs({ -1, 1 }) do
        local comp
        local ok, err = pcall(function()
            comp = actor:AddComponentByClass(cls, true,
                { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
        end)
        if not ok or not OX.Valid(comp) then Log("horns: couldn't add component " .. tostring(err)) return end
        table.insert(HornComps, comp)
        local V, T, N, UV = HornGeometry(side)
        ok, err = pcall(function()
            comp:K2_SetWorldLocationAndRotation(loc, rot, false, {}, true)
            comp:K2_AttachToComponent(mesh, FName(sock), 1, 1, 1, false)   -- 1 = KeepWorld
            comp:CreateMeshSection_LinearColor(0, V, T, N, UV, {}, {}, {}, {}, {}, false, false)
            if OX.Valid(mat) then comp:SetMaterial(0, mat) end
        end)
        if ok then made = made + 1 else Log("horns: build failed " .. tostring(err)) end
    end
    local al = OX.Call(actor, "K2_GetActorLocation")
    pcall(function()
        Log(string.format("horns: built %d on bone '%s' | head %.0f,%.0f,%.0f | actor %.0f,%.0f,%.0f | len %.1f radius %.1f base z %.1f",
            made, sock, loc.X, loc.Y, loc.Z, al.X, al.Y, al.Z, HORN.len, HORN.radius, HORN.base.z))
    end)
end

--------------------------------------------------------------------------------
-- OX models: our own 3D models made in Blender, loaded at runtime (2026-12-04).
--   OXSkins\models\<name>.oxm   geometry exported from Blender (UE actor space, cm)
--   OXSkins\models\<name>.png   our own texture
--   OXSkins\models.txt          which model, which bone, offset:
--       model = valk_jetpack
--       bone = auto            (or a bone name; auto tries the upper spine)
--       offset = 0 0 0         (cm: forward right up, from the bone)
--       scale = 1
-- Triggers: model.now (build), nomodel.now (remove). Rebuilt on every spawn while models.txt exists.
-- Material: an engine material whose only input is a texture, so the look is 100% our PNG.
--------------------------------------------------------------------------------
local ModelComps = {}
local FPComps = {}     -- copies of hand/arm pieces on the first-person arms (fp=1 parts)
local AnimParts = {}   -- jet pack pieces animated from the pawn's flight state
local HiddenBody = {}  -- Splitgate skin meshes we stopped drawing (hidebody = 1); restored by RemoveModel
local BodyHiddenByUs = false   -- true when the fallback used SetHiddenInGame: the FP check must ignore it
local MODEL_MATS = {   -- tried in order; first that loads and takes our texture wins
    { "/Engine/EngineMaterials/Widget3DPassThrough_Opaque_OneSided.Widget3DPassThrough_Opaque_OneSided", "SlateUI" },
    { "/Engine/EngineMaterials/Widget3DPassThrough_Opaque.Widget3DPassThrough_Opaque", "SlateUI" },
}
-- 2026-12-12: LoadPng pins each imported texture through this (global: LoadPng is defined before MODEL_MATS)
PinTexHook = function(tex)
    if BAKE.proven and BAKE.Hold(tex) then return end          -- kept for the whole session, not only this map
    local m = MODEL_MATS[1]
    local base = StaticFindObject(m[1])
    if OX.Valid(base) then KeepAlive(base, { { m[2], tex } }, false) end
end
MODEL_MAT_BASE = MODEL_MATS[1][1]
local SPINE = { "spine_05", "spine_04", "spine_03", "Spine3", "Spine2", "spine_02", "chest", "Chest" }

-- 2026-12-05: there is more than one Valk. Each locker profile has its own model list (models.txt = the
-- original Valk, models_vu.txt = the user's own Blender model). Auto-apply points this at the worn profile.
local ModelsFile = "models.txt"
local function ReadModelSettings(file)
    local s = { model = "valk_pack", bone = "auto", offset = { 0, 0, 0 }, scale = 1, yaw = 90, base = "mesh" }
    local f = io.open(MOD_DIR .. (file or ModelsFile), "r")
    if not f then return nil end
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k == "model" or k == "bone" then s[k] = v
        elseif k == "scale" then s.scale = tonumber(v) or 1
        elseif k == "yaw" then s.yaw = tonumber(v) or 0
        elseif k == "base" then s.base = v
        elseif k == "hidebody" then s.hidebody = (v == "1" or v == "true")
        elseif k == "winding" then s.winding = v
        elseif k == "material" then s.material = v
        elseif k == "part" then
            -- 2026-12-04: extra pieces, one per line: part = <model> <bone> [yaw]
            -- options (2026-12-04): anim=wing|blade|flame pivot=x,y,z axis=x,y,z a1=deg (cm/deg, model frame)
            local m, b, rest = v:match("^(%S+)%s+(%S+)%s*(.*)$")
            if m then
                local pc = { model = m, bone = b, yaw = 90, offset = { 0, 0, 0 }, scale = 1, base = "mesh" }
                for tok in (rest or ""):gmatch("%S+") do
                    local ok_, ov = tok:match("^(%w+)=(.+)$")
                    local function vec(x) local p, q, r = x:match("([%-%d%.]+),([%-%d%.]+),([%-%d%.]+)")
                        return p and { X = tonumber(p), Y = tonumber(q), Z = tonumber(r) } end
                    if not ok_ and tonumber(tok) then pc.yaw = tonumber(tok)
                    elseif ok_ == "anim" then pc.anim = ov
                    elseif ok_ == "pivot" then pc.pivot = vec(ov)
                    elseif ok_ == "axis" then pc.axis = vec(ov)
                    elseif ok_ == "a1" then pc.a1 = tonumber(ov)
                    elseif ok_ == "fp" then pc.fp = (ov == "1") end
                end
                s.parts = s.parts or {}
                table.insert(s.parts, pc)
            end
        elseif k == "offset" then
            local a, b, c = v:match("([%-%d%.]+)%s+([%-%d%.]+)%s+([%-%d%.]+)")
            if a then s.offset = { tonumber(a), tonumber(b), tonumber(c) } end
        end
    end
    f:close()
    for _, pc in ipairs(s.parts or {}) do pc.winding = s.winding; pc.material = s.material end
    return s
end

-- BAKE (2026-12-17, owner: "our skins have to be their own models"). Every piece used to be built again from text on every spawn,
-- for every wearer, as a procedural mesh. Now each piece is turned ONCE per game start into a real engine model (StaticMesh), in
-- small slices while nobody is playing, kept for the whole session, and a spawn only attaches it. Until a piece is ready, or if
-- anything here fails, the old way is used. Lit pieces (material = lit) stay on the old way: these models carry no normals.
-- (Globals: main.lua is near Lua's 200-local limit.)
BAKE = { ready = {}, addr = {}, known = {}, q = {}, n = 0, left = 0, marker = MOD_DIR .. "bake_running.txt", off = nil, proven = false }
do  -- two game starts in a row that never got past the first model = it crashes here: stay on the old way
    local f = io.open(BAKE.marker, "r")
    if f then
        BAKE.tries = tonumber(f:read("*l") or "") or 1
        f:close()
        if BAKE.tries >= 2 then BAKE.off = "it stopped the game before (delete bake_running.txt to try again)" end
    end
end
function BAKE.Key(name, s)
    return string.format("%s|%s|%s|%s|%s|%s", name, s.offset[1], s.offset[2], s.offset[3], s.scale, tostring(s.winding))
end
-- 2026-12-19 (owner: "fix the valk skin asap", spawns froze 213-342 ms): the marker used to stay from the first piece until
-- 20 s after the last one, so quitting the game from the menu while pieces were still being made counted as a crash.
-- It read 2 on 12-17 11:46 and real models stayed off ever since: the Valk was rebuilt from 77 text files on every
-- spawn. Now the marker only covers the two engine calls that could really crash (self-test, each piece's build)
-- and is removed the moment each returns.
function BAKE.Risky(fn)
    local f = io.open(BAKE.marker, "w")
    if f then f:write(tostring((BAKE.tries or 0) + 1)); f:close() end
    local a, b = fn()
    os.remove(BAKE.marker)
    BAKE.tries = 0
    return a, b
end
function BAKE.Stop(why)
    BAKE.off, BAKE.job, BAKE.q = why, nil, {}
    os.remove(BAKE.marker)
    Log("models: staying on the old way - " .. why)
end
-- The engine throws away anything nobody uses. The game instance lives as long as the game and has a list for exactly this.
function BAKE.List()
    if not OX.Valid(BAKE.gi) then
        local gs, pc = StaticFindObject("/Script/Engine.Default__GameplayStatics"), OX.LocalPC()
        BAKE.gi = OX.Valid(gs) and OX.Valid(pc) and OX.Call(gs, "GetGameInstance", pc) or nil
    end
    return OX.Valid(BAKE.gi) and BAKE.gi.ReferencedObjects or nil
end
function BAKE.Find(list, a)
    for i = 1, #list do if OX.Addr(list[i]) == a then return i end end
    return nil
end
function BAKE.Hold(o)
    local a = OX.Addr(o)
    if a == 0 then return false end
    local ok, held = pcall(function()
        local list = BAKE.List()
        if not list then return false end
        if BAKE.Find(list, a) then return true end
        local n = #list
        list[n + 1] = o
        return #list == n + 1 and OX.Addr(list[n + 1]) == a
    end)
    return ok and held == true
end
function BAKE.Drop(o, with)                        -- give o's place in the list to something already held
    pcall(function()
        local list = BAKE.List()
        local i = list and BAKE.Find(list, OX.Addr(o))
        if i then list[i] = with end
    end)
end
function BAKE.Geo(name, s)
    local b = BAKE.ready[BAKE.Key(name, s)]
    if not b or s.material == "lit" then return nil end
    if OX.Valid(b.baked) then return b end
    return nil
end
function BAKE.Want(name, s, mine)                  -- mine: my own skin, ahead of everybody else's (2026-12-25)
    if BAKE.off or s.material == "lit" then return end
    local k = BAKE.Key(name, s)
    local e
    if BAKE.known[k] then
        if not mine then return end
        for i, q in ipairs(BAKE.q) do if q.key == k then e = not q.mine and table.remove(BAKE.q, i) or nil break end end
        if not e then return end
    end
    BAKE.known[k] = true
    e = e or { key = k, name = name, s = { offset = s.offset, scale = s.scale, winding = s.winding } }
    if not mine then BAKE.q[#BAKE.q + 1] = e return end
    e.mine = true
    local at = 1
    while BAKE.q[at] and BAKE.q[at].mine do at = at + 1 end
    table.insert(BAKE.q, at, e)
end
function BAKE.New()
    local sc, lib = StaticFindObject("/Script/Engine.StaticMesh"), StaticFindObject("/Script/Engine.Default__StaticMesh")
    local gi = BAKE.List() and BAKE.gi
    if not OX.Valid(sc) or not OX.Valid(lib) or not gi then return nil, "no StaticMesh class or game instance" end
    local sm = StaticConstructObject(sc, gi)
    if not OX.Valid(sm) or not BAKE.Hold(sm) then return nil, "the new model can't be kept" end
    local d = lib:CreateStaticMeshDescription(gi)
    if not OX.Valid(d) or not BAKE.Hold(d) then return nil, "the model description can't be kept" end
    return sm, d
end
function BAKE.Probe()                              -- are the numbers we pass really arriving? Wrong ones could crash later.
    local sm, d = BAKE.New()
    if not sm then return false, d end
    local ok, why = pcall(function()
        for i = 0, 3 do
            local v = d:CreateVertex()
            if v.IDValue ~= i then error("vertex id " .. tostring(v.IDValue)) end
            d:SetVertexPosition({ IDValue = i }, { X = i * 10, Y = i * i, Z = 5 - i })
            if d:CreateVertexInstance({ IDValue = i }).IDValue ~= i then error("instance id") end
        end
        local p = d:GetVertexPosition({ IDValue = 3 })
        if math.abs(p.X - 30) > 0.01 or math.abs(p.Y - 9) > 0.01 or math.abs(p.Z - 2) > 0.01 then error("position reads back wrong") end
        local g = d:CreatePolygonGroup()
        if g.IDValue ~= 0 then error("group id") end
        d:CreateTriangle({ IDValue = 0 }, { { IDValue = 1 }, { IDValue = 2 }, { IDValue = 3 } }, {})
        if d:GetTriangleCount() ~= 1 then error("triangle count") end
        for k = 0, 2 do
            if d:GetTriangleVertexInstance({ IDValue = 0 }, k).IDValue ~= k + 1 then error("triangle corners read back wrong") end
        end
    end)
    BAKE.Drop(d, sm)
    return ok, why
end
function BAKE.Start(j)
    local f = io.open(MOD_DIR .. "models\\" .. j.name .. ".oxm", "r")
    if not f then return "no file" end
    local base = StaticFindObject(MODEL_MAT_BASE)
    if not OX.Valid(base) then pcall(function() base = LoadAsset(MODEL_MAT_BASE) end) end
    if not OX.Valid(base) then f:close() return "no material" end
    local sm, d = BAKE.New()
    if not sm then f:close() return d end
    j.f, j.next, j.sm, j.d, j.nv, j.nt, j.t0, j.cost = f, f:lines(), sm, d, 0, 0, os.clock(), 0
    local slot = sm:AddMaterial(base)
    d:CreatePolygonGroup()
    d:SetPolygonGroupMaterialSlotName({ IDValue = 0 }, slot)
    return nil
end
-- one line of the file: a corner or a triangle. Returns false at the end of the file.
function BAKE.Line(j)
    local line = j.next()
    if not line then return false end
    local c, d = line:sub(1, 1), j.d
    if c == "v" then
        local x, y, z, u, v = line:match("^v (%S+) (%S+) (%S+) %S+ %S+ %S+ (%S+) (%S+)")
        if x then
            local s, id = j.s, { IDValue = j.nv }
            d:CreateVertex()
            d:SetVertexPosition(id, { X = tonumber(x) * s.scale + s.offset[1], Y = tonumber(y) * s.scale + s.offset[2], Z = tonumber(z) * s.scale + s.offset[3] })
            d:CreateVertexInstance(id)
            d:SetVertexInstanceUV(id, { X = tonumber(u), Y = tonumber(v) }, 0)
            j.nv = j.nv + 1
        end
    elseif c == "t" then
        if line:sub(1, 8) == "texture " then j.tex = (line:sub(9):gsub("%s+$", "")) return true end
        local a, b, e = line:match("^t (%d+) (%d+) (%d+)")
        if a then
            a, b, e = tonumber(a), tonumber(b), tonumber(e)
            if j.s.winding ~= "keep" then b, e = e, b end
            if a ~= b and b ~= e and a ~= e and a < j.nv and b < j.nv and e < j.nv then
                d:CreateTriangle({ IDValue = 0 }, { { IDValue = a }, { IDValue = b }, { IDValue = e } }, {})
                j.nt = j.nt + 1
            end
        end
    end
    return true
end
function BAKE.Finish(j)
    j.f:close(); j.f = nil
    local d, sm = j.d, j.sm
    if j.nt == 0 or d:GetVertexCount() ~= j.nv or d:GetTriangleCount() ~= j.nt then
        BAKE.Drop(d, sm)
        return "the count is off"
    end
    local tb = os.clock()
    BAKE.Risky(function() sm:BuildFromStaticMeshDescriptions({ d }, false, true) end)   -- the last one MUST be true: the shipped game only has the fast build
    tb = os.clock() - tb
    -- 2026-12-18 (Dubl's menu log: 74-87 ms frames at this loop): one engine call per piece, can't be split. Say which piece
    -- and how big, to see if cutting big pieces into smaller ones is worth it.
    if tb > 0.02 then
        BAKE.slowN = (BAKE.slowN or 0) + 1
        if BAKE.slowN <= 30 then Log(string.format("models: making %s took %.0f ms in one frame (%d triangles, menu only)", j.name, tb * 1000, j.nt)) end
    end
    BAKE.Drop(d, sm)                                            -- the description is big and no longer needed
    BAKE.addr[OX.Addr(sm)] = true
    BAKE.ready[j.key] = { baked = sm, tex = j.tex, nv = j.nv, nt = j.nt }
    if BAKE.forget then BAKE.forget(j.key) end                  -- the text copy in Lua memory
    BAKE.n = BAKE.n + 1
    if j.mine then
        local left = 0
        for _, q in ipairs(BAKE.q) do if q.mine then left = left + 1 end end
        if left == 0 or left % 10 == 0 then Log(string.format("models: my own skin: %d pieces left to make ready (%.0f s so far)", left, os.clock() - (BAKE.t0 or os.clock()))) end
    end
    return nil
end
-- 2026-12-25 (dubl's log: 33 s in the menu, then every respawn of a friend's skin was built the old way, 1.5 s of work each time, up to
-- 300 slow frames a minute; ready models: 0.06 s): the skins of the people who are here come first, and go on during the match.
-- mode: nil = menu, everything | "small" = playing, small files first | "any" = dead or watching
-- 2027-01-02 (owner: "the performance has been really bad"; log: 25 s in the menu, then the 16 big pieces of the Valk waited for a long death
-- that never came, so every respawn built them again: 298 steps over 8 ms in 10 minutes). Big ones are made while playing too, after the small
-- ones: their one engine call is 23 ms for the biggest (44,000 triangles), once, instead of 8-22 ms per piece on every respawn.
BAKE.SMALL = 120000
function BAKE.Size(q)
    if not q.size then
        q.size = 0
        local f = io.open(MOD_DIR .. "models\\" .. q.name .. ".oxm", "r")
        if f then q.size = f:seek("end") or 0; f:close() end
    end
    return q.size
end
function BAKE.May(q, mode)
    return mode == nil or q.mine or q.here or false
end
function BAKE.Pick(mode)                           -- the next piece: my own, then the people here, then the rest
    local best, rank
    for i, q in ipairs(BAKE.q) do
        local r = (q.mine and 1 or q.here and 2 or 3) + (mode == "small" and BAKE.Size(q) > BAKE.SMALL and 2 or 0)
        if (not rank or r < rank) and BAKE.May(q, mode) then best, rank = i, r; if r == 1 then break end end
    end
    return best and table.remove(BAKE.q, best) or nil
end
function BAKE.Mine()                               -- is a piece of my own skin still waiting?
    if BAKE.job and BAKE.job.mine then return true end
    for _, q in ipairs(BAKE.q) do if q.mine then return true end end
    return false
end
function BAKE.Here(keys)                           -- keys of the pieces worn by people who are here now
    for _, q in ipairs(BAKE.q) do q.here = keys[q.key] end
    if BAKE.job then BAKE.job.here = keys[BAKE.job.key] end
end
function BAKE.Tick(budget, mode)
    if BAKE.off then return end
    if BAKE.job and not BAKE.May(BAKE.job, mode) then table.insert(BAKE.q, 1, BAKE.job); BAKE.job = nil end      -- goes on later where it stopped
    if not BAKE.job and #BAKE.q == 0 then
        if BAKE.t0 then
            Log(string.format("models: %d pieces are real models now (%.0f s in the background, longest step %.0f ms)", BAKE.n, os.clock() - BAKE.t0, (BAKE.worst or 0) * 1000))
            BAKE.t0 = nil
        end
        return
    end
    local t = os.clock()
    local ok, err = pcall(function()
        if not BAKE.proven then
            if not BAKE.List() then return end                  -- too early, no player yet
            local good, why = BAKE.Risky(BAKE.Probe)
            if not good then BAKE.Stop("the self-test failed: " .. tostring(why)) return end
            BAKE.proven, BAKE.at = true, os.clock()
            Log("models: self-test ok, making real models in the background")
        end
        BAKE.t0 = BAKE.t0 or t
        local j = BAKE.job
        if not j then
            j = BAKE.Pick(mode)
            if not j then return end
            local bad = not j.f and BAKE.Start(j)
            if bad then Log("models: " .. j.name .. " skipped: " .. bad) return end
            BAKE.job = j
        end
        repeat
            for _ = 1, 8 do
                if not BAKE.Line(j) then
                    BAKE.job = nil
                    local bad = BAKE.Finish(j)
                    if bad then Log("models: " .. j.name .. " skipped: " .. bad) end
                    return
                end
            end
        until os.clock() - t > budget
    end)
    BAKE.worst = math.max(BAKE.worst or 0, os.clock() - t)
    if not ok then
        if BAKE.job and BAKE.job.f then pcall(function() BAKE.job.f:close() end) end
        BAKE.Stop("error: " .. tostring(err))
    end
end
-- our own pieces, old way or new way, on an actor
function OurPiece(c)
    local cn = OX.ClassName(c)
    if cn:find("Procedural") then return true end
    if cn ~= "StaticMeshComponent" then return false end
    local m = OX.Prop(c, "StaticMesh")
    return OX.Valid(m) and BAKE.addr[OX.Addr(m)] == true
end
function OurPieces(actor)
    local out = {}
    for _, c in ipairs(MeshComponents(actor)) do if OurPiece(c) then out[#out + 1] = c end end
    return out
end
-- END BAKE

-- 2026-12-09 freeze fix: every spawn / first-person refresh re-read the .oxm text (Demo 2 spawn = ~4 s frozen,
-- first-person refresh = ~0.6 s). Parsed geometry is now kept per (file, offset, scale, winding); nothing edits
-- it after loading (BuildPiece/CreateMeshSection only read it). OxmWarm pre-reads the worn Valk in menus.
local OxmCache, OxmCacheN = {}, 0
local LoadOxmRaw
BAKE.forget = function(key) if OxmCache[key] then OxmCache[key] = nil; OxmCacheN = OxmCacheN - 1 end end
local function LoadOxm(name, s)
    local model = BAKE.Geo(name, s)
    if model then return model end
    BAKE.Want(name, s)                  -- needed now, not ready: the old way this time, a real model from the next spawn on
    local key = BAKE.Key(name, s)
    local hit = OxmCache[key]
    if hit then return hit end
    local geo, err = LoadOxmRaw(name, s)
    if geo then
        if OxmCacheN > 600 then OxmCache, OxmCacheN = {}, 0 end
        OxmCache[key] = geo; OxmCacheN = OxmCacheN + 1
    end
    return geo, err
end
-- 2026-12-18 (logs: "longest frame 110 ms" building Plaiz in the locker, 63 hitches at the build step): pzs_spine3_a.oxm is
-- 1.1 MB of text and was parsed in one frame. OXM.Parse reads a file in slices (budget seconds per call) and keeps its place;
-- builders call it every frame until the piece is cached, then build. LoadOxmRaw = the whole file at once (as before).
OXM = OXM or { jobs = {}, failed = {}, parseT = 0 }
OXM.toPack = OXM.toPack or {}
function OXM.Need(name, s)
    local key = BAKE.Key(name, s)
    if OxmCache[key] or OXM.failed[key] then return false end
    if BAKE.Geo(name, s) then return false end
    return true
end
function OXM.Parse(name, s, budget)
    local key = BAKE.Key(name, s)
    local j = OXM.jobs[key]
    if not j then
        local f = io.open(MOD_DIR .. "models\\" .. name .. ".oxm", "r")
        if not f then OXM.failed[key] = "no file models\\" .. name .. ".oxm" return true end
        j = { f = f, V = {}, N = {}, UV = {}, T = {}, t0 = os.clock(), spent = 0, slices = 0 }
        OXM.jobs[key] = j
    end
    local V, N, UV, T = j.V, j.N, j.UV, j.T
    local ox, oy, oz, sc = s.offset[1], s.offset[2], s.offset[3], s.scale
    local t0, k, eof = os.clock(), 0, false
    while true do
        local line = j.f:read("l")
        if not line then eof = true break end
        local c = line:sub(1, 1)
        if line:sub(1, 8) == "texture " then j.tex = (line:sub(9):gsub("%s+$", ""))
        elseif c == "v" then
            local x, y, z, nx, ny, nz, u, v = line:match("^v (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)")
            if x then
                -- 2026-12-11: flat number arrays, not one small table per vertex (GC hitches with ~1M small tables)
                local n3 = #V
                V[n3 + 1], V[n3 + 2], V[n3 + 3] = tonumber(x) * sc + ox, tonumber(y) * sc + oy, tonumber(z) * sc + oz
                N[n3 + 1], N[n3 + 2], N[n3 + 3] = tonumber(nx), tonumber(ny), tonumber(nz)
                local n2 = #UV
                UV[n2 + 1], UV[n2 + 2] = tonumber(u), tonumber(v)
            end
        elseif c == "t" then
            local a, b, d = line:match("^t (%d+) (%d+) (%d+)")
            -- the game culls the side .oxm files call front, so flip each triangle; "winding = keep" restores the file order
            if a then
                local n = #T
                if s.winding == "keep" then T[n + 1], T[n + 2], T[n + 3] = tonumber(a), tonumber(b), tonumber(d)
                else T[n + 1], T[n + 2], T[n + 3] = tonumber(a), tonumber(d), tonumber(b) end
            end
        end
        k = k + 1
        if budget and k % 256 == 0 and os.clock() - t0 > budget then break end
    end
    j.spent, j.slices = j.spent + (os.clock() - t0), j.slices + 1
    OXM.parseT = OXM.parseT + (os.clock() - t0)
    if not eof then return false end
    j.f:close()
    OXM.jobs[key] = nil
    if #V == 0 or #T == 0 then OXM.failed[key] = "model file has no geometry" return true end
    local geo = { V = V, N = N, UV = UV, T = T, tex = j.tex, nv = math.floor(#V / 3), nt = math.floor(#T / 3) }
    OXM.toPack[#OXM.toPack + 1] = geo
    if OxmCacheN > 600 then OxmCache, OxmCacheN = {}, 0 end
    OxmCache[key] = geo; OxmCacheN = OxmCacheN + 1
    if budget and j.slices > 1 then
        Log(string.format("build: read %s over %d frames (%.0f ms of reading, %d triangles)", name, j.slices, j.spent * 1000, #T / 3))
    end
    return true, geo
end
LoadOxmRaw = function(name, s)
    local key = BAKE.Key(name, s)
    OXM.failed[key] = nil
    local _, geo = OXM.Parse(name, s, nil)
    if geo then OxmCache[key] = nil; OxmCacheN = OxmCacheN - 1 end    -- LoadOxm caches it itself
    if not geo then return nil, OXM.failed[key] or "model file has no geometry" end
    return geo
end

-- 2026-12-19 (owner's Training Grounds log: OXSkins at 160-505 MB, 70-106 ms freezes in the per-frame third person loop
-- every ~20 s, felt as rubber banding): the parsed .oxm numbers are kept per (file, offset, scale, winding), and the Lua GC
-- walks every array slot of them on its big passes. Built pieces live in the engine and don't need this copy. Every 5 s,
-- when nothing is being read and the mod holds over 150 MB, drop the copy; a later build reads the files again in slices.
-- 2026-12-26 (owner's logs: 120-140 MB from the first minute on, and 20-58 ms hitches on whatever line was running; dubl: 20 MB): do the
-- big clean-up in the menu, where a short pause doesn't matter, so that it doesn't come by itself in a fight.
function OXM.Clean(now, inMatch, mb)               -- pure: is this the moment?
    if inMatch or mb < 60 or next(OXM.jobs) ~= nil or #OXM.toPack > 0 or BUILDQ.Busy() then return false end
    return now - (OXM.cleanAt or -1e9) > 180
end
OX.GameLoop(5000, function()
    if OXM.Clean(os.clock(), OX.InMatch() or MyPawn() ~= nil, collectgarbage("count") / 1024) then
        local t0, was = os.clock(), collectgarbage("count") / 1024
        OXM.cleanAt = t0
        collectgarbage("collect")
        Log(string.format("memory: cleaned up in the menu, %.0f -> %.0f MB in %.0f ms (%d model files kept, %d ready models)", was, collectgarbage("count") / 1024,
            (os.clock() - t0) * 1000, OxmCacheN, BAKE.n))
    end
end)
OX.GameLoop(5000, function()
    if OxmCacheN == 0 or next(OXM.jobs) ~= nil then return end
    -- 2026-12-20 (Dubl's log: in a match the copy was dropped at 150 MB, and the next respawn read all 68 Valk/other pieces
    -- again - two 1-2 minute bursts of 8 ms+ freezes, 3 a second): keep it for the whole match, let go in menus only
    if OX.InMatch() then return end
    -- 2027-01-02 (log: 55 files let go on the loading screen, all read again 18 s later at the first spawn: 317 steps over 8 ms)
    if BAKE.Mine() then return end
    local kb = collectgarbage("count")
    if kb < 150 * 1024 then return end
    local n = OxmCacheN
    OxmCache, OxmCacheN = {}, 0
    OXM.dropN = (OXM.dropN or 0) + 1
    if OXM.dropN <= 5 or OXM.dropN % 50 == 0 then
        Log(string.format("memory: %.0f MB - let go of %d read model files (built pieces stay; the next build reads them again) (%d)", kb / 1024, n, OXM.dropN))
    end
end)
-- OxmWarm (2026-12-10: the first spawn of a session froze 378 ms parsing vb_head.oxm mid-match). In menus,
-- read + parse + split every piece of the worn model file, one file per tick, so match spawns hit the cache.
local OxmWarmChunk                  -- = GeoChunks, set once that is defined
local OxmWarmed = {}
local function OxmWarmStart()
    -- owner PC only: players don't wear the Valk, and a menu pre-read for everyone stuttered (2026-12-09)
    if not DEV or OX.InMatch() or MyPawn() then return end
    for _, file in ipairs({ ModelsFile, "models.txt" }) do
        if not OxmWarmed[file] then
            OxmWarmed[file] = true
            local st = ReadModelSettings(file)
            if st and not BAKE.off and st.material ~= "lit" then          -- made into real models instead of kept as text
                BAKE.Want(st.model, st)
                for _, pc in ipairs(st.parts or {}) do BAKE.Want(pc.model, pc) end
                return
            end
            local parts = st and st.parts or {}
            local i, t0, worst = 0, os.clock(), 0
            local function step()
                if OX.InMatch() or MyPawn() then OxmWarmed[file] = nil return end   -- a match started: finish later
                i = i + 1
                local pc = parts[i]
                if not pc then
                    if #parts > 0 then Log(string.format("model: pre-loaded %d pieces of %s in menus (%.1f s, longest %.0f ms)", #parts, file, os.clock() - t0, worst * 1000)) end
                    return
                end
                local t1 = os.clock()
                local g = LoadOxm(pc.model, pc)
                if g and OxmWarmChunk then pcall(OxmWarmChunk, g) end
                worst = math.max(worst, os.clock() - t1)
                OX.Later(60, step)
            end
            OX.Later(60, step)
            return                                                   -- one file at a time
        end
    end
end
OX.GameLoop(5000, function() pcall(OxmWarmStart) end)

-- 2026-12-09 "material = lit" (Plaiz, user: "he looks so weird"): the unlit Widget3D material draws the texture
-- flat, so white cloth blows out with no shading. A lit look uses the game's own character skin material (Fray, the
-- same one the maps skin builds on): Diffuse = our texture, matte ORM, overlays/camo/chameleon masks neutral.
local LIT_PARENT = "/CHR_SBK_Fray/Materials/MI_SBK_Fray_Torso.MI_SBK_Fray_Torso"
local function ImportTex(path)
    local tex = TexCache[path]
    if OX.Valid(tex) then return tex end
    local chk = io.open(path, "rb")
    if not chk then return nil end
    chk:close()
    local lib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    local pc = OX.LocalPC()
    tex = OX.Valid(lib) and OX.Valid(pc) and OX.Call(lib, "ImportFileAsTexture2D", pc, path) or nil
    if OX.Valid(tex) then TexCache[path] = tex; PinTexHook(tex) end
    return OX.Valid(tex) and tex or nil
end
local function LitMaterial(comp, tex)
    local base = StaticFindObject(LIT_PARENT)
    if not OX.Valid(base) then pcall(function() base = LoadAsset(LIT_PARENT) end) end
    if not OX.Valid(base) then return false end
    local mid = OX.Call(comp, "CreateDynamicMaterialInstance", 0, base, FName("OX_ModelLit"))
    if not OX.Valid(mid) then return false end
    local ok = pcall(function() mid:SetTextureParameterValue(FName("Diffuse"), tex) end)
    if not ok then return false end
    local sk = MOD_DIR .. "skins\\"
    local orm, black, flat = ImportTex(sk .. "orm_matte.png"), ImportTex(sk .. "black.png"), ImportTex(sk .. "flat_normal.png")
    -- 2026-12-12: hold this piece's textures for the map (they were re-imported after every death)
    local keep = { { "Diffuse", tex } }
    if orm then table.insert(keep, { "ORM", orm }) end
    if flat then table.insert(keep, { "Normal", flat }) end
    if black then table.insert(keep, { "Mask_Texture", black }) end
    pcall(KeepAlive, base, keep, false)
    pcall(function()
        if orm then mid:SetTextureParameterValue(FName("ORM"), orm) end
        if flat then mid:SetTextureParameterValue(FName("Normal"), flat) end
        for _, n in ipairs({ "Mask_Texture", "Chameleon ID Mask", "VID Map", "Micro Normal ID Mask" }) do
            if black then mid:SetTextureParameterValue(FName(n), black) end
        end
        local one = { R = 1, G = 1, B = 1, A = 1 }
        for _, n in ipairs({ "Base_Overlay", "B_Overlay", "G_Overlay", "Secondary Color", "Transition Color" }) do
            mid:SetVectorParameterValue(FName(n), one)
        end
        mid:SetVectorParameterValue(FName("Transition Emissive"), { R = 0, G = 0, B = 0, A = 1 })
        for n, v in pairs({ B_Desaturate = 0, G_Desaturate = 0, ["Transition Emissive Intensity"] = 0, Normal_str = 0,
                            ["Micro Normal 1 Intensity"] = 0, ["Micro Normal 2 Intensity"] = 0, ["Micro Normal 3 Intensity"] = 0,
                            CamoRoughness = 0.85, ["Secondary Color Roughness Shift"] = 0 }) do
            mid:SetScalarParameterValue(FName(n), v)
        end
    end)
    return true
end
local function ModelMaterial(comp, texFile, material)
    local path = MOD_DIR .. "models\\" .. (texFile or "")
    local chk = texFile and io.open(path, "rb")
    if not chk then return false, "no texture file " .. path end
    chk:close()
    local tex = ImportTex(path)
    if not OX.Valid(tex) then return false, "could not load texture " .. path end
    if material == "lit" then
        local okl, lit = pcall(LitMaterial, comp, tex)
        if okl and lit then return true, "lit skin material" end
    end
    for _, m in ipairs(MODEL_MATS) do
        local base = StaticFindObject(m[1])
        if not OX.Valid(base) then pcall(function() base = LoadAsset(m[1]) end) end
        if OX.Valid(base) then
            local mid = OX.Call(comp, "CreateDynamicMaterialInstance", 0, base, FName("OX_Model"))
            if OX.Valid(mid) and pcall(function() mid:SetTextureParameterValue(FName(m[2]), tex) end) then
                -- 2026-12-12: model textures weren't held, so every death re-imported 6-8 of them (20-90 ms each)
                pcall(KeepAlive, base, { { m[2], tex } }, false)
                return true, m[1]:match("%.([%w_]+)$")
            end
        end
    end
    return false, "no engine material took the texture"
end

-- 2026-12-10 FREEZE FIX (in-match Valk: ~55 pieces + first-person copies were built in ONE frame, 2.5-4 s).
-- Staged() runs one job per frame. ModelGen / FPGen are tokens: RemoveModel, a respawn or a newer build
-- replaces them, and a stale build stops at its next step. (Globals: main.lua is near Lua's 200-local limit.)
ModelGen, FPGen = nil, nil
-- 2026-12-16 (owner: "issue with the valk skin in the game and the firing range"): pieces appeared one by one over ~4 s
-- on top of the old body, a mix of both characters on every spawn. New pieces now start hidden; ShowPieces turns them all
-- on in the frame the old body goes. A cancelled build just leaves the normal body. Flames stay with the jet pack loop.
OXFlame = {}
BUILD_BUDGET = 0.006       -- seconds of building per frame (was one piece per ~30 ms: 0.8 s of work took 3-4 s)
-- 2026-12-20 (Dubl: frame drops while other players' models were read mid-match): half of that in a match, full in menus
OX.GameLoop(2000, function() BUILD_BUDGET = OX.InMatch() and 0.003 or 0.006 end)
-- 2026-12-16 (owner's screenshot: a grey dummy through the Valk): the masked "clear" material isn't built for skeletal
-- meshes, so the engine draws its grey default instead. ShowMaterialSection stops the drawing itself; bones keep animating.
function HideSections(c)
    if not OX.ClassName(c):find("Skeletal") then return false end
    local n = tonumber(OX.Call(c, "GetNumMaterials")) or 0
    local lods = tonumber(OX.Call(c, "GetNumLODs")) or 0
    if n < 1 or lods < 1 then return false end
    return (pcall(function()
        for lod = 0, lods - 1 do
            for sec = 0, math.max(n, 12) - 1 do c:ShowMaterialSection(math.min(sec, n - 1), sec, false, lod) end
        end
    end))
end
function ShowPieces(comps)
    for _, c in ipairs(comps) do
        if OX.Valid(c) and not OXFlame[OX.Addr(c)] then pcall(function() c:SetVisibility(true, false) end) end
    end
end
-- 2026-12-25 (owner: "stuttering at the start"; log: arms and body built side by side, each with its own time per frame, the locker's
-- two copies too: 67 FPS for the first 10 s). One build at a time: first come, first served. 0.25 s of silence = that build was dropped.
BUILDQ = { at = 0 }
function BUILDQ.Turn(id)
    local now = os.clock()
    if BUILDQ.id ~= nil and BUILDQ.id ~= id and now - BUILDQ.at < 0.25 then return false end
    BUILDQ.id, BUILDQ.at = id, now
    return true
end
function BUILDQ.Done(id) if BUILDQ.id == id then BUILDQ.id = nil end end
function BUILDQ.Busy() return BUILDQ.id ~= nil and os.clock() - BUILDQ.at < 0.25 end
-- END BUILDQ
function Staged(isLive, jobs, done)
    local i, worst, t0 = 0, 0, os.clock()
    local function step()
        local t1 = os.clock()
        if not isLive() then BUILDQ.Done(jobs) return end
        if not BUILDQ.Turn(jobs) then OX.Later(1, step) return end
        repeat
            if not isLive() then BUILDQ.Done(jobs) return end
            i = i + 1
            local job = jobs[i]
            if not job then
                BUILDQ.Done(jobs)
                if done then pcall(done, os.clock() - t0, worst) end
                return
            end
            local ok, e = pcall(job)
            if not ok then Log("model: staged step failed " .. tostring(e))
            elseif type(e) == "table" then
                for k = #e, 1, -1 do table.insert(jobs, i + 1, e[k]) end    -- a big piece's remaining sections
            end
        until os.clock() - t1 >= BUILD_BUDGET
        worst = math.max(worst, os.clock() - t1)
        OX.Later(1, step)
    end
    step()
end

local function RemoveModel()
    ModelGen, FPGen = nil, nil
    for _, c in ipairs(ModelComps) do
        if OX.Valid(c) then pcall(function() c:K2_DestroyComponent(c) end) end
    end
    ModelComps = {}
    AnimParts = {}
    for _, c in ipairs(FPComps) do
        if OX.Valid(c) then pcall(function() c:K2_DestroyComponent(c) end) end
    end
    FPComps = {}
    FPActorAddr = nil
    for _, h in ipairs(HiddenBody) do
        local c = h.comp
        if OX.Valid(c) then
            if h.fx then pcall(function() c:SetHiddenInGame(false, false) end)
            elseif h.vis then
                if h.hands then HANDS.On(c) end
                pcall(function() c:SetVisibility(true, false) end); pcall(function() c:SetForcedLOD(0) end)
            else
                pcall(function() c:SetForcedLOD(0) end)
                if OX.ClassName(c):find("Skeletal") then
                    for lod = 0, (tonumber(OX.Call(c, "GetNumLODs")) or 0) - 1 do pcall(function() c:ShowAllMaterialSections(lod) end) end
                end
                for i, m in pairs(h.mats or {}) do
                    if OX.Valid(m) then pcall(function() c:SetMaterial(i, m) end) end
                end
                pcall(function() c:SetCastShadow(true) end)
            end
        end
    end
    if #HiddenBody > 0 then Log("model: Splitgate body shown again") end
    BodyReplaced = false
    HiddenBody = {}
    HANDS.native = {}
    BodyHiddenByUs = false
end

-- 2026-12-04: our own body REPLACES the Splitgate one (user: "she has to be her own character").
-- The render-pass switches did nothing on this build's budgeted mesh, so instead every material slot of
-- the skin actor's meshes gets a masked material fed a fully transparent texture: nothing draws, but the
-- mesh stays visible to the engine, so its bones keep animating our pieces and the first/third-person
-- check keeps working. The skin's effects (Niagara: sparks, fur cloud) are hidden outright.
local CLEAR_MATS = {
    "/Engine/EngineMaterials/Widget3DPassThrough_Masked_OneSided.Widget3DPassThrough_Masked_OneSided",
    "/Engine/EngineMaterials/Widget3DPassThrough_Masked.Widget3DPassThrough_Masked",
}
-- HANDS (2026-12-25, owner: "whenever we're closing the portal there's like 3 hands", "the hands don't align to holding the gun").
-- 1) The game's first-person arms are an arm mesh + a portal launcher mesh. We switched them off once per life; an animation can switch
--    one on again (a third hand). Now three separate switches are off, and a check 20 times a second puts them back and logs which one it was.
-- 2) First-person arms and guns are drawn with the game's first-person correction (material number "1p", 1.0 on the real arms). Our
--    unlit pieces had none, so they sat beside the gun. First-person copies now use the game's own character material with 1p set.
HANDS = { native = {}, said = 0 }
function HANDS.Off(c)
    pcall(function() c:SetVisibility(false, false) end)
    pcall(function() c:SetHiddenInGame(true, false) end)
    pcall(function() c:SetRenderInMainPass(false) end)
    pcall(function() c:SetRenderInDepthPass(false) end)
end
function HANDS.On(c)
    pcall(function() c:SetHiddenInGame(false, false) end)
    pcall(function() c:SetRenderInMainPass(true) end)
    pcall(function() c:SetRenderInDepthPass(true) end)
end
function HANDS.Check()
    for i = #HANDS.native, 1, -1 do
        local c = HANDS.native[i]
        if not OX.Valid(c) then table.remove(HANDS.native, i)
        else
            local vis, shown = OX.Bool(OX.Prop(c, "bVisible")), not OX.Bool(OX.Prop(c, "bHiddenInGame"))
            if vis or shown then
                HANDS.Off(c)
                HANDS.said = HANDS.said + 1
                if HANDS.said <= 12 then
                    Log("hands: the game switched its own " .. OX.Str(OX.Call(c, "GetName")) .. " back on (" .. (vis and "visible " or "") .. (shown and "shown" or "") .. ") - off again")
                end
            end
        end
    end
end
-- 2026-12-25 (owner's screenshot: "whenever I change guns the hands are in the back of the character"): in F6 our arm copies were hidden
-- once, with the same switch the game turns back on for everything on the arms at a gun swap. They are now left out of the drawing
-- itself, which the game never touches; the old switch stays as a second lock.
function HANDS.Hide(list, h)
    HANDS.hid = h
    for _, c in ipairs(list) do
        if OX.Valid(c) then
            pcall(function() c:SetRenderInMainPass(not h) end)
            pcall(function() c:SetRenderInDepthPass(not h) end)
            pcall(function() c:SetHiddenInGame(h, false) end)
        end
    end
end
-- 2026-12-25 (owner: "arms are still there when I'm flying in"): during the BR drop the GAME shows you from behind, and only the body
-- and horns followed. third = the game shows your body right now, nil = not known. In our own third person (F6) that code decides.
function HANDS.View(list, third, ours)
    if ours then HANDS.byView = nil return end
    if third == nil then
        if not HANDS.byView then return end                -- only take back what was hidden here
        third = false
    end
    if #list == 0 or (HANDS.hid == true) == third then return end
    HANDS.byView = third or nil
    HANDS.Hide(list, third)
end
function HANDS.Copy(pc, fpmesh)                    -- a first-person copy of one piece: the game's material, the gun's correction
    local cp = {}
    for k, v in pairs(pc) do cp[k] = v end
    cp.fpcopy, cp.material, cp.onep = true, "lit", 1
    pcall(function()
        local v = OX.Call(fpmesh, "GetMaterial", 0):K2_GetScalarParameterValue(FName("1p"))
        if type(v) == "number" and v > 0 then cp.onep = v end
    end)
    return cp
end
function HANDS.Correct(comp, onep)
    local m = OX.Call(comp, "GetMaterial", 0)
    return OX.Valid(m) and pcall(function() m:SetScalarParameterValue(FName("1p"), onep) end) or false
end
-- END HANDS
local function HideBody(actor, firstPerson, playing)
    if firstPerson then
        -- the masked trick drew grey on the first-person arms: switch them off outright instead, keeping
        -- their bones animating (our hand pieces ride them); nothing reads their visibility
        local n = 0
        for _, c in ipairs(List(OX.Call(actor, "K2_GetComponentsByClass", StaticFindObject("/Script/Engine.PrimitiveComponent")))) do
            if OX.Valid(c) and not OurPiece(c) then
                pcall(function() c.VisibilityBasedAnimTickOption = 0 end)
                pcall(function() c:SetForcedLOD(1) end)
                if pcall(function() c:SetVisibility(false, false) end) then
                    table.insert(HiddenBody, { comp = c, vis = true, hands = playing }); n = n + 1
                    if playing then HANDS.Off(c); table.insert(HANDS.native, c) end
                end
            end
        end
        Log("model: first-person arms switched off (" .. n .. " components), bones still animating")
        return
    end
    local lib = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
    local pc = OX.LocalPC()
    local path = MOD_DIR .. "models\\clear.png"
    local tex = TexCache[path]
    if not OX.Valid(tex) and OX.Valid(lib) and OX.Valid(pc) then
        tex = OX.Call(lib, "ImportFileAsTexture2D", pc, path)
        if OX.Valid(tex) then TexCache[path] = tex end
    end
    if not OX.Valid(tex) then Log("model: hidebody - could not load models\\clear.png") return end
    local base
    for _, m in ipairs(CLEAR_MATS) do
        base = StaticFindObject(m)
        if not OX.Valid(base) then pcall(function() base = LoadAsset(m) end) end
        if OX.Valid(base) then break end
    end
    if not OX.Valid(base) then Log("model: hidebody - no masked engine material") return end
    local meshes, slots, fx, cut = 0, 0, 0, 0
    local all = List(OX.Call(actor, "K2_GetComponentsByClass", StaticFindObject("/Script/Engine.PrimitiveComponent")))
    for _, c in ipairs(all) do
        local cn = OX.Valid(c) and OX.ClassName(c) or ""
        if cn ~= "" and OurPiece(c) then
            -- ours
        elseif cn:find("Niagara") or cn:find("Particle") then
            if pcall(function() c:SetHiddenInGame(true, false) end) then
                table.insert(HiddenBody, { comp = c, fx = true }); fx = fx + 1
            end
        elseif cn:find("Mesh") then
            pcall(function() c.VisibilityBasedAnimTickOption = 0 end)   -- AlwaysTickPoseAndRefreshBones
            -- full detail: at the low LODs an unseen mesh drops to, the finger bones stop animating and sit at
            -- the rest pose beside the hips (measured 2026-12-04 with bones.now)
            pcall(function() c:SetForcedLOD(1) end)
            local n = tonumber(OX.Call(c, "GetNumMaterials")) or 0
            local orig = {}
            for i = 0, n - 1 do
                orig[i] = OX.Call(c, "GetMaterial", i)
                local mid = OX.Call(c, "CreateDynamicMaterialInstance", i, base, FName("OX_Clear"))
                if OX.Valid(mid) and pcall(function() mid:SetTextureParameterValue(FName("SlateUI"), tex) end) then
                    pcall(function() c:SetMaterial(i, mid) end); slots = slots + 1
                end
            end
            pcall(function() c:SetCastShadow(false) end)
            if HideSections(c) then cut = cut + 1 end
            table.insert(HiddenBody, { comp = c, mats = orig }); meshes = meshes + 1
        end
    end
    -- 2026-12-05 (Eve): the pawn's own base mannequin (BP_Character_Base_C, grey WorldGridMaterial) drew
    -- through on the Eve skin once her meshes were cleared. Give the pawn's skeletal meshes the clear
    -- material too (they keep animating; Revert puts their materials back).
    local pawn = MyPawn()
    if OX.Valid(pawn) and OX.Addr(pawn) ~= OX.Addr(actor) then
        local skel = StaticFindObject("/Script/Engine.SkeletalMeshComponent")
        for _, c in ipairs(OX.Valid(skel) and List(OX.Call(pawn, "K2_GetComponentsByClass", skel)) or {}) do
            if OX.Valid(c) then
                local n = tonumber(OX.Call(c, "GetNumMaterials")) or 0
                local orig = {}
                for i = 0, n - 1 do
                    orig[i] = OX.Call(c, "GetMaterial", i)
                    local mid = OX.Call(c, "CreateDynamicMaterialInstance", i, base, FName("OX_Clear"))
                    if OX.Valid(mid) and pcall(function() mid:SetTextureParameterValue(FName("SlateUI"), tex) end) then
                        pcall(function() c:SetMaterial(i, mid) end); slots = slots + 1
                    end
                end
                pcall(function() c:SetCastShadow(false) end)
                if HideSections(c) then cut = cut + 1 end
                table.insert(HiddenBody, { comp = c, mats = orig }); meshes = meshes + 1
            end
        end
    end
    BodyReplaced = true
    Log(string.format("model: Splitgate body made invisible (%d meshes, %d material slots, %d effects, %d bodies switched off)", meshes, slots, fx, cut))
end

local function DumpBones(mesh)
    local f = io.open(MOD_DIR .. "models_bones.txt", "w")
    if not f then return end
    local n = tonumber(OX.Call(mesh, "GetNumBones")) or 0
    for i = 0, n - 1 do
        local b = OX.Call(mesh, "GetBoneName", i)
        local name = b and OX.Str(b) or "?"
        local loc = OX.Call(mesh, "GetSocketLocation", FName(name))
        if loc then f:write(string.format("%3d %-28s %.1f %.1f %.1f\n", i, name, loc.X, loc.Y, loc.Z))
        else f:write(string.format("%3d %s\n", i, name)) end
    end
    f:close()
    Log("model: " .. n .. " bones listed in models_bones.txt")
end


-- Quaternion helpers (UE order: A*B applies B first, then A).
local function QMul(a, b)
    return { X = a.W * b.X + a.X * b.W + a.Y * b.Z - a.Z * b.Y,
             Y = a.W * b.Y - a.X * b.Z + a.Y * b.W + a.Z * b.X,
             Z = a.W * b.Z + a.X * b.Y - a.Y * b.X + a.Z * b.W,
             W = a.W * b.W - a.X * b.X - a.Y * b.Y - a.Z * b.Z }
end
local function QConj(q) return { X = -q.X, Y = -q.Y, Z = -q.Z, W = q.W } end
local function QYaw(deg) local h = math.rad(deg) / 2 return { X = 0, Y = 0, Z = math.sin(h), W = math.cos(h) } end

-- Rest-pose (bind) rotation of a bone in mesh-component space: product of the ref-pose local
-- rotations from the root down. Independent of the current animation / aim twist.
local function RefPoseCompRot(mesh, bone)
    local chain, name, guard = {}, bone, 0
    while name and name ~= "None" and name ~= "" and guard < 64 do
        table.insert(chain, 1, name)
        local p = OX.Call(mesh, "GetParentBone", FName(name))
        name = p and OX.Str(p) or nil
        guard = guard + 1
    end
    local q = { X = 0, Y = 0, Z = 0, W = 1 }
    for _, n in ipairs(chain) do
        local idx = OX.Call(mesh, "GetBoneIndex", FName(n))
        local t = idx and OX.Call(mesh, "GetRefPoseTransform", idx)
        local r = t and t.Rotation
        if not r then return nil, "no ref pose for " .. n end
        q = QMul(q, { X = r.X, Y = r.Y, Z = r.Z, W = r.W })
    end
    return q, #chain
end

-- Rotate vector v by quaternion q.
local function QRot(q, v)
    local r = QMul(QMul(q, { X = v.X, Y = v.Y, Z = v.Z, W = 0 }), QConj(q))
    return { X = r.X, Y = r.Y, Z = r.Z }
end

-- rest.now: every bone's REST-pose position in the model frame (cm: X forward, Y right, Z up,
-- same frame .oxm files use) -> models_rest.txt. Used to model armour to the exact body.
local function DumpRestPose()
    local target
    for _, x in ipairs(Targets()) do
        if OX.ClassName(x.actor):find("_TP_C$") and OX.ClassName(x.comp):find("SkeletalMesh") then target = x break end
    end
    if not target then Log("rest: no third-person skin mesh (spawn first)") return end
    local mesh = target.comp
    local n = tonumber(OX.Call(mesh, "GetNumBones")) or 0
    local cache, toModel = {}, QYaw(-90)
    local function cs(name)
        if cache[name] then return cache[name] end
        local idx = OX.Call(mesh, "GetBoneIndex", FName(name))
        local t = idx and OX.Call(mesh, "GetRefPoseTransform", idx)
        if not t then return nil end
        local lq = { X = t.Rotation.X, Y = t.Rotation.Y, Z = t.Rotation.Z, W = t.Rotation.W }
        local lp = { X = t.Translation.X, Y = t.Translation.Y, Z = t.Translation.Z }
        local par = OX.Call(mesh, "GetParentBone", FName(name))
        local pn = par and OX.Str(par) or "None"
        local res
        if pn == "None" or pn == "" then res = { q = lq, p = lp }
        else
            local pr = cs(pn)
            if not pr then return nil end
            local o = QRot(pr.q, lp)
            res = { q = QMul(pr.q, lq), p = { X = pr.p.X + o.X, Y = pr.p.Y + o.Y, Z = pr.p.Z + o.Z } }
        end
        cache[name] = res
        return res
    end
    local f = io.open(MOD_DIR .. "models_rest.txt", "w")
    if not f then return end
    f:write("# bone  x y z (cm, model frame: X forward, Y right, Z up, rest pose, from mesh origin)" .. NL)
    local wrote = 0
    for i = 0, n - 1 do
        local b = OX.Call(mesh, "GetBoneName", i)
        local name = b and OX.Str(b) or ""
        local r = name ~= "" and cs(name)
        if r then
            local m = QRot(toModel, r.p)
            f:write(string.format("%s %.2f %.2f %.2f", name, m.X, m.Y, m.Z) .. NL); wrote = wrote + 1
        end
    end
    f:close()
    Log("rest: wrote " .. wrote .. " bones to models_rest.txt")
end

-- 2026-12-10 STUTTER FIX: one CreateMeshSection with a 70k-triangle piece cost ~115 ms in a single frame (vb_head,
-- valk_pack, ss_sash...). Big pieces are split ONCE (cached on the geometry) into sections of <= CHUNK_TRIS, and
-- BuildPiece returns the extra sections as jobs, so the staged builders add one section per frame.
-- 2026-12-18 (Dubl's "3rd person lag" log: 63 frames over 8 ms at the build step): 6000 triangles = ~10 ms per section, now
-- 3000 (~5 ms); and OXM.SplitStep splits a piece one section per call, so the builders can spread the split over frames too.
local CHUNK_TRIS = 3000
function OXM.OneChunk(geo, t0)
        local nt = math.floor(#geo.T / 3)
        local V, N, UV, T, remap = {}, {}, {}, {}, {}
        for t = t0, math.min(nt, t0 + CHUNK_TRIS) - 1 do
            for k = 1, 3 do
                local i = geo.T[t * 3 + k]
                local j = remap[i]
                if not j then
                    j = math.floor(#V / 3)
                    remap[i] = j
                    local a, b = j * 3, i * 3
                    V[a + 1], V[a + 2], V[a + 3] = geo.V[b + 1], geo.V[b + 2], geo.V[b + 3]
                    N[a + 1], N[a + 2], N[a + 3] = geo.N[b + 1], geo.N[b + 2], geo.N[b + 3]
                    UV[j * 2 + 1], UV[j * 2 + 2] = geo.UV[i * 2 + 1], geo.UV[i * 2 + 2]
                end
                T[#T + 1] = j
            end
        end
        return { V = V, N = N, UV = UV, T = T, tex = geo.tex, nv = math.floor(#V / 3) }
end
local function GeoChunks(geo)
    if geo.baked then return { geo } end
    if geo.chunks then return geo.chunks end
    local nt = math.floor(#geo.T / 3)
    if nt <= CHUNK_TRIS then geo.chunks = { geo } return geo.chunks end
    local sp = geo.splitting or { list = {}, at = 0 }
    for t0 = sp.at, nt - 1, CHUNK_TRIS do table.insert(sp.list, OXM.OneChunk(geo, t0)) end
    geo.chunks, geo.splitting = sp.list, nil
    return geo.chunks
end
-- PACK (2026-12-25, owner: "zooming in is causing a small freeze"; log: a 20-30 ms OXSkins spike every 10 s, on whatever line was
-- running, with 100-110 MB held). The Lua GC walked every number of the kept models on each big pass. As packed text the GC sees one
-- object per section and never looks inside. Expand and OXM.Tris read both forms.
function OXM.PackList(t, f)
    local out, n = {}, #t
    local full = "<" .. f:rep(150)
    for i = 1, n, 150 do
        local m = math.min(150, n - i + 1)
        out[#out + 1] = string.pack(m == 150 and full or ("<" .. f:rep(m)), table.unpack(t, i, i + m - 1))
    end
    return table.concat(out)
end
function OXM.UnpackList(str, f, size)
    local out, n, at = {}, math.floor(#str / size), 1
    local full = "<" .. f:rep(150)
    for i = 0, n - 1, 150 do
        local m = math.min(150, n - i)
        local got = { string.unpack(m == 150 and full or ("<" .. f:rep(m)), str, at) }
        at = got[m + 1]
        table.move(got, 1, m, i + 1, out)
    end
    return out
end
function OXM.Pack(ch)
    if ch.packed or not ch.V then return end
    ch.packed = { V = OXM.PackList(ch.V, "f"), N = OXM.PackList(ch.N, "f"), UV = OXM.PackList(ch.UV, "f"), T = OXM.PackList(ch.T, "I4") }
    ch.V, ch.N, ch.UV, ch.T = nil, nil, nil, nil
end
function OXM.Tris(ch) return ch.T or OXM.UnpackList(ch.packed.T, "I4", 4) end
function OXM.PackStep()                            -- one section split or packed per call; false = nothing to do
    local geo = OXM.toPack[1]
    if not geo then return false end
    if not geo.chunks then OXM.SplitStep(geo) return true end
    if geo.chunks[1] ~= geo and geo.V then geo.V, geo.N, geo.UV, geo.T = nil, nil, nil, nil end
    for _, ch in ipairs(geo.chunks) do
        if not ch.packed then OXM.Pack(ch) return true end
    end
    table.remove(OXM.toPack, 1)
    return true
end
-- END PACK
-- one more section of geo split off; true when the whole piece is split (or needs no split)
function OXM.SplitStep(geo)
    if geo.baked or geo.chunks then return true end
    local nt = math.floor(#geo.T / 3)
    if nt <= CHUNK_TRIS then geo.chunks = { geo } return true end
    local sp = geo.splitting or { list = {}, at = 0 }
    geo.splitting = sp
    table.insert(sp.list, OXM.OneChunk(geo, sp.at))
    sp.at = sp.at + CHUNK_TRIS
    if sp.at >= nt then geo.chunks, geo.splitting = sp.list, nil return true end
    return false
end

OxmWarmChunk = GeoChunks
OX.GameLoop(50, function() if not BUILDQ.Busy() then pcall(OXM.PackStep) end end)

-- per-vertex tables for one CreateMeshSection call; short-lived, so the generational GC frees them cheaply
local function Expand(ch)
    local V, N, UV = {}, {}, {}
    local fv, fn, fu = ch.V, ch.N, ch.UV
    if ch.packed then
        fv, fn, fu = OXM.UnpackList(ch.packed.V, "f", 4), OXM.UnpackList(ch.packed.N, "f", 4), OXM.UnpackList(ch.packed.UV, "f", 4)
    end
    for j = 0, ch.nv - 1 do
        local a = j * 3
        V[j + 1] = { X = fv[a + 1], Y = fv[a + 2], Z = fv[a + 3] }
        N[j + 1] = { X = fn[a + 1], Y = fn[a + 2], Z = fn[a + 3] }
        UV[j + 1] = { X = fu[j * 2 + 1], Y = fu[j * 2 + 2] }
    end
    return V, N, UV
end

-- 2026-12-25 (owner: "stuttering at the start"): in a match a model file that wasn't in memory yet was read whole in one frame (her head:
-- 241 ms) and cut up in one more. Same small steps as the locker now, and unpacking a section and handing it to the game are two steps.
function OXM.Pre(ch)
    if ch.pre then return end
    local V, N, UV = Expand(ch)
    ch.pre = { V, N, UV, OXM.Tris(ch) }
end
function OXM.Take(ch)
    local p = ch.pre
    if not p then OXM.Pre(ch); p = ch.pre end
    ch.pre = nil
    return p[1], p[2], p[3], p[4]
end
function OXM.Ready(name, s)                        -- one small step towards this piece; true = it can be built now
    if BAKE.Geo(name, s) then return true end
    if OXM.Need(name, s) then
        if not pcall(OXM.Parse, name, s, 0.003) then OXM.failed[BAKE.Key(name, s)] = "read error" end
        return false
    end
    local g = OxmCache[BAKE.Key(name, s)]
    if not g or g.baked then return true end
    if not g.chunks then OXM.SplitStep(g) return false end
    if not g.chunks[1].pre then OXM.Pre(g.chunks[1]) return false end
    return true
end
-- END READY

local function BuildPiece(mesh, actor, cls, s, bone, geo)
    local loc = OX.Call(mesh, "GetSocketLocation", FName(bone))
    -- 2026-12-04: the TP cosmetic actor's rotation is NOT the facing direction (pack came out
    -- 90 degrees sideways). Base it on the body mesh (UE meshes are usually yawed -90) + yaw.
    local arot = OX.Call(actor, "K2_GetActorRotation")
    local mrot = OX.Call(mesh, "K2_GetComponentRotation")
    local rot = (s.base == "actor") and arot or mrot
    if not loc or not rot then Log("model: couldn't read bone position") return end
    rot = { Pitch = rot.Pitch, Yaw = rot.Yaw + s.yaw, Roll = rot.Roll }
    local comp
    local ok, e = pcall(function()
        comp = actor:AddComponentByClass(geo.baked and StaticFindObject("/Script/Engine.StaticMeshComponent") or cls, true,
            { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
    end)
    if not ok or not OX.Valid(comp) then Log("model: couldn't add component " .. tostring(e)) return end
    table.insert(s.fpcopy and FPComps or ModelComps, comp)
    pcall(function() comp:SetVisibility(false, false) end)        -- shown by ShowPieces when the whole build is done
    OXFlame[OX.Addr(comp)] = (s.anim == "flame") or nil           -- also clears a reused address
    -- 2026-12-12 FPS (owner: "should be 144, not 90"): ~150 cosmetic pieces were made with engine defaults -
    -- overlap checks on every move, collision, navigation, and a shadow for every finger. All of that is per-frame
    -- game/render-thread work the Lua numbers never showed. Pieces are looks only: switch it all off; shadows stay
    -- only on big third-person parts (body, pack, wings) so the Valk still casts a proper shadow.
    pcall(function() comp:SetGenerateOverlapEvents(false) end)
    pcall(function() comp:SetCollisionEnabled(0) end)
    pcall(function() comp:SetCanEverAffectNavigation(false) end)
    pcall(function() comp:SetReceivesDecals(false) end)
    local tris = geo.nt or math.floor(#geo.T / 3)
    if s.fpcopy or tris < 4000 then pcall(function() comp:SetCastShadow(false) end) end
    local t0 = os.clock()
    ok, e = pcall(function()
        -- 2026-12-04: attach relative to the bone's REST pose, so the aim twist / stance at build
        -- time can't bake in (pack came out rotated off-centre while holding a rifle).
        local qref, n = RefPoseCompRot(mesh, bone)
        if qref and s.ref and OX.Valid(s.ref) then                     -- first-person copy: the piece was modelled on the BODY's rest pose
            local qb = RefPoseCompRot(s.ref, bone)
            if qb then
                local dot = math.min(1, math.abs(qref.X * qb.X + qref.Y * qb.Y + qref.Z * qb.Z + qref.W * qb.W))
                HANDS.turn = math.max(HANDS.turn or 0, math.deg(2 * math.acos(dot)))
                qref = qb
            end
        end
        if qref then
            local qrel = QMul(QConj(qref), QYaw(s.yaw))
            local tr = s.pivot and QRot(qrel, s.pivot) or { X = 0, Y = 0, Z = 0 }
            comp:K2_AttachToComponent(mesh, FName(bone), 0, 0, 0, false)   -- 0 = KeepRelative
            comp:K2_SetRelativeTransform({ Rotation = qrel, Translation = tr,
                                           Scale3D = { X = 1, Y = 1, Z = 1 } }, false, {}, true)
            if s.anim then
                table.insert(AnimParts, { comp = comp, qrel = qrel, tr = tr, kind = s.anim,
                    axis = s.axis or { X = 1, Y = 0, Z = 0 }, a1 = s.a1 or 0, last = nil })
                if s.anim == "flame" then pcall(function() comp:SetVisibility(false, false) end) end
            end
        else
            Log("model: " .. tostring(n) .. " - falling back to world attach")
            comp:K2_SetWorldLocationAndRotation(loc, rot, false, {}, true)
            comp:K2_AttachToComponent(mesh, FName(bone), 1, 1, 1, false)   -- 1 = KeepWorld
        end
        if geo.baked then comp:SetStaticMesh(geo.baked) return end
        local first = GeoChunks(geo)[1]
        local V, N, UV, T = OXM.Take(first)
        comp:CreateMeshSection_LinearColor(0, V, T, N, UV, {}, {}, {}, {}, {}, false, false)
    end)
    if not ok then Log("model: build failed " .. tostring(e)) return end
    local mok, how = ModelMaterial(comp, geo.tex, s.material)
    if s.onep and how == "lit skin material" then HANDS.Correct(comp, s.onep) end
    if geo.baked then
        if not mok then Log("model: '" .. s.model .. "' texture FAILED: " .. tostring(how)) end
        return {}
    end
    local chunks = GeoChunks(geo)
    Log(string.format("model: '%s' built on bone '%s' | %d verts %d tris (%d sections) in %.0f ms | texture %s (%s)",
        s.model, bone, geo.nv, geo.nt or 0, #chunks, (os.clock() - t0) * 1000, mok and "ok" or "FAILED", tostring(how)))
    local extra = {}
    for k = 2, #chunks do
        local ch = chunks[k]
        table.insert(extra, function() if OX.Valid(comp) then OXM.Pre(ch) end end)
        table.insert(extra, function()
            if not OX.Valid(comp) then ch.pre = nil return end
            local V, N, UV, T = OXM.Take(ch)
            comp:CreateMeshSection_LinearColor(k - 1, V, T, N, UV, {}, {}, {}, {}, {}, false, false)
            local m = OX.Call(comp, "GetMaterial", 0)
            if OX.Valid(m) then pcall(function() comp:SetMaterial(k - 1, m) end) end
        end)
    end
    return extra
end

-- 2026-12-04: first person draws a separate arms actor (SkinBP_..._FP_C). It does not exist yet at spawn,
-- so this runs from AddModel AND from a loop until it succeeds; it re-runs if the game rebuilds the arms.
-- The arms are switched off and copies of our fp=1 pieces (forearms, hands, fingers, claws, gauntlets) ride
-- their bones, so her own hands animate in first person.
FPSettings, FPCls, FPActorAddr = nil, nil, nil
local FPActor = nil          -- the first-person arms actor the pieces are on (kept while it exists)
-- 2026-12-12: the character the third-person Valk was last built on. The arms built twice per life: the 1.5 s
-- retry put them on the NEW character's arms right after a respawn, then auto-apply dropped them (still drawn,
-- forgotten) and built them again. Now arms only go on the character whose Valk build has finished.
FPPawnAddr = 0
FPBuiltFor = 0     -- the character the arms were last built for: one build per life (it also built at death)
function TryFirstPerson()
    local s, cls = FPSettings, FPCls
    if not s then return false end
    -- 2026-12-11 (owner: "stutters are really bad"): the arms were rebuilt from scratch every ~5 s (36 pieces,
    -- 10-13% of the game thread). Several first-person actors end in _FP_C and the first one found changed between
    -- checks, so the arms "moved" back and forth. Keep the arms while the actor they're on still exists, and only
    -- pick arms that really have hand bones.
    if FPActorAddr and FPActor and OX.Valid(FPActor) and not OX.Bool(OX.Prop(FPActor, "bActorIsBeingDestroyed")) then
        return true
    end
    -- 2026-12-11: no build while dead/respawning (it built once on the killcam arms, then again 3 s later)
    local me = MyPawn()
    if not me or OX.Bool(OX.Prop(me, "bTearOff")) then return false end
    if OX.Addr(me) ~= FPPawnAddr then return false end      -- wait for this character's own Valk build
    local fp
    for _, x in ipairs(Targets()) do
        if OX.ClassName(x.actor):find("^SkinBP_.*_FP_.*C$") and OX.ClassName(x.comp):find("SkeletalMesh")
            and OX.Call(x.comp, "DoesSocketExist", FName("RightHand")) == true then fp = x break end
    end
    if not fp then return false end
    if FPActorAddr == OX.Addr(fp.actor) then FPActor = fp.actor return true end          -- already on these arms
    if FPBuiltFor == OX.Addr(me) then return false end      -- already built once this life (death cam arms etc.)
    FPBuiltFor = OX.Addr(me)
    for _, c in ipairs(FPComps) do
        if OX.Valid(c) then pcall(function() c:K2_DestroyComponent(c) end) end
    end
    FPComps = {}
    FPActorAddr = OX.Addr(fp.actor)                -- set now: the retry loop must not start a second build
    FPActor = fp.actor
    local gen = {}
    FPGen = gen
    local nfp, missing, jobs = 0, 0, {}
    local body
    for _, x in ipairs(Targets()) do
        if OX.ClassName(x.actor):find("^SkinBP_.*_TP_.*C$") and OX.ClassName(x.comp):find("SkeletalMesh") then body = x.comp break end
    end
    HANDS.turn = 0
    for _, pc in ipairs(s.parts or {}) do
        if pc.fp then
            if OX.Call(fp.comp, "DoesSocketExist", FName(pc.bone)) == true then
                local cp
                local function job()
                    cp = cp or HANDS.Copy(pc, fp.comp)
                    cp.ref = body
                    if not OXM.Ready(pc.model, cp) then return { job } end
                    local g2 = LoadOxm(pc.model, cp)
                    if g2 then
                        nfp = nfp + 1
                        return BuildPiece(fp.comp, fp.actor, cls, cp, pc.bone, g2)
                    end
                end
                table.insert(jobs, job)
            else missing = missing + 1 end
        end
    end
    -- 2027-01-02 (a log with 33 failed pieces in a row): the character died during the build; a dying actor takes no new pieces
    Staged(function() return FPGen == gen and OX.Valid(fp.actor) and OX.Valid(fp.comp) and not OX.Bool(OX.Prop(fp.actor, "bActorIsBeingDestroyed")) end, jobs, function(secs, worst)
        ShowPieces(FPComps)
        if HANDS.hid then HANDS.Hide(FPComps, true) end            -- F6 was pressed while they were being built
        if nfp > 0 and s.hidebody then HANDS.native = {}; HideBody(fp.actor, true, true) end
        Log(string.format("model: first-person arms: %d pieces, %d bones missing (%.1f s, longest frame %.0f ms)",
            nfp, missing, secs, worst * 1000) .. string.format(" | arms' own rest pose was up to %.1f degrees off the body's", HANDS.turn or 0))
    end)
    return true
end

local function AddModel()
    RemoveModel()
    local s = ReadModelSettings()
    if not s then Log("model: no " .. ModelsFile) return end
    Log("model: building from " .. ModelsFile)
    do
        local have, all = 0, 1
        if BAKE.Geo(s.model, s) then have = 1 end
        for _, pc in ipairs(s.parts or {}) do all = all + 1; if BAKE.Geo(pc.model, pc) then have = have + 1 end end
        Log("model: " .. have .. " of " .. all .. " pieces were made ready in the menu" .. (have < all and " (the rest is built now, slower)" or ""))
    end
    local target
    for _, x in ipairs(Targets()) do
        if OX.ClassName(x.actor):find("^SkinBP_.*_TP_.*C$") and OX.ClassName(x.comp):find("SkeletalMesh") then target = x break end
    end
    if not target then Log("model: no third-person skin mesh found (spawn first)") return end
    local mesh, actor = target.comp, target.actor
    HornMesh = HornMesh or mesh
    local bone = s.bone ~= "auto" and s.bone or nil
    if not bone then
        for _, n in ipairs(SPINE) do
            if OX.Call(mesh, "DoesSocketExist", FName(n)) == true then bone = n break end
        end
    end
    if not bone or OX.Call(mesh, "DoesSocketExist", FName(bone)) ~= true then
        Log("model: bone '" .. tostring(bone or s.bone) .. "' not found - see models_bones.txt")
        DumpBones(mesh)
        return
    end
    local mf = io.open(MOD_DIR .. "models\\" .. s.model .. ".oxm", "r")
    if not mf then Log("model: no file models\\" .. s.model .. ".oxm") return end
    mf:close()
    local cls = StaticFindObject("/Script/ProceduralMeshComponent.ProceduralMeshComponent")
    if not OX.Valid(cls) then Log("model: ProceduralMeshComponent class missing") return end
    -- 2026-12-04: hot reloads forget ModelComps, leaving old copies stacked on the body.
    -- Remove every procedural mesh on this actor that isn't one of our current horns.
    local keep, swept = {}, 0
    for _, h in ipairs(HornComps) do keep[OX.Addr(h)] = true end
    pcall(function()
        for _, c in ipairs(OurPieces(actor)) do
            if OX.Valid(c) and not keep[OX.Addr(c)] then
                if pcall(function() c:K2_DestroyComponent(c) end) then swept = swept + 1 end
            end
        end
    end)
    if swept > 0 then Log("model: removed " .. swept .. " leftover model copy(ies)") end
    local pieces = { s }
    for _, pc in ipairs(s.parts or {}) do table.insert(pieces, pc) end
    -- 2026-12-16: the first-person arms go first - they are what the owner sees (they used to wait for the whole body)
    FPSettings, FPCls, FPActorAddr, FPBuiltFor = s, cls, nil, 0
    FPPawnAddr = OX.Addr(MyPawn() or actor)
    pcall(TryFirstPerson)
    -- a few pieces per frame; the Splitgate body stays visible until the last piece is on (as in the locker)
    local gen, jobs = {}, {}
    ModelGen = gen
    for i, pc in ipairs(pieces) do
        local function job()
            local pbone = (i == 1) and bone or pc.bone
            if OX.Call(mesh, "DoesSocketExist", FName(pbone)) ~= true then
                Log("model: part '" .. pc.model .. "' bone '" .. tostring(pbone) .. "' not found")
            else
                if not OXM.Ready(pc.model, pc) then return { job } end
                local pgeo, perr = LoadOxm(pc.model, pc)
                if not pgeo then Log("model: " .. pc.model .. ": " .. tostring(perr))
                else return BuildPiece(mesh, actor, cls, pc, pbone, pgeo) end
            end
        end
        table.insert(jobs, job)
    end
    Staged(function() return ModelGen == gen and OX.Valid(actor) and OX.Valid(mesh) end, jobs, function(secs, worst)
        ShowPieces(ModelComps)
        if s.hidebody then HideBody(actor) end
        TryFirstPerson()                        -- only does something if the arms weren't there yet at the start
        lastNoSee = nil
        Log(string.format("model: %d pieces built over %.1f s (longest frame %.0f ms)", #pieces, secs, worst * 1000))
        local bf = io.open(MOD_DIR .. "models_bones.txt", "r")
        if bf then bf:close() else DumpBones(mesh) end
    end)
end

-- Jet pack animation (2026-12-04). The body uses the game's own animations (pieces ride its bones);
-- the pack reacts to the real flight state: AGF1047Character.bIsThrusting + CharacterMovement:IsFalling.
--   grounded -> folded, airborne -> half spread, thrusting -> full spread + flutter + flickering flames.
local function QAxis(ax, deg)
    local l = math.sqrt(ax.X * ax.X + ax.Y * ax.Y + ax.Z * ax.Z); if l == 0 then l = 1 end
    local h = math.rad(deg) / 2; local sn = math.sin(h) / l
    return { X = ax.X * sn, Y = ax.Y * sn, Z = ax.Z * sn, W = math.cos(h) }
end
local Spread, Flame, AnimClock, AnimErr = 0, 0, os.clock(), 0
OX.GameLoop(33, function()
    if #AnimParts == 0 then return end
    local now = os.clock(); local dt = math.min(0.1, now - AnimClock); AnimClock = now
    local thrust, falling = false, false
    pcall(function()
        local pawn = OX.Prop(OX.LocalPC(), "Pawn")
        if not OX.Valid(pawn) then return end
        thrust = OX.Bool(OX.Prop(pawn, "bIsThrusting"))
        local cm = OX.Prop(pawn, "CharacterMovement")
        falling = OX.Valid(cm) and OX.Call(cm, "IsFalling") == true
    end)
    local tS = thrust and 1 or (falling and 0.45 or 0)
    local kS = (tS > Spread) and 9 or 5                      -- open fast, fold back a bit slower
    Spread = Spread + (tS - Spread) * math.min(1, dt * kS)
    Flame = Flame + ((thrust and 1 or 0) - Flame) * math.min(1, dt * 16)
    if math.abs(tS - Spread) < 0.002 then Spread = tS end
    if Flame < 0.01 and not thrust then Flame = 0 end
    for _, p in ipairs(AnimParts) do
        if OX.Valid(p.comp) then
            local ok, e = pcall(function()
                if p.kind == "flame" then
                    local show = Flame > 0.02
                    if show ~= p.shown then p.shown = show; p.comp:SetVisibility(show, false) end
                    if show then
                        local f = Flame * (0.82 + 0.3 * math.random())
                        -- uniform scale: the flame grows out of the nozzle along its own direction
                        p.comp:K2_SetRelativeTransform({ Rotation = p.qrel, Translation = p.tr,
                            Scale3D = { X = f, Y = f, Z = f } }, false, {}, true)
                    end
                else
                    local flutter = (p.kind == "wing") and (math.sin(now * 22) * 1.6 * Flame) or 0
                    local ang = p.a1 * Spread + flutter * (p.a1 >= 0 and 1 or -1)
                    if p.last == nil or math.abs(ang - p.last) > 0.05 then
                        p.last = ang
                        p.comp:K2_SetRelativeTransform({ Rotation = QMul(p.qrel, QAxis(p.axis, ang)), Translation = p.tr,
                            Scale3D = { X = 1, Y = 1, Z = 1 } }, false, {}, true)
                    end
                end
            end)
            if not ok and AnimErr < 3 then AnimErr = AnimErr + 1; Log("pack anim: " .. tostring(e)) end
        end
    end
end)

OX.GameLoop(50, function() if #HANDS.native > 0 then HANDS.Check() end end)

OX.GameLoop(1500, function()
    if not FPSettings or #ModelComps == 0 then return end
    local ok, e = pcall(TryFirstPerson)
    if not ok then Log("first-person arms: " .. tostring(e)) end
end)

-- Horns and models hide in first person and show in third person, the same way the body does.
OX.GameLoop(200, function()
    if (#HornComps == 0 and #ModelComps == 0) or not OX.Valid(HornMesh) then HANDS.View(FPComps, nil, TPPlay ~= nil) return end
    -- 2026-12-25 (owner: "zooming in is causing a small freeze"): in F6 the game hides its body on every zoom and we followed, all 68
    -- pieces off and on. In F6 the body simply stays on.
    local noSee = not TPPlay and (OX.Bool(OX.Prop(HornMesh, "bOwnerNoSee"))
        or (not BodyHiddenByUs and OX.Bool(OX.Prop(HornMesh, "bHiddenInGame")))
        or OX.Bool(OX.Prop(HornMesh, "bVisible")) == false)
    HANDS.View(FPComps, not noSee, TPPlay ~= nil)
    if noSee == lastNoSee then return end
    lastNoSee = noSee
    Log("horns: " .. (noSee and "hidden (first person)" or "shown (third person)"))
    for _, list in ipairs({ HornComps, ModelComps }) do
        for _, c in ipairs(list) do
            if OX.Valid(c) then pcall(function() c:SetOwnerNoSee(noSee) end) end
        end
    end
end)

-- Bone diagnostics (2026-12-04): where are the hand / finger bones right now, on the third-person skin
-- and on the first-person arms, relative to the camera? Trigger: bones.now  ->  log lines "bones: ..."
local function DebugBones()
    local pawn, pc = MyPawn()
    if not pawn then Log("bones: spawn in first") return end
    local cam = OX.Valid(pc) and OX.Prop(pc, "PlayerCameraManager")
    local cl = OX.Valid(cam) and OX.Call(cam, "GetCameraLocation")
    if cl then Log(string.format("bones: camera %.0f %.0f %.0f", cl.X, cl.Y, cl.Z)) end
    for _, x in ipairs(Targets()) do
        local an = OX.ClassName(x.actor)
        if (an:find("_TP_C$") or an:find("_FP_C$")) and OX.ClassName(x.comp):find("SkeletalMesh") then
            local tag = an:find("_FP_C$") and "FP" or "TP"
            pcall(function()
                Log(string.format("bones: %s predictedLOD=%s forcedLOD=%s", tag,
                    tostring(OX.Prop(x.comp, "PredictedLODLevel")), tostring(OX.Prop(x.comp, "ForcedLodModel"))))
            end)
            local h = OX.Call(x.comp, "GetSocketLocation", FName("LeftHand"))
            for _, b in ipairs({ "LeftHand", "LeftInHandIndex1", "LeftInHandIndex3", "LeftHandThumb2", "RightHand", "RightInHandMiddle2" }) do
                local p = OX.Call(x.comp, "GetSocketLocation", FName(b))
                if p and h then
                    Log(string.format("bones: %s %-20s %.0f %.0f %.0f  (%.1f cm from LeftHand)", tag, b, p.X, p.Y, p.Z,
                        math.sqrt((p.X - h.X) ^ 2 + (p.Y - h.Y) ^ 2 + (p.Z - h.Z) ^ 2)))
                end
            end
        end
    end
end

-- Third-person view (2026-12-04). The game's own third-person camera mode crashed (photo mode, 12-02),
-- so this places a plain local CameraActor behind the shoulder, attached to the pawn, and makes it the
-- view target. With a camera as the view target the engine itself shows OwnerNoSee meshes (our body)
-- and hides the first-person arms. F6 or the file tp.now toggles it. Not replicated: only you see it.
local TPCam, TPPawn, TPMode
local TPSpecLogged = false
local TP_VIEWS = {
    behind = { L = { X = -260, Y = 55, Z = 75 }, R = { Pitch = -12, Yaw = 0, Roll = 0 } },
    front  = { L = { X = 210, Y = 0, Z = 55 }, R = { Pitch = -8, Yaw = 180, Roll = 0 } },
}
local function FPCopiesHidden(h) HANDS.Hide(FPComps, h) end
-- Spectating (2026-12-10 user: "3rd person while spectating, both back and forth"): with no pawn of your own,
-- F6/F7 put the same camera on the player you're watching. When the game switches you to another player it
-- sets its own view target; the loop below moves our camera onto the new player.
local TPSpec = false
local function IsPawnActor(a)
    return OX.Valid(a) and not OX.IsCDO(a) and OX.Valid(OX.Prop(a, "PlayerState"))
        and OX.Valid(OX.Prop(a, "Mesh"))
end
local function SpectatedPawn()
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then return nil end
    local vt = OX.Call(pc, "GetViewTarget")
    if OX.Valid(TPCam) and OX.Addr(vt) == OX.Addr(TPCam) then return TPPawn end
    if IsPawnActor(vt) then return vt end
    local spec = vt                                       -- a spectator pawn / camera: ask the camera manager
    local pcm = OX.Prop(pc, "PlayerCameraManager")
    local t = pcm and OX.Call(pcm, "GetViewTarget")
    if IsPawnActor(t) then return t end
    if not TPSpecLogged then
        TPSpecLogged = true
        Log("third person (spectate): view target is " .. OX.ClassName(spec) .. " / camera target " .. OX.ClassName(t) .. " - no player found")
    end
    return nil
end
-- 2026-12-16 (owner: "works side to side but no up and down"): the camera sat at a fixed angle on the body, which only turns
-- left/right. It now rides the engine's spring arm, which follows the aim both ways every frame and pulls in at walls.
-- If the arm can't be made, the old fixed camera is used. (Global: main.lua is near Lua's 200-local limit.)
TPArm, TPArmPawn = nil, nil
TP_ARM = {
    behind = { len = 270, sock = { X = 0, Y = 55, Z = 0 }, up = 70, rot = { Pitch = 0, Yaw = 0, Roll = 0 } },
    front  = { len = -210, sock = { X = 0, Y = 0, Z = 0 }, up = 50, rot = { Pitch = 0, Yaw = 180, Roll = 0 } },
}
function DropTPArm()
    if OX.Valid(TPArm) and OX.Valid(TPArmPawn) and not OX.Bool(OX.Prop(TPArmPawn, "bTearOff")) then
        pcall(function() TPArm:K2_DestroyComponent(TPArm) end)
    end
    TPArm, TPArmPawn = nil, nil
end
function PlaceTPCam(cam, pawn, mode)
    local a = TP_ARM[mode]
    local ok, err = pcall(function()
        if not OX.Valid(TPArm) or OX.Addr(TPArmPawn) ~= OX.Addr(pawn) then
            cam:K2_DetachFromActor(1, 1, 1)
            DropTPArm()
            local cls = StaticFindObject("/Script/Engine.SpringArmComponent")
            local arm = pawn:AddComponentByClass(cls, false,
                { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
            if not OX.Valid(arm) then error("no spring arm") end
            TPArm, TPArmPawn = arm, pawn
            arm.bUsePawnControlRotation = true
            arm.bDoCollisionTest = true
        end
        TPArm.TargetArmLength = a.len
        TPArm.SocketOffset = a.sock
        TPArm.TargetOffset = { X = 0, Y = 0, Z = a.up }
        cam:K2_AttachToComponent(TPArm, FName("SpringEndpoint"), 0, 0, 0, false)
        cam:K2_GetRootComponent():K2_SetRelativeLocationAndRotation({ X = 0, Y = 0, Z = 0 }, a.rot, false, {}, true)
    end)
    if ok then return true end
    Log("third person: follow camera failed, using the fixed one: " .. tostring(err))
    DropTPArm()
    cam:K2_AttachToActor(pawn, FName("None"), 0, 0, 0, false)              -- 0 = keep relative
    local v = TP_VIEWS[mode]
    cam:K2_GetRootComponent():K2_SetRelativeLocationAndRotation(v.L, v.R, false, {}, true)
    return false
end
local function AttachTPCam(cam, pawn, mode, blend)
    PlaceTPCam(cam, pawn, mode)
    OX.LocalPC():SetViewTargetWithBlend(cam, blend, 0, 0, false)
end

-- 2026-12-16 (owner: "in 3rd person you can't shoot, reload, heal, portal or anything"): a separate camera as the view target makes
-- the game treat you as a spectator. Behind-view of your OWN player now keeps the view target on you and uses the engine's
-- built-in follow camera (camera style FreeCam). The engine then no longer swaps the arms for the body, so that is done here,
-- on this PC only. The front view and spectating keep the separate camera.
TPPlay = nil                              -- { pawn, pc, fov, dist, off, up, seen = { [addr] = { comp, noSee } } }
TP_MESHCLS = nil
-- GUNFX (2026-12-25, owner: "the gun firing and the flame in 3rd person is coming from the back of the character"): the effects belong to
-- the hidden first-person gun at the eyes. In F6 they ride the same socket of the gun you see; back again when F6 goes off.
GUNFX = { names = { "MuzzleNiagaraComponent", "ChargeNiagaraComponent", "MuzzleSmokeVFX" }, said = 0 }
function GUNFX.Move(T, actors)
    local fp, tp = {}, {}
    for _, a in ipairs(actors) do
        if OX.Valid(a) and OX.Prop(a, "MuzzleSocketName") ~= nil then
            -- the gun others see is a plain model (StaticMeshTPP) without the skeleton gun's sockets; its own flash sits at its muzzle
            local m, st = OX.Prop(a, "Mesh"), OX.Prop(a, "StaticMeshTPP")
            if OX.Valid(st) then tp[OX.ClassName(a)] = { st, OX.Prop(a, "MuzzleNiagaraComponent") }
            elseif OX.Valid(m) then
                if OX.Bool(OX.Prop(m, "bOnlyOwnerSee")) then fp[#fp + 1] = { a = a, m = m } else tp[OX.ClassName(a)] = { m } end
            end
        end
    end
    T.fx = T.fx or {}
    for _, g in ipairs(fp) do
        local gun = tp[OX.ClassName(g.a)]
        for _, n in ipairs(gun and GUNFX.names or {}) do
            local c = OX.Prop(g.a, n)
            local e = OX.Valid(c) and T.fx[OX.Addr(c)]
            if OX.Valid(c) and (not e or (e.back and OX.Addr(OX.Call(c, "GetAttachParent")) ~= e.to)) then
                local how = "?"
                local ok, why = pcall(function()
                    local from = OX.Call(c, "GetAttachSocketName")
                    local to, sock = gun[1], nil
                    for _, x in ipairs({ from or false, g.a.MuzzleSocketName or false }) do
                        if x and not sock and OX.Call(to, "DoesSocketExist", x) == true then sock, how = x, "its muzzle" end
                    end
                    if not sock then
                        if not OX.Valid(gun[2]) then error("no socket, no flash of its own") end
                        to, sock, how = gun[2], FName("None"), "its own flash"
                    end
                    c:K2_AttachToComponent(to, sock, 0, 0, 0, false)
                    T.fx[OX.Addr(c)] = e or { c = c, back = g.m, sock = from or g.a.MuzzleSocketName }
                    T.fx[OX.Addr(c)].to = OX.Addr(to)
                end)
                if not ok then T.fx[OX.Addr(c)] = { c = c }; pcall(function() c:SetOwnerNoSee(true) end) end    -- rather none than behind you
                if GUNFX.said < 8 then
                    GUNFX.said = GUNFX.said + 1
                    Log("third person: " .. n .. " of " .. OX.ClassName(g.a) .. (ok and " moved to the gun you see (" .. how .. ")" or " hidden (couldn't be moved: " .. tostring(why) .. ")"))
                end
            end
        end
    end
end
function GUNFX.Back(T)
    for _, e in pairs(T.fx or {}) do
        if OX.Valid(e.c) then
            if OX.Valid(e.back) then pcall(function() e.c:K2_AttachToComponent(e.back, e.sock, 0, 0, 0, false) end)
            else pcall(function() e.c:SetOwnerNoSee(false) end) end
        end
    end
    T.fx = {}
end
-- END GUNFX
function TPPlayMeshes()
    local T = TPPlay
    -- 2026-12-20 (kup's logs: 94 OXSkins hitches at this loop): StaticFindObject costs 6-40 ms even when found; once per game now
    if not OX.Valid(TP_MESHCLS) then TP_MESHCLS = StaticFindObject("/Script/Engine.MeshComponent") end
    local cls = TP_MESHCLS
    local actors, got = { T.pawn }, {}
    pcall(function() T.pawn:GetAttachedActors(got, true, true) end)
    for _, a in ipairs(List(got)) do table.insert(actors, a) end
    pcall(GUNFX.Move, T, actors)
    for _, a in ipairs(actors) do
        for _, c in ipairs(OX.Valid(a) and List(OX.Call(a, "K2_GetComponentsByClass", cls)) or {}) do
            if OX.Valid(c) then
                local noSee, only = OX.Bool(OX.Prop(c, "bOwnerNoSee")), OX.Bool(OX.Prop(c, "bOnlyOwnerSee"))
                local k = OX.Addr(c)
                if not T.seen[k] and (noSee or only) then T.seen[k] = { c = c, noSee = noSee } end
                if only and not noSee then
                    pcall(function() c:SetOwnerNoSee(true) end)                                   -- first-person arms and gun
                    -- 2026-12-17 (owner: "reload and the ammo count don't work" in F6): a hidden mesh stops animating, and the
                    -- reload only finishes on a signal from the first-person animation. Keep it animating while hidden.
                    if T.seen[k] and T.seen[k].tick == nil then
                        local t = OX.Prop(c, "VisibilityBasedAnimTickOption")
                        if t ~= nil then
                            T.seen[k].tick = t
                            pcall(function() c.VisibilityBasedAnimTickOption = 0 end)
                        end
                    end
                elseif noSee and not only then pcall(function() c:SetOwnerNoSee(false) end) end   -- body and world gun
            end
        end
    end
end
function TPPlayOff(why)
    local T = TPPlay
    if not T then return end
    TPPlay = nil
    HANDS.hid = false                                              -- also after a death: the next life's arms must show
    pcall(TPPortals, T, false)
    if T.offset then pcall(TPOffsets, T, false) end
    if T.native and OX.Valid(T.pawn) and not OX.Bool(OX.Prop(T.pawn, "bTearOff")) then
        local okr, er = pcall(function() T.pawn:RestoreCameraMode() end)
        if not okr then Log("third person: RestoreCameraMode failed: " .. tostring(er)) end
    end
    if OX.Valid(T.pc) then
        pcall(function() T.pc:ClientSetCameraMode(FName("Default")) end)
        local cm = OX.Prop(T.pc, "PlayerCameraManager")
        if OX.Valid(cm) then pcall(function() cm.DefaultFOV = T.fov; cm.FreeCamDistance = T.dist; cm.FreeCamOffset = T.off; cm.ViewTargetOffset = T.up end) end
        if OX.Valid(cm) and T.locked ~= nil then pcall(function() cm.LockedFOV = T.locked end) end
    end
    if OX.Valid(T.pawn) and not OX.Bool(OX.Prop(T.pawn, "bTearOff")) then
        pcall(GUNFX.Back, T)
        for _, m in pairs(T.seen) do
            if OX.Valid(m.c) then
                pcall(function() m.c:SetOwnerNoSee(m.noSee) end)
                if m.tick ~= nil then pcall(function() m.c.VisibilityBasedAnimTickOption = m.tick end) end
            end
        end
        FPCopiesHidden(false)
    end
    Log("third person off" .. (why and (" (" .. why .. ")") or ""))
end
-- 2026-12-17 (owner: "in 3rd person you can't go through portals, you just phase through"): the game's camera modes have
-- bUseCameraForTeleports, so the portal crossing is checked at the camera. In F6 the camera is 2.6 m behind: the body walks
-- through the portal before the camera gets there. While F6 is on, the modes on the character's camera stack check the body
-- instead; put back as they were when F6 goes off. Re-checked every second (zooming pushes another mode).
function TPPortals(T, on)
    T.portalModes = T.portalModes or {}
    if not on then
        local alive = OX.Valid(T.pawn) and not OX.Bool(OX.Prop(T.pawn, "bTearOff"))
        if not alive then T.portalModes = {} return end        -- a dying character is never touched; the next one has fresh modes
        for _, m in pairs(T.portalModes) do if OX.Valid(m) then pcall(function() m.bUseCameraForTeleports = true end) end end
        T.portalModes = {}
        return
    end
    local cc = OX.Prop(T.pawn, "CameraComponent")
    if not OX.Valid(cc) then return end
    local n = 0
    pcall(function()
        cc.CameraModeStack.CameraModeStack:ForEach(function(_, e)
            local m = e:get()
            if OX.Valid(m) and m.bUseCameraForTeleports == true then
                m.bUseCameraForTeleports = false
                T.portalModes[OX.Addr(m)] = m
                n = n + 1
            end
        end)
    end)
    if n > 0 and (T.portalSaid or 0) < 6 then
        T.portalSaid = (T.portalSaid or 0) + 1
        Log("third person: portals now check your body, not the camera (" .. n .. " camera mode(s))")
    end
end
-- 2026-12-17 FIX (owner's screenshots: crosshair up at her head, portals land low and straight ahead). The aim log said it:
-- portals followed "straight ahead of the body", 20 m off the crosshair. The game fires portals along the character's own
-- camera component, which is only turned by the game's camera modes; in F6 (FreeCam) nothing turns it, so it stays level and
-- follows the body. While F6 is on it is turned to your aim every frame (one small call); the camera modes take it back after.
-- 2026-12-17 (owner, still: "the aiming is the issue and the portals"): turning the character's camera to the aim made its line
-- PARALLEL to the crosshair's, 2.6 m apart, and parallel lines hit different spots on floors, angled walls and anything near.
-- Now: find what the crosshair is on (one trace from the screen camera, 150 m, ignoring me), then turn the character's camera to
-- look at that spot from where it is. Shots and portals land on the crosshair unless something blocks the eyes' own line.
AIM = AIM or {}
function AIM.Atan2(y, x)                            -- math.atan takes 1 argument here
    if x > 0 then return math.atan(y / x) end
    if x < 0 then return math.atan(y / x) + (y >= 0 and math.pi or -math.pi) end
    return y > 0 and math.pi / 2 or (y < 0 and -math.pi / 2 or 0)
end
function AIM.LookAt(from, to)                       -- rotator from a point to a point
    local dx, dy, dz = to.X - from.X, to.Y - from.Y, to.Z - from.Z
    return { Pitch = math.deg(AIM.Atan2(dz, math.sqrt(dx * dx + dy * dy))), Yaw = math.deg(AIM.Atan2(dy, dx)), Roll = 0 }
end
AIM.REACH = 15000
function AIM.Trace(T, a, b)                         -- hit point between a and b, or nil
    T.ksl = T.ksl or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    if not T.ignore then
        T.ignore = { T.pawn }
        local got = {}
        pcall(function() T.pawn:GetAttachedActors(got, true, true) end)
        for _, x in ipairs(List(got)) do T.ignore[#T.ignore + 1] = x end
    end
    local c, out = { R = 0, G = 0, B = 0, A = 0 }, {}
    local hit = T.ksl:LineTraceSingle(T.pawn, a, b, 0, false, T.ignore, 0, out, true, c, c, 0.0)
    if hit ~= true then return nil end
    local p = out.ImpactPoint or out.Location or (out.OutHit and (out.OutHit.ImpactPoint or out.OutHit.Location))
    if p and p.X then return { X = p.X, Y = p.Y, Z = p.Z } end
    -- the hit point didn't come back: narrow it down with yes/no traces (8 of them, 0.6 m at 150 m)
    local lo, hi = 0, 1
    for _ = 1, 8 do
        local m = (lo + hi) / 2
        local e = { X = a.X + (b.X - a.X) * m, Y = a.Y + (b.Y - a.Y) * m, Z = a.Z + (b.Z - a.Z) * m }
        if T.ksl:LineTraceSingle(T.pawn, a, e, 0, false, T.ignore, 0, {}, true, c, c, 0.0) == true then hi = m else lo = m end
    end
    if not T.bisectSaid then T.bisectSaid = true; Log("aim: the trace gives no hit point here, found by narrowing down instead") end
    return { X = a.X + (b.X - a.X) * hi, Y = a.Y + (b.Y - a.Y) * hi, Z = a.Z + (b.Z - a.Z) * hi }
end
function AIM.Converge(T, r)
    local plain = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = 0 }
    if T.noConverge then return plain end
    local ok, res = pcall(function()
        local cm = T.pc.PlayerCameraManager
        local cl, d = cm:GetCameraLocation(), AIM.Dir(cm:GetCameraRotation())
        local a = { X = cl.X, Y = cl.Y, Z = cl.Z }
        local b = { X = a.X + d.X * AIM.REACH, Y = a.Y + d.Y * AIM.REACH, Z = a.Z + d.Z * AIM.REACH }
        local p = AIM.Trace(T, a, b) or b
        local from = T.cc:K2_GetComponentLocation()
        -- the spot is behind or right at the eyes (aiming at something between camera and me): keep the plain aim
        local ahead = (p.X - from.X) * d.X + (p.Y - from.Y) * d.Y + (p.Z - from.Z) * d.Z
        if ahead < 50 then return plain end
        return AIM.LookAt({ X = from.X, Y = from.Y, Z = from.Z }, p)
    end)
    if not ok then T.noConverge = true; Log("aim: can't find what the crosshair is on: " .. tostring(res)); return plain end
    return res
end
AIM_VIEW_MARK = MOD_DIR .. "aim_view_trying.txt"
AIM_VIEW_DEAD = MOD_DIR .. "aim_view_crashed.txt"
do
    local f = io.open(AIM_VIEW_MARK, "r")
    if f then
        f:close(); os.remove(AIM_VIEW_MARK)
        local w = io.open(AIM_VIEW_DEAD, "w"); if w then w:write("the game crashed on the first F6 camera update\n"); w:close() end
    end
end
function TPAimCam()
    local T = TPPlay
    if not T or T.noAimCam then return end
    if not T.cc then
        T.cc = OX.Prop(T.pawn, "CameraComponent")
        if not OX.Valid(T.cc) then T.noAimCam = true; Log("aim: no camera component on the character, portals keep the body's line") return end
    end
    local ok, e = pcall(function()
        local r = T.pc:GetControlRotation()
        local before = T.cc:K2_GetComponentRotation()
        local look = AIM.Converge(T, r)
        -- 2026-12-17 (20 portals, 17:52): shots follow the BODY's level facing, not any camera we turned. In first person the
        -- engine asks the character's camera for its view every frame (GetCameraView), and that keeps the game's aim up to date.
        -- FreeCam skips that call, so the aim froze level. Ask for it ourselves every frame (the engine's own call).
        if not T.noView then
            if not T.viewTried then
                T.viewTried = true
                if io.open(AIM_VIEW_DEAD, "r") then T.noView = true; Log("aim: skipping the camera update (it crashed the game before)") end
                local mk = io.open(AIM_VIEW_MARK, "w"); if mk then mk:write(os.date()); mk:close() end
            end
            if not T.noView then
                local okv, ev = pcall(function() T.cc:GetCameraView(0.016, {}) end)
                if T.viewTried == true then T.viewTried = 2; os.remove(AIM_VIEW_MARK); Log("aim: the game's camera update runs in F6" .. (okv and "" or (" - failed: " .. tostring(ev)))) end
                if not okv then T.noView = true end
            end
        end
        -- 2026-12-17: per-frame record of every line a shot could come from (the aim log matches each portal to all of them)
        local function V(q) return { X = q.X, Y = q.Y, Z = q.Z } end
        local cm = T.pc.PlayerCameraManager
        local h = { t = os.clock(), drift = 0 }
        h.A = { V(cm:GetCameraLocation()), AIM.Dir(cm:GetCameraRotation()) }
        h.B = { V(T.cc:K2_GetComponentLocation()), AIM.Dir(T.cc:K2_GetComponentRotation()) }
        if T.anim == nil then T.anim = OX.Prop(T.pawn, "AnimCamera") or false end
        if T.anim and OX.Valid(T.anim) then
            pcall(function()
                T.anim:K2_SetWorldRotation(look, false, {}, false)
                h.C = { V(T.anim:K2_GetComponentLocation()), AIM.Dir(T.anim:K2_GetComponentRotation()) }
            end)
        end
        pcall(function()
            local el, er = {}, {}
            T.pawn:GetActorEyesViewPoint(el, er)
            if el.X and er.Pitch then h.D = { V(el), AIM.Dir(er) } end
        end)
        local me = T.pawn:K2_GetActorLocation()
        h.E = { { X = me.X, Y = me.Y, Z = me.Z + (tonumber(T.pawn.BaseEyeHeight) or 64) }, AIM.Dir(T.pawn:K2_GetActorRotation()) }
        T.hist = T.hist or {}
        table.insert(T.hist, h)
        if #T.hist > 90 then table.remove(T.hist, 1) end
    end)
    if not ok then T.noAimCam = true; Log("aim: can't turn the character's camera: " .. tostring(e)) end
end
OX.GameLoop(1, function()
    local T = TPPlay
    if not T or T.native then return end
    -- 2026-12-17 18:10 crash (access violation inside UE4SS, OXSkins running): this per-frame code wrote into T.pawn after it
    -- was gone (death / respawn). Check the pawn and controller every frame, and never touch a dying one.
    if not OX.Valid(T.pawn) or not OX.Valid(T.pc) then return end
    if (T.tearAt or 0) < os.clock() then
        T.tearAt = os.clock() + 0.1
        T.dying = OX.Bool(OX.Prop(T.pawn, "bTearOff"))
    end
    if T.dying then return end
    local okc, cur = pcall(function() return T.pc.Pawn end)
    if not okc or not OX.Valid(cur) or OX.Addr(cur) ~= OX.Addr(T.pawn) then return end
    -- 2026-12-19 FIX (owner: "rubber banding going side to side through portals", only in third person; fine in first person,
    -- still there with !tplevel off): crossing a portal makes the game push a fresh camera mode, and fresh modes decide portal
    -- crossings by the CAMERA again. TPPortals put the body rule back only once a second, so for up to 1 s the camera, 2.9 m
    -- behind you and still on the old side, crossed the portal and sent you back. Every frame now: any mode that uses the
    -- camera for teleports is switched to the body at once (1-3 modes, a flag read each).
    if not T.cc and not T.noPortalFrame then
        T.cc = OX.Prop(T.pawn, "CameraComponent")
        if not OX.Valid(T.cc) then T.cc = nil; T.noPortalFrame = true; Log("third person: no camera component - portal check stays once a second") end
    end
    if T.cc and not T.noPortalFrame then
        local okp = pcall(function()
            T.cc.CameraModeStack.CameraModeStack:ForEach(function(_, e)
                local m = e:get()
                if OX.Valid(m) and m.bUseCameraForTeleports == true then
                    m.bUseCameraForTeleports = false
                    T.portalModes = T.portalModes or {}
                    T.portalModes[OX.Addr(m)] = m
                    T.portalFixN = (T.portalFixN or 0) + 1
                    if T.portalFixN <= 5 or T.portalFixN % 100 == 0 then
                        Log("third person: a new camera mode after a portal used the camera - switched to your body (" .. T.portalFixN .. ")")
                    end
                end
            end)
        end)
        if not okp then T.noPortalFrame = true; Log("third person: can't check camera modes every frame") end
    end
    if T.offset then
        -- 2026-12-17 (owner: "when I jump or glide down it breaks"): jumping / gliding / sliding push the game's falling / slide
        -- camera modes. Move a new one behind you in the same frame it appears (only the top of the stack is looked at).
        pcall(function()
            local new = false
            T.cc.CameraModeStack.CameraModeStack:ForEach(function(_, e)          -- 1-3 modes
                local m = e:get()
                if OX.Valid(m) and not (T.offs and T.offs[OX.Addr(m)]) then new = true end
            end)
            if new then TPOffsets(T, true) end
        end)
        return
    end
    -- 2026-12-17 18:02: TPAimCam (trace + camera update + 5-line record every frame) cost 14% of the game thread with 15-20 ms
    -- spikes. It never moved the shots; RemoteViewPitch below is what made them follow the aim. Off.
    if AIM_HEAVY then TPAimCam() end
    -- FreeCam: the engine's GetBaseAimRotation uses the body's rotation plus RemoteViewPitch while the camera is FreeCam (APawn::
    -- InFreeCam). The body is level, so feed it the aim's pitch (1 byte, 1.4 degree steps).
    -- 2026-12-17 18:12 (owner: works, then breaks after a portal / flying): in FreeCam the engine aims along the BODY
    -- (APawn::GetBaseAimRotation) and only uses RemoteViewPitch while the body's pitch is 0. After a portal the game tips the
    -- body to the exit and stands it up slowly, so the aim is wrong until then. Keep the body upright in F6 (yaw kept).
    -- 2026-12-19 test switch (owner: "rubber banding going side to side in portals"): !tplevel off stops the stand-up, to see
    -- whether it fights the game's own turn after a portal. TPLevelOff is a global so it outlives F6 on/off.
    if not T.noLevel and not TPLevelOff then
        -- 2026-12-18 15:43: K2_SetActorRotation failed in the game (error not logged). Now three ways, the first that works is kept;
        -- each failure is logged with its message, and only when all three fail does this switch off.
        local ar, ap, aroll
        local okr, er = pcall(function()
            ar = T.pawn:K2_GetActorRotation()
            ap = ((ar.Pitch + 180) % 360) - 180
            aroll = ((ar.Roll + 180) % 360) - 180
        end)
        if not okr then
            T.noLevel = true; Log("aim: can't read the body's rotation: " .. tostring(er))
        elseif math.abs(ap) > 0.3 or math.abs(aroll) > 0.3 then
            local want = { Pitch = 0, Yaw = ar.Yaw, Roll = 0 }
            local ways = {           -- 2026-12-18: the root component way works (owner-confirmed); K2_SetActorRotation wants 3 params in UE4SS
                function() T.pawn.RootComponent:K2_SetWorldRotation(want, false, {}, false) end,
                function() T.pawn:K2_SetActorRotation(want, false, false) end,
                function() T.pawn:K2_SetActorLocationAndRotation(T.pawn:K2_GetActorLocation(), want, false, {}, false) end,
            }
            local done = false
            for w = T.levelWay or 1, #ways do
                local okw, ew = pcall(ways[w])
                if okw then
                    if T.levelWay ~= w then T.levelWay = w; Log("aim: standing the body up works (way " .. w .. ")") end
                    done = true
                    break
                end
                T.levelErr = T.levelErr or {}
                if not T.levelErr[w] then T.levelErr[w] = true; Log("aim: way " .. w .. " to stand the body up failed: " .. tostring(ew)) end
                T.levelWay = w + 1
            end
            if done then
                T.levelN = (T.levelN or 0) + 1
                if T.levelN <= 5 or T.levelN % 200 == 0 then
                    Log(string.format("third person: body was tipped (pitch %.1f, roll %.1f) - stood it up for the aim (%d)", ap, aroll, T.levelN))
                end
            else
                T.noLevel = true; Log("aim: can't stand the body up (all 3 ways failed)")
            end
        end
    end
    -- 2026-12-18 (owner: "the camera angle is a bit messed up when a person is close to a wall"): the camera sits TP_SHOULDER
    -- to the right. With that side against a wall the shoulder point is inside the wall and the camera ends up in or behind
    -- it. 30 times a second: trace from the eye to the shoulder point; on a hit pull the side offset in (at once), and let it
    -- slide back out (slowly) when the side is clear again.
    if AIM_CHECK and not T.noCheck then
        local okc, ec = pcall(function()
            if os.clock() >= (T.ringAt or 0) then T.ringAt = os.clock() + 0.033; AIM.Ring(T) end
            if os.clock() >= (T.checkAt or 0) then T.checkAt = os.clock() + 0.2; AIM.Check(T) end
        end)
        if not okc then T.noCheck = true; Log("aim check off: " .. tostring(ec)) end
    end
    -- 2026-12-20 (owner: "the camera is a right hand camera... moving left through a portal the camera thinks we're on a
    -- wall"): right after a crossing the side and back traces hit the wall the portal sits in, the camera snapped in and
    -- slid back out. Wall and shoulder checks wait 0.6 s after every crossing (T.recAt, set by the crossing recorder).
    if not T.noWall and not TPWallOff and os.clock() >= (T.wallAt or 0) and os.clock() - (T.recAt or -9) > 0.6 then
        T.wallAt = os.clock() + 0.033
        local okw, ew = pcall(function()
            if os.clock() >= (T.eyeAt or 0) then T.eyeAt = os.clock() + 1; T.eyeUp = TPEyeUp(T.pawn) end
            local l, cr = T.pawn:K2_GetActorLocation(), T.pc:GetControlRotation()
            local yaw, pit = math.rad(cr.Yaw), math.rad(((cr.Pitch + 180) % 360) - 180)
            local eye = { X = l.X, Y = l.Y, Z = l.Z + (T.eyeUp or 64) }
            local rx, ry = -math.sin(yaw), math.cos(yaw)
            local fx, fy, fz = math.cos(pit) * math.cos(yaw), math.cos(pit) * math.sin(yaw), math.sin(pit)
            -- 2026-12-19 (owner's screenshots of kup by a pillar: his back filled the screen / the camera was in his head): pulling the
            -- side in was not enough, the engine then pulled the whole camera into the body. Now both shoulders are checked: how
            -- far out to the side there is room, and how far back from there the camera can sit. The camera takes the shoulder
            -- with more room behind it (switches only for a clear gain, so it doesn't flip back and forth).
            local function Side(sign)
                local reach = TP_SHOULDER + 25
                local hit = AIM.Trace(T, eye, { X = eye.X + rx * reach * sign, Y = eye.Y + ry * reach * sign, Z = eye.Z })
                local side = TP_SHOULDER
                if hit then side = math.max(0, math.min(TP_SHOULDER, math.sqrt((hit.X - eye.X) ^ 2 + (hit.Y - eye.Y) ^ 2) - 25)) end
                local from = { X = eye.X + rx * side * sign, Y = eye.Y + ry * side * sign, Z = eye.Z }
                local dist = 260
                local back = AIM.Trace(T, from, { X = from.X - fx * dist, Y = from.Y - fy * dist, Z = from.Z - fz * dist })
                if back then dist = math.sqrt((back.X - from.X) ^ 2 + (back.Y - from.Y) ^ 2 + (back.Z - from.Z) ^ 2) end
                return side, dist
            end
            T.shoulder = T.shoulder or TPSide
            local sideA, backA = Side(T.shoulder)
            local want = sideA * T.shoulder
            if backA < 200 then
                local sideB, backB = Side(-T.shoulder)
                if backB > backA + 60 then
                    T.swapN = (T.swapN or 0) + 1
                    if T.swapN >= 6 then                     -- 0.2 s of the other side being clearly better (was 0.1 s; 2026-12-20 flicker by portals)
                        T.shoulder, T.swapN, want = -T.shoulder, 0, sideB * -T.shoulder
                        T.swaps = (T.swaps or 0) + 1
                        if T.swaps <= 5 or T.swaps % 100 == 0 then
                            Log(string.format("third person: camera to the %s shoulder (room behind %.0f vs %.0f cm) (%d)", T.shoulder > 0 and "right" or "left", backB, backA, T.swaps))
                        end
                    end
                else T.swapN = 0 end
            else T.swapN = 0 end
            -- 2026-12-20 (owner strafing right next to a portal: "a lot of rubberbanding and vibrations"): beside a portal the
            -- traces sometimes go through the opening and sometimes hit the wall around it, so "wall / no wall" flipped every
            -- check and the camera shook. The wall reading is averaged now (a single odd reading moves it only a quarter).
            T.wantS = (T.wantS or want) + (want - (T.wantS or want)) * 0.25
            if (want >= 0) ~= (T.wantS >= 0) then T.wantS = want end          -- a shoulder switch takes effect as before
            want = T.wantS
            local cur = T.side or TP_SHOULDER * TPSide
            if math.abs(want) < math.abs(cur) and (want >= 0) == (cur >= 0) then cur = cur + (want - cur) * 0.5   -- a wall: in fast but smooth (was at once)
            elseif want > cur then cur = math.min(want, cur + 15) else cur = math.max(want, cur - 15) end   -- out / across: ~0.2 s
            if math.abs(cur - (T.sideSet or TP_SHOULDER)) >= 0.5 then
                T.pc.PlayerCameraManager.FreeCamOffset = { X = 0, Y = cur, Z = 0 }
                T.sideSet = cur
                if math.abs(cur) < TP_SHOULDER - 10 and not T.wallSaid then T.wallSaid = true; Log(string.format("third person: wall at your side - camera pulled in to %.0f", cur)) end
            end
            -- flicker meter: direction changes of the camera's side position per second
            local dir = (cur > (T.side or cur) + 0.5) and 1 or ((cur < (T.side or cur) - 0.5) and -1 or 0)
            if dir ~= 0 and dir ~= (T.lastDir or 0) then T.flips = (T.flips or 0) + 1; T.lastDir = dir end
            if os.clock() - (T.flipAt or 0) >= 1 then
                if (T.flips or 0) > 4 and (T.flipSaid or 0) < 20 then
                    T.flipSaid = (T.flipSaid or 0) + 1
                    Log(string.format("third person: camera shook sideways %d times in 1 s (side %.0f)", T.flips, cur))
                end
                T.flips, T.flipAt = 0, os.clock()
            end
            T.side = cur
        end)
        if not okw then T.noWall = true; Log("third person: can't check the wall at your side: " .. tostring(ew)) end
    end
    -- 2026-12-17 (owner screenshot): after a portal the aim keeps a sideways roll. The game's own camera straightens it, FreeCam
    -- doesn't, so the view and the shots stay tilted. Ease the roll back to 0 (fast, so it looks like the normal camera).
    if not T.noRoll then
        local okr = pcall(function()
            local cr = T.pc:GetControlRotation()
            local roll = ((cr.Roll + 180) % 360) - 180
            if math.abs(roll) > 0.05 then
                local nr = math.abs(roll) < 1 and 0 or roll * 0.8
                T.pc:SetControlRotation({ Pitch = cr.Pitch, Yaw = cr.Yaw, Roll = nr })
                if not T.rollSaid then T.rollSaid = true; Log(string.format("third person: straightening a %.0f degree tilt (portal)", roll)) end
            end
        end)
        if not okr then T.noRoll = true; Log("aim: can't straighten the tilt") end
    end
    -- 2026-12-20 (kup, 6 logs: "in 3rd person portals don't register from far away", "not in line with the crosshair",
    -- "camera angle is overriding crosshair placement", portal aim assist kicking in): shots leave from the eyes along the
    -- body, the crosshair is on a camera 2.9 m behind and 0.5 m to the side, so the two lines never meet and far shots land
    -- beside what the crosshair is on. Now: what the crosshair is on is found (one trace every 33 ms), and the shot's pitch
    -- (RemoteViewPitch) plus a small turn of the body (at most 12 degrees) point the eyes at exactly that spot.
    -- !tpaim off = the old parallel aim, for comparison.
    -- 2026-12-20 (kup: "aiming in 3rd person is the same fov", "ads is the same sens as the regular sens"): F6 locks the
    -- camera's field of view, so the game's zoom never shows. While the character zooms (IsZooming, read 20 times a second)
    -- the locked view eases to TP_ZOOM (70%) of the F6 value and back. The game's zoom sensitivity follows the camera's
    -- zoom, so it should slow down with it.
    if not T.noZoom then
        local okz, ez = pcall(function()
            if os.clock() >= (T.zoomAt or 0) then
                T.zoomAt = os.clock() + 0.05
                T.zooming = T.pawn:IsZooming() == true
            end
            local base = T.fovSet or TPFovValue()
            local goal = T.zooming and base * TP_ZOOM or base
            local cur = T.fovNow or base
            if math.abs(goal - cur) > 0.05 then
                cur = cur + (goal - cur) * 0.35
                if math.abs(goal - cur) < 0.3 then cur = goal end
                local cm = T.pc.PlayerCameraManager
                cm.DefaultFOV = cur; cm.LockedFOV = cur
                if T.zooming and not T.zoomSaid then T.zoomSaid = true; Log(string.format("third person: zoom works (%.0f -> %.0f)", base, goal)) end
            end
            T.fovNow = cur
        end)
        if not okz then T.noZoom = true; Log("third person: can't follow the zoom - " .. tostring(ez)) end
    end
    -- 2026-12-20 crossing recorder (owner: rubber band still there, only through the left-click portal, only in F6; the
    -- camera-mode fix saw nothing at those crossings). A body jump of 2.5 m+ in one frame = a portal crossing: write body,
    -- camera, view and body yaw for the next 30 frames, and say loudly if a second jump comes within a second (sent back).
    if not T.noRec then
        local okq, eq = pcall(function()
            local l = T.pawn:K2_GetActorLocation()
            local p = T.recLast
            T.recLast = { X = l.X, Y = l.Y, Z = l.Z }
            if not p then return end
            local jump = math.sqrt((l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2)
            if jump > 250 then
                T.recN = (T.recN or 0) + 1
                T.recAt = os.clock()
                if not TPRecOn then return end              -- 2026-12-20 owner: "no rubberbanding" - quiet unless !tprec on
                local back = T.recPrev and os.clock() - T.recPrev < 1.0
                Log(string.format("crossing %d: body jumped %.0f cm (%.0f %.0f %.0f -> %.0f %.0f %.0f)%s", T.recN, jump, p.X, p.Y, p.Z, l.X, l.Y, l.Z,
                    back and string.format("  (%.2f s after the last crossing)", os.clock() - T.recPrev) or ""))
                T.recPrev = T.recAt
                T.recLeft = (T.recN <= 40) and 30 or 0
            end
            if TPRecOn and (T.recLeft or 0) > 0 then
                T.recLeft = T.recLeft - 1
                local cm = T.pc.PlayerCameraManager
                local c, cr, ar = cm:GetCameraLocation(), T.pc:GetControlRotation(), T.pawn:K2_GetActorRotation()
                local v = T.pawn:GetVelocity()
                Log(string.format("  rec: body %.0f %.0f %.0f | cam %.0f %.0f %.0f (side %.0f, %.0f cm from body) | view yaw %.1f pitch %.1f | body yaw %.1f pitch %.1f | speed %.0f %.0f %.0f",
                    l.X, l.Y, l.Z, c.X, c.Y, c.Z, T.side or 0, math.sqrt((c.X - l.X) ^ 2 + (c.Y - l.Y) ^ 2 + (c.Z - l.Z) ^ 2), cr.Yaw, cr.Pitch, ar.Yaw, ar.Pitch, v.X, v.Y, v.Z))
            end
        end)
        if not okq then T.noRec = true; Log("crossing recorder off: " .. tostring(eq)) end
    end
    local aimPitch = nil
    if not T.noAim2 and not TPAimOff then
        local oka, ea = pcall(function()
            if not T.cc then T.cc = OX.Prop(T.pawn, "CameraComponent") end
            if not OX.Valid(T.cc) then error("no camera component") end
            local cr = T.pc:GetControlRotation()
            if os.clock() >= (T.aimAt or 0) then
                T.aimAt = os.clock() + 0.033
                T.aimPY = AIM.Converge(T, cr)
            end
            local want = T.aimPY
            if not want then return end
            local dy = ((want.Yaw - cr.Yaw + 180) % 360) - 180
            if math.abs(dy) > 12 then return end                              -- something odd (very close / behind): plain aim
            -- 2026-12-20 (owner beside a portal: "I can see my character freaking out"): the crosshair spot jumps between the
            -- near wall and the far side seen through the portal, so the aim pitch (and the body's aim pose) jumped with it.
            -- The pitch eases toward the new value (about 0.1 s), and never more than 8 degrees from the camera's.
            local wp = ((want.Pitch + 180) % 360) - 180
            local cp = ((cr.Pitch + 180) % 360) - 180
            wp = math.max(cp - 8, math.min(cp + 8, wp))
            T.aimSm = T.aimSm and (T.aimSm + (wp - T.aimSm) * 0.3) or wp
            aimPitch = T.aimSm
            -- 2026-12-20 08:38 live: the body turn never reached the shots (aim check: "body yaw +0.00 off the camera") because
            -- the game puts the body back to the view every frame, and turning it again each frame can shake it (owner:
            -- "vibrations"). Only the pitch is used; sideways the camera's shoulder offset stays.
            T.aimN = (T.aimN or 0) + 1
            if T.aimN == 1 or T.aimN % 3000 == 0 then
                Log(string.format("third person aim: shots now go to what the crosshair is on (turn %.1f, pitch %.1f vs camera %.1f)", dy,
                    ((want.Pitch + 180) % 360) - 180, ((cr.Pitch + 180) % 360) - 180))
            end
        end)
        if not oka then T.noAim2 = true; aimPitch = nil; Log("third person aim: crosshair aim off - " .. tostring(ea)) end
    end
    if not T.noPitch then
        local okp = pcall(function()
            local pitch = (aimPitch or T.pc:GetControlRotation().Pitch) % 360
            T.pawn.RemoteViewPitch = math.floor(pitch * 255 / 360 + 0.5) % 256
        end)
        if not okp then T.noPitch = true; Log("aim: can't set RemoteViewPitch") end
    end
end)
-- OFF: AGF1047Character:SetCameraMode(GF1047CameraMode_ThirdPerson) crashes the game itself (2026-12-17 17:43 and 17:45, the second
-- time straight from first person, the log ends at "switching to the game's own third-person camera..."). Never call it.
TP_NATIVE = false
-- 2026-12-17 17:43 CRASH: F7 (front camera) on, then F6 switched the game's camera mode in the same frame the front camera was
-- being removed. A marker file is written right before the switch and removed right after: if the game dies in between, the next
-- start finds it and F6 keeps to FreeCam (delete OXSkins\tp_native_crashed.txt to try the game's camera again).
TP_MARK = MOD_DIR .. "tp_native_trying.txt"
TP_DEAD = MOD_DIR .. "tp_native_crashed.txt"
do
    local f = io.open(TP_MARK, "r")
    if f then
        f:close(); os.remove(TP_MARK)
        local w = io.open(TP_DEAD, "w"); if w then w:write("the game crashed while F6 switched to its own third-person camera\n"); w:close() end
        Log("third person: the game crashed last time while switching to its own third-person camera - F6 uses FreeCam now")
    end
    local d = io.open(TP_DEAD, "r")
    if d then d:close(); TP_NATIVE = false end
end
-- the game's own third-person camera (AGF1047Character:SetCameraMode). If the mode has no offset curve the camera would stay at
-- the eyes: then the game's own third-person curve (made for emotes) is given to it. Checked again in the tick (see TPNativeCheck).
function TPNative(T)
    local cls = StaticFindObject("/Script/GameFramework1047.GF1047CameraMode_ThirdPerson")
    if not OX.Valid(cls) then Log("third person: the game's third-person camera class isn't there, using FreeCam") return false end
    Log("third person: switching to the game's own third-person camera...")
    local mk = io.open(TP_MARK, "w"); if mk then mk:write(os.date()); mk:close() end
    local ok, err = pcall(function() T.pawn:SetCameraMode(cls, false) end)
    os.remove(TP_MARK)
    if not ok then Log("third person: SetCameraMode failed (" .. tostring(err) .. "), using FreeCam") return false end
    T.nativeAt = os.clock()
    return true
end
TP_CURVE = "/Game/Player/Camera/ThirdPerson/C_ThirdPerson_Emote_OffsetCurve.C_ThirdPerson_Emote_OffsetCurve"
function TPNativeCheck(T)
    if not T.native or T.nativeDone or os.clock() - (T.nativeAt or 0) < 0.4 then return end
    T.nativeDone = true
    local cc = OX.Prop(T.pawn, "CameraComponent")
    local mode, names = nil, {}
    pcall(function()
        cc.CameraModeStack.CameraModeStack:ForEach(function(_, e)
            local m = e:get()
            if OX.Valid(m) then
                names[#names + 1] = OX.ClassName(m)
                if not mode and OX.ClassName(m):find("ThirdPerson", 1, true) then mode = m end
            end
        end)
    end)
    local curve = mode and OX.Prop(mode, "OffsetCurve") or nil
    local fixed = ""
    if mode and not OX.Valid(curve) then
        local c = StaticFindObject(TP_CURVE)
        if not OX.Valid(c) then pcall(function() LoadAsset(TP_CURVE) end); c = StaticFindObject(TP_CURVE) end
        if OX.Valid(c) and pcall(function() mode.OffsetCurve = c end) then fixed = ", gave it the game's third-person curve" end
    end
    local d = "?"
    pcall(function()
        local a, b = T.pc.PlayerCameraManager:GetCameraLocation(), T.pawn:K2_GetActorLocation()
        d = string.format("%.0f cm", math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2))
    end)
    Log("third person: camera modes now " .. table.concat(names, " > ") .. ", curve " .. (OX.Valid(curve) and OX.ClassName(curve) or "none") .. fixed .. ", camera " .. d .. " from you")
end
-- 2026-12-17 ROOT CAUSE of "shots only move horizontally": UE's APawn::GetBaseAimRotation ignores the camera while the camera
-- style is FreeCam (APawn::InFreeCam) and uses the body's rotation, which is level. So F6 no longer uses FreeCam: the game's own
-- camera modes stay on and each mode's ViewOffset moves the view back over the shoulder. The engine then aims through that camera,
-- so shots and portals go to the crosshair. Only property values are set (SetCameraMode crashed). Put back on F6 off.
-- OFF: the game ignores ViewOffset (2026-12-17 18:00 and 18:07: the camera stayed at eye height, 63 cm, after 2.5 s)
TP_OFFSET = false
AIM_HEAVY = false        -- per-frame camera turning / recording (diagnostic, heavy)
AIM_LOG = false          -- per-portal aim lines (diagnostic)
TP_BACK = 250
function TPOffsets(T, on)
    T.offs = T.offs or {}
    if not on then
        if OX.Valid(T.pawn) and not OX.Bool(OX.Prop(T.pawn, "bTearOff")) then
            for _, o in pairs(T.offs) do if OX.Valid(o.m) then pcall(function() o.m.ViewOffset = o.v end) end end
        end
        T.offs = {}
        return true
    end
    local cc = OX.Prop(T.pawn, "CameraComponent")
    if not OX.Valid(cc) then return false end
    T.cc = cc
    local n = 0
    pcall(function()
        cc.CameraModeStack.CameraModeStack:ForEach(function(_, e)
            local m = e:get()
            if OX.Valid(m) then
                local a = OX.Addr(m)
                if not T.offs[a] then
                    local v = m.ViewOffset
                    T.offs[a] = { m = m, v = { X = v.X, Y = v.Y, Z = v.Z } }
                    n = n + 1
                end
                local o = T.offs[a].v
                m.ViewOffset = { X = o.X - TP_BACK, Y = o.Y + TP_SHOULDER, Z = o.Z + AIM_OVER }
            end
        end)
    end)
    if n > 0 and (T.offSaid or 0) < 6 then T.offSaid = (T.offSaid or 0) + 1; Log("third person: moved " .. n .. " of the game's camera mode(s) behind you") end
    return next(T.offs) ~= nil
end
TP_SHOULDER = 50                          -- cm to the side of the eyes
-- 2026-12-20 owner: "an option for left hand or right hand camera" (!tpside left|right, kept in tpside.txt), and the
-- wall/shoulder camera off by default (owner: "perfect" with it off - it reacted to the wall around portals; !tpwall on).
TPSide, TPWallOff, TPSideKey = 1, true, nil
do
    local f = io.open(MOD_DIR .. "tpside.txt", "r")
    if f then
        if (f:read("*l") or ""):lower():find("left") then TPSide = -1 end
        local k = (f:read("*l") or ""):upper():gsub("%s+", "")
        if k ~= "" then TPSideKey = k end
        f:close()
    end
    f = io.open(MOD_DIR .. "tpwall.txt", "r"); if f then if (f:read("*l") or ""):lower():find("on") then TPWallOff = false end f:close() end
end
AIM_OVER = 32                             -- cm above the eyes: the crosshair clears the head, portals land this much under it
function TPEyeUp(pawn)                    -- eye height over the actor's centre (lower when crouching), plus AIM_OVER
    local up = 64
    pcall(function()
        local loc, eyes = pawn:K2_GetActorLocation(), {}
        local rot = {}
        pawn:GetActorEyesViewPoint(eyes, rot)
        if eyes.Z and math.abs(eyes.Z - loc.Z) < 200 then up = eyes.Z - loc.Z end
    end)
    return up + AIM_OVER
end
-- 2026-12-19 (owner: "there should be a fov slider for the 3rd person pov since it's like 160 fov"): third person used the
-- first-person FOV, far too wide from behind the shoulder. Its own FOV: OXSkins\tpfov.txt (launcher slider, or !fov <50-130>), default 90.
TPFOV = { at = 0 }
function TPFovValue()
    local v = nil
    local f = io.open(MOD_DIR .. "tpfov.txt", "r")
    if f then v = tonumber((f:read("*l") or ""):match("%d+%.?%d*")); f:close() end
    return math.max(50, math.min(130, v or 90))
end
TP_ZOOM = 0.7
do local f = io.open(MOD_DIR .. "tpzoom.txt", "r"); if f then local z = tonumber(f:read("*l") or ""); f:close(); if z and z >= 0.3 and z <= 1 then TP_ZOOM = z end end end
function TPFovApply(T, force)
    if not T or not OX.Valid(T.pc) then return end
    if not force and os.clock() < TPFOV.at then return end
    TPFOV.at = os.clock() + 1
    local v = TPFovValue()
    if T.fovSet == v and not force then return end
    local cm = OX.Prop(T.pc, "PlayerCameraManager")
    if not OX.Valid(cm) then return end
    if T.locked == nil then pcall(function() T.locked = cm.LockedFOV end) end
    if T.zooming then return end
    local ok = pcall(function() cm.DefaultFOV = v; cm.LockedFOV = v end)
    if ok then
        T.fovNow = v
        if T.fovSet ~= v then Log("third person: field of view " .. v) end
        T.fovSet = v
    end
end
function TPPlayOn(pawn, pc)
    local cm = OX.Prop(pc, "PlayerCameraManager")
    if not OX.Valid(cm) then return false end
    local function vec(v) return { X = v.X, Y = v.Y, Z = v.Z } end
    local ok, err = pcall(function()
        TPPlay = { pawn = pawn, pc = pc, fov = cm.DefaultFOV, dist = cm.FreeCamDistance, off = vec(cm.FreeCamOffset), up = vec(cm.ViewTargetOffset), seen = {}, at = os.clock() }
        local fov = tonumber(OX.Call(cm, "GetFOVAngle"))
        if fov and fov > 60 and fov < 150 then cm.DefaultFOV = fov end
        cm.FreeCamDistance = 260
        -- 2026-12-17 (owner: "the portal goes always straight, not where the crosshair is"): portals are fired from the eyes, the
        -- crosshair is the camera's. The camera sat 45 cm to the right, so portals landed 45 cm left of it at every distance.
        -- Now it is straight behind the eyes (no side offset) and AIM_OVER above them, so it looks over the head.
        -- 2026-12-17 later: with AIM.Converge the shot goes to what the crosshair is on, so the camera goes back over the right
        -- shoulder (owner's screenshots: straight behind, her head covered the crosshair and the target)
        -- 2026-12-17 last: the game's OWN third-person camera mode (death cam / emotes) when it takes. Then the character's
        -- camera itself sits behind the shoulder and the game aims bullets and portals from it: they go to the crosshair by
        -- construction (the FreeCam crosshair and the shots never agreed, owner's screenshots 17:35-17:36). FreeCam = fallback.
        if TP_NATIVE and TPNative(TPPlay) then
            TPPlay.native = true
        elseif TP_OFFSET and TPOffsets(TPPlay, true) then
            TPPlay.offset = true
        else
            cm.FreeCamOffset = { X = 0, Y = TP_SHOULDER * TPSide, Z = 0 }
            cm.ViewTargetOffset = { X = 0, Y = 0, Z = TPEyeUp(pawn) }
            pc:ClientSetCameraMode(FName("FreeCam"))
        end
        TPPlayMeshes()
        FPCopiesHidden(true)
    end)
    if ok then pcall(TPPortals, TPPlay, true); pcall(TPFovApply, TPPlay, true) end
    if not ok then Log("third person failed: " .. tostring(err)); TPPlayOff("failed") return false end
    Log("third person on: " .. (TPPlay.native and "the game's own third-person camera" or TPPlay.offset and "the game's camera moved behind you (no FreeCam)" or "behind view (FreeCam)") .. ", you can play in it (F6 again = first person)")
    return true
end
-- 2026-12-17 (owner: "the crosshair doesn't match with the portal position" in F6): the game keeps the trace of every portal shot.
-- Where it starts, seen along the shot: right 0 = from the eyes, right 45 = from our camera. Only read and logged, 12 shots at most.
AIM = AIM or {}
function AIM.Along(dir, d)                          -- d split into: along the shot, to the right of it, above it
    local n = math.sqrt(dir.X ^ 2 + dir.Y ^ 2 + dir.Z ^ 2)
    local x, y, z = dir.X / n, dir.Y / n, dir.Z / n
    local h = math.max(math.sqrt(x * x + y * y), 0.001)
    local rx, ry = -y / h, x / h
    local right = d.X * rx + d.Y * ry
    local along = d.X * x + d.Y * y + d.Z * z
    return along, right, d.X * (-z * x / h) + d.Y * (-z * y / h) + d.Z * h
end
function AIM.Dir(r)                                 -- rotator -> unit vector
    local p, y = math.rad(r.Pitch or 0), math.rad(r.Yaw or 0)
    return { X = math.cos(p) * math.cos(y), Y = math.cos(p) * math.sin(y), Z = math.sin(p) }
end
function AIM.Off(o, d, q)                           -- how far q is from the line o + t*d, and how far along it
    local v = { X = q.X - o.X, Y = q.Y - o.Y, Z = q.Z - o.Z }
    local t = v.X * d.X + v.Y * d.Y + v.Z * d.Z
    local x, y, z = v.X - t * d.X, v.Y - t * d.Y, v.Z - t * d.Z
    return math.sqrt(x * x + y * y + z * z), t
end
-- 2026-12-17 (owner: "the portal isn't firing from the crosshair" in F6). The portal shot's ability object wasn't found, so the
-- portals themselves are watched: when one lands, how far is its centre from the camera's line (the crosshair), from the eyes'
-- line, and from the line straight ahead of the body. The smallest is where portals come from. 12 portals at most.
function AIM.Look(T)
    T.shots = T.shots or 0
    if T.shots >= 20 then return end
    local function v(q) return { X = q.X, Y = q.Y, Z = q.Z } end
    local cm = T.pc.PlayerCameraManager
    local now = { cam = v(cm:GetCameraLocation()), camDir = AIM.Dir(cm:GetCameraRotation()), me = v(T.pawn:K2_GetActorLocation()),
                  aim = AIM.Dir(T.pc:GetControlRotation()), body = AIM.Dir(T.pawn:K2_GetActorRotation()) }
    now.eyes = { X = now.me.X, Y = now.me.Y, Z = now.me.Z + (tonumber(T.pawn.BaseEyeHeight) or 64) }
    local prev = T.view or now
    T.view = now
    local now0 = os.clock()
    AIM.cls = AIM.cls or StaticFindObject("/Script/GameFramework1047.GF1047Portal")
    local gps = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    if not OX.Valid(AIM.cls) or not OX.Valid(gps) then return end
    local got = {}
    gps:GetAllActorsOfClass(T.pc, AIM.cls, got)
    T.seenPortals = T.seenPortals or {}
    local first = T.portalsKnown == nil
    T.portalsKnown = true
    for _, x in ipairs(List(got)) do
        local a, q = OX.Addr(x), v(x:K2_GetActorLocation())
        local was = T.seenPortals[a]
        T.seenPortals[a] = q
        local moved = not was or math.abs(was.X - q.X) + math.abs(was.Y - q.Y) + math.abs(was.Z - q.Z) > 30
        if moved and not first then
            T.shots = T.shots + 1
            local NAMES = { A = "crosshair", B = "character camera", C = "AnimCamera", D = "eye viewpoint", E = "body facing" }
            local best = {}
            for _, h in ipairs(T.hist or {}) do
                if now0 - h.t < 1.0 then
                    for _, k in ipairs({ "A", "B", "C", "D", "E" }) do
                        local l = h[k]
                        if l then
                            local o = AIM.Off(l[1], l[2], q)
                            if not best[k] or o < best[k][1] then best[k] = { o, now0 - h.t } end
                        end
                    end
                end
            end
            local parts = {}
            for _, k in ipairs({ "A", "B", "C", "D", "E" }) do
                parts[#parts + 1] = best[k] and string.format("%s %.0f cm (%.0f ms)", NAMES[k], best[k][1], best[k][2] * 1000) or (NAMES[k] .. " n/a")
            end
            local _, dist = AIM.Off(prev.cam, prev.camDir, q)
            Log(string.format("aim: portal %d at %.0f m - %s", T.shots, dist / 100, table.concat(parts, " | ")))
        end
    end
end
-- 2026-12-18 (owner: F6 portals land "down and to the left" of the crosshair). Light check, not the old 5-line one: 30 times a
-- second the camera's place and direction go into a 1 s ring; every 0.2 s new portals are looked up. For each new portal: where it
-- is from the crosshair line in cm (right +, up +) and in degrees, and from a line through the eyes in the camera's direction.
-- Constant cm at every distance = the shot starts at the eyes (fix: converge); constant degrees = the aim direction is off.
AIM_CHECK = true
function AIM.Ring(T)
    local cm = T.pc.PlayerCameraManager
    local c, r = cm:GetCameraLocation(), cm:GetCameraRotation()
    local l = T.pawn:K2_GetActorLocation()
    T.ring = T.ring or {}
    table.insert(T.ring, { t = os.clock(), c = { X = c.X, Y = c.Y, Z = c.Z }, p = r.Pitch, y = r.Yaw,
        e = { X = l.X, Y = l.Y, Z = l.Z + (T.eyeUp or 64) }, by = T.pawn:K2_GetActorRotation().Yaw, rv = T.pawn.RemoteViewPitch })
    if #T.ring > 30 then table.remove(T.ring, 1) end
end
function AIM.Check(T)
    if not T.ring or #T.ring == 0 then return end
    AIM.cls = AIM.cls or StaticFindObject("/Script/GameFramework1047.GF1047Portal")
    AIM.gps = AIM.gps or StaticFindObject("/Script/Engine.Default__GameplayStatics")
    if not OX.Valid(AIM.cls) or not OX.Valid(AIM.gps) then return end
    local got = {}
    AIM.gps:GetAllActorsOfClass(T.pc, AIM.cls, got)
    T.seenPortals = T.seenPortals or {}
    local first = T.portalsKnown == nil
    T.portalsKnown = true
    for _, x in ipairs(List(got)) do
        local a, l = OX.Addr(x), x:K2_GetActorLocation()
        local q = { X = l.X, Y = l.Y, Z = l.Z }
        local was = T.seenPortals[a]
        T.seenPortals[a] = q
        if not first and (not was or math.abs(was.X - q.X) + math.abs(was.Y - q.Y) + math.abs(was.Z - q.Z) > 30) then
            T.checks = (T.checks or 0) + 1
            if T.checks > 40 then return end
            local best
            for _, h in ipairs(T.ring) do
                local d = AIM.Dir({ Pitch = h.p, Yaw = h.y })
                local o = AIM.Off(h.c, d, q)
                if not best or o < best.o then best = { o = o, h = h, d = d } end
            end
            local h, d = best.h, best.d
            local yr = math.rad(h.y)
            local rt = { X = -math.sin(yr), Y = math.cos(yr), Z = 0 }                       -- camera right
            local up = { X = d.Y * rt.Z - d.Z * rt.Y, Y = d.Z * rt.X - d.X * rt.Z, Z = d.X * rt.Y - d.Y * rt.X }
            if up.Z < 0 then up = { X = -up.X, Y = -up.Y, Z = -up.Z } end
            local function rel(o)
                local v = { X = q.X - o.X, Y = q.Y - o.Y, Z = q.Z - o.Z }
                local f = v.X * d.X + v.Y * d.Y + v.Z * d.Z
                return f, v.X * rt.X + v.Y * rt.Y + v.Z * rt.Z, v.X * up.X + v.Y * up.Y + v.Z * up.Z
            end
            local f, sx, sz = rel(h.c)
            local _, ex, ez = rel(h.e)
            local by = ((h.by - h.y + 180) % 360) - 180
            local rvp = h.rv and (h.rv * 360 / 255) or 0
            rvp = ((rvp + 180) % 360) - 180
            Log(string.format("aim check %d: portal at %.1f m | from crosshair: right %.0f cm, up %.0f cm (%.2f / %.2f deg) | from eye line: right %.0f, up %.0f cm | body yaw %+.2f deg off the camera, pitch sent %.1f vs camera %.1f, %.0f ms before",
                T.checks, f / 100, sx, sz, math.deg(math.atan(sx / math.max(f, 1))), math.deg(math.atan(sz / math.max(f, 1))), ex, ez, by, rvp, h.p, (os.clock() - h.t) * 1000))
        end
    end
end
-- END AIM
function TPPlayTick()
    pcall(TPFovApply, TPPlay)
    local T = TPPlay
    if not T then return end
    if not OX.Valid(T.pc) or not OX.Valid(T.pawn) or OX.Bool(OX.Prop(T.pawn, "bTearOff")) or OX.Addr(MyPawn()) ~= OX.Addr(T.pawn) then
        TPPlayOff("respawned / died") return
    end
    if OX.Addr(OX.Call(T.pc, "GetViewTarget")) ~= OX.Addr(T.pawn) then TPPlayOff("the game changed the view") return end
    TPPlayMeshes()                        -- new weapons, and anything the game switched back
    if os.clock() >= (T.portalAt or 0) then
        T.portalAt = os.clock() + 1
        pcall(TPPortals, T, true)
        if T.offset then pcall(TPOffsets, T, true) end          -- zoom / slide push new modes
    end
    pcall(TPNativeCheck, T)
    local up = TPEyeUp(T.pawn)            -- crouching moves the eyes; the camera follows them
    if T.native then up = T.eyeUp or up end
    if not T.native and math.abs(up - (T.eyeUp or 0)) > 2 then
        T.eyeUp = up
        pcall(function() T.pc.PlayerCameraManager.ViewTargetOffset = { X = 0, Y = 0, Z = up } end)
    end
    if AIM_LOG and not T.noAim then
        local oka, ea = pcall(AIM.Look, T)
        if not oka then T.noAim = true; Log("aim: can't read the portal shot: " .. tostring(ea)) end
    end
    if not T.checked and os.clock() - T.at > (T.offset and 2.5 or 0.7) then     -- the game eases its camera back: give it time
        T.checked = true
        local cm = OX.Prop(T.pc, "PlayerCameraManager")
        local a, b = OX.Call(cm, "GetCameraLocation"), OX.Call(T.pawn, "K2_GetActorLocation")
        local ok, d = pcall(function() return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) end)
        local n = 0
        for _ in pairs(T.seen) do n = n + 1 end
        Log(string.format("third person check: camera is %s from you, %d meshes switched", ok and string.format("%.0f cm", d) or "?", n))
        if T.offset and ok and d < 100 then
            -- the game ignored ViewOffset: go to FreeCam (with the RemoteViewPitch aim fix) instead
            Log("third person: the game's camera didn't move (ViewOffset ignored) - using FreeCam")
            pcall(TPOffsets, T, false)
            T.offset = false
            pcall(function()
                local cm = T.pc.PlayerCameraManager
                cm.FreeCamOffset = { X = 0, Y = TP_SHOULDER * TPSide, Z = 0 }
                cm.ViewTargetOffset = { X = 0, Y = 0, Z = TPEyeUp(T.pawn) }
                T.pc:ClientSetCameraMode(FName("FreeCam"))
            end)
        end
    end
end

local function ThirdPersonOff(why)
    local pc = OX.LocalPC()
    if OX.Valid(pc) and OX.Valid(TPPawn) and not OX.Bool(OX.Prop(TPPawn, "bTearOff")) then
        pcall(function() pc:SetViewTargetWithBlend(TPPawn, 0.25, 0, 0, false) end)
    end
    if OX.Valid(TPCam) then pcall(function() TPCam:K2_DetachFromActor(1, 1, 1); TPCam:K2_DestroyActor() end) end
    DropTPArm()
    TPCam, TPPawn, TPMode, TPSpec = nil, nil, nil, false
    FPCopiesHidden(false)
    Log("third person off" .. (why and (" (" .. why .. ")") or ""))
end
local function ToggleThirdPerson(mode)
    mode = mode or "behind"
    if TPBan and not TPPlay and not OX.Valid(TPCam) then
        local gs = OX.GetGameState()
        if gs and OX.Addr(gs) ~= TPBan then TPBan = nil                   -- a new match: the old rule is over
        else OX.Say("Third person is off in this comp match (host rule).", Log) return end
    end
    if TPPlay then
        TPPlayOff()
        if mode == "behind" then return end
    end
    if mode == "behind" and not TPSpec and OX.Valid(TPCam) and TPMode == "front" then
        ThirdPersonOff()
        -- give the camera blend back to you time to finish before the camera mode changes (17:43 crash)
        OX.Later(500, function() pcall(ToggleThirdPerson, "behind") end)
        return
    end
    if not OX.Valid(TPCam) and mode == "behind" then
        local me, mypc = MyPawn(), OX.LocalPC()
        if me and OX.Valid(mypc) and OX.Addr(OX.Call(mypc, "GetViewTarget")) == OX.Addr(me) and TPPlayOn(me, mypc) then return end
    end
    if OX.Valid(TPCam) then
        if TPMode == mode then ThirdPersonOff() return end
        pcall(PlaceTPCam, TPCam, TPPawn, mode)
        TPMode = mode; Log("third person: " .. mode .. " view")
        return
    end
    local pawn, pc = MyPawn(), OX.LocalPC()
    local spec = false
    if not pawn and OX.InMatch() then pawn = SpectatedPawn(); spec = pawn ~= nil end
    if not pawn or not OX.Valid(pc) then Log("third person: spawn in first (or spectate a player)") return end
    local gsl = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local cls = StaticFindObject("/Script/Engine.CameraActor")
    if not OX.Valid(gsl) or not OX.Valid(cls) then Log("third person: GameplayStatics / CameraActor missing") return end
    local cam
    local ok, err = pcall(function()
        local loc = pawn:K2_GetActorLocation()
        local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = loc, Scale3D = { X = 1, Y = 1, Z = 1 } }
        cam = gsl:BeginDeferredActorSpawnFromClass(pawn, cls, xf, 1, pawn, 0)   -- 1 = always spawn
        gsl:FinishSpawningActor(cam, xf, 0)
        AttachTPCam(cam, pawn, mode, 0.25)
    end)
    if not ok or not OX.Valid(cam) then
        Log("third person failed: " .. tostring(err))
        if OX.Valid(cam) then pcall(function() cam:K2_DestroyActor() end) end
        return
    end
    TPCam, TPPawn, TPMode, TPSpec = cam, pawn, mode, spec
    if not spec then FPCopiesHidden(true) end
    Log("third person on: " .. mode .. " view" .. (spec and (" of " .. tostring(OX.PSName(OX.Prop(pawn, "PlayerState"))) .. " (spectating)") or "")
        .. " (" .. (TPKEY and TPKEY.name or "F6") .. " behind, F7 front; same key again = first person)")
end
OX.GameLoop(250, function()
    if TPPlay then
        local ok, e = pcall(TPPlayTick)
        if not ok then Log("third person: " .. tostring(e)); TPPlayOff("error") end
    end
    if TPCam == nil then return end
    if not OX.Valid(TPCam) then ThirdPersonOff("camera gone") return end
    if not TPSpec then
        if not OX.Valid(TPPawn) or OX.Addr(MyPawn()) ~= OX.Addr(TPPawn) then ThirdPersonOff("respawned / died") end
        return
    end
    -- spectating
    if MyPawn() then ThirdPersonOff("you respawned") return end
    if not OX.InMatch() then ThirdPersonOff("match over") return end
    local pc = OX.LocalPC()
    local vt = OX.Valid(pc) and OX.Call(pc, "GetViewTarget") or nil
    if OX.Addr(vt) == OX.Addr(TPCam) then
        if OX.Valid(TPPawn) and not OX.Bool(OX.Prop(TPPawn, "bTearOff")) then return end
        vt = nil                                              -- watched player died: wait for the game's switch
    end
    if IsPawnActor(vt) and not OX.Bool(OX.Prop(vt, "bTearOff")) then
        local ok, e = pcall(AttachTPCam, TPCam, vt, TPMode, 0)
        if ok then
            if OX.Addr(vt) ~= OX.Addr(TPPawn) then Log("third person: now watching " .. tostring(OX.PSName(OX.Prop(vt, "PlayerState")))) end
            TPPawn = vt
        else ThirdPersonOff("switch failed: " .. tostring(e)) end
    elseif not OX.Valid(TPPawn) then
        ThirdPersonOff("watched player gone")
    end
end)
-- third person for everyone (2026-12-08 user): F6 behind, F7 face. Factions on/off moved to F9.
-- 2026-12-25 (dubl hosting: "whenever he goes in 3rd person the lobby lags, everybody jitters"): SGLStatsPoC, a mod that isn't ours,
-- stops that PC for 2.5 to 4 s after every F6 press (its "discover" line follows each time; nobody without it has the pause). While the
-- host's game stands still nobody else's movement is confirmed. So where that mod is switched on, third person is on F2 instead.
TPKEY = { name = "F6" }
function TPKEY.Clash(dir)                          -- is SGLStatsPoC here and switched on? (enabled.txt, or "SGLStatsPoC : 1" in mods.txt)
    local mods = tostring(dir):gsub("[^\\/]+[\\/]*$", "")
    local f = io.open(mods .. "SGLStatsPoC\\Scripts\\main.lua", "r")
    if not f then return false end
    f:close()
    f = io.open(mods .. "SGLStatsPoC\\enabled.txt", "r")
    if f then f:close() return true end
    f = io.open(mods .. "mods.txt", "r")
    if not f then return false end
    local on = false
    for line in f:lines() do
        local v = line:match("^%s*SGLStatsPoC%s*:%s*(%d)")
        if v then on = v == "1" end
    end
    f:close()
    return on
end
do
    local ok, clash = pcall(TPKEY.Clash, MOD_DIR)
    if ok and clash and Key.F2 then
        TPKEY.name = "F2"
        Log("third person: on F2 on this PC - the mod SGLStatsPoC freezes the game for some seconds on every F6 press")
    end
end
RegisterKeyBind(Key[TPKEY.name], function() Run("third person", ToggleThirdPerson, "behind") end)
if TPKEY.name ~= "F6" then                         -- the old key only says where it went (own screen, shown by HostTools)
    RegisterKeyBind(Key.F6, function()
        TPKEY.n = (TPKEY.n or 0) + 1
        OX.ShSet("OX_TOAST", "tpkey" .. TPKEY.n .. "|4|Third person is on " .. TPKEY.name .. " on this PC")
    end)
end
-- END TPKEY
RegisterKeyBind(Key.F7, function() Run("third person", ToggleThirdPerson, "front") end)
-- shoulder swap key (2026-12-20): tpside.txt line 2, set from the launcher (Customize > Look); default N
do
    local k = TPSideKey or "N"
    if Key[k] then
        RegisterKeyBind(Key[k], function() Run("shoulder", function() TPSetSide(-(TPSide or 1), false) end) end)
        Log("third person: " .. k .. " swaps the camera shoulder")
    else
        Log("third person: unknown shoulder key '" .. tostring(k) .. "' in tpside.txt")
    end
end

--------------------------------------------------------------------------------
-- Valk's locker slot (2026-12-04). User: "it needs its own selector where I go to the locker and select the
-- skin from there". The locker's items are native item definitions in the encrypted paks, so a brand-new
-- item can't be added. Instead one existing skin is Valk's slot:
--   * locker: that skin's tile reads VALK DEMO 1 / SEA AND SKY and shows our own icon (models\valk_icon.png)
--   * match:  Valk (our body, suit, pack) is built ONLY while that skin is equipped; any other skin plays
--             as the normal Splitgate character
-- OXSkins\slot.txt, first line: text in the skin's name (default CocoChaos = the yellow Coco Chaos; exact skin name).
--   "any" = Valk on every skin (the old behaviour).
-- The locker pass only runs in menus. It writes locker_items.txt once (every item name on the locker
-- tiles) so the slot can be moved, and shows Valk on the locker's 3D preview while her slot is previewed.
--------------------------------------------------------------------------------
local SLOT_DEFAULT = "CocoChaos"      -- the yellow Coco Chaos; the blue CocoChaosUltra item stays normal
local function SlotKey()
    local f = io.open(MOD_DIR .. "slot.txt", "r")
    local k = ""
    if f then k = OX.Trim(f:read("*l") or ""); f:close() end
    return k ~= "" and k or SLOT_DEFAULT
end

-- exact skin match: SkinID_AER_CocoChaos (locker item) / SkinBP_AER_CocoChaos_TP_C (spawned actor) -> "cocochaos";
-- the Ultra variant (cocochaosultra) is a separate item and stays a normal skin
local function IsSlotName(name, key)
    local b = OX.Lower(name):gsub("^skinid_%a+_", ""):gsub("^skinbp_%a+_", ""):gsub("_tp_c$", ""):gsub("_fp_c$", "")
    return b == key
end
-- worn/previewed actors: both colour variants of the slot skin (yellow + the blue "Ultra" variant) become Valk
local function IsSlotActor(name, key)
    local b = OX.Lower(name):gsub("^skinbp_%a+_", ""):gsub("_tp_c$", ""):gsub("_fp_c$", "")
    return b == key or b == key .. "ultra"
end
-- Valk profiles (2026-12-05). Profile 1 is always the original Valk on the slot.txt skin (models.txt,
-- valk_icon.png, recoloured with the "valk" preset). OXSkins\profiles.txt adds more, one per line:
--   <skin key> | <models file> | <name> | <subtitle> | <icon in models\> | <locker preview models file>
-- Extra profiles hide the Splitgate body and build only their own model (no recolour). The preview file
-- (optional) is what the locker's 3D character shows, e.g. the model in a fixed showcase pose.
local function Profiles()
    local list = { { key = OX.Lower(SlotKey()), file = "models.txt", name = "VALK DEMO 1", sub = "SEA AND SKY",
        icon = "valk_icon.png", recolor = false, guns = "valk",      -- 2026-12-25: her own model only, no recoloured game skin under it
        desc = "Valkyrie in her Sea and Sky look - her own body, horns, water suit and jet pack. OX custom skin." } }
    local f = io.open(MOD_DIR .. "profiles.txt", "r")
    if f then
        for line in f:lines() do
            if not line:match("^%s*#") then
                local p = {}
                for c in (line .. "|"):gmatch("([^|]*)|") do table.insert(p, OX.Trim(c)) end
                local function opt(i) return (p[i] and p[i] ~= "") and p[i] or nil end
                if opt(1) and opt(2) then
                    table.insert(list, { key = OX.Lower(p[1]), file = p[2], name = opt(3) or "VALKYRIE", sub = opt(4) or "",
                        icon = opt(5), preview = opt(6), recolor = false,
                        desc = (opt(3) or "Valkyrie") .. " - OX custom skin." })
                end
            end
        end
        f:close()
    end
    return list
end
-- Pre-read the Valk model files in menus (2026-12-09 freeze fix): one file per 100 ms tick, never in a match,
-- so a spawn finds everything already in OxmCache. Owner PC (dev) and PCs that show someone's Valk (players.txt
-- "| valk") warm every profile; other PCs skip it (no memory spent).
-- 2026-12-09 OFF: it read a 10-30 ms file every 100 ms (142 files) - stutter in the home screen, and in the
-- practice range where MyPawn() is nil. Spawns read through OxmCache on demand instead.
local WarmQueue, WarmDone, WarmT0 = nil, true, 0
OX.GameLoop(100, function()
    if WarmDone or MyPawn() then return end
    if not WarmQueue then
        local want = DEV
        if not want then
            local pf = io.open(MOD_DIR .. "players.txt", "r")
            if pf then
                for line in pf:lines() do if line:match("^[^#]*|%s*valk") then want = true end end
                pf:close()
            end
        end
        if not want then WarmDone = true return end
        WarmQueue, WarmT0 = {}, os.clock()
        local seen = {}
        for _, prof in ipairs(Profiles()) do
            for _, file in ipairs({ prof.file, prof.preview }) do
                if file and not seen[file] then
                    seen[file] = true
                    local st = ReadModelSettings(file)
                    if st then
                        table.insert(WarmQueue, { st.model, st })
                        for _, pc in ipairs(st.parts or {}) do table.insert(WarmQueue, { pc.model, pc }) end
                    end
                end
            end
        end
        Log("warm: pre-reading " .. #WarmQueue .. " Valk model files in the background")
    end
    local job = table.remove(WarmQueue, 1)
    if job then pcall(LoadOxm, job[1], job[2])
    else WarmDone = true; Log(string.format("warm: done (%.1f s, %d files cached)", os.clock() - WarmT0, OxmCacheN)) end
end)
local function ProfileFor(name, list, actor)
    for _, p in ipairs(list) do
        if (actor and IsSlotActor(name, p.key)) or (not actor and IsSlotName(name, p.key)) then return p end
    end
    return nil
end
-- OWN SKINS (2026-12-17, owner: "I'm not doing any more skin covering"). An own skin is no longer tied to a game skin: it goes over
-- whatever is equipped, and no locker item is renamed any more. own_skins.txt says who owns which: <player> | <id> | <name> | <subtitle>
-- | <picture>. The OX SKINS panel in the locker (LeaderboardUI) writes the choice into my_skin.txt: an id, or "off" for the game's skin.
-- Nothing chosen = the first own skin. Friends' games assume the same, and are told in the lobby chat (!oxskin) when it is another one.
PICK = { dev = DEV == true, posed = {}, others = {}, skins = {}, hid = {}, orig = {}, me = "" }
function PICK.Own(name)
    if not PICK.list then
        PICK.list = {}
        local f = io.open(MOD_DIR .. "own_skins.txt", "r")
        if f then
            for line in f:lines() do
                local who, id = line:match("^%s*([^#|][^|]-)%s*|%s*([%w_]+)%s*|")
                if who then
                    who = OX.Lower(who)
                    PICK.list[who] = PICK.list[who] or {}
                    table.insert(PICK.list[who], OX.Lower(id))
                end
            end
            f:close()
        end
    end
    return PICK.list[OX.Lower(name or "")]
end
function PICK.Read()
    local now = os.clock()
    if now >= (PICK.next or 0) then
        PICK.next = now + 1
        local f = io.open(MOD_DIR .. "my_skin.txt", "r")
        PICK.mine = f and OX.Lower(OX.Trim(f:read("*l") or "")) or ""
        if f then f:close() end
    end
    return PICK.mine
end
-- the owner's PC (dev.txt) may also try on the others' skins (2026-12-17, owner: "I can't see their skins in my locker").
-- Only on this PC: friends are never told about a skin that isn't the owner's own (see PICK.Tell).
function PICK.Any()
    PICK.Own("")
    local all = {}
    for _, ids in pairs(PICK.list) do for _, id in ipairs(ids) do all[#all + 1] = id end end
    return all
end
function PICK.Id(name, isMe)                        -- what this player wears: an own skin's id, "off", or nil (has no own skin)
    local own = PICK.Own(name)
    if not own then return nil end
    local want = isMe and PICK.Read() or PICK.others[OX.Lower(name)]
    if want == "off" then return "off" end
    for _, id in ipairs(own) do if id == want then return id end end
    if isMe and PICK.dev then for _, id in ipairs(PICK.Any()) do if id == want then return id end end end
    return own[1]
end
-- 2026-12-17 (owner: a launcher switch "Show other players' skins"): OXSkins\others.txt "off" = only your own look is put on.
-- Read at most every 5 s. Looks already on stay until the next match.
function PICK.OthersOff()
    if os.clock() >= (PICK.othersAt or 0) then
        PICK.othersAt = os.clock() + 5
        local f = io.open(MOD_DIR .. "others.txt", "r")
        local t = f and (f:read("*l") or "") or ""
        if f then f:close() end
        local off = t:lower():match("^%s*off") ~= nil
        if off ~= PICK.othersOff then Log("players: other players' looks " .. (off and "OFF (launcher switch)" or "on")) end
        PICK.othersOff = off
    end
    return PICK.othersOff
end
function PICK.Looks(name, entries, isMe)            -- the players.txt lines that count for this player right now
    if not isMe and PICK.OthersOff() then return nil end
    local id = PICK.Id(name, isMe)
    if not id then return entries end
    if id ~= "off" then return { { preset = (id:gsub("%d+$", "")), opts = {} } } end
    local rest = {}
    for _, e in ipairs(entries or {}) do
        local own = false
        for _, o in ipairs(PICK.Own(name)) do if (o:gsub("%d+$", "")) == e.preset then own = true end end
        if not own then rest[#rest + 1] = e end
    end
    return #rest > 0 and rest or nil
end
function PICK.Valk(name, isMe, profiles)            -- valk = the first profile, valk2 = the second
    local id = PICK.Id(name, isMe)
    local n = id and id:match("^valk(%d*)$")
    return n and profiles[tonumber(n) or 1] or nil
end
function PICK.InLocker() return os.clock() - (tonumber(OX.ShGet("OX_LOCKER") or "") or -99) <= 4 end
-- 2026-12-25: a click on Plaiz / Kup / Dubl took up to 7.5 s to show (one kind of preview per 1.5 s, five kinds). While the locker is
-- open every second look goes to the kind my character was last found on, and the looks come twice a second.
function PICK.NextClass(n, inLocker)
    if inLocker and PICK.hot and not PICK.hotTurn then PICK.hotTurn = true return PICK.hot end
    PICK.hotTurn = nil
    PICK.classAt = ((PICK.classAt or 0) % n) + 1
    return PICK.classAt
end
function PICK.IsMe(ps) return OX.Addr(ps) ~= 0 and OX.Addr(ps) == OX.Addr(OX.LocalPS()) end
function PICK.HasModel(preset)
    local f = io.open(MOD_DIR .. "models_" .. preset .. ".txt", "r")
    if f then f:close() end
    return f ~= nil
end
-- 2026-12-25 (owner: "actually make my skins their own skin and not a locker recolor"): a look whose model list says hidebody = 1 is
-- a whole character. The game's skin under it is only hidden, never recoloured, so it no longer matters which skin is equipped or
-- whether its materials could be changed. Only the guns still take the look's colours. (Dubl has no hidebody: stays a recolor.)
function PICK.FullModel(preset)
    local f = io.open(MOD_DIR .. "models_" .. preset .. ".txt", "r")
    if not f then return false end
    local full = false
    for line in f:lines() do if line:match("^%s*hidebody%s*=%s*1") then full = true break end end
    f:close()
    return full
end
function PICK.GunsOnly(targets)                     -- everything but the character's own skin and body
    local out = {}
    for _, x in ipairs(targets) do
        local cn = OX.ClassName(x.actor)
        if not cn:find("^SkinBP_") and not cn:find("Character", 1, true) then out[#out + 1] = x end
    end
    return out
end
-- 2026-12-20 owner: "set that option to change the 3rd person angle... in the settings, and the bind for it". One place
-- that moves the camera to a shoulder; used by !tpside, the swap key (tpside.txt line 2, default N) and the launcher.
function TPSetSide(side, say)
    TPSide = side
    local key = TPSideKey or "N"
    local f = io.open(MOD_DIR .. "tpside.txt", "w"); if f then f:write((side < 0 and "left" or "right") .. "\n" .. key .. "\n"); f:close() end
    if TPPlay then
        pcall(function() TPPlay.pc.PlayerCameraManager.FreeCamOffset = { X = 0, Y = TP_SHOULDER * TPSide, Z = 0 } end)
        TPPlay.side, TPPlay.sideSet, TPPlay.shoulder, TPPlay.wantS = TP_SHOULDER * TPSide, TP_SHOULDER * TPSide, TPSide, nil
    end
    local msg = "Third person camera: " .. (side < 0 and "left" or "right") .. " shoulder"
    if say then OX.Say(msg, Log) else Log(msg) end
end
function PICK.Hear(msg, sender, isLocal)
    -- 2026-12-20 comp rule from the host (OXComp !tpban): "!oxtp off" = no F6 for this match, "!oxtp on" = allowed
    local tpr = OX.Lower(msg):match("^!oxtp%s+(%a+)")
    if tpr == "off" or tpr == "on" then
        local gs = OX.GetGameState()
        TPBan = (tpr == "off") and (gs and OX.Addr(gs) or 1) or nil
        if TPBan and TPPlay then TPPlayOff("comp rule"); OX.Say("Third person is off in this comp match (host rule).", Log)
        elseif TPBan then Log("comp rule: third person is off for this match") else Log("comp rule: third person allowed again") end
        return
    end
    local fv = isLocal and OX.Lower(msg):match("^!fov%s+(%d+)")
    if fv then
        fv = math.max(50, math.min(130, tonumber(fv)))
        local f = io.open(MOD_DIR .. "tpfov.txt", "w")
        if f then f:write(fv .. "\n"); f:close() end
        if TPPlay then pcall(TPFovApply, TPPlay, true) end
        OX.Say("Third-person field of view: " .. fv, Log)
        return
    end
    local tw = isLocal and OX.Lower(msg):match("^!tpwall%s+(%a+)")
    if tw == "off" or tw == "on" then
        TPWallOff = (tw == "off")
        local f = io.open(MOD_DIR .. "tpwall.txt", "w"); if f then f:write(tw .. "\n"); f:close() end
        if TPWallOff and TPPlay then
            pcall(function() TPPlay.pc.PlayerCameraManager.FreeCamOffset = { X = 0, Y = TP_SHOULDER * TPSide, Z = 0 } end)
            TPPlay.side, TPPlay.sideSet, TPPlay.shoulder, TPPlay.wantS = TP_SHOULDER * TPSide, TP_SHOULDER * TPSide, TPSide, nil
        end
        OX.Say("Third person wall camera: " .. (TPWallOff and "OFF (camera stays on your shoulder)" or "ON (camera dodges walls)"), Log)
        return
    end
    local sd = isLocal and OX.Lower(msg):match("^!tpside%s+(%a+)")
    if sd == "left" or sd == "right" then TPSetSide((sd == "left") and -1 or 1, true) return end
    local rc = isLocal and OX.Lower(msg):match("^!tprec%s+(%a+)")
    if rc == "off" or rc == "on" then
        TPRecOn = (rc == "on")
        OX.Say("Portal crossing recorder: " .. (TPRecOn and "ON (writes to the log)" or "OFF"), Log)
        return
    end
    local ta = isLocal and OX.Lower(msg):match("^!tpaim%s+(%a+)")
    if ta == "off" or ta == "on" then
        TPAimOff = (ta == "off")
        OX.Say("Third person crosshair aim: " .. (TPAimOff and "OFF (old aim, test)" or "ON"), Log)
        return
    end
    local lv = isLocal and OX.Lower(msg):match("^!tplevel%s+(%a+)")
    if lv == "off" or lv == "on" then
        TPLevelOff = (lv == "off")
        OX.Say("Third person stand-up after portals: " .. (TPLevelOff and "OFF (test)" or "ON"), Log)
        return
    end
    if OX.SkinName then sender = OX.SkinName(sender) end
    local id = OX.Lower(msg):match("^!oxskin%s+([%w_]+)$")
    if not id or isLocal or not PICK.Own(sender) then return end
    PICK.others[OX.Lower(sender)] = id
    Log("skins: " .. sender .. " wears " .. id)
end
function PICK.Say(text)                             -- into the lobby channel, then back to the channel that was on
    local function channel() local n = ""; pcall(function() n = OX.Str(OX.PDS().TextChatVM.OutgoingChannelVM.ChannelTag.TagName) end) return n end
    -- 2026-12-25 (Plaiz's logs 12-20 + 12-23: a 55-64 ms freeze every 30 s all match): finding the chat box walks over every object
    -- in the game. The box is kept while it is still on screen, and PICK.Tell stops after 3 failed tries.
    local best, top = PICK.box, -1
    if not (OX.Valid(best) and OX.Call(best, "IsInViewport") == true) then
        best = nil
        for _, w in ipairs(OX.FindAll({ "WBP_TextChat_C" })) do
            local score = (OX.Call(w, "IsVisible") == true and 2 or 0) + (OX.Call(w, "IsInViewport") == true and 1 or 0)
            if score > top then best, top = w, score end
        end
        PICK.box = best
    end
    if not best then return false end
    local was, sent = channel(), false
    pcall(function()
        -- 2026-12-25: a match has no "Lobby" channel (HostTools found that on 12-20), so this never sent anything in a match.
        -- The first channel that isn't team/squad/party chat, the same rule as BRX.Ask in HostTools.
        local function shared(c) c = OX.Lower(c) return c ~= "" and not c:find("team", 1, true) and not c:find("squad", 1, true) and not c:find("party", 1, true) end
        for _ = 1, 6 do if shared(channel()) then break end best:CycleChatChannel() end
        if shared(channel()) then best:SendMessage(FText(text)); sent = true end
        if was ~= "" then for _ = 1, 6 do if channel() == was then break end best:CycleChatChannel() end end
    end)
    return sent
end
function PICK.Tell()                                -- only when it isn't the first own skin; again when somebody joins (at most every 30 s)
    local ps = OX.LocalPS()
    if not OX.InMatch() or not OX.Valid(ps) then PICK.told = nil return end
    local own, id = PICK.Own(OX.PSName(ps)), PICK.Id(OX.PSName(ps), true)
    if not own then return end
    local people = 0
    for _, p in ipairs(OX.PlayerStates()) do if not OX.PSIsBot(p) then people = people + 1 end end
    local now, w = os.clock(), OX.Addr(OX.GetGameState())
    local t = PICK.told
    if not t or t.w ~= w then t = { w = w, at = now - 22, n = 0, id = own[1] }; PICK.told = t end
    local mine = id == "off"
    for _, o in ipairs(own) do if o == id then mine = true end end
    if not mine then return end                     -- someone else's skin, tried on: friends keep seeing the owner's own
    if now - t.at < 30 or people < 2 or (t.id == id and (id == own[1] or people <= t.n)) then return end
    if t.failId ~= id or people > (t.failN or 0) then t.fails, t.failId, t.failN = 0, id, people end   -- new skin or somebody joined: try again
    if t.fails >= 3 then return end
    t.at = now
    if PICK.Say("!oxskin " .. id) then t.n, t.id, t.fails = people, id, 0
    else
        t.fails = t.fails + 1
        PICK.box = nil
        if t.fails == 3 then Log("skin choice: couldn't be sent through the chat 3 times, not trying again until somebody joins") end
    end
end
function PICK.Mine(pa)                              -- a menu character: is it mine, or a party member's?
    local cn = OX.ClassName(pa)
    if cn:find("CosmeticWrapper_Party", 1, true) then return false end      -- can't be tied to a player; the character inside it can
    if not cn:find("PartyPlayer", 1, true) then return true end             -- locker and store previews are always mine
    local yes = false
    pcall(function()
        local vm = pa.PortalWarsUIPartyPlayerLoadoutCosmeticPreview.PreviewedPartyPlayerVM
        if OX.Valid(vm) then yes = OX.Call(vm, "IsLocalPlayer") == true or OX.Bool(OX.Prop(OX.Prop(vm, "PlayerVM"), "bIsLocalPlayer")) end
    end)
    return yes
end
-- 2026-12-17 (owner: "her pose, it's off of a skin inside the game"): the locker picks a stance per game skin. With an own skin on it
-- is always the same one, the locker's own female idle. Only the variables of the menu's animation are changed, and put back after.
PICK.POSE = { "CustomPoseAnimation", "CharacterAnimation", "ChosenIdleAnim" }
function PICK.Stance(mesh)
    local an = OX.Call(mesh, "GetAnimInstance")
    if not OX.Valid(an) then return end
    local a, cn = OX.Addr(an), OX.ClassName(an)
    if not cn:find("ABP_Menu_Locker", 1, true) then
        if PICK.poseSaid ~= cn then PICK.poseSaid = cn; Log("pose: the preview moves with " .. cn .. ", left alone") end
        return
    end
    local want = nil
    OX.EachObj(OX.Prop(an, "FemaleIdleAnimcollection"), function(o) if not want and OX.Valid(o) then want = o end end)
    if not want then return end
    local had = PICK.posed[a] or { an = an }
    for _, k in ipairs(PICK.POSE) do
        local now = OX.Prop(an, k)
        if OX.Valid(now) and OX.Addr(now) ~= OX.Addr(want) and pcall(function() an[k] = want end) then
            had[k] = now
            Log("pose: " .. k .. " was " .. OX.Str(OX.Call(now, "GetFName")) .. ", now " .. OX.Str(OX.Call(want, "GetFName")))
        end
    end
    PICK.posed[a] = had
end
function PICK.Unpose()
    for _, had in pairs(PICK.posed) do
        if OX.Valid(had.an) then for _, k in ipairs(PICK.POSE) do if OX.Valid(had[k]) then pcall(function() had.an[k] = had[k] end) end end end
    end
    PICK.posed = {}
end
-- END PICK

-- true/false + the worn skin actor's class + its profile; nil class = the skin hasn't loaded yet
local function WearingSlot()
    local list = Profiles()
    if list[1].key == "any" then return true, "any", list[1] end
    -- "_TP_.*C$": styles are their own classes, e.g. SkinBP_SBK_Fray_TP_Platinum_01_C (2026-12-05)
    for _, x in ipairs(Targets()) do
        local cn = OX.ClassName(x.actor)
        if cn:find("^SkinBP_") and cn:find("_TP_.*C$") then
            -- 2026-12-18 (owner: Valk missing in a match, log "Valk is on the CocoChaos slot, nothing to do"): right after a
            -- spawn the player state can still have no name, so the own-skin pick wasn't found. Fall back to the menu name.
            local nm = OX.PSName(OX.LocalPS())
            if nm == "" or OX.Lower(nm) == "player" then nm = PICK.me or "" end
            if nm == "" then return false, cn, nil, true end           -- name unknown yet: try again, don't give up
            local p = PICK.Valk(nm, true, list)
            return p ~= nil, cn, p
        end
    end
    return false, nil
end

-- No object scans in menus (API_FINDINGS: FindAllOf walks every object; ForEachUObject froze the menu).
-- Classes are looked up once (StaticFindObject, retried at most every 30 s), then the engine's own
-- iterators are used: WidgetBlueprintLibrary:GetAllWidgetsOfClass for the tiles,
-- GameplayStatics:GetAllActorsOfClass for the locker's 3D preview.
local PREVIEW_CLS = {
    "/Game/CosmeticPreviews/BP_DefaultCharacterCosmeticPreview_Locker.BP_DefaultCharacterCosmeticPreview_Locker_C",
    "/Game/CosmeticPreviews/BP_DefaultCharacterCosmeticPreview_Default.BP_DefaultCharacterCosmeticPreview_Default_C",
    "/Game/CosmeticPreviews/BP_DefaultSkeletalCosmeticPreview.BP_DefaultSkeletalCosmeticPreview_C",
    "/Game/CosmeticPreviews/BP_CosmeticWrapper_Default.BP_CosmeticWrapper_Default_C",
    "/Game/CosmeticPreviews/BP_PartyPlayerLoadoutCharacterWithPrimaryPreview.BP_PartyPlayerLoadoutCharacterWithPrimaryPreview_C",
    "/Game/CosmeticPreviews/Party/BP_CosmeticWrapper_Party.BP_CosmeticWrapper_Party_C",
}
local Found, FoundTry = {}, {}
local function Cached(path)
    if OX.Valid(Found[path]) then return Found[path] end
    if FoundTry[path] and os.clock() - FoundTry[path] < 30 then return nil end
    FoundTry[path] = os.clock()
    local o
    pcall(function() o = StaticFindObject(path) end)
    if OX.Valid(o) then Found[path] = o end
    return OX.Valid(o) and o or nil
end

-- the locker's 3D character: build Valk on it while her slot is previewed (pieces live on the preview's
-- skin actor; when the game swaps the skin it destroys that actor and our pieces with it)
local PreviewBuilt, PreviewDiag = {}, false
local PreviewGen = {}   -- actor address -> the running staged build (a newer one cancels it)
local PreviewNoSee = {} -- actor address -> true: pieces built on it are hidden from their owner (our own pawn)
SPEC = { bodies = {}, arms = {} }      -- spectating (2026-12-17): other players' model pieces, see the loop after the players loop
local function BuildPreviewOn(skin, mesh, prof)
    local file = prof.preview or prof.file
    local s = ReadModelSettings(file)
    local cls = StaticFindObject("/Script/ProceduralMeshComponent.ProceduralMeshComponent")
    if not s or not OX.Valid(cls) then return end
    -- a live mod reload forgets PreviewAddr: clear our earlier pieces on this actor before building again
    pcall(function()
        for _, c in ipairs(OurPieces(skin)) do
            if OX.Valid(c) then pcall(function() c:K2_DestroyComponent(c) end) end
        end
    end)
    -- 2026-12-09 FREEZE FIX (Plaiz: 21 pieces, 265k tris = 3.6 s in one frame). One piece per frame instead:
    -- each step reads + builds a single piece (cached after the first time), then hands the frame back.
    -- The old body stays visible until the last piece is on. A newer build on the same actor cancels this one.
    local addr = OX.Addr(skin)
    local gen = {}
    PreviewGen[addr] = gen
    local pieces = { s }
    for _, p in ipairs(s.parts or {}) do table.insert(pieces, p) end
    local t0, n, idx, worst, kept = os.clock(), 0, 0, 0, {}
    local readT, buildT, slowD, slowWhat = 0, 0, 0, "-"
    local shown = false
    local pending = {}      -- a big piece's remaining mesh sections, one per frame (2026-12-10)
    local step
    local frameAt = 0
    local function again()          -- same frame while there is time left, else the next one
        if os.clock() - frameAt < BUILD_BUDGET then return step() end
        OX.Later(1, function() frameAt = os.clock(); step() end)
    end
    step = function()
        if PreviewGen[addr] ~= gen or not OX.Valid(skin) or not OX.Valid(mesh) then BUILDQ.Done(gen) return end
        if not BUILDQ.Turn(gen) then OX.Later(1, function() frameAt = os.clock(); step() end) return end
        if #pending > 0 then
            local t1 = os.clock()
            local job = table.remove(pending, 1)
            pcall(job)
            local d = os.clock() - t1
            worst = math.max(worst, d); buildT = buildT + d
            if d > slowD then slowD, slowWhat = d, "section of " .. tostring((pieces[idx] or {}).model) end
            return again()
        end
        local nx = pieces[idx + 1]
        if nx and nx.model and not nx.fpcopy and OXM.Need(nx.model, nx) then
            local t1 = os.clock()
            local okp = pcall(OXM.Parse, nx.model, nx, 0.004)
            if not okp then OXM.failed[BAKE.Key(nx.model, nx)] = "read error" end
            local d = os.clock() - t1
            worst = math.max(worst, d); readT = readT + d
            return again()
        end
        local ng = nx and nx.model and not nx.fpcopy and OxmCache[BAKE.Key(nx.model, nx)]
        if ng and not ng.chunks and not ng.baked then
            local t1 = os.clock()
            pcall(OXM.SplitStep, ng)
            local d = os.clock() - t1
            worst = math.max(worst, d); readT = readT + d
            return again()
        end
        idx = idx + 1
        -- build with fresh lists, then forget them: the match code must never touch the preview's pieces
        local keep = { ModelComps, FPComps, AnimParts, HiddenBody, BodyReplaced, BodyHiddenByUs }
        ModelComps, FPComps, AnimParts, HiddenBody = {}, {}, {}, {}
        local t1 = os.clock()
        local p = pieces[idx]
        if p then
            local bone = (idx == 1) and (s.bone ~= "auto" and s.bone or "Spine3") or p.bone
            if not p.fpcopy and OX.Call(mesh, "DoesSocketExist", FName(bone)) == true then
                local g = LoadOxm(p.model, p)
                if g then
                    local okb, extra = pcall(BuildPiece, mesh, skin, cls, p, bone, g)
                    if okb and type(extra) == "table" then for _, j in ipairs(extra) do table.insert(pending, j) end end
                    n = n + 1
                end
                for _, c in ipairs(ModelComps) do table.insert(kept, c) end
                if PreviewNoSee[addr] then
                    for _, c in ipairs(ModelComps) do if OX.Valid(c) then pcall(function() c:SetOwnerNoSee(true) end) end end
                end
            end
        end
        if not p and not shown then shown = true; ShowPieces(kept); SPEC.bodies[addr] = { mesh = mesh, comps = kept } end
        if not p and s.hidebody then
            -- the masked clear material drew the old body BLACK in the locker: switch it off outright (bones keep animating).
            -- 2026-12-09 in a MATCH (players.txt looks on pawns) that switch-off also lost the third-person gun and
            -- broke reload / weapon swap for the owner: in a match use the invisible-material path instead.
            if MyPawn() then pcall(function() HideBody(skin) end)
            else pcall(function() HideBody(skin, true) end); PICK.hid[addr] = HiddenBody end
        end
        local d = os.clock() - t1
        worst = math.max(worst, d); buildT = buildT + d
        if d > slowD then slowD, slowWhat = d, tostring(p and p.model or "finish") end
        ModelComps, FPComps, AnimParts, HiddenBody, BodyReplaced, BodyHiddenByUs = keep[1], keep[2], keep[3], keep[4], keep[5], keep[6]
        if p then return again()
        else
            BUILDQ.Done(gen)
            if PreviewGen[addr] == gen then PreviewGen[addr] = nil end
            OX.ShSet("OX_SKIN_ON", string.format("%.2f", os.clock()))          -- the panel's "PUTTING IT ON" ends
            Log(string.format("locker: %s shown on the preview from %s (%d pieces over %.1f s, longest frame %.0f ms)",
                prof.name, file, n, os.clock() - t0, worst * 1000))
            Log(string.format("build: %s - reading %.0f ms, building %.0f ms, slowest step %.0f ms (%s)%s",
                prof.name, readT * 1000, buildT * 1000, slowD * 1000, slowWhat, MyPawn() and " | in a match" or " | menu"))
        end
    end
    step()
end

-- OXSkins\looks.txt (2026-12-05): "text in skin name | preset" per line. When the worn skin (not Valk's
-- slot) contains that text, the preset goes on at every spawn. First one: "fray | maps" = Platinum Fray
-- covered in the 5 Splitgate maps (skins\maps.png from art/map_skin/make_map_skin.py), chrome off.
local LookInspected = {}
local function LookFor(worn)
    local f = io.open(MOD_DIR .. "looks.txt", "r")
    if not f then return nil end
    local low, found = OX.Lower(worn or ""), nil
    for line in f:lines() do
        local key, preset = line:match("^%s*([^#|]-)%s*|%s*(%S+)")
        if key and key ~= "" and not found and low:find(OX.Lower(key), 1, true) then found = preset end
    end
    f:close()
    return found
end

-- 2026-12-05 user: "in the locker he looks the same". The locker preview skin gets its looks.txt preset too.
-- Originals is swapped out so a later Revert never touches the preview (the menu destroys it).
local PreviewLooked = {}
local function PreviewLook(skin)
    local cn = OX.ClassName(skin)
    local key = tostring(OX.Addr(skin)) .. cn
    if PreviewLooked[key] then return end
    local look = LookFor(cn)
    if not look then return end
    PreviewLooked[key] = true
    local t = {}
    for _, c in ipairs(MeshComponents(skin)) do table.insert(t, { actor = skin, comp = c }) end
    local keep = Originals
    Originals = {}
    Apply(look, t)
    local n = #Originals
    Originals = keep
    if n == 0 then PreviewLooked[key] = nil end            -- not loaded yet: try again next pass
    Log("locker: '" .. look .. "' on preview " .. cn .. " (" .. n .. " slots)")
end

local function PreviewValk(list, pc, paths)
    local gsl = Cached("/Script/Engine.Default__GameplayStatics")
    if not gsl then return end
    local cands, diag = {}, {}
    local function consider(x, from, mine, pa)
        local cn = OX.ClassName(x)
        if not (cn:find("^SkinBP_") and cn:find("_TP_.*C$")) then return end
        pcall(PreviewLook, x)
        for _, c in ipairs(MeshComponents(x)) do
            if OX.ClassName(c):find("SkeletalMesh") then
                local seen = OX.Call(c, "WasRecentlyRendered", 0.5) == true
                table.insert(cands, { skin = x, mesh = c, seen = seen, prof = mine and PICK.Valk(PICK.me, true, list) or nil, locker = not from:find("Party", 1, true), root = OX.Prop(pa, "SkeletalRoot") })
                table.insert(diag, string.format("%s<-%s seen=%s mine=%s", cn, from, tostring(seen), tostring(mine)))
                return
            end
        end
    end
    for _, path in ipairs(paths) do
        local cls = Cached(path)
        if cls then
            local got = {}
            pcall(function() gsl:GetAllActorsOfClass(pc, cls, got) end)
            for _, pa in ipairs(List(got)) do
                local att = {}
                pcall(function() pa:GetAttachedActors(att, true, true) end)
                local mine = PICK.Mine(pa)
                for _, x in ipairs(List(att)) do consider(x, OX.ClassName(pa), mine, pa) end
            end
        end
    end
    if #diag > 0 then
        local key = table.concat(diag, " | ")
        if PreviewDiag ~= key then PreviewDiag = key; Log("locker: preview skins: " .. key) end
    end
    -- 2026-12-17 (owner's log: 5 s for a switch, the same skin built on 3 characters at once): only characters on screen get it.
    for _, c in ipairs(cands) do
        local a = OX.Addr(c.skin)
        -- the main menu's own character said "not on screen" every time (2026-12-17 log): it is the only one that is mine, build it
        if c.prof and (c.seen or not c.locker) and not PreviewBuilt[a] then
            PreviewBuilt[a] = true
            PICK.skins[a] = c.skin
            BuildPreviewOn(c.skin, c.mesh, c.prof)
        end
        if c.prof and c.locker and PreviewBuilt[a] and OX.Valid(c.root) then pcall(PICK.Stance, c.root) end   -- the skin only copies SkeletalRoot's pose
    end
end

function PICK.Clear()                               -- another choice in the locker: the character there goes back to the game's skin first
    PreviewGen = {}
    PICK.Unpose()
    for a, skin in pairs(PICK.skins) do
        if OX.Valid(skin) then
            for _, c in ipairs(OurPieces(skin)) do pcall(function() c:K2_DestroyComponent(c) end) end
            for _, h in ipairs(PICK.hid[a] or {}) do
                if OX.Valid(h.comp) then pcall(function() h.comp:SetVisibility(true, false); h.comp:SetForcedLOD(0) end) end
            end
            for _, o in ipairs(PICK.orig[a] or {}) do if OX.Valid(o.comp) then pcall(function() o.comp:SetMaterial(o.slot, o.material) end) end end
        end
    end
    PICK.skins, PICK.hid, PICK.orig, PICK.reset = {}, {}, {}, true
    PreviewBuilt, PreviewLooked = {}, {}
end
local function LockerPass()
    if MyPawn() or OX.InMatch() then                              -- menus only ("no pawn" also means dead in a match)
        PreviewBuilt, PreviewLooked, PICK.skins, PICK.hid, PICK.orig = {}, {}, {}, {}, {}
        PICK.posed = {}
        return
    end
    local id = PICK.Id(PICK.me, true)
    if not id then return end
    if PICK.shown ~= id then
        if PICK.shown then PICK.Clear() end
        PICK.shown = id
        if id == "off" then OX.ShSet("OX_SKIN_ON", string.format("%.2f", os.clock())) end
    end
    if not DEV then return end
    -- locker page open (LeaderboardUI says so): every kind of preview. Elsewhere: only the character on the main menu
    -- (2026-12-17, owner's screenshot: back from a match the menu showed the plain game skin).
    local pc = OX.LocalPC()
    if OX.Valid(pc) then PreviewValk(Profiles(), pc, PICK.InLocker() and PREVIEW_CLS or { PREVIEW_CLS[5] }) end
end
-- players.txt in menus (2026-12-08, user: "kup can't see his skin"): your own locker / lobby character
-- gets your players.txt preset too, for everyone (not just dev). Party previews of OTHER players are skipped
-- (their wrapper can't be tied to a name), so nobody else wears your look in your party screen.
-- players.txt line: <name> | <preset> [| <skins>]  (2026-12-09 user: "an option to make it the theme for all
-- skins or select skins"). No third column (or "all") = every skin; else a comma list of words found in the
-- worn skin's class name, e.g. "fray, rhinok" -> SkinBP_SBK_Fray_TP_Platinum_01_C matches "fray".
local function ParsePlayerLine(line)
    if line:match("^%s*#") then return nil end
    local name, preset, rest = line:match("^%s*([^|]-)%s*|%s*([^|%s]+)%s*(.*)$")
    if not name or name == "" then return nil end
    local skins, opts = nil, {}
    local list = rest and rest:match("^|%s*(.-)%s*$")
    if list and list:find("|", 1, true) then                    -- 4th column: options, e.g. "noguns"
        local o
        list, o = list:match("^(.-)%s*|%s*(.-)%s*$")
        for w in (o or ""):gmatch("[%w_]+") do opts[OX.Lower(w)] = true end
    end
    if list and list ~= "" and OX.Lower(list) ~= "all" then
        skins = {}
        for raw in list:gmatch("[^,]+") do
            local w = OX.Lower(OX.Trim(raw)):gsub("%s+", "")
            if w ~= "" then table.insert(skins, w) end
        end
        if #skins == 0 then skins = nil end
    end
    return OX.Lower(name), preset, skins, opts
end
local function SkinAllowed(skins, cn)
    if not skins then return true end
    local low = OX.Lower(cn or "")
    for _, w in ipairs(skins) do if low:find(w, 1, true) then return true end end
    return false
end
-- several lines per player are allowed (2026-12-09): the first whose skin list fits the worn skin wins,
-- e.g. "oxed | dubl | rhinok" then "oxed | valk" = dubl's look on Rhinok, Valk on the Valk skins.
local function PickLook(entries, cn)
    for _, e in ipairs(entries or {}) do if SkinAllowed(e.skins, cn) then return e end end
    return nil
end
-- a look can bring its own 3D pieces: OXSkins\models_<preset>.txt (same format as models.txt), built on the
-- skin actor like the locker preview (e.g. dubl's black X badge on the back)
-- 2026-12-17 (owner: "Plaiz's skin shows in 3rd person but not his hands"): a look's own model only went on the
-- third-person body; first-person hands were built for the Valk only. When the look is on MY character, its fp=1
-- pieces go on my first-person arms too (same TryFirstPerson as the Valk; once per life).
function LookHands(skin, file)
    local me = MyPawn()
    if not me or (FPSettings and FPSettings ~= LookFP) then return end   -- the Valk path already owns the hands
    if LookFPPawn == OX.Addr(me) then return end            -- once per life: the look is put on again and again
    local own = OX.Call(skin, "GetOwner")
    if not (OX.Valid(own) and OX.Addr(own) == OX.Addr(me)) then
        own = OX.Call(skin, "GetAttachParentActor")
        if not (OX.Valid(own) and OX.Addr(own) == OX.Addr(me)) then return end
    end
    local st = ReadModelSettings(file)
    local cls = StaticFindObject("/Script/ProceduralMeshComponent.ProceduralMeshComponent")
    if not st or not OX.Valid(cls) then return end
    local any = false
    for _, pc in ipairs(st.parts or {}) do if pc.fp then any = true end end
    if not any then return end
    FPSettings, FPCls, FPActorAddr, FPBuiltFor = st, cls, nil, 0
    FPPawnAddr, LookFP, LookFPPawn = OX.Addr(me), st, OX.Addr(me)
    Log("model: " .. file .. " is on me - its hands go on the first-person arms")
    pcall(TryFirstPerson)
end
local function LookModel(skin, preset)
    local file = "models_" .. preset .. ".txt"
    local chk = io.open(MOD_DIR .. file, "r")
    if not chk then
        -- no 3D pieces for this look (any more): clear old ones, e.g. a floating badge from an earlier version
        for _, c in ipairs(OurPieces(skin)) do pcall(function() c:K2_DestroyComponent(c) end) end
        return
    end
    chk:close()
    for _, c in ipairs(MeshComponents(skin)) do
        if OX.ClassName(c):find("SkeletalMesh") then
            pcall(BuildPreviewOn, skin, c, { file = file, name = preset })
            pcall(LookHands, skin, file)
            return
        end
    end
end
local MenuStyled, MenuMeLogged = {}, nil
local MenuPassIdx = 0
-- 2026-12-17 (owner: "Plaiz says he doesn't see anything", no logs): a friend's menus only knew their name from
-- MatchReporter\me.txt, written during a match. Without it: no own skin in menus and no OX SKINS panel. The menu's own
-- party card of the local player has the real name: read it (every 5 s at most, until known) and save me.txt if missing.
function PICK.MenuName(pc, gsl)
    if os.clock() < (PICK.nameAt or 0) then return nil end
    PICK.nameAt = os.clock() + 5
    local cls = Cached(PREVIEW_CLS[5])
    if not OX.Valid(pc) or not gsl or not cls then return nil end
    local got, name = {}, nil
    pcall(function() gsl:GetAllActorsOfClass(pc, cls, got) end)
    for _, pa in ipairs(List(got)) do
        pcall(function()
            local vm = pa.PortalWarsUIPartyPlayerLoadoutCosmeticPreview.PreviewedPartyPlayerVM
            local pvm = OX.Valid(vm) and OX.Prop(vm, "PlayerVM") or nil
            if OX.Valid(pvm) and (OX.Call(vm, "IsLocalPlayer") == true or OX.Bool(OX.Prop(pvm, "bIsLocalPlayer"))) then
                local n = OX.Trim(OX.Str(OX.Prop(pvm, "UserName")) or "")
                if n == "" then n = OX.Trim(OX.Str(OX.Prop(pvm, "PlatformUserName")) or "") end
                if n ~= "" and OX.Lower(n) ~= "player" then name = n end
            end
        end)
        if name then break end
    end
    if not name then return nil end
    local path = MOD_DIR .. "../MatchReporter/me.txt"
    local f = io.open(path, "r")
    local had = f and OX.Trim(f:read("*a") or "") or ""
    if f then f:close() end
    if had == "" or OX.Lower(had) == "player" then
        local w = io.open(path, "w")
        if w then w:write(name); w:close() end
    end
    Log("players: your name from the menu is '" .. name .. "'" .. ((had == "" or OX.Lower(had) == "player") and " (saved for the OX SKINS panel)" or ""))
    return OX.Lower(name)
end
local function PlayersMenuPass()
    if MyPawn() or OX.InMatch() then MenuStyled = {} return end  -- in a match (alive or dead) the players.txt loop handles it
    local pc0, gsl0 = OX.LocalPC(), Cached("/Script/Engine.Default__GameplayStatics")
    local f = io.open(MOD_DIR .. "players.txt", "r")
    if not f then return end
    local me = OX.Lower(OX.PSName(OX.LocalPS()) or "")
    if me == "" or me == "player" then                         -- menus show the placeholder "player": MatchReporter saves the real name in matches
        local mf = io.open(MOD_DIR .. "../MatchReporter/me.txt", "r")
        if mf then me = OX.Lower(OX.Trim(mf:read("*a") or "")); mf:close() end
    end
    if me == "" or me == "player" then me = PICK.MenuName(pc0, gsl0) or "" end
    PICK.me = me
    if PICK.reset then PICK.reset = nil; MenuStyled = {} end
    if me ~= MenuMeLogged then MenuMeLogged = me; Log("players: you are '" .. me .. "' (players.txt matches this name)") end
    local mine = {}
    for line in f:lines() do
        local name, pr, sk = ParsePlayerLine(line)
        if name and me ~= "" and name == me then table.insert(mine, { preset = pr, skins = sk }) end
    end
    f:close()
    mine = PICK.Looks(me, mine, true) or {}
    if #mine == 0 then return end
    local pc = OX.LocalPC()
    local gsl = Cached("/Script/Engine.Default__GameplayStatics")
    if not OX.Valid(pc) or not gsl then return end
    -- 2026-12-12 STUTTER (87-119 ms on every lobby entry): one preview class per pass instead of all five,
    -- and any slow step is logged so the expensive part is visible.
    MenuPassIdx = PICK.NextClass(#PREVIEW_CLS, PICK.InLocker())
    for _, path in ipairs({ PREVIEW_CLS[MenuPassIdx] }) do
        local tq = os.clock()
        local cls = (not path:find("_Party%.")) and Cached(path) or nil
        local tFind = os.clock() - tq
        if cls then
            local got = {}
            pcall(function() gsl:GetAllActorsOfClass(pc, cls, got) end)
            local tAll = os.clock() - tq - tFind
            if tFind + tAll > 0.02 then
                Log(string.format("menu pass: %s find %.0f ms, actors %.0f ms (%d)", path:match("([^/.]+)_C$") or path,
                    tFind * 1000, tAll * 1000, #List(got)))
            end
            for _, pa in ipairs(List(got)) do
                local att = {}
                pcall(function() pa:GetAttachedActors(att, true, true) end)
                for _, x in ipairs(PICK.Mine(pa) and List(att) or {}) do        -- never on a party member
                    local cn, a = OX.ClassName(x), OX.Addr(x)
                    local e = (a ~= 0 and not MenuStyled[a] and cn:find("^SkinBP_") and cn:find("_TP_.*C$")) and PickLook(mine, cn) or nil
                    local preset = e and e.preset
                    if preset == "valk" then MenuStyled[a] = true; preset = nil end   -- Valk previews are the locker pass's job
                    if preset then
                        local t = {}
                        for _, c in ipairs(MeshComponents(x)) do table.insert(t, { actor = x, comp = c }) end
                        local keep = Originals
                        Originals = {}
                        if not PICK.FullModel(preset) then pcall(Apply, preset, t) end
                        local n = #Originals
                        PICK.skins[a], PICK.orig[a] = x, Originals
                        Originals = keep
                        if n > 0 or PICK.HasModel(preset) then
                            MenuStyled[a] = true
                            if PICK.InLocker() then PICK.hot = MenuPassIdx end
                            LookModel(x, preset)
                            Log("players: '" .. preset .. "' on your menu character " .. cn .. " (" .. n .. " slots)")
                        end
                    end
                end
            end
        end
    end
end
OX.GameLoop(500, function()                          -- every 1.5 s; the locker's own character twice a second while it is open
    PICK.beat = ((PICK.beat or 0) + 1) % 3
    if PICK.beat == 0 or PICK.InLocker() then PlayersMenuPass() end
    if PICK.beat == 0 or PICK.InLocker() then LockerPass() end
end)


-- No-keys capture (2026-12-02: Ctrl+F10 never reached the game on the user's keyboard).
--   * once per game start: a few seconds after you spawn wearing a skin, capture it automatically
--     if export\ has no textures yet
--   * any time: create the file OXSkins\capture.now and the next check captures (the file is removed)
-- OXSkins\players.txt (2026-12-08): "<in-game name> | <preset>" per line, e.g. "kup | maps".
-- Every OX player's game puts that preset on that player's character, by name. Players without
-- OX still see the normal skin. Re-read every 3 s (cheap: one small file, PlayerArray, no scans).
-- Each character is styled once (up to 5 tries while its skin loads); dying characters are never
-- touched again (crash rule), the next life is a new pawn and gets styled fresh.
local PlayerLooks = {}
local function LoadPlayerLooks()
    local f = io.open(MOD_DIR .. "players.txt", "r")
    if not f then PlayerLooks = {} return end
    local t = {}
    for line in f:lines() do
        local name, preset, skins, opts = ParsePlayerLine(line)
        if name then t[name] = t[name] or {}; table.insert(t[name], { preset = preset, skins = skins, opts = opts or {} }) end
    end
    f:close()
    PlayerLooks = t
end
-- 2026-12-16 (157 ms hitch when a player with a look appeared): their pictures were read from disk at that moment. They are now
-- read while YOU have no body yet (loading, drop ship, dead), one per tick, as soon as that player is in the match.
PreWorld, PreDone, PrePresets = nil, {}, nil
OX.GameLoop(1000, function()
    if MyPawn() or not OX.InMatch() then return end
    local w = OX.Addr(OX.GetGameState())
    if PreWorld ~= w then PreWorld, PreDone, PrePresets = w, {}, LoadPresets(); LoadPlayerLooks() end
    for _, ps in ipairs(OX.PlayerStates()) do
        for _, e in ipairs(PICK.Looks(OX.PSName(ps), PlayerLooks[OX.Lower(OX.PSName(ps))], PICK.IsMe(ps)) or {}) do
            local files = { e.preset .. ".png" }
            for _, r in ipairs(PrePresets[e.preset] or {}) do
                local f = r.value:match("^png:(.+)$")
                if f and f ~= "auto" then table.insert(files, f) end
            end
            for _, f in ipairs(e.preset ~= "valk" and files or {}) do
                if not PreDone[f] then PreDone[f] = true; LoadPng(f) return end
            end
        end
    end
end)
local Styled, StyleTries, StyledCount = {}, {}, 0
-- weapons picked up after the look went on (2026-12-09: Deadbolt stayed normal): per styled pawn its look,
-- and every actor we already styled; new attached actors (guns) get the look too, every 3 s check
local StyledLook, StyledActors = {}, {}
-- 2026-12-11 (user: "sometimes the effect doesn't show up on the gun skin"): a gun was styled once when it
-- appeared and then marked done forever. When the game's own weapon skin loaded a moment later (or the gun's
-- materials weren't ready yet) it replaced ours and the gun stayed normal. Now each weapon mesh is checked for
-- 30 s after it appears: if none of its slots holds one of our OX_ materials, the look goes on again (5 tries).
local GunCheck = {}      -- mesh component address -> { tries, since }
local function HasOXMat(comp)
    local n = OX.Call(comp, "GetNumMaterials") or 0
    for i = 0, math.min(n, 32) - 1 do
        local m = OX.Call(comp, "GetMaterial", i)
        if OX.Valid(m) and OurMIDs[OX.Addr(m)] then return true end
    end
    return false
end
OX.GameLoop(3000, function()
    LoadPlayerLooks()
    if next(PlayerLooks) == nil then return end
    local gunBudget, gunT0 = 12, os.clock()          -- gun re-checks: at most 12 meshes / 3 ms per tick (no stutter)
    if StyledCount > 200 then Styled, StyleTries, StyledCount, StyledLook, StyledActors, GunCheck = {}, {}, 0, {}, {}, {}; StyledComps, OurMIDs = {}, {} end
    for _, ps in ipairs(OX.PlayerStates()) do
        local name = OX.PSName(ps)
        local isMe = PICK.IsMe(ps)
        local entries = PICK.Looks(name, PlayerLooks[OX.Lower(name)], isMe)
        local preset, skinActor, opts
        if entries then
            local pawn = OX.Prop(ps, "PawnPrivate")
            if OX.Valid(pawn) then
                local addr = OX.Addr(pawn)
                -- 2026-12-08 fix: the pawn's own meshes are placeholders and the real skin actor
                -- (SkinBP_..._TP_..._C) attaches seconds later. Styling before it exists "succeeded" on
                -- the placeholders and never touched the skin. Wait for the skin actor, then style it.
                local targets, skinLoaded = {}, false
                -- never touch a dying character (bTearOff = the game is tearing it down; touching it crashes)
                if addr ~= 0 and Styled[addr] and StyledLook[addr] and not OX.Bool(OX.Prop(pawn, "bTearOff")) then
                    local lk, fresh, now = StyledLook[addr], {}, os.clock()
                    for _, x in ipairs(Targets(pawn)) do
                        local a = OX.Addr(x.actor)
                        if a ~= 0 and a ~= addr and not OX.ClassName(x.actor):find("^SkinBP_") then
                            local ca = OX.Addr(x.comp)
                            local g = GunCheck[ca]
                            if not g then
                                g = { tries = 0, since = now }; GunCheck[ca] = g
                            end
                            -- new actor, or the game put its own skin back within 30 s
                            -- 2026-12-11 test: parts that never take our look (scope glass, ammo screen) were re-styled every
                            -- 3 s with the whole gun = 280-320 ms hitches. Only re-check a part that HAD our look and lost it.
                            local recheck = StyledActors[a] and StyledComps[ca] and g.tries < 5 and now - g.since < 30
                                and gunBudget > 0 and os.clock() - gunT0 < 0.003
                            if recheck then gunBudget = gunBudget - 1 end
                            if not StyledActors[a] or (recheck and OX.Valid(x.comp) and not HasOXMat(x.comp)) then
                                table.insert(fresh, x)
                            end
                        end
                    end
                    for _, x in ipairs(fresh) do
                        local g = GunCheck[OX.Addr(x.comp)]
                        if g then g.tries = g.tries + 1 end
                    end
                    if #fresh > 0 then
                        local keepOrig, keepBody = Originals, BodyReplaced
                        Originals, BodyReplaced = {}, false
                        pcall(Apply, lk, fresh)
                        Originals, BodyReplaced = keepOrig, keepBody
                        for _, x in ipairs(fresh) do
                            StyledActors[OX.Addr(x.actor)] = true
                        end
                    end
                end
                if addr ~= 0 and not Styled[addr] then
                    targets = Targets(pawn)
                    for _, x in ipairs(targets) do
                        local cn = OX.ClassName(x.actor)
                        if cn:find("^SkinBP_") and cn:find("_TP_.*C$") then
                            local e = PickLook(entries, cn)
                            if e then skinLoaded, preset, skinActor, opts = true, e.preset, x.actor, e.opts
                            else                                            -- not one of their themed skins: normal look
                                Styled[addr] = true; StyledCount = StyledCount + 1
                                Log("players: " .. name .. " wears " .. cn .. " - not in their skin list, normal look")
                            end
                            break
                        end
                    end
                end
                if skinLoaded and preset == "valk" then
                    -- 2026-12-08 user: "he doesn't see the valk skin". players.txt "<name> | valk": build the Valk
                    -- profile that player is wearing (Demo 1 on the slot skin, Demo 2 on Eve...) on their character
                    -- here, so everyone with OX sees the owner's Valk. Our own character is left to auto-apply.
                    if pawn ~= MyPawn() and OX.Addr(pawn) ~= OX.Addr(MyPawn() or pawn) then
                        local skin, mesh
                        for _, x in ipairs(targets) do
                            local cn = OX.ClassName(x.actor)
                            if cn:find("^SkinBP_") and cn:find("_TP_.*C$") and OX.ClassName(x.comp):find("SkeletalMesh") then
                                skin, mesh = x.actor, x.comp break
                            end
                        end
                        if skin then
                            local cn = OX.ClassName(skin)
                            local prof = PICK.Valk(name, false, Profiles()) or ProfileFor(cn, Profiles(), true)
                            Styled[addr] = true; StyledCount = StyledCount + 1
                            if prof then
                                pcall(BuildPreviewOn, skin, mesh, { file = prof.file, name = prof.name })
                                -- the pawn's grey base mannequin showed through hidden bodies: switch it off (bones keep animating)
                                for _, c in ipairs(MeshComponents(pawn)) do
                                    if OX.ClassName(c):find("SkeletalMesh") then
                                        pcall(function() c.VisibilityBasedAnimTickOption = 0 end)
                                        pcall(function() c:SetVisibility(false, false) end)
                                    end
                                end
                                Log("players: " .. prof.name .. " on " .. name .. " (" .. cn .. ")")
                            else
                                Log("players: " .. name .. " wears " .. cn .. " - not a Valk skin, normal look")
                            end
                        end
                    else
                        Styled[addr] = true
                    end
                elseif skinLoaded then                    -- no try limit (2026-12-08 user: "remove any limiters")
                    StyleTries[addr] = (StyleTries[addr] or 0) + 1
                    if opts and opts.noguns then                -- "noguns": only the character, weapons keep their look
                        local only = {}
                        for _, x in ipairs(targets) do if OX.ClassName(x.actor):find("^SkinBP_") then table.insert(only, x) end end
                        targets = only
                    end
                    local full = PICK.FullModel(preset)
                    if full then targets = PICK.GunsOnly(targets) end
                    local keepOrig, keepBody = Originals, BodyReplaced
                    Originals, BodyReplaced = {}, false     -- our own Valk body swap must not skip their skin
                    if #targets > 0 then pcall(Apply, preset, targets) end
                    local n = #Originals
                    Originals, BodyReplaced = keepOrig, keepBody
                    if n > 0 or full or (StyleTries[addr] >= 4 and PICK.HasModel(preset)) then
                        Styled[addr] = true; StyledCount = StyledCount + 1
                        for _, x in ipairs(targets) do StyledActors[OX.Addr(x.actor)] = true end
                        if not (opts and opts.noguns) then StyledLook[addr] = preset end
                        if skinActor then
                            -- our own: others see the pieces, we don't (set before the staged build starts)
                            PreviewNoSee[OX.Addr(skinActor)] = (OX.Addr(pawn) == OX.Addr(MyPawn() or pawn) and MyPawn()) and true or nil
                            -- 2026-12-12: the look's textures load in this frame; building the first model piece in the
                            -- same frame made a 95-101 ms hitch when dubl first appeared. Start the models next frame.
                            local own = OX.Addr(pawn) == OX.Addr(MyPawn() or pawn) and MyPawn() and true or false
                            local sa, pw, pr = skinActor, pawn, preset
                            OX.Later(30, function()
                                if not OX.Valid(sa) or not OX.Valid(pw) or OX.Bool(OX.Prop(pw, "bTearOff")) then return end
                                LookModel(sa, pr)
                                if own then   -- our own: others see it, we don't
                                    for _, c in ipairs(OurPieces(sa)) do
                                        if OX.Valid(c) then pcall(function() c:SetOwnerNoSee(true) end) end
                                    end
                                end
                            end)
                        end
                        Log("players: '" .. preset .. "' on " .. name .. " (" .. n .. " slots)")
                    else
                        if StyleTries[addr] <= 3 then
                            Log("players: '" .. preset .. "' on " .. name .. " matched nothing yet (try " .. StyleTries[addr] .. ")")
                        end
                    end
                end
            end
        end
    end
end)

-- SPECTATING THROUGH SOMEONE'S EYES (2026-12-17, owner: "dubl can't see my skin when he's watching from my POV"). Their first-person
-- arms are a separate actor that only got our look on their own PC. While you have no body of your own, the player you watch gets
-- their Valk arms (or their preset) here too, and their body pieces are hidden exactly when the game hides their body.
function SPEC.Body(skin)
    local b = SPEC.bodies[OX.Addr(skin)]
    if not b or not OX.Valid(b.mesh) then return end
    local noSee = OX.Bool(OX.Prop(b.mesh, "bOwnerNoSee"))
    if b.noSee == noSee then return end
    b.noSee = noSee
    for _, c in ipairs(b.comps) do if OX.Valid(c) then pcall(function() c:SetOwnerNoSee(noSee) end) end end
end
function SPEC.Arms(fp, prof, name)                         -- same steps as TryFirstPerson, on somebody else's arms
    local s, cls = ReadModelSettings(prof.file), StaticFindObject("/Script/ProceduralMeshComponent.ProceduralMeshComponent")
    if not s or not OX.Valid(cls) then return end
    local only, comps, jobs = OX.Bool(OX.Prop(fp.comp, "bOnlyOwnerSee")), {}, {}
    local function Own(fn)                                  -- our own character's lists stay untouched
        local keep = { ModelComps, FPComps, AnimParts, HiddenBody, BodyReplaced, BodyHiddenByUs }
        ModelComps, FPComps, AnimParts, HiddenBody = {}, {}, {}, {}
        local ok, v = pcall(fn)
        for _, c in ipairs(FPComps) do
            comps[#comps + 1] = c
            if only and OX.Valid(c) then pcall(function() c:SetOnlyOwnerSee(true) end) end
        end
        ModelComps, FPComps, AnimParts, HiddenBody, BodyReplaced, BodyHiddenByUs = keep[1], keep[2], keep[3], keep[4], keep[5], keep[6]
        if not ok then error(v, 0) end
        return v
    end
    for _, pc in ipairs(s.parts or {}) do
        if pc.fp and OX.Call(fp.comp, "DoesSocketExist", FName(pc.bone)) == true then
            local cp
            local function job()
                cp = cp or HANDS.Copy(pc, fp.comp)
                if not OXM.Ready(pc.model, cp) then return { job } end
                local g = LoadOxm(pc.model, cp)
                if not g then return end
                return Own(function() return BuildPiece(fp.comp, fp.actor, cls, cp, pc.bone, g) end)
            end
            jobs[#jobs + 1] = job
        end
    end
    if #jobs == 0 then Log("spectating " .. name .. ": no arm pieces in " .. prof.file) return end
    Staged(function() return OX.Valid(fp.actor) and OX.Valid(fp.comp) and not OX.Bool(OX.Prop(fp.actor, "bActorIsBeingDestroyed")) end, jobs, function(secs, worst)
        ShowPieces(comps)
        if s.hidebody then Own(function() HideBody(fp.actor, true) end) end
        Log(string.format("spectating %s: their %s arms are on (%d pieces, %.1f s, longest frame %.0f ms)", name, prof.name, #comps, secs, worst * 1000))
    end)
end
function SPEC.Tick()
    if next(PlayerLooks) == nil or not OX.InMatch() then return end
    local pc = OX.LocalPC()
    local mine = OX.Valid(pc) and OX.Prop(pc, "Pawn") or nil
    if OX.Valid(mine) and OX.Valid(OX.Prop(mine, "PlayerState")) then return end       -- alive: nothing to watch
    local pawn = SpectatedPawn()
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return end
    local ps, me = OX.Prop(pawn, "PlayerState"), OX.LocalPS()
    if not OX.Valid(ps) or OX.Addr(ps) == OX.Addr(me) then return end                 -- our own death camera
    local name = OX.PSName(ps)
    local entries = PICK.Looks(name, PlayerLooks[OX.Lower(name)], false)
    if not entries then return end
    local body, fp = nil, nil
    for _, x in ipairs(Targets(pawn)) do
        local cn = OX.ClassName(x.actor)
        if cn:find("^SkinBP_") and OX.ClassName(x.comp):find("SkeletalMesh") then
            if cn:find("_TP_.*C$") then body = body or x
            elseif cn:find("_FP_.*C$") and OX.Call(x.comp, "DoesSocketExist", FName("RightHand")) == true then fp = x end
        end
    end
    if not body then return end
    SPEC.Body(body.actor)
    local look = PickLook(entries, OX.ClassName(body.actor))
    if not look then return end
    if not fp then
        local a = OX.Addr(pawn)
        if SPEC.missed ~= a then SPEC.missed = a; Log("spectating " .. name .. ": no first-person arms here yet") end
        return
    end
    local k = OX.Addr(fp.actor)
    if SPEC.arms[k] and OX.Addr(SPEC.arms[k].comp) == OX.Addr(fp.comp) and SPEC.arms[k].pawn == OX.Addr(pawn) then return end      -- done
    SPEC.arms[k] = { comp = fp.comp, pawn = OX.Addr(pawn) }
    if look.preset == "valk" then
        local prof = PICK.Valk(name, false, Profiles()) or ProfileFor(OX.ClassName(body.actor), Profiles(), true)
        if prof then SPEC.Arms(fp, prof, name) end
        return
    end
    local keepOrig, keepBody = Originals, BodyReplaced
    Originals, BodyReplaced = {}, false
    pcall(Apply, look.preset, { fp })
    local n = #Originals
    Originals, BodyReplaced = keepOrig, keepBody
    Log("spectating " .. name .. ": '" .. look.preset .. "' on their arms (" .. n .. " slots)")
end
SPEC.world = nil
OX.GameLoop(500, function()
    local w = OX.Addr(OX.GetGameState())
    if SPEC.world ~= w then SPEC.world, SPEC.bodies, SPEC.arms, SPEC.missed = w, {}, {}, nil end
    local ok, e = pcall(SPEC.Tick)
    if not ok and not SPEC.err then SPEC.err = true; Log("spectating ERROR: " .. tostring(e)) end
end)

local autoDone, spawnedChecks = false, 0
local AppliedPawn, AppliedWait = 0, 0
-- 2026-12-09: this used io.popen("dir ..."), which starts cmd.exe on the game thread: a 5.5 s freeze in a match.
-- Now a plain file check (the portal gun is captured with every skin).
local function HasExports()
    local f = io.open(MOD_DIR .. "export\\MI_SHRD_PortalGun.png", "rb")
    if f then f:close() return true end
    return false
end
OX.GameLoop(1000, function()                -- 2026-12-16: 3000 -> 1000, a spawn was noticed only after 3-6 s
    if not DEV then return end              -- triggers, Valk auto-apply and auto-capture: owner only
    DevTick = (DevTick or 0) + 1
    if DevTick % 3 == 0 then                -- the trigger files: every 3 s is enough (16 file checks = up to 67 ms on a busy disk)
    local trigger = MOD_DIR .. "capture.now"
    local f = io.open(trigger, "r")
    if f then
        f:close(); os.remove(trigger)
        if MyPawn() then Log("capture.now found - capturing"); ExportSkin() else Log("capture.now found but you haven't spawned yet") end
        return
    end
    for _, t in ipairs({ { "apply.now", function() Apply("valk") end }, { "revert.now", Revert }, { "inspect.now", Inspect }, { "horns.now", AddHorns }, { "nohorns.now", RemoveHorns }, { "model.now", AddModel }, { "bones.now", DebugBones }, { "lod0.now", function()
        for _, x in ipairs(Targets()) do
            if OX.ClassName(x.actor):find("_TP_C$") and OX.ClassName(x.comp):find("SkeletalMesh") then
                local ok = pcall(function() x.comp:SetForcedLOD(1) end); Log("bones: TP SetForcedLOD(1) " .. tostring(ok))
            end
        end
    end }, { "tp.now", function() ToggleThirdPerson("behind") end }, { "front.now", function() ToggleThirdPerson("front") end }, { "rest.now", DumpRestPose }, { "nomodel.now", RemoveModel }, { "photo.now", function() if PHOTO_ENABLED then TogglePhoto() else Log("photo mode is disabled (crashed)") end end } }) do
        local tf = io.open(MOD_DIR .. t[1], "r")
        if tf then tf:close(); os.remove(MOD_DIR .. t[1]); Log(t[1] .. " found"); t[2]() return end
    end
    end
    -- autoapply.txt present: wear the Valk look on every spawn (skin actors are rebuilt each life)
    local pawn = MyPawn()
    local af = io.open(MOD_DIR .. "autoapply.txt", "r")
    if af then
        af:close()
        local addr = pawn and OX.Addr(pawn) or 0
        if addr ~= 0 and addr ~= AppliedPawn then
            AppliedWait = (AppliedWait or 0) + 1
            if addr ~= AutoTriesPawn then AutoTriesPawn, AutoTries = addr, 0 end
            if AppliedWait >= 2 and AutoTries < 15 then         -- give up after 15 tries on the same character
                AppliedWait = 0
                AutoTries = AutoTries + 1
                -- the previous character is being destroyed by the game (respawn / match end):
                -- forget its materials and horns instead of touching them (touching dying actors crashes)
                Originals = {}
                HornComps = {}
                ModelComps = {}
                FPComps = {}
                HiddenBody = {}
                BodyReplaced, BodyHiddenByUs, FPSettings, FPActorAddr = false, false, nil, nil
                ModelGen, FPGen = nil, nil      -- stop any staged build still running on the old character
                HornMesh = nil
                local slotOk, worn, prof, noName = WearingSlot()
                if noName and AutoTries >= 3 then AutoTries = 2 end      -- keep looking until the name is known
                if worn and slotOk and prof and not prof.recolor then
                    -- an extra Valk profile (profiles.txt): no recolour, just her own model on the hidden body
                    AppliedPawn = addr
                    ModelsFile = prof.file
                    Log("auto-apply: wearing " .. worn .. " - " .. prof.name .. " from " .. prof.file)
                    AddModel()
                    if prof.guns then
                        local guns = PICK.GunsOnly(Targets(pawn))
                        if #guns > 0 then pcall(Apply, prof.guns, guns) end
                        if not Styled[addr] then Styled[addr] = true; StyledCount = StyledCount + 1 end
                        StyledLook[addr] = prof.guns            -- guns picked up later get it from the 3 s check
                        for _, x in ipairs(guns) do StyledActors[OX.Addr(x.actor)] = true end
                    end
                    slotOk = false                  -- skip the original Valk's recolour / horns / models.txt below
                    worn = nil
                elseif not worn then
                    Log("auto-apply: skin not loaded yet")
                elseif not slotOk then
                    local look = LookFor(worn)
                    if look then
                        if not LookInspected[worn] then LookInspected[worn] = true; Inspect() end  -- param names, once per game
                        Log("auto-apply: wearing " .. worn .. " - looks.txt says '" .. look .. "'")
                        Apply(look)
                        if #Originals > 0 then
                            AppliedPawn = addr   -- else retry in 3 s (skin still loading)
                            -- 2026-12-11 (owner: "the Synapse is still the normal skin"): looks.txt styled only what was
                            -- held at spawn. Hand the look to the 3 s gun check so guns picked up later get it too.
                            if not Styled[addr] then Styled[addr] = true; StyledCount = StyledCount + 1 end
                            StyledLook[addr] = look
                            for _, x in ipairs(Targets(pawn)) do
                                local a = OX.Addr(x.actor)
                                if a ~= 0 then StyledActors[a] = true end
                                local ca = OX.Addr(x.comp)
                                if ca ~= 0 and OX.Valid(x.comp) then
                                    GunCheck[ca] = { tries = 0, since = os.clock() }
                                end
                            end
                        end
                    else
                    -- checked early now: the game may still swap its stand-in skin, so believe it only on the 3rd look
                    if AutoTries >= 3 then AppliedPawn = addr end
                    if AutoTries == 3 then Log("auto-apply: wearing " .. worn .. " - Valk is on the " .. SlotKey() .. " slot, nothing to do") end
                    end
                else
                Log("auto-apply on spawn" .. (AutoTries > 1 and (" (try " .. AutoTries .. ")") or "")
                    .. string.format(" - %s %X", OX.ClassName(pawn), addr))   -- 2026-12-11: which pawn (respawn churn check)
                Apply("valk")
                end
                if worn and slotOk and #Originals > 0 then
                    AppliedPawn = addr          -- only count it once the skin really changed (else retry in 3 s)
                    local hf = io.open(MOD_DIR .. "horns.txt", "r")
                    if hf then hf:close(); AddHorns() end
                    local mf = io.open(MOD_DIR .. "models.txt", "r")
                    if mf then mf:close(); ModelsFile = "models.txt"; AddModel() end
                end
            end
        elseif addr == 0 then AppliedWait = 0 end
    end
    if autoDone then return end
    if not pawn then spawnedChecks = 0 return end
    spawnedChecks = spawnedChecks + 1
    if spawnedChecks < 5 then return end      -- let the skin finish loading (about 3-6 s after spawn)
    autoDone = true
    if HasExports() then return end
    Log("auto-capture: you're spawned, saving your skin textures")
    ExportSkin()
end)

-- real models: 3 ms slices while you have no character (menus, loading, drop ship, dead), nothing while you play.
-- Players who wear one of these skins are found as soon as they are in the lobby or match.
BAKE.looks, BAKE.keys = {}, {}
function BAKE.For(name, isMe, here)                       -- queue this player's look; true = there was something new
    local new = false
    for _, e in ipairs(PICK.Looks(name, PlayerLooks[OX.Lower(name)], isMe) or {}) do
        local files = { "models_" .. e.preset .. ".txt" }
        if e.preset == "valk" then
            local p = PICK.Valk(name, isMe, Profiles())
            files = { p and p.file or nil }
        end
        for _, file in ipairs(files) do
            local first = isMe and BAKE.mine ~= file
            if first then BAKE.mine = file; for _, q in ipairs(BAKE.q) do q.mine = nil end end
            if here then here[file] = true end
            if first or not BAKE.looks[file] then
                BAKE.looks[file], new = true, true
                local st = ReadModelSettings(file)
                if st then
                    local keys = { BAKE.Key(st.model, st) }
                    BAKE.Want(st.model, st, isMe)
                    for _, pc in ipairs(st.parts or {}) do BAKE.Want(pc.model, pc, isMe); keys[#keys + 1] = BAKE.Key(pc.model, pc) end
                    BAKE.keys[file] = keys
                end
            end
        end
    end
    return new
end
function BAKE.Players(inMatch)
    if next(PlayerLooks) == nil then LoadPlayerLooks() end
    local here, keys = {}, {}
    for _, ps in ipairs(OX.PlayerStates()) do BAKE.For(OX.PSName(ps), PICK.IsMe(ps), here) end
    for file in pairs(here) do for _, k in ipairs(BAKE.keys[file] or {}) do keys[k] = true end end
    BAKE.Here(keys)
    if inMatch then return end
    -- 2026-12-25 (log of 12-20: Plaiz joined as the match started, his 15 pieces were read and built mid-match: 1.1 s of work, one
    -- step 99 ms, again at every death): when the people here are done, everybody else in players.txt, one look at a time.
    if BAKE.job or #BAKE.q > 0 then return end
    local names = {}
    for name in pairs(PlayerLooks) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do if BAKE.For(name, false) then return end end
end
OX.GameLoop(15, function()
    local now = os.clock()
    local look = now >= (BAKE.look or 0)
    if BAKE.off or not (look or BAKE.job or #BAKE.q > 0) then return end
    local pawn, inMatch = MyPawn(), OX.InMatch()
    if pawn and not inMatch then return end
    if look then BAKE.look = now + 3; pcall(BAKE.Players, inMatch) end
    if inMatch then                                -- only the skins of people in this match; small ones first while you play
        if BAKE.job or #BAKE.q > 0 then BAKE.Tick(pawn and 0.0015 or 0.004, pawn and "small" or "any") end
        return
    end
    local q = BAKE.job or BAKE.q[1]
    BAKE.Tick(q and (q.mine or q.here) and 0.010 or 0.006)      -- the skins of the people here: be ready before the match
end)

PICK.Poll = OX.ChatPoller(PICK.Hear)
OX.GameLoop(1000, function()
    pcall(PICK.Poll)
    if os.clock() >= (PICK.tellAt or 0) then PICK.tellAt = os.clock() + 3; pcall(PICK.Tell) end
end)

LoadPresets()
Log(DEV and "Loaded (dev). In a match: Ctrl+F8 inspect, Ctrl+F9 valk skin, Ctrl+Shift+F9 revert" or "Loaded. Per-player skins from players.txt | " .. (TPKEY and TPKEY.name or "F6") .. " third person behind, F7 face")
