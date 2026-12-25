--[[
    OXShieldWatch (2026-11-30) - DIAGNOSTIC for the "shield popping" bug.
    Report: after a short freeze the HUD shows ~2 shield, but the game treats you as
    having full shields when you get shot, and it stays stuck that way.

    The shield ("Armor" in code) lives in two places:
      REAL: Pawn.HealthComponent.HealthAttributeSet.Armor (what damage uses)
      HUD : SC1047PlayerHealthViewModel.CurrentArmor      (what the bar shows)
    4x a second, in a match, this reads both for the local player and logs
      [OXShield] MISMATCH real=.. hud=.. (after a ..ms freeze)  when they disagree,
    and a line every time either one changes, so the log shows the exact sequence.

    2026-12-15: reads MY bar straight from my PlayerState's view-model component (before, the bars were listed once per
    match and mine was often not in the list, so a teammate's was compared). And it now FIXES a stuck bar: it replays the
    engine's own "armor changed" notification (HealthAttributeSet:OnRep_Armor) with the CURRENT value, which makes the HUD
    redraw from the real number. It never changes the shield itself. Clients only, at most 3 tries per stuck bar.
    nofix.txt next to this mod turns the fix off (log only).
]]
local OX = require("OXCommon")
local BaseLog = OX.Logger("OXShield")
-- 2026-12-11: UE4SS.log is wiped on every game start, so the evidence vanished between sessions.
-- Everything is also appended to OXShieldWatch\shield_log.txt (trimmed when it passes ~2 MB).
local DIR = (debug.getinfo(1, "S").source:match("^@(.*[\\/])") or ""):gsub("[Ss]cripts[\\/]$", "")
local FILE = DIR .. "shield_log.txt"
do
    local f = io.open(FILE, "r")
    if f then
        local size = f:seek("end"); f:close()
        if size and size > 2000000 then os.rename(FILE, FILE .. ".old") end
    end
end
local function Log(msg)
    BaseLog(msg)
    local f = io.open(FILE, "a")
    if f then f:write(os.date("%Y-%m-%d %H:%M:%S "), msg, "\n"); f:close() end
end
Log("---- game started ----")

local VMs, VMWorld, LastScan = {}, 0, -100
local VMOwner = {}          -- vm address -> address of the PlayerState it belongs to (2026-12-12)
local Last = { real = nil, hud = nil, t = os.clock(), mismatchSince = nil, reported = false }

local function AttrValue(set, name)
    local v = nil
    pcall(function() v = set[name].CurrentValue end)
    return type(v) == "number" and v or nil
end

local function Real()
    local ps = OX.LocalPS()
    local pawn = ps and OX.Prop(ps, "PawnPrivate") or nil
    if not OX.Valid(pawn) then return nil end
    local hc = OX.Prop(pawn, "HealthComponent")
    local set = OX.Valid(hc) and OX.Prop(hc, "HealthAttributeSet") or nil
    if not OX.Valid(set) then return nil end
    return AttrValue(set, "Armor"), AttrValue(set, "MaxArmor"), AttrValue(set, "Health")
end

-- the HUD view model(s): found once per match (one search), then cached
local function HudVMs(gs)
    local a = OX.Addr(gs)
    local valid = {}
    for _, vm in ipairs(VMs) do if OX.Valid(vm) then table.insert(valid, vm) end end
    VMs = valid
    if (a ~= VMWorld or #VMs == 0) and os.clock() - LastScan > 15 then
        LastScan = os.clock()
        VMWorld = a
        VMs = {}
        VMOwner = {}
        local list = nil
        pcall(function() list = FindAllOf("SC1047PlayerHealthViewModel") end)
        if type(list) == "table" then
            for _, vm in ipairs(list) do if OX.Valid(vm) and not OX.IsCDO(vm) then table.insert(VMs, vm) end end
        end
        Log("found " .. #VMs .. " health view model(s)")
        -- which bar is which: each model's owner chain (read-only, once per search)
        for i, vm in ipairs(VMs) do
            local chain, o = {}, vm
            for _ = 1, 4 do
                local nxt = nil
                if OX.Valid(o) then pcall(function() nxt = o:GetOuter() end) end
                if not OX.Valid(nxt) then break end
                o = nxt
                if OX.ClassName(o):find("PlayerState") then VMOwner[OX.Addr(vm)] = OX.Addr(o) end
                local nm = ""
                pcall(function() nm = o:GetFName():ToString() end)
                table.insert(chain, OX.ClassName(o) .. ":" .. nm)
            end
            Log(string.format("  model %d owner: %s", i, table.concat(chain, " < ")))
        end
    end
    return VMs
end

-- my own bar: PlayerState -> GF1047ViewModelControllerComponent -> health controller -> PlayerHealthVM
local VMC_CLASS, Mine, MinePS, MineAt, MineSaid = nil, nil, 0, -10, nil
local function MyVM(ps)
    local a = OX.Addr(ps)
    if a == MinePS and OX.Valid(Mine) then return Mine end
    if a == MinePS and os.clock() - MineAt < 2 then return nil end
    MinePS, MineAt, Mine = a, os.clock(), nil
    VMC_CLASS = OX.Valid(VMC_CLASS) and VMC_CLASS or StaticFindObject("/Script/GameFramework1047.GF1047ViewModelControllerComponent")
    if not OX.Valid(VMC_CLASS) then return nil end
    local comp = OX.Call(ps, "GetComponentByClass", VMC_CLASS)
    if not OX.Valid(comp) then return nil end
    OX.EachObj(OX.Prop(comp, "ViewModelControllers"), function(c)
        if not Mine and OX.ClassName(c):find("PlayerHealthViewModelController", 1, true) then
            local vm = OX.Prop(c, "PlayerHealthVM")
            if OX.Valid(vm) then Mine = vm end
        end
    end)
    local said = a .. (Mine and "+" or "-")                 -- once per player state, not every 2 s
    if said ~= MineSaid then MineSaid = said; Log(Mine and "my own bar found through my player state" or "my own bar not found yet") end
    return Mine
end

local NOFIX = false
do local f = io.open(DIR .. "nofix.txt", "r"); if f then f:close(); NOFIX = true end end
local FixTries, FixAt = 0, -10
local function Resync(real, hud)
    if NOFIX or FixTries >= 3 or os.clock() - FixAt < 1 or OX.IsHost() then return end
    local pawn = OX.Prop(OX.LocalPS(), "PawnPrivate")
    if not OX.Valid(pawn) or OX.Bool(OX.Prop(pawn, "bTearOff")) then return end          -- never touch a dying character
    local hc = OX.Prop(pawn, "HealthComponent")
    local set = OX.Valid(hc) and OX.Prop(hc, "HealthAttributeSet") or nil
    if not OX.Valid(set) then return end
    FixTries, FixAt = FixTries + 1, os.clock()
    local ok, err = pcall(function() set:OnRep_Armor(set.Armor) end)
    Log(string.format("RESYNC try %d: real=%.0f hud=%.0f %s", FixTries, real, hud, ok and "sent" or ("failed: " .. tostring(err))))
end

local function Tick()
    local now = os.clock()
    local gap = now - Last.t
    Last.t = now
    local gs = OX.GetGameState()
    if not OX.InMatch(gs) then Last.real, Last.hud, Last.mismatchSince = nil, nil, nil return end
    local real, maxReal, health = Real()
    if real == nil then return end
    -- 2026-12-25 (Plaiz's log: real=0/0 for whole matches, 30 ms searches and 489 "not found" lines): a mode without shields has no
    -- bar to compare. Read again every tick, so it starts as soon as there is a shield.
    if real <= 0 and (maxReal or 0) <= 0 then Last.real, Last.hud, Last.mismatchSince, Last.reported = nil, nil, nil, false return end
    -- 2026-12-12: the bar that belongs to MY PlayerState (owner chain). The old "closest value" guess raised
    -- false alarms (16 s when max shield went to 75) and missed real ones (real 51, bar 18). Guess only if no owner.
    local myPS = OX.LocalPS()
    local myAddr = myPS and OX.Addr(myPS) or 0
    local hud, guess, hudList = nil, nil, {}
    local own = myPS and MyVM(myPS) or nil
    if own then hud = tonumber(OX.Prop(own, "CurrentArmor")) end
    if hud then table.insert(hudList, string.format("*%.0f", hud)) end
    for _, vm in ipairs(hud and {} or HudVMs(gs)) do
        local v = tonumber(OX.Prop(vm, "CurrentArmor"))
        local alive = OX.Prop(vm, "bIsAlive")
        if v then
            local mine = myAddr ~= 0 and VMOwner[OX.Addr(vm)] == myAddr
            table.insert(hudList, string.format("%s%.0f%s", mine and "*" or "", v, alive == false and "(dead)" or ""))
            if mine then hud = v end
            if guess == nil or math.abs(v - real) < math.abs(guess - real) then guess = v end
        end
    end
    local guessed = hud == nil
    if guessed then hud = guess end
    local freeze = gap > 0.4 and string.format(" (after a %.0f ms freeze)", gap * 1000) or ""
    if Last.real == nil or math.abs(real - Last.real) >= 1 or (hud and Last.hud and math.abs(hud - Last.hud) >= 1) then
        Log(string.format("real=%.0f/%.0f hud=%s hp=%.0f%s", real, maxReal or 0, table.concat(hudList, ","),
            health or 0, freeze))
    end
    Last.real, Last.hud = real, hud
    if hud ~= nil and math.abs(real - hud) >= 5 then
        Last.mismatchSince = Last.mismatchSince or now
        -- the HUD normally catches up within a few frames; 0.75 s apart = stuck
        if now - Last.mismatchSince >= 0.75 and not Last.reported then
            Last.reported = true
            Log(string.format("MISMATCH real=%.0f hud=%.0f for %.1f s%s%s", real, hud, now - Last.mismatchSince, freeze,
                guessed and " (bar guessed - owner unknown)" or ""))
        end
        if Last.reported and not guessed then Resync(real, hud) end
    else
        if Last.reported then
            Log(string.format("back in sync after %.1f s (real=%.0f hud=%s)", now - (Last.mismatchSince or now), real,
                tostring(hud)))
        end
        Last.mismatchSince, Last.reported = nil, false
        FixTries = 0
    end
end

-- THE HOST SENDS SHIELDS AT ONCE (2026-12-17, owner: shields can't be popped in a full lobby, worst for players far from the host).
-- Health and shield belong to the player state. The engine sends a quiet one less and less often (down to twice a second, and our
-- BR profile switches that saver on). Now real players' states keep at least 20 looks a second, and every change goes out at once.
local Push = { world = 0, set = {}, was = {}, n = 0 }
local function HostPush()
    local gs = OX.GetGameState()
    if not OX.InMatch(gs) or not OX.IsHost(gs) then return end
    local w = OX.Addr(gs)
    if Push.world ~= w then Push = { world = w, set = {}, was = {}, n = 0 } end
    for _, ps in ipairs(OX.PlayerStates(gs)) do
        local k = OX.Addr(ps)
        if Push.set[k] == nil then
            Push.set[k] = not OX.PSIsBot(ps)
            if Push.set[k] then
                local was, full = tonumber(OX.Prop(ps, "MinNetUpdateFrequency")), tonumber(OX.Prop(ps, "NetUpdateFrequency"))
                if was and was < 20 then pcall(function() ps.MinNetUpdateFrequency = 20.0 end) end
                if full and full < 20 then pcall(function() ps.NetUpdateFrequency = 20.0 end) end
                Push.n = Push.n + 1
                if Push.n == 1 then
                    Log(string.format("host: shields are sent at least %s times a second (was %s, at most %s)", tostring(OX.Prop(ps, "MinNetUpdateFrequency")), tostring(was), tostring(full)))
                end
            end
        end
        if Push.set[k] then
            local set = OX.Prop(ps, "HealthAttributeSet")
            local now = OX.Valid(set) and ((AttrValue(set, "Armor") or 0) * 1000 + (AttrValue(set, "Health") or 0)) or nil
            if now and now ~= Push.was[k] then
                Push.was[k] = now
                pcall(function() ps:ForceNetUpdate() end)
            end
        end
    end
end
OX.GameLoop(100, function()
    if Push.err then return end
    local ok, err = pcall(HostPush)
    if not ok then Push.err = true; Log("host push ERROR: " .. tostring(err)) end
end)

OX.GameLoop(250, function()
    local ok, err = pcall(Tick)
    if not ok then Log("ERROR: " .. tostring(err)) end
end)
Log("Loaded: compares the real shield with your HUD bar and resyncs a stuck bar" .. (NOFIX and " (fix OFF: nofix.txt)" or ""))
