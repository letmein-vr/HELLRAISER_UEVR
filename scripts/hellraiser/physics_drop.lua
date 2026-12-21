-- Physics for items dropped by the manual reload (Hellraiser, 2026-12-21; port of the Outer Worlds 2 module
-- ow2/physics_drop.lua, CONFIRMED there 2026-12-19): the ejected magazine, a magazine / shell / speedloader let go of in
-- the left hand.
--
-- Every drop gets its own body: a BoxComponent on a spawned helper actor, simulating (Chaos), with the visible copy (the
-- manual reload's isolated magazine copy) attached to it at its current world pose - it tumbles, bounces and slides with
-- the box. The caller says where the box goes and how big it is (spec).
--   * collision: PhysicsActor, then Pawn (the player's capsule is ObjectType Pawn, profile PlayerCapsule), Visibility,
--     Camera and Hellraiser's blocking trace channels (Projectile, Sound, AbilityTargeting, RangedWeapon,
--     TelekinesisTarget) ignored: a magazine at the feet never pushes the player, blocks a step, stops a bullet or gets
--     picked by an ability / interaction trace. Continuous collision (CCD, with the bone name - without it the call does
--     nothing, OW2 2026-12-19) so small fast items do not pass through floors.
--   * the copy keeps living on its own helper actor (attached, not welded); the body is never on the pawn.
--   * lifetime: removed after `life` seconds or when more than `maxCount` are down (oldest first), or if one falls out
--     of the world. Forgotten (not touched) on level change, destroyed on script reset.
-- M.sample / M.velocity: positions per key over the last ~60 ms, for the gun's and the held item's velocity at release.

local uevrUtils = require('libs/uevr_utils')

local M = {}

-- ECollisionChannel: Pawn, Visibility, Camera + GameTraceChannel1 Projectile (14), 3 Sound (16), 7 AbilityTargeting (20),
-- 10 RangedWeapon (23), 12 TelekinesisTarget (25) - the Hellraiser channels that block by default
-- (Default__CollisionProfile.DefaultChannelResponses, MCP 2026-12-21)
local IGNORED_CHANNELS = { 2, 3, 4, 14, 16, 20, 23, 25 }
local RESP_IGNORE = 0
local QUERY_AND_PHYSICS = 3                       -- ECollisionEnabled
local COLLISION_PROFILE = "PhysicsActor"
local KEEP_WORLD = 1                              -- EAttachmentRule
local FALL_LIMIT_CM = 5000                        -- below its start: fell out of the world
local EXISTS_GRACE_S = 1.0                        -- a fresh component can read "not existing" until the backend adopts it
local SAMPLE_KEEP_S = 0.3
local MAX_SPEED = 900.0                           -- cm/s

local bodies = {}   -- { box, visual, t0, z0, onExpire, prev, half, label, id }
local samples = {}  -- [key] = list of { t, X, Y, Z }

local function fname(s) return uevrUtils.fname_from_string(s) end
local function vec(v) return uevrUtils.vector(v.X, v.Y, v.Z) end

local function exists(obj)
    if obj == nil then return false end
    local ok, r = pcall(function() return UEVR_UObjectHook.exists(obj) end)
    return ok and r == true
end

-- rare events only (a failed CCD setup, an anti-tunnel catch, a trace error); set by the caller: function(text)
M.diagLog = nil

-- ---------------------------------------------------------------------------------------------------------------
-- velocity from recent positions
-- ---------------------------------------------------------------------------------------------------------------
function M.sample(key, now, loc)
    if loc == nil then return end
    local list = samples[key]
    if list == nil then list = {} samples[key] = list end
    list[#list + 1] = { t = now, X = loc.X, Y = loc.Y, Z = loc.Z }
    while #list > 2 and now - list[1].t > SAMPLE_KEEP_S do table.remove(list, 1) end
end

-- cm/s over about `window` seconds (default 0.06), capped; nil without two samples
function M.velocity(key, window)
    local list = samples[key]
    if list == nil or #list < 2 then return nil end
    local last = list[#list]
    local first = list[1]
    for i = #list - 1, 1, -1 do
        first = list[i]
        if last.t - first.t >= (window or 0.06) then break end
    end
    local dt = last.t - first.t
    if dt < 0.005 then return nil end
    local v = { X = (last.X - first.X) / dt, Y = (last.Y - first.Y) / dt, Z = (last.Z - first.Z) / dt }
    local s = math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
    if s > MAX_SPEED then v = { X = v.X * MAX_SPEED / s, Y = v.Y * MAX_SPEED / s, Z = v.Z * MAX_SPEED / s } end
    return v
end

function M.clearSamples(key)
    if key == nil then samples = {} else samples[key] = nil end
end

-- ---------------------------------------------------------------------------------------------------------------
-- drop
-- ---------------------------------------------------------------------------------------------------------------
local function destroyBox(box)
    if box == nil then return end
    pcall(function() box:SetSimulatePhysics(false) end)
    pcall(function() uevrUtils.destroyComponent(box, true, false) end)
end

-- spec = { center = {X,Y,Z} world cm, rot = {Pitch,Yaw,Roll} world, extent = {X,Y,Z} half size cm,
--          vel = {X,Y,Z} cm/s, spin = {X,Y,Z} deg/s, mass = kg, label = text }
-- onExpire(visual, why) is called when the item is removed. Returns true, or false + the reason (the caller falls back).
function M.drop(visual, spec, onExpire)
    if visual == nil or spec == nil then return false, "no visual / spec" end
    local box = nil
    local ok, err = pcall(function()
        box = uevrUtils.create_component_of_class("Class /Script/Engine.BoxComponent", true, nil, false, nil, "hr_phys_drop")
        if box == nil then error("BoxComponent not created") end
        pcall(function() box:SetHiddenInGame(true, false) end)
        pcall(function() box:SetVisibility(false, false) end)
        local e = spec.extent
        box:SetBoxExtent(uevrUtils.vector(math.max(0.3, e.X), math.max(0.3, e.Y), math.max(0.3, e.Z)), false)
        box:K2_SetWorldLocationAndRotation(vec(spec.center), uevrUtils.rotator(spec.rot.Pitch, spec.rot.Yaw, spec.rot.Roll),
            false, reusable_hit_result, true)
        pcall(function() box:SetCollisionProfileName(fname(COLLISION_PROFILE), true) end)
        box:SetCollisionEnabled(QUERY_AND_PHYSICS)
        for _, ch in ipairs(IGNORED_CHANNELS) do
            pcall(function() box:SetCollisionResponseToChannel(ch, RESP_IGNORE) end)
        end
        local ccdOk, ccdErr = pcall(function() box:SetUseCCD(true, fname("None")) end)
        if not ccdOk and M.diagLog ~= nil then M.diagLog("SetUseCCD failed: " .. tostring(ccdErr)) end
        pcall(function() box:SetMassOverrideInKg(fname("None"), spec.mass or 0.4, true) end)
        -- the copy rides the box from where it is now (no weld: its collision is off)
        visual:K2_AttachToComponent(box, fname(""), KEEP_WORLD, KEEP_WORLD, KEEP_WORLD, false)
        box:SetSimulatePhysics(true)
        local sim = false
        pcall(function() sim = box:IsSimulatingPhysics(fname("None")) == true end)
        if not sim then error("the box does not simulate") end
        box:SetPhysicsLinearVelocity(vec(spec.vel or { X = 0, Y = 0, Z = 0 }), false, fname("None"))
        box:SetPhysicsAngularVelocityInDegrees(vec(spec.spin or { X = 0, Y = 0, Z = 0 }), false, fname("None"))
    end)
    if not ok then
        pcall(function() visual:K2_DetachFromComponent(KEEP_WORLD, KEEP_WORLD, KEEP_WORLD) end)
        destroyBox(box)
        return false, tostring(err)
    end
    bodies[#bodies + 1] = { box = box, visual = visual, t0 = os.clock(), z0 = spec.center.Z, onExpire = onExpire,
                            prev = { X = spec.center.X, Y = spec.center.Y, Z = spec.center.Z },
                            half = math.min(spec.extent.X, spec.extent.Y, spec.extent.Z),
                            label = spec.label, id = (#bodies + 1) .. "@" .. string.format("%.2f", os.clock()) }
    return true
end

-- Anti-tunnel backstop: a Visibility trace from last tick's position to this one (the player's capsule and the physics
-- boxes, the box's own included, ignore Visibility); if it crossed a surface, the box goes back onto it and bounces off
-- (velocity reflected, RESTITUTION). (An object-type trace WorldStatic + WorldDynamic was tried first: UEVR's Lua
-- rejects that call, "Invalid argument type for ArrayProperty<ObjectProperty>", 2026-12-21.)
local RESTITUTION = 0.3
local TRACE_VISIBILITY = 0     -- ETraceTypeQuery: TraceTypeQuery1 = Visibility
local function traceWorld(world, a, b, hit)
    return kismet_system_library:LineTraceSingle(world, a, b, TRACE_VISIBILITY, false, {}, 0, hit, true,
        zero_color, zero_color, 0.0)
end

local function antiTunnel(b)
    local cur = b.box:K2_GetComponentLocation()
    local p = b.prev
    b.prev = { X = cur.X, Y = cur.Y, Z = cur.Z }
    local dx, dy, dz = cur.X - p.X, cur.Y - p.Y, cur.Z - p.Z
    if dx * dx + dy * dy + dz * dz < 1.0 then return end -- < 1 cm moved
    local world = uevrUtils.get_world()
    if world == nil or kismet_system_library == nil then return end
    local traceHit = reusable_hit_result
    local hit = traceWorld(world, uevrUtils.vector(p.X, p.Y, p.Z), uevrUtils.vector(cur.X, cur.Y, cur.Z), traceHit)
    if not hit or traceHit.bStartPenetrating then return end
    -- plain copies: the hit struct is shared (reusable_hit_result) and the set-location call below writes into it
    local loc = { X = traceHit.Location.X, Y = traceHit.Location.Y, Z = traceHit.Location.Z }
    local n = { X = traceHit.ImpactNormal.X, Y = traceHit.ImpactNormal.Y, Z = traceHit.ImpactNormal.Z }
    local lift = (b.half or 1.0) + 0.3
    local back = { X = loc.X + n.X * lift, Y = loc.Y + n.Y * lift, Z = loc.Z + n.Z * lift }
    local v = b.box:GetPhysicsLinearVelocity(fname("None"))
    local vn = v.X * n.X + v.Y * n.Y + v.Z * n.Z
    local nv = { X = v.X, Y = v.Y, Z = v.Z }
    if vn < 0 then
        local k = (1 + RESTITUTION) * vn
        nv = { X = v.X - k * n.X, Y = v.Y - k * n.Y, Z = v.Z - k * n.Z }
    end
    b.box:K2_SetWorldLocation(uevrUtils.vector(back.X, back.Y, back.Z), false, reusable_hit_result, true)
    b.box:SetPhysicsLinearVelocity(uevrUtils.vector(nv.X, nv.Y, nv.Z), false, fname("None"))
    b.prev = back
    b.caught = (b.caught or 0) + 1
    if M.diagLog ~= nil then
        M.diagLog(string.format("phys anti-tunnel %s %s: crossed a surface at (%.1f, %.1f, %.1f) moving %.0f cm/s, put back (#%d)",
            tostring(b.label or "?"), b.id, loc.X, loc.Y, loc.Z, math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z), b.caught))
    end
end

local function removeBody(i, why)
    local b = table.remove(bodies, i)
    if b == nil then return end
    if b.onExpire ~= nil then pcall(b.onExpire, b.visual, why) end
    destroyBox(b.box)
end

-- every tick: lifetime, count cap, fell out of the world
function M.tick(now, life, maxCount)
    if #bodies == 0 then return end
    life = life or 20
    maxCount = maxCount or 10
    for i = #bodies, 1, -1 do
        local b = bodies[i]
        local age = now - b.t0
        local gone = age > EXISTS_GRACE_S and (not exists(b.box) or not exists(b.visual))
        if not gone then
            local okT, errT = pcall(antiTunnel, b)
            if not okT and not b.traceErr then
                b.traceErr = true
                if M.diagLog ~= nil then M.diagLog("phys anti-tunnel error: " .. tostring(errT)) end
            end
        end
        local fell = false
        if not gone then
            pcall(function() fell = b.box:K2_GetComponentLocation().Z < b.z0 - FALL_LIMIT_CM end)
        end
        if gone or fell or age > life then removeBody(i, gone and "gone" or (fell and "fell" or "life")) end
    end
    while #bodies > maxCount do removeBody(1, "cap") end
end

function M.count() return #bodies end

-- level change: everything belonged to the old world
function M.forget()
    bodies, samples = {}, {}
end

-- script reset: the components outlive the Lua state
function M.destroyAll()
    for i = #bodies, 1, -1 do removeBody(i, "reset") end
    bodies, samples = {}, {}
end

return M
