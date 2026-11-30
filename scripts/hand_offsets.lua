-- Per-weapon right-hand offsets (2026-11-30: "adjust the IK hands and hands-only hands offsets / rotations on the
-- current weapon"). Same idea as the OW2 / BL4 per-attachment "Hand Position / Rotation Offset" pairs, built for
-- Hellraiser's layout: the GUN never moves (its aim stays tuned), only the hand moves on it.
--   * Hands mode: the gun rides the raw controller (UObjectHook attachment); the glove hand is a child of the controller
--     too. Its relative transform = the hands library's own one (captured per glove) composed with the offset.
--   * IK modes: the gun is parented to the IK rig's hand_r with a cached grip (weaponhook.lua). weaponhook adds the
--     offset to the right-hand IK target (solver end_bone_offset / end_bone_rotation) and moves the cached grip by its
--     inverse, so the hand moves and the gun stays where it was. weapon_recoil.lua / two_handed.lua read the same
--     effective target through weaponhook (_G.hrIKKickInfo / _G.hrIKWeaponBase).
-- Values are saved per attachment id (the held weapon, attachments.getActiveAttachmentID) in data/hr_hand_offsets.json:
--   { [id] = { hl = {x,y,z}, hr = {p,y,r}, il = {x,y,z}, ir = {p,y,r} } }  (h = Hands mode, i = IK modes)
-- Offsets are in the hand's own frame (cm / deg): rotation turns the hand about its wrist.
-- API: _G.hrHandOffset(ik) -> loc {x,y,z}, rot {p,y,r} for the held weapon (zeros when none).

local uevrUtils = require('libs/uevr_utils')
local configui = require('libs/configui')
local attachments = require('libs/attachments')
local hands = nil
pcall(function() hands = require('libs/hands') end)

local SAVE_FILE = "hr_hand_offsets.json"
local REAPPLY_AFTER_S = { 0.3, 1.0, 2.0 }   -- the hands library may set the glove again after a weapon change

_G.HR_SECTIONS = _G.HR_SECTIONS or {}
table.insert(_G.HR_SECTIONS, { order = 1.6, label = "Weapon Hand Offset (this weapon)", layout = {
    { widgetType = "text", id = "ho_weapon", label = "Weapon: -" },
    { widgetType = "text", label = "Hands mode - right hand on this weapon (hand frame):" },
    { widgetType = "drag_float3", id = "ho_hands_loc", label = "Hands: position offset (cm)", initialValue = { 0.0, 0.0, 0.0 }, range = {-20, 20}, speed = 0.05 },
    { widgetType = "drag_float3", id = "ho_hands_rot", label = "Hands: rotation offset (pitch / yaw / roll)", initialValue = { 0.0, 0.0, 0.0 }, range = {-90, 90}, speed = 0.2 },
    { widgetType = "text", label = "IK modes - right hand on this weapon (hand frame):" },
    { widgetType = "drag_float3", id = "ho_ik_loc", label = "IK: position offset (cm)", initialValue = { 0.0, 0.0, 0.0 }, range = {-20, 20}, speed = 0.05 },
    { widgetType = "drag_float3", id = "ho_ik_rot", label = "IK: rotation offset (pitch / yaw / roll)", initialValue = { 0.0, 0.0, 0.0 }, range = {-90, 90}, speed = 0.2 },
    { widgetType = "button", id = "ho_reset", label = "Reset this weapon's hand offsets", size = {240, 22} },
}})

local function log(s) pcall(function() uevr.params.functions.log_info("[hand_offsets] " .. s) end) end

local data = {}
pcall(function() local d = json.load_file(SAVE_FILE) if type(d) == "table" then data = d end end)
local function save() pcall(function() json.dump_file(SAVE_FILE, data, 1) end) end

local FIELDS = { hl = "ho_hands_loc", hr = "ho_hands_rot", il = "ho_ik_loc", ir = "ho_ik_rot" }

local function vec3(v)
    if type(v) ~= "table" and type(v) ~= "userdata" then return { 0, 0, 0 } end
    local ok, x, y, z = pcall(function() return v.X or v.x or v[1], v.Y or v.y or v[2], v.Z or v.z or v[3] end)
    if ok and type(x) == "number" and type(y) == "number" and type(z) == "number" then return { x, y, z } end
    return { 0, 0, 0 }
end
local function isZero(v) return v == nil or (math.abs(v[1]) < 1e-4 and math.abs(v[2]) < 1e-4 and math.abs(v[3]) < 1e-4) end

local currentId = nil
local function weaponId()
    local id = nil
    pcall(function() id = attachments.getActiveAttachmentID(Handed.Right) end)
    if id == "" then id = nil end
    return id
end

local function offsetOf(id, ik)
    local e = id ~= nil and data[id] or nil
    local l = e and e[ik and "il" or "hl"] or nil
    local r = e and e[ik and "ir" or "hr"] or nil
    return vec3(l), vec3(r)
end

-- for weaponhook.lua (IK): the held weapon's IK offset
_G.hrHandOffset = function(ik)
    return offsetOf(currentId, ik == true)
end
-- bumped on every change, so weaponhook re-targets without comparing tables
_G.hrHandOffsetVersion = 0

local function loadUI(id)
    currentId = id
    pcall(function() configui.setLabel("ho_weapon", "Weapon: " .. tostring(id or "none")) end)
    local e = id ~= nil and data[id] or {}
    for f, wid in pairs(FIELDS) do
        local v = vec3(e[f])
        pcall(function() configui.setValue(wid, { v[1], v[2], v[3] }, true) end)
    end
end

-- -------------------------------------------------------------------------------------------------------------------
-- Hands mode: the right glove's relative transform = the library's own (captured per glove) * offset (hand frame)
-- -------------------------------------------------------------------------------------------------------------------
local glove = { comp = nil, addr = nil, base = nil, applied = nil }
local reapplyAt = {}

local function isIK() return _G.getHandsMode ~= nil and _G.getHandsMode() == 2 end

local function gloveAddr(c)
    local ok, a = pcall(function() return c:get_address() end)
    return ok and a or nil
end

local function applyGlove(force)
    if isIK() or hands == nil then return end
    -- two-handing / a recoil kick own the right glove meanwhile (both restore the relative they captured)
    if _G.isTwoHandingActive == true then return end
    local c = nil
    pcall(function() c = hands.getHandComponent(Handed.Right) end)
    if c == nil then glove = { comp = nil } return end
    local a = gloveAddr(c)
    if a == nil then return end
    if glove.addr ~= a then
        -- a new glove: the library's own placement (libs/hands.lua getCreatedRelative; its current relative only as a
        -- fallback - after a script reset that could already carry an offset)
        local ok = pcall(function()
            local base = hands.getCreatedRelative ~= nil and hands.getCreatedRelative(c) or nil
            if base == nil then
                local l, r = c.RelativeLocation, c.RelativeRotation
                base = { loc = { X = l.X, Y = l.Y, Z = l.Z }, rot = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } }
            end
            glove = { comp = c, addr = a, base = base }
        end)
        if not ok then return end
        force = true
    end
    local l, r = offsetOf(currentId, false)
    local key = string.format("%s|%.4f,%.4f,%.4f|%.4f,%.4f,%.4f", tostring(currentId), l[1], l[2], l[3], r[1], r[2], r[3])
    if not force and glove.applied == key then return end
    local ok, err = pcall(function()
        local b = glove.base
        local baseT = kismet_math_library:MakeTransform(uevrUtils.vector(b.loc.X, b.loc.Y, b.loc.Z),
            uevrUtils.rotator(b.rot.Pitch, b.rot.Yaw, b.rot.Roll), uevrUtils.vector(1, 1, 1))
        local offT = kismet_math_library:MakeTransform(uevrUtils.vector(l[1], l[2], l[3]),
            uevrUtils.rotator(r[1], r[2], r[3]), uevrUtils.vector(1, 1, 1))
        local t = kismet_math_library:ComposeTransforms(offT, baseT)   -- offset in the hand's own frame
        local tl = t.Translation
        local tr = kismet_math_library:Quat_Rotator(t.Rotation)
        local s = c.RelativeScale3D
        uevrUtils.set_component_relative_transform(c, { X = tl.X, Y = tl.Y, Z = tl.Z },
            { Pitch = tr.Pitch, Yaw = tr.Yaw, Roll = tr.Roll }, { X = s.X, Y = s.Y, Z = s.Z })
    end)
    if ok then glove.applied = key else log("glove: " .. tostring(err)) end
end

local function scheduleReapply()
    local now = os.clock()
    reapplyAt = {}
    for _, d in ipairs(REAPPLY_AFTER_S) do reapplyAt[#reapplyAt + 1] = now + d end
end

-- -------------------------------------------------------------------------------------------------------------------
-- panel
-- -------------------------------------------------------------------------------------------------------------------
for f, wid in pairs(FIELDS) do
    configui.onUpdate(wid, function(value)
        if currentId == nil then return end
        data[currentId] = data[currentId] or {}
        local v = vec3(value)
        data[currentId][f] = (not isZero(v)) and v or nil
        if next(data[currentId]) == nil then data[currentId] = nil end
        save()
        _G.hrHandOffsetVersion = (_G.hrHandOffsetVersion or 0) + 1
        applyGlove(true)
    end)
end
configui.onUpdate("ho_reset", function()
    if currentId == nil then return end
    data[currentId] = nil
    save()
    _G.hrHandOffsetVersion = (_G.hrHandOffsetVersion or 0) + 1
    uevrUtils.setTimeout(1, function() loadUI(currentId) applyGlove(true) end)
end)

-- -------------------------------------------------------------------------------------------------------------------
-- tick: follow the held weapon; re-apply the glove after weapon / glove / mode changes
-- -------------------------------------------------------------------------------------------------------------------
local nextPoll, lastMode = 0, nil
uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta)
    local now = os.clock()
    if now < nextPoll then return end
    nextPoll = now + 0.1
    local id = weaponId()
    local mode = isIK()
    if id ~= currentId then
        loadUI(id)
        _G.hrHandOffsetVersion = (_G.hrHandOffsetVersion or 0) + 1
        applyGlove(true)
        scheduleReapply()
    elseif mode ~= lastMode then
        glove = { comp = nil }
        scheduleReapply()
    end
    lastMode = mode
    for i = #reapplyAt, 1, -1 do
        if now >= reapplyAt[i] then table.remove(reapplyAt, i) applyGlove(true) end
    end
    applyGlove(false)   -- picks up a rebuilt glove
end)

uevrUtils.registerPreLevelChangeCallback(function()
    glove = { comp = nil }
    currentId = nil
end)

log("loaded, " .. (function() local n = 0 for _ in pairs(data) do n = n + 1 end return n end)() .. " weapons with offsets")
