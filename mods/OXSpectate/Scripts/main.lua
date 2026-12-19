--[[
    OXSpectate (2026-12-19, owner: "add more spectator / host tools so it's better for them to spectate Splitgate with us").
    Everything here runs on the watcher's own PC and only while they are spectating (no living character of their own),
    so none of it can be used to scout while playing.

    Keys (spectating only)
      Page Down / Page Up   next / previous player (the game's own switch)
      Home                  watch the leader (most kills, still alive)
      End                   auto-follow the action on/off: jumps to whoever just got a kill (stays at least 6 s on a player)
      F3                    free camera on/off: W A S D + mouse (or arrow keys to turn), Space up, Ctrl down, Shift fast
      F4                    spectator panel on/off
      Alt+1 .. Alt+9        fly to saved camera spot 1-9 of this map;  Alt+0  spot tour on/off (next spot every 9 s)

    Chat (only your own messages count)
      !watch                list the players still in it, numbered (shown in the panel)
      !watch <part of name> / !watch <number>   watch that player: "!watch ku" finds kup
      !freecam              free camera on/off
      !spot save <name>     save where the camera is now as a spot for this map (OXSpectate\spots.txt)
      !spot <name|number>   fly there      !spot del <name>   remove it      !spots   list them      !tour   tour on/off
]]

local OX = require("OXCommon")
local Log = OX.Logger("OXSpectate")
local MOD_DIR = OX.ModDir()
local SPOTS_PATH = MOD_DIR .. "spots.txt"
local SPEC_TEAMS = { [254] = true, [255] = true }

SP = {
    panelOn = true, auto = false, tour = false,
    kills = {}, rr = 1, world = nil,
    msg = nil, msgUntil = 0,
    want = nil,                  -- { addr, name, until, steps, nextStep }
    lastSwitch = 0,
    cam = nil,                   -- free camera actor
    spots = {},
}

--------------------------------------------------------------------------------
-- Basics
--------------------------------------------------------------------------------
function SP.Note(text)
    SP.msg, SP.msgUntil = text, os.clock() + 9
    SP.dirty = true
    Log(text)
end

function SP.MapKey()
    local gs = OX.GetGameState()
    local full = ""
    pcall(function() full = gs:GetFullName() end)
    local level = full:match("/([%w_%-]+)%.[%w_%-]+:PersistentLevel") or full:match("/([%w_%-]+)%.") or "map"
    return OX.Lower(level)
end

function SP.Alive(ps)
    local ok, v = pcall(function() return ps:IsAlive() end)
    return ok and v == true
end

-- spectating = on the spectator team, or we had a character this match and have had none for 3 s (dead / out of the BR).
-- 2026-12-19 (owner: "the spectating UI is showing when he's solo inside the match"): the game's IsAlive was false while
-- playing; now only our own character counts. Before the first spawn (drop ship) nobody is spectating either.
function SP.MyPawn()
    local pc = OX.LocalPC()
    local pawn = OX.Valid(pc) and OX.Prop(pc, "Pawn") or nil
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return nil end
    if not OX.Valid(OX.Prop(pawn, "PlayerState")) then return nil end   -- a spectator pawn has no player state
    return pawn
end
function SP.Spectating()
    if not OX.InMatch() then return false end
    local me = OX.LocalPS()
    if not OX.Valid(me) then return false end
    local t = OX.PSTeam(me)
    if t ~= nil and SPEC_TEAMS[t] then return true end
    local now = os.clock()
    if SP.MyPawn() then SP.hadPawn, SP.lostAt = true, nil return false end
    if not SP.hadPawn then return false end
    SP.lostAt = SP.lostAt or now
    return now - SP.lostAt > 3
end

function SP.ReadKills(ps)
    local k = nil
    pcall(function()
        ps.ReplicatedStatsContainer.Items:ForEach(function(_, e)
            local item = e:get()
            local tag = OX.Str(item.ID.TagName)
            if tag:match("%.Kills$") and not tag:find("Team", 1, true) then k = tonumber(item.Value) or k end
        end)
    end)
    return k
end

-- everyone still in it (not spectators), sorted by name so the numbers stay put
function SP.Players()
    local out = {}
    local mine = OX.Addr(OX.LocalPS())
    for _, ps in ipairs(OX.PlayerStates(OX.GetGameState())) do
        local t = OX.PSTeam(ps)
        if not (t ~= nil and SPEC_TEAMS[t]) then
            local a = OX.Addr(ps)
            table.insert(out, { ps = ps, addr = a, name = OX.PSName(ps), bot = OX.PSIsBot(ps), team = t,
                alive = SP.Alive(ps), kills = SP.kills[a] or 0, me = a == mine })
        end
    end
    table.sort(out, function(x, y) return OX.Lower(x.name) < OX.Lower(y.name) end)
    return out
end

function SP.AlivePlayers()
    local out = {}
    for _, p in ipairs(SP.Players()) do if p.alive and not p.me then table.insert(out, p) end end
    return out
end

function SP.WatchedPS()
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then return nil end
    local vt = OX.Call(pc, "GetViewTarget")
    if not OX.Valid(vt) then return nil end
    local ps = OX.Prop(vt, "PlayerState")
    if OX.Valid(ps) then return ps end
    local pcm = OX.Prop(pc, "PlayerCameraManager")
    local t = OX.Valid(pcm) and OX.Call(pcm, "GetViewTarget") or nil
    ps = OX.Valid(t) and OX.Prop(t, "PlayerState") or nil
    return OX.Valid(ps) and ps or nil
end

--------------------------------------------------------------------------------
-- Watching a player
--------------------------------------------------------------------------------
function SP.Step(dir)
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then return false end
    return pcall(function() if dir < 0 then pc:ServerViewPrevPlayer() else pc:ServerViewNextPlayer() end end)
end

function SP.Watch(p, why)
    if SP.cam then SP.FreeOff(true) end
    local pc = OX.LocalPC()
    if not OX.Valid(pc) or not p then return end
    SP.lastSwitch = os.clock()
    local pawn = OX.Prop(p.ps, "PawnPrivate")
    if OX.Valid(pawn) then
        pcall(function() pc:SetViewTargetWithBlend(pawn, 0.35, 0, 0, false) end)
    end
    -- the server may put the camera back on its own pick (or the player is too far away to have a body here):
    -- then step through the game's own next-player switch until it lands on them
    SP.want = { addr = p.addr, name = p.name, untilT = os.clock() + 8, steps = 0, nextStep = os.clock() + 0.6 }
    SP.Note("Watching " .. p.name .. (why and (" - " .. why) or ""))
end

function SP.WantTick()
    local w = SP.want
    if not w then return end
    local cur = SP.WatchedPS()
    if cur and OX.Addr(cur) == w.addr then SP.want = nil return end
    if os.clock() > w.untilT or w.steps > 40 then
        SP.want = nil
        SP.Note("Couldn't switch to " .. w.name .. " (out of the match?)")
        return
    end
    if os.clock() >= w.nextStep then
        w.steps = w.steps + 1
        w.nextStep = os.clock() + 0.3
        SP.Step(1)
    end
end

function SP.Leader()
    local best = nil
    for _, p in ipairs(SP.AlivePlayers()) do
        if not best or p.kills > best.kills then best = p end
    end
    return best
end

function SP.Find(query)
    local list = SP.AlivePlayers()
    local q = OX.Trim(query or "")
    local n = tonumber(q)
    if n then
        if list[n] then return list[n] end
        return nil, "no player " .. q .. " - type !watch to see the numbers"
    end
    return OX.Resolve(list, q)
end

function SP.ListText(list)
    local parts = {}
    for i, p in ipairs(list) do table.insert(parts, i .. " " .. p.name) end
    return table.concat(parts, "   ")
end

--------------------------------------------------------------------------------
-- Free camera
--------------------------------------------------------------------------------
SP.fkeys = {}
function SP.KeyDown(pc, name)
    local k = SP.fkeys[name]
    if not k then k = { KeyName = FName(name) }; SP.fkeys[name] = k end
    local ok, v = pcall(function() return pc:IsInputKeyDown(k) end)
    return ok and v == true
end

function SP.CameraNow()
    local pc = OX.LocalPC()
    local pcm = OX.Valid(pc) and OX.Prop(pc, "PlayerCameraManager") or nil
    if not OX.Valid(pcm) then return nil end
    local loc, rot
    pcall(function() loc = pcm:GetCameraLocation(); rot = pcm:GetCameraRotation() end)
    if not loc or not rot then return nil end
    return { X = loc.X, Y = loc.Y, Z = loc.Z }, { Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = 0 }
end

function SP.FreeOn(loc, rot)
    if not SP.Spectating() then SP.Note("Free camera works while you're spectating") return false end
    local pc = OX.LocalPC()
    local gsl = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local cls = StaticFindObject("/Script/Engine.CameraActor")
    if not OX.Valid(pc) or not OX.Valid(gsl) or not OX.Valid(cls) then SP.Note("Free camera: camera class missing") return false end
    local nowLoc, nowRot = SP.CameraNow()
    loc, rot = loc or nowLoc, rot or nowRot
    if not loc then SP.Note("Free camera: no camera yet") return false end
    local cam
    local ok, err = pcall(function()
        local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = loc, Scale3D = { X = 1, Y = 1, Z = 1 } }
        cam = gsl:BeginDeferredActorSpawnFromClass(pc, cls, xf, 1, nil, 0)
        gsl:FinishSpawningActor(cam, xf, 0)
        cam:K2_SetActorLocationAndRotation(loc, rot, false, {}, true)
        pc:SetViewTargetWithBlend(cam, 0.3, 0, 0, false)
    end)
    if not ok or not OX.Valid(cam) then
        Log("free camera failed: " .. tostring(err))
        if OX.Valid(cam) then pcall(function() cam:K2_DestroyActor() end) end
        return false
    end
    SP.cam, SP.want = cam, nil
    SP.pos = { X = loc.X, Y = loc.Y, Z = loc.Z }
    SP.pitch, SP.yaw = rot.Pitch, rot.Yaw
    SP.ctrl = nil
    SP.camT = os.clock()
    SP.fly = nil
    SP.dirty = true
    return true
end

function SP.FreeOff(quiet)
    local cam = SP.cam
    SP.cam, SP.fly, SP.tour = nil, nil, false
    if OX.Valid(cam) then pcall(function() cam:K2_DestroyActor() end) end
    if not quiet then
        SP.Step(1)                                   -- back on a player
        SP.Note("Free camera off")
    end
    SP.dirty = true
end

-- smooth flight to a spot: eased over 2 s (the tour uses it too)
function SP.FlyTo(spot)
    if not SP.cam and not SP.FreeOn() then return end
    SP.fly = { from = { X = SP.pos.X, Y = SP.pos.Y, Z = SP.pos.Z }, fp = SP.pitch, fy = SP.yaw, to = spot, t0 = os.clock(), dur = 2.0 }
end

local function Wrap(a) a = a % 360 if a > 180 then a = a - 360 end return a end

function SP.CamTick()
    local cam = SP.cam
    if not cam then return end
    if not OX.Valid(cam) or not SP.Spectating() then SP.FreeOff(true) SP.Note("Free camera off") return end
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then return end
    local now = os.clock()
    local dt = math.min(0.1, math.max(0.001, now - (SP.camT or now)))
    SP.camT = now
    if SP.fly then
        local f = SP.fly
        local k = math.min(1, (now - f.t0) / f.dur)
        local e = k * k * (3 - 2 * k)
        local to = f.to
        SP.pos = { X = f.from.X + (to.x - f.from.X) * e, Y = f.from.Y + (to.y - f.from.Y) * e, Z = f.from.Z + (to.z - f.from.Z) * e }
        SP.pitch = f.fp + (to.pitch - f.fp) * e
        SP.yaw = f.fy + Wrap(to.yaw - f.fy) * e
        if k >= 1 then SP.fly = nil end
    else
        -- look: the controller's own rotation when the mouse moves it, arrow keys otherwise
        local cr = nil
        pcall(function() local r = pc:GetControlRotation(); cr = { r.Pitch, r.Yaw } end)
        if cr then
            if SP.ctrl and (cr[1] ~= SP.ctrl[1] or cr[2] ~= SP.ctrl[2]) then
                SP.yaw = SP.yaw + Wrap(cr[2] - SP.ctrl[2])
                SP.pitch = SP.pitch + Wrap(cr[1] - SP.ctrl[1])
                if not SP.mouseSaid then SP.mouseSaid = true; Log("free camera: mouse look works") end
            end
            SP.ctrl = cr
        end
        local turn = 90 * dt
        if SP.KeyDown(pc, "Left") then SP.yaw = SP.yaw - turn end
        if SP.KeyDown(pc, "Right") then SP.yaw = SP.yaw + turn end
        if SP.KeyDown(pc, "Up") then SP.pitch = SP.pitch + turn end
        if SP.KeyDown(pc, "Down") then SP.pitch = SP.pitch - turn end
        SP.pitch = math.max(-89, math.min(89, SP.pitch))
        local speed = (SP.KeyDown(pc, "LeftShift") and 3600 or 1200) * dt
        local yr, pr = math.rad(SP.yaw), math.rad(SP.pitch)
        local fx, fy, fz = math.cos(pr) * math.cos(yr), math.cos(pr) * math.sin(yr), math.sin(pr)
        local rx, ry = -math.sin(yr), math.cos(yr)
        local mx, my, mz = 0, 0, 0
        if SP.KeyDown(pc, "W") then mx, my, mz = mx + fx, my + fy, mz + fz end
        if SP.KeyDown(pc, "S") then mx, my, mz = mx - fx, my - fy, mz - fz end
        if SP.KeyDown(pc, "D") then mx, my = mx + rx, my + ry end
        if SP.KeyDown(pc, "A") then mx, my = mx - rx, my - ry end
        if SP.KeyDown(pc, "SpaceBar") then mz = mz + 1 end
        if SP.KeyDown(pc, "LeftControl") then mz = mz - 1 end
        SP.pos = { X = SP.pos.X + mx * speed, Y = SP.pos.Y + my * speed, Z = SP.pos.Z + mz * speed }
    end
    pcall(function()
        cam:K2_SetActorLocationAndRotation(SP.pos, { Pitch = SP.pitch, Yaw = SP.yaw, Roll = 0 }, false, {}, true)
    end)
    -- the game sometimes puts the view back on a player (a respawn wave, a squad wipe): take it back
    local vt = OX.Call(pc, "GetViewTarget")
    if OX.Addr(vt) ~= OX.Addr(cam) then pcall(function() pc:SetViewTargetWithBlend(cam, 0, 0, 0, false) end) end
end

--------------------------------------------------------------------------------
-- Camera spots:  map | name | x y z | pitch yaw
--------------------------------------------------------------------------------
function SP.LoadSpots()
    SP.spots = {}
    local f = io.open(SPOTS_PATH, "r")
    if not f then return end
    for line in f:lines() do
        local m, name, x, y, z, p, yw = line:match("^%s*([^|#]-)%s*|%s*(.-)%s*|%s*(%S+)%s+(%S+)%s+(%S+)%s*|%s*(%S+)%s+(%S+)")
        if m and name ~= "" and tonumber(x) then
            SP.spots[m] = SP.spots[m] or {}
            table.insert(SP.spots[m], { name = name, x = tonumber(x), y = tonumber(y), z = tonumber(z), pitch = tonumber(p) or 0, yaw = tonumber(yw) or 0 })
        end
    end
    f:close()
end

function SP.SaveSpots()
    local f = io.open(SPOTS_PATH, "w")
    if not f then SP.Note("Couldn't write spots.txt") return end
    f:write("# OXSpectate camera spots: map | name | x y z | pitch yaw   (!spot save <name> while spectating adds one)\n")
    local maps = {}
    for m in pairs(SP.spots) do table.insert(maps, m) end
    table.sort(maps)
    for _, m in ipairs(maps) do
        for _, s in ipairs(SP.spots[m]) do
            f:write(string.format("%s | %s | %.0f %.0f %.0f | %.1f %.1f\n", m, s.name, s.x, s.y, s.z, s.pitch, s.yaw))
        end
    end
    f:close()
end

function SP.MapSpots()
    local m = SP.MapKey()
    SP.spots[m] = SP.spots[m] or {}
    return SP.spots[m], m
end

function SP.GoSpot(query)
    local list = SP.MapSpots()
    if #list == 0 then SP.Note("No camera spots on this map yet - fly somewhere (F3) and type !spot save <name>") return end
    local s = list[tonumber(query or "") or 0]
    if not s then
        local hits = {}
        for _, x in ipairs(list) do if OX.Lower(x.name):find(OX.Lower(OX.Trim(query or "")), 1, true) then table.insert(hits, x) end end
        s = hits[1]
    end
    if not s then SP.Note("No spot '" .. tostring(query) .. "'. Spots: " .. SP.SpotList()) return end
    SP.FlyTo(s)
    SP.Note("Camera: " .. s.name)
end

function SP.SpotList()
    local parts = {}
    for i, s in ipairs(SP.MapSpots()) do table.insert(parts, i .. " " .. s.name) end
    return #parts > 0 and table.concat(parts, "   ") or "none yet"
end

function SP.TourTick()
    if not SP.tour or SP.fly then return end
    local list = SP.MapSpots()
    if #list == 0 then SP.tour = false SP.Note("Tour: no spots on this map yet") return end
    if os.clock() < (SP.tourNext or 0) then return end
    SP.tourI = ((SP.tourI or 0) % #list) + 1
    SP.tourNext = os.clock() + 9
    SP.FlyTo(list[SP.tourI])
end

--------------------------------------------------------------------------------
-- Panel (top right, on the game's own UI root; never takes clicks)
--------------------------------------------------------------------------------
local WHITE, GREY, GOLD, RED = { R = 1, G = 1, B = 1, A = 1 }, { R = 0.55, G = 0.62, B = 0.7, A = 1 }, { R = 1, G = 0.72, B = 0.2, A = 1 }, { R = 0.85, G = 0.08, B = 0.1, A = 1 }

function SP.New(path, outer)
    local cls = StaticFindObject(path)
    if not OX.Valid(cls) then error("missing class " .. path) end
    return StaticConstructObject(cls, outer)
end
function SP.Text(tree, size, color)
    local t = SP.New("/Script/UMG.TextBlock", tree)
    pcall(function() t.Font.Size = size end)
    pcall(function() t:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 }) end)
    return t
end
function SP.Set(t, s)
    if not OX.Valid(t) then return end
    SP.was = SP.was or {}
    local a = OX.Addr(t)
    if SP.was[a] == s then return end
    SP.was[a] = s
    pcall(function() t:SetText(FText(s)) end)
end

function SP.Build()
    local pc = OX.LocalPC()
    if not OX.Valid(pc) then return false end
    SP.helpers = OX.Valid(SP.helpers) and SP.helpers or StaticFindObject("/Script/UI1047.Default__UI1047Helpers")
    local mgr = OX.Valid(SP.helpers) and OX.Call(SP.helpers, "GetSceneManager", pc) or nil
    local root = OX.Valid(mgr) and OX.Prop(mgr, "SceneRoot") or nil
    local canvas = OX.Valid(root) and OX.Prop(root, "SceneRootPanel") or nil
    local tree = OX.Valid(root) and OX.Prop(root, "WidgetTree") or nil
    if not OX.Valid(canvas) or not OX.Valid(tree) then return false end
    local P = {}
    P.title = SP.Text(tree, 13, GOLD)
    P.who = SP.Text(tree, 20, WHITE)
    P.info = SP.Text(tree, 13, GREY)
    P.list = SP.Text(tree, 14, WHITE)
    P.msg = SP.Text(tree, 13, GOLD)
    P.keys = SP.Text(tree, 11, GREY)
    local vb = SP.New("/Script/UMG.VerticalBox", tree)
    for i, w in ipairs({ P.title, P.who, P.info, P.list, P.msg, P.keys }) do
        local s = vb:AddChildToVerticalBox(w)
        pcall(function() s:SetPadding({ Left = 0, Top = (i == 1) and 0 or 6, Right = 0, Bottom = 0 }) end)
    end
    local box = SP.New("/Script/UMG.Border", tree)
    pcall(function() box:SetBrushColor({ R = 0.01, G = 0.03, B = 0.05, A = 0.78 }) end)
    pcall(function() box:SetPadding({ Left = 16, Top = 12, Right = 16, Bottom = 12 }) end)
    box:SetContent(vb)
    local accent = SP.New("/Script/UMG.Border", tree)
    pcall(function() accent:SetBrushColor(RED) end)
    pcall(function() accent:SetPadding({ Left = 0, Top = 3, Right = 0, Bottom = 0 }) end)
    accent:SetContent(box)
    local slot = canvas:AddChildToCanvas(accent)
    pcall(function() slot:SetAnchors({ Minimum = { X = 1, Y = 0 }, Maximum = { X = 1, Y = 0 } }) end)
    pcall(function() slot:SetAlignment({ X = 1, Y = 0 }) end)
    pcall(function() slot:SetPosition({ X = -28, Y = 150 }) end)
    pcall(function() slot:SetAutoSize(true) end)
    pcall(function() slot:SetZOrder(480) end)
    pcall(function() accent:SetVisibility(4) end)          -- SelfHitTestInvisible
    P.root = accent
    SP.panel, SP.was = P, {}
    Log("spectator panel ready")
    return true
end

function SP.Remove()
    if SP.panel and OX.Valid(SP.panel.root) then pcall(function() SP.panel.root:RemoveFromParent() end) end
    SP.panel = nil
end

function SP.PanelTick(spectating)
    local show = SP.panelOn and spectating or (os.clock() < SP.msgUntil and OX.InMatch())
    if not show then if SP.panel then SP.Remove() end return end
    if SP.panel and not (OX.Valid(SP.panel.root) and OX.Call(SP.panel.root, "GetParent") ~= nil) then SP.panel = nil end
    if not SP.panel then
        if os.clock() < (SP.buildAt or 0) then return end
        local ok, err = pcall(SP.Build)
        if not ok or not SP.panel then
            if not ok then Log("panel: " .. tostring(err)) end
            SP.buildAt = os.clock() + 5
            return
        end
    end
    local P = SP.panel
    local players = SP.Players()
    local alive, squads, sq = 0, 0, {}
    for _, p in ipairs(players) do
        if p.alive then
            alive = alive + 1
            local k = p.team ~= nil and tostring(p.team) or p.name
            if not sq[k] then sq[k] = true; squads = squads + 1 end
        end
    end
    local watched = SP.WatchedPS()
    local wa = OX.Addr(watched)
    SP.Set(P.title, "SPECTATING" .. (SP.auto and "  ·  AUTO-FOLLOW" or "") .. (SP.tour and "  ·  TOUR" or ""))
    if SP.cam then
        SP.Set(P.who, "Free camera")
    elseif watched then
        local hp = ""
        pcall(function()
            local hs = watched.HealthAttributeSet
            local h, a = hs.Health.CurrentValue, hs.Armor.CurrentValue
            hp = string.format("   %d hp%s", math.floor(h + 0.5), a > 0 and string.format(" + %d", math.floor(a + 0.5)) or "")
        end)
        SP.Set(P.who, OX.PSName(watched) .. "   " .. (SP.kills[wa] or 0) .. " kills" .. hp)
    else
        SP.Set(P.who, "-")
    end
    SP.Set(P.info, string.format("%d players alive  ·  %d squads", alive, squads))
    local lines, n, lead = {}, 0, SP.Leader()
    for _, p in ipairs(players) do
        if p.alive and not p.me then
            n = n + 1
            if n <= 14 then
                table.insert(lines, string.format("%s%d  %s%s  %d", p.addr == wa and "> " or "   ", n, p.name, p.bot and " (bot)" or "", p.kills)
                    .. ((lead and lead.addr == p.addr and p.kills > 0) and "  *" or ""))
            end
        end
    end
    if n > 14 then table.insert(lines, "   + " .. (n - 14) .. " more") end
    SP.Set(P.list, table.concat(lines, "\n"))
    SP.Set(P.msg, os.clock() < SP.msgUntil and (SP.msg or "") or "")
    SP.Set(P.keys, SP.cam and "WASD + mouse/arrows · Space up · Ctrl down · Shift fast · F3 back · Alt+1-9 spots · Alt+0 tour"
        or "PgDn/PgUp switch · Home leader · End auto · F3 free cam · Alt+1-9 spots · F4 hide · !watch <name>")
end

--------------------------------------------------------------------------------
-- Ticks
--------------------------------------------------------------------------------
function SP.Tick()
    local gs = OX.GetGameState()
    local w = OX.Addr(gs)
    if w ~= SP.world then
        SP.world, SP.kills, SP.want, SP.tour, SP.auto = w, {}, nil, false, false
        SP.hadPawn, SP.lostAt = false, nil
        if SP.cam then SP.FreeOff(true) end
        SP.panel = nil
    end
    local spectating = SP.Spectating()
    if spectating then
        -- kills: two players per tick (a stat read walks a small map; all 24 are fresh every ~3 s)
        local all = OX.PlayerStates(gs)
        for _ = 1, 2 do
            if #all == 0 then break end
            SP.rr = (SP.rr % #all) + 1
            local ps = all[SP.rr]
            local a = OX.Addr(ps)
            local k = SP.ReadKills(ps)
            if k then
                local old = SP.kills[a]
                SP.kills[a] = k
                if SP.auto and old and k > old and not SP.cam and os.clock() - SP.lastSwitch > 6 and SP.Alive(ps)
                    and OX.Addr(SP.WatchedPS()) ~= a then
                    SP.Watch({ ps = ps, addr = a, name = OX.PSName(ps) }, "got a kill")
                end
            end
        end
        SP.WantTick()
        SP.TourTick()
    elseif SP.cam then
        SP.FreeOff(true)
    end
    if os.clock() >= (SP.panelAt or 0) or SP.dirty then
        SP.panelAt, SP.dirty = os.clock() + 0.5, false
        local ok, err = pcall(SP.PanelTick, spectating)
        if not ok and SP.panelErr ~= err then SP.panelErr = err; Log("panel: " .. tostring(err)) end
    end
end

--------------------------------------------------------------------------------
-- Keys and chat
--------------------------------------------------------------------------------
local function Run(name, fn, ...)
    local args = { ... }
    ExecuteInGameThread(function()
        local ok, err = pcall(fn, table.unpack(args))
        if not ok then Log(name .. " error: " .. tostring(err)) end
    end)
end

function SP.Only(fn)
    return function(...)
        if not SP.Spectating() then return end
        fn(...)
    end
end

function SP.KeyNext(dir) if SP.cam then SP.FreeOff(true) end SP.want = nil; SP.lastSwitch = os.clock(); SP.Step(dir) end
function SP.KeyLeader()
    local p = SP.Leader()
    if p then SP.Watch(p, p.kills .. " kills, the most") else SP.Note("Nobody to watch") end
end
function SP.KeyAuto() SP.auto = not SP.auto; SP.Note(SP.auto and "Auto-follow on: jumps to whoever gets a kill" or "Auto-follow off") end
function SP.KeyFree() if SP.cam then SP.FreeOff() elseif SP.FreeOn() then SP.Note("Free camera: WASD + mouse, Space up, Ctrl down, Shift fast") end end
function SP.KeyPanel() SP.panelOn = not SP.panelOn; SP.dirty = true; Log("panel " .. (SP.panelOn and "on" or "off")) end
function SP.KeyTour()
    SP.tour = not SP.tour
    SP.tourNext = 0
    SP.Note(SP.tour and ("Spot tour on (" .. #SP.MapSpots() .. " spots)") or "Spot tour off")
end

local function Bind(key, mods, name, fn)
    if key == nil then Log("key for " .. name .. " doesn't exist in this UE4SS") return end
    local ok, err = pcall(function()
        if mods then RegisterKeyBind(key, mods, function() Run(name, SP.Only(fn)) end)
        else RegisterKeyBind(key, function() Run(name, SP.Only(fn)) end) end
    end)
    if not ok then Log("key for " .. name .. ": " .. tostring(err)) end
end
Bind(Key.PAGE_DOWN, nil, "next player", function() SP.KeyNext(1) end)
Bind(Key.PAGE_UP, nil, "previous player", function() SP.KeyNext(-1) end)
Bind(Key.HOME, nil, "leader", SP.KeyLeader)
Bind(Key.END, nil, "auto-follow", SP.KeyAuto)
Bind(Key.F3, nil, "free camera", SP.KeyFree)
Bind(Key.F4, nil, "panel", SP.KeyPanel)
local DIGITS = { "ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX", "SEVEN", "EIGHT", "NINE" }
for i, d in ipairs(DIGITS) do Bind(Key[d], { ModifierKey.ALT }, "spot " .. i, function() SP.GoSpot(tostring(i)) end) end
Bind(Key.ZERO, { ModifierKey.ALT }, "spot tour", SP.KeyTour)

function SP.OnChat(text, _, isLocal)
    if not isLocal then return end
    local cmd, rest = text:match("^!(%a+)%s*(.*)$")
    if not cmd then return end
    cmd, rest = OX.Lower(cmd), OX.Trim(rest or "")
    local known = { watch = true, freecam = true, spot = true, spots = true, tour = true }
    if not known[cmd] then return end
    if not SP.Spectating() then SP.Note("!" .. cmd .. " works while you're spectating") return end
    if cmd == "watch" then
        if rest == "" then
            local list = SP.AlivePlayers()
            SP.Note(#list > 0 and ("!watch <number or name>:  " .. SP.ListText(list)) or "Nobody left to watch")
            return
        end
        local p, err = SP.Find(rest)
        if p then SP.Watch(p) else SP.Note(err) end
    elseif cmd == "freecam" then
        SP.KeyFree()
    elseif cmd == "spots" then
        SP.Note("Spots on " .. SP.MapKey() .. ":  " .. SP.SpotList())
    elseif cmd == "tour" then
        SP.KeyTour()
    elseif cmd == "spot" then
        local sub, arg = rest:match("^(%a+)%s*(.*)$")
        sub = OX.Lower(sub or "")
        if sub == "save" or sub == "add" then
            if arg == "" then SP.Note("Use !spot save <name>") return end
            local loc, rot = SP.CameraNow()
            if SP.cam then loc, rot = SP.pos, { Pitch = SP.pitch, Yaw = SP.yaw } end
            if not loc then SP.Note("No camera to save") return end
            local list, m = SP.MapSpots()
            for i = #list, 1, -1 do if OX.Lower(list[i].name) == OX.Lower(arg) then table.remove(list, i) end end
            table.insert(list, { name = arg:gsub("|", "/"), x = loc.X, y = loc.Y, z = loc.Z, pitch = rot.Pitch, yaw = rot.Yaw })
            SP.SaveSpots()
            SP.Note("Saved spot " .. #list .. " '" .. arg .. "' on " .. m .. " (Alt+" .. #list .. " flies there)")
        elseif sub == "del" or sub == "delete" or sub == "remove" then
            local list = SP.MapSpots()
            for i = #list, 1, -1 do
                if OX.Lower(list[i].name) == OX.Lower(arg) or tostring(i) == arg then
                    local name = list[i].name
                    table.remove(list, i); SP.SaveSpots(); SP.Note("Removed spot '" .. name .. "'")
                    return
                end
            end
            SP.Note("No spot '" .. arg .. "'")
        elseif rest == "" then
            SP.Note("Spots: " .. SP.SpotList() .. "   (!spot save <name> adds one)")
        else
            SP.GoSpot(rest)
        end
    end
end

SP.LoadSpots()
local PollChat = OX.ChatPoller(SP.OnChat)
OX.GameLoop(250, function()
    pcall(PollChat)
    local ok, err = pcall(SP.Tick)
    if not ok and SP.tickErr ~= err then SP.tickErr = err; Log("tick: " .. tostring(err)) end
end)
OX.GameLoop(16, function()
    if not SP.cam then return end
    local ok, err = pcall(SP.CamTick)
    if not ok then Log("free camera: " .. tostring(err)); SP.FreeOff(true) end
end)
Log("loaded: PgDn/PgUp switch, Home leader, End auto-follow, F3 free camera, F4 panel, Alt+1-9 spots, !watch <name>")
