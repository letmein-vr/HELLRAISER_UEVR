-- Two-handed weapon aiming for Hellraiser (copied from the Outer Worlds 2 profile, itself ported from the Cronos profile's
-- two_handed_integration.lua, reduced to the weapon-aiming part and driven by uevrlib).
--
-- Only attachments flagged "Two Handed" in Attachment Configuration (attachments_parameters.json
-- "two_handed": true) can be two-handed. To grab: bring the left controller to the fore-grip point on
-- the weapon and hold the grab button (left grip by default, or left trigger; see the panel). While held:
--   * the weapon mesh is rotated every frame so its barrel points from the right hand towards the
--     left hand (libs/two_handed_aiming.lua, applied in the post-stereo callback, i.e. after
--     UObjectHook has positioned the weapon on the right controller - same timing Cronos uses),
--   * both hand copies are parented to the weapon mesh (keeping their world transform at grab
--     time) so they stay glued to the gun while it pivots, and the left hand shows the weapon's
--     left grip pose (left_grip_weapon_<animation>, from the hands wizard),
--   * the grab button is optionally hidden from the game.
-- Releasing the button (or moving the left hand too far from the grip point) restores everything.
--
-- The fore-grip point has no socket on Hellraiser weapons (as on OW2), so it is derived per weapon: a point along the
-- line from the weapon mesh origin to the MuzzleFlashSocket (fraction), plus a per-attachment
-- offset in weapon-local space (X = barrel axis, Y = right, Z = up). Tune with the sliders in the
-- "Two-Handed" panel; values are saved per attachment id into data/two_handed_parameters.json.

local uevrUtils = require('libs/uevr_utils')
local controllers = require('libs/controllers')
local attachments = require('libs/attachments')
local hands = require('libs/hands')
local configui = require('libs/configui')
local twoHandedAiming = require('libs/two_handed_aiming')
local animation = require('libs/animation')
local pawnModule = require('libs/pawn')

local vr = uevr.params.vr

local paramsFile = "two_handed_parameters"
local params = {}      -- { [attachmentID] = { offX, offY, offZ, fraction } }
local function loadParams()
    local p = json.load_file(paramsFile .. ".json")
    if p ~= nil then params = p end
end
local function saveParams()
    json.dump_file(paramsFile .. ".json", params, 4)
end
loadParams()

-- ---------------------------------------------------------------------------------------------
-- Config UI
-- ---------------------------------------------------------------------------------------------
-- Off-hand glide (2026-10-19): accessory two-handing (pistol / revolver, Attachments > accessories) moves the left
-- hand / IK arm onto the gun's socket over this time instead of snapping (libs/hands.lua Hands mode, libs/ik.lua IK
-- modes; both default 0.15 s until the panel value arrives).
configui.onCreateOrUpdate("th_offhand_glide", function(value)
    local t = type(value) == "number" and value or 0.15
    pcall(function() require('libs/hands').setAccessoryBlendTime(t) end)
    pcall(function() require('libs/ik').setAccessoryBlendTime(t) end)
end)

-- Section of the merged "Hellraiser VR" panel (see scripts/zz_hellraiser_vr_panel.lua)
_G.HR_SECTIONS = _G.HR_SECTIONS or {}
table.insert(_G.HR_SECTIONS, { order = 2, label = "Two-Handed Aiming", layout = {
            { widgetType = "checkbox", id = "th_enabled", label = "Enable Two-Handing", initialValue = true },
            { widgetType = "checkbox", id = "th_game_left_grip", label = "Left hand takes the game's own grip (hand + fingers, measured per weapon)", initialValue = true },
            { widgetType = "text", id = "th_game_left_label", label = "Game left grip: -" },
            { widgetType = "button", id = "th_game_left_remeasure", label = "Re-measure this weapon's left grip", size = {260, 24} },
            { widgetType = "slider_float", id = "th_offhand_glide", label = "Off-hand glide time onto / off the gun when two-handing (s, 0 = snap)", initialValue = 0.15, range = {0.0, 0.6} },
            { widgetType = "combo", id = "th_grab_button", label = "Grab button", initialValue = 1, selections = {"Left grip", "Left trigger"} },
            { widgetType = "checkbox", id = "th_suppress_left_grip", label = "Hide grab button from game while two-handing", initialValue = true },
            { widgetType = "checkbox", id = "th_snap_left_hand", label = "Snap left hand to grip point", initialValue = true },
            { widgetType = "slider_float", id = "th_grab_radius", label = "Grab radius (cm)", initialValue = 14.0, range = {3.0, 40.0} },
            { widgetType = "slider_float", id = "th_release_radius", label = "Release radius (cm)", initialValue = 35.0, range = {5.0, 100.0} },
            { widgetType = "spacing" },
            { widgetType = "text", id = "th_weapon_label", label = "Weapon: none" },
            { widgetType = "text", id = "th_status_label", label = "Status: idle" },
            { widgetType = "spacing" },
            { widgetType = "text", label = "-- Grip point for the current weapon (saved per attachment)" },
            { widgetType = "slider_float", id = "th_fraction", label = "Along barrel (0=grip, 1=muzzle)", initialValue = 0.55, range = {0.0, 1.5} },
            { widgetType = "slider_float", id = "th_off_x", label = "Offset X (forward)", initialValue = 0.0, range = {-40.0, 40.0} },
            { widgetType = "slider_float", id = "th_off_y", label = "Offset Y (right)", initialValue = 0.0, range = {-40.0, 40.0} },
            { widgetType = "slider_float", id = "th_off_z", label = "Offset Z (up)", initialValue = 0.0, range = {-40.0, 40.0} },
            { widgetType = "checkbox", id = "th_show_marker", label = "Show grip point marker", initialValue = false },
            { widgetType = "spacing" },
            { widgetType = "text", label = "-- Left hand pose while two-handing (saved per attachment)" },
            { widgetType = "text", id = "th_pose_label", label = "Pose: none" },
            { widgetType = "checkbox", id = "th_apply_pose", label = "Apply captured pose while two-handing", initialValue = true },
            { widgetType = "button", id = "th_capture_pose", label = "Get left hand pose from current mesh", size = {260, 24} },
            { widgetType = "button", id = "th_clear_pose", label = "Clear left hand pose", size = {180, 24} },
            { widgetType = "spacing" },
            { widgetType = "text", label = "-- Left hand placement while two-handing, Hands mode (weapon-local, saved per attachment)" },
            { widgetType = "slider_float", id = "th_lh_off_x", label = "LH Offset X", initialValue = 0.0, range = {-30.0, 30.0} },
            { widgetType = "slider_float", id = "th_lh_off_y", label = "LH Offset Y", initialValue = 0.0, range = {-30.0, 30.0} },
            { widgetType = "slider_float", id = "th_lh_off_z", label = "LH Offset Z", initialValue = 0.0, range = {-30.0, 30.0} },
            { widgetType = "slider_float", id = "th_lh_rot_pitch", label = "LH Rot Pitch", initialValue = 0.0, range = {-180.0, 180.0} },
            { widgetType = "slider_float", id = "th_lh_rot_yaw", label = "LH Rot Yaw", initialValue = 0.0, range = {-180.0, 180.0} },
            { widgetType = "slider_float", id = "th_lh_rot_roll", label = "LH Rot Roll", initialValue = 0.0, range = {-180.0, 180.0} },
            { widgetType = "text", label = "-- Left hand placement while two-handing, IK modes (weapon-local, saved per attachment)" },
            { widgetType = "slider_float", id = "th_lh_ik_off_x", label = "IK LH Offset X", initialValue = 0.0, range = {-30.0, 30.0} },
            { widgetType = "slider_float", id = "th_lh_ik_off_y", label = "IK LH Offset Y", initialValue = 0.0, range = {-30.0, 30.0} },
            { widgetType = "slider_float", id = "th_lh_ik_off_z", label = "IK LH Offset Z", initialValue = 0.0, range = {-30.0, 30.0} },
            { widgetType = "slider_float", id = "th_lh_ik_rot_pitch", label = "IK LH Rot Pitch", initialValue = 0.0, range = {-180.0, 180.0} },
            { widgetType = "slider_float", id = "th_lh_ik_rot_yaw", label = "IK LH Rot Yaw", initialValue = 0.0, range = {-180.0, 180.0} },
            { widgetType = "slider_float", id = "th_lh_ik_rot_roll", label = "IK LH Rot Roll", initialValue = 0.0, range = {-180.0, 180.0} },
            { widgetType = "checkbox", id = "th_force", label = "Force two-handing ON (dev)", initialValue = false },
}})

-- ---------------------------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------------------------
local active = false
local currentWeaponID = nil
local lastLeftButtons = 0
local poseReapplyTimer = 0
local leftGripDown = false   -- state of the configured grab button (grip or trigger), raw, before the game sees it
local ranThisTick = false
local snapshots = {}          -- [hand] = { parent, socket, loc={X,Y,Z}, rot={Pitch,Yaw,Roll} }
local marker = nil
local hitResult = nil

local function getHitResult()
    if hitResult == nil then
        hitResult = uevrUtils.get_struct_object("ScriptStruct /Script/Engine.HitResult")
    end
    return hitResult
end

local function status(text)
    configui.setLabel("th_status_label", "Status: " .. text)
end

local function getWeaponParams(id)
    if id == nil then return nil end
    if params[id] == nil then
        params[id] = { fraction = 0.55, offX = 0, offY = 0, offZ = 0 }
    end
    return params[id]
end

-- Left-hand placement sliders: Hands mode (lh*) and IK modes (lhIk*) have their own values per weapon
local LH_SLIDERS = {
    { id = "th_lh_off_x", field = "lhOffX", ik = "lhIkOffX", ikId = "th_lh_ik_off_x" },
    { id = "th_lh_off_y", field = "lhOffY", ik = "lhIkOffY", ikId = "th_lh_ik_off_y" },
    { id = "th_lh_off_z", field = "lhOffZ", ik = "lhIkOffZ", ikId = "th_lh_ik_off_z" },
    { id = "th_lh_rot_pitch", field = "lhRotPitch", ik = "lhIkRotPitch", ikId = "th_lh_ik_rot_pitch" },
    { id = "th_lh_rot_yaw", field = "lhRotYaw", ik = "lhIkRotYaw", ikId = "th_lh_ik_rot_yaw" },
    { id = "th_lh_rot_roll", field = "lhRotRoll", ik = "lhIkRotRoll", ikId = "th_lh_ik_rot_roll" },
}

-- a weapon without IK values starts from its Hands values (copied once, separate afterwards); true = changed
local function seedIKLeftHand(p)
    local changed = false
    for _, s in ipairs(LH_SLIDERS) do
        if p[s.ik] == nil then p[s.ik] = p[s.field] or 0 changed = true end
    end
    return changed
end

-- the weapon's left-hand offset for the current hands mode: loc {X,Y,Z}, rot {Pitch,Yaw,Roll}
local function leftHandOffset(p, ik)
    local function v(s) return (ik and p[s.ik] or p[s.field]) or 0 end
    local s = LH_SLIDERS
    return { X = v(s[1]), Y = v(s[2]), Z = v(s[3]) }, { Pitch = v(s[4]), Yaw = v(s[5]), Roll = v(s[6]) }
end

-- Shows the weapon's saved values in the sliders. No callbacks (perf pass 2026-10-17): the slider callbacks only wrote
-- the same values back into params and saved two_handed_parameters.json - ~10 file writes on every weapon switch.
-- The left-hand offsets are applied on the next grab (the grip release on a weapon switch happens first).
local function loadWeaponParamsToUI(id)
    local p = getWeaponParams(id)
    if p == nil then return end
    configui.setValue("th_fraction", p.fraction or 0.55, true)
    configui.setValue("th_off_x", p.offX or 0, true)
    configui.setValue("th_off_y", p.offY or 0, true)
    configui.setValue("th_off_z", p.offZ or 0, true)
    if seedIKLeftHand(p) then saveParams() end
    for _, s in ipairs(LH_SLIDERS) do
        configui.setValue(s.id, p[s.field] or 0, true)
        configui.setValue(s.ikId, p[s.ik] or 0, true)
    end
end

for _, id in ipairs({"th_fraction", "th_off_x", "th_off_y", "th_off_z"}) do
    configui.onUpdate(id, function(value)
        local p = getWeaponParams(currentWeaponID)
        if p == nil then return end
        if id == "th_fraction" then p.fraction = value
        elseif id == "th_off_x" then p.offX = value
        elseif id == "th_off_y" then p.offY = value
        elseif id == "th_off_z" then p.offZ = value end
        saveParams()
    end)
end

-- ---------------------------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------------------------
local function alive(obj)
    if obj == nil then return false end
    local ok, r = pcall(function() return obj:get_full_name() ~= nil end)
    return ok and r
end

-- ---------------------------------------------------------------------------------------------
-- The game's own left grip (OW2 / BL4 port, 2026-11-30). The flat game hangs the gun root on Pawn.Mesh
-- weapon_jnt_r1Socket with zero relative (weaponhook.lua; BP template relative 0/0), and Pawn.Mesh keeps animating while
-- hidden (VisibilityBasedAnimTickOption 0). So the body's hand_l relative to that socket = where the game holds the gun
-- with its left hand, in the gun's own frame (AK: the handguard ~33 cm up, shotgun: the pump ~43 cm, the reload
-- recordings' idle frames). Measured once per attachment while the arms are settled (no montage, standing still,
-- steady 0.75 s) and saved as params[id].gameLeft. With th_game_left_grip the left hand's hand_l goes exactly there in
-- both hand modes, the game's finger pose is copied onto it every tick, and the grab point is that spot. A steady pose
-- off the gun is saved as { none = true }: the grip point + offsets as before.
-- ---------------------------------------------------------------------------------------------
local GAME_LEFT_BONE = "hand_l"          -- the IK left solver's end bone and the glove's cut bone too
local GUN_SOCKET = "weapon_jnt_r1Socket"
local GAME_LEFT_VERSION = 1
local RTS_COMPONENT = 2
local LEFT_SETTLE_S, LEFT_STABLE_S = 1.0, 0.75
local LEFT_STABLE_CM, LEFT_STABLE_DEG = 1.0, 3.0
local LEFT_MAX_SPEED = 20.0              -- cm/s horizontal: moving / sprinting poses hold the gun differently
local LEFT_MAX_ON_GUN_CM = 60.0          -- Hellraiser guns have no MuzzleFlashSocket: on the gun = within this of its origin
local gameLeftActive = false             -- two-handing with the left hand on the game's grip (fingers copied)

local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end
local function logInfo(msg) pcall(function() uevr.params.functions.log_info("[two_handed] " .. msg) end) end
local function unitT(component)
    return kismet_math_library:MakeTransform(component:K2_GetComponentLocation(), component:K2_GetComponentRotation(), uevrUtils.vector(1, 1, 1))
end

local function gameLeftEnabled() return configui.getValue("th_game_left_grip") ~= false end

-- the measured grip of the current attachment as a transform in the gun's frame, or nil
local function gameLeftGripT()
    if not gameLeftEnabled() or currentWeaponID == nil then return nil end
    local p = params[currentWeaponID]
    local g = p and p.gameLeft or nil
    if g == nil or g.v ~= GAME_LEFT_VERSION or g.none or g.loc == nil then return nil end
    return kismet_math_library:MakeTransform(uevrUtils.vector(g.loc.X, g.loc.Y, g.loc.Z),
        uevrUtils.rotator(g.rot.Pitch, g.rot.Yaw, g.rot.Roll), uevrUtils.vector(1, 1, 1))
end

local function updateGameLeftLabel(text)
    if text == nil then
        local p = currentWeaponID ~= nil and params[currentWeaponID] or nil
        local g = p and p.gameLeft or nil
        if not gameLeftEnabled() then text = "off"
        elseif currentWeaponID == nil then text = "-"
        elseif g == nil or g.v ~= GAME_LEFT_VERSION then text = "not measured yet (hold the gun, stand still)"
        elseif g.none then text = "the game holds this weapon one-handed (grip point used)"
        else text = string.format("(%.1f %.1f %.1f) / (%.1f %.1f %.1f)", g.loc.X, g.loc.Y, g.loc.Z, g.rot.Pitch, g.rot.Yaw, g.rot.Roll) end
    end
    pcall(function() configui.setLabel("th_game_left_label", "Game left grip: " .. text) end)
end

local function measureGameLeft(arms)
    local grip = nil
    pcall(function()
        local hand = arms:GetSocketTransform(fname(GAME_LEFT_BONE), RTS_COMPONENT)
        local sock = arms:GetSocketTransform(fname(GUN_SOCKET), RTS_COMPONENT)
        local rel = kismet_math_library:MakeRelativeTransform(hand, sock)
        local t, r = rel.Translation, kismet_math_library:Quat_Rotator(rel.Rotation)
        local onGun = math.sqrt(t.X * t.X + t.Y * t.Y + t.Z * t.Z) <= LEFT_MAX_ON_GUN_CM
        grip = { loc = { X = t.X, Y = t.Y, Z = t.Z }, rot = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll }, onGun = onGun }
    end)
    return grip
end

local function angleDelta(a, b) return math.abs((a - b + 180) % 360 - 180) end
local function gripsClose(a, b)
    local dx, dy, dz = a.loc.X - b.loc.X, a.loc.Y - b.loc.Y, a.loc.Z - b.loc.Z
    return a.onGun == b.onGun and math.sqrt(dx * dx + dy * dy + dz * dz) <= LEFT_STABLE_CM
        and angleDelta(a.rot.Pitch, b.rot.Pitch) <= LEFT_STABLE_DEG and angleDelta(a.rot.Yaw, b.rot.Yaw) <= LEFT_STABLE_DEG
        and angleDelta(a.rot.Roll, b.rot.Roll) <= LEFT_STABLE_DEG
end

-- the arms show the plain hold: no montage (equip / reload / melee / shot), no manual reload, standing still
local function armsSettled(pawn, arms)
    if _G.hrManualReloadBusy == true or _G.hrCutsceneActive == true then return false end
    local settled = false
    pcall(function()
        local anim = arms.AnimScriptInstance
        if anim:IsAnyMontagePlaying() == true then return end
        local v = pawn:GetVelocity()
        if math.sqrt(v.X * v.X + v.Y * v.Y) > LEFT_MAX_SPEED then return end
        settled = true
    end)
    return settled
end

local leftProbe = { id = nil, since = 0, last = nil, stableSince = nil }
-- called every tick while a two-handable weapon is held and not two-handed
local function probeGameLeft()
    if not gameLeftEnabled() or currentWeaponID == nil then return end
    local p = getWeaponParams(currentWeaponID)
    if p.gameLeft ~= nil and p.gameLeft.v == GAME_LEFT_VERSION then return end
    local now = os.clock()
    if leftProbe.id ~= currentWeaponID then leftProbe = { id = currentWeaponID, since = now, last = nil, stableSince = nil } end
    if now - leftProbe.since < LEFT_SETTLE_S then return end
    local pawn = uevr.api:get_local_pawn(0)
    local arms = nil
    pcall(function() arms = pawn.Mesh end)
    if not alive(arms) then return end
    local grip = armsSettled(pawn, arms) and measureGameLeft(arms) or nil
    if grip == nil then leftProbe.last, leftProbe.stableSince = nil, nil return end
    if leftProbe.last ~= nil and gripsClose(grip, leftProbe.last) then
        leftProbe.stableSince = leftProbe.stableSince or now
    else
        leftProbe.stableSince = nil
    end
    leftProbe.last = grip
    if leftProbe.stableSince == nil or now - leftProbe.stableSince < LEFT_STABLE_S then return end
    if grip.onGun then
        p.gameLeft = { loc = grip.loc, rot = grip.rot, v = GAME_LEFT_VERSION }
        logInfo(string.format("game LEFT grip %s: (%.1f %.1f %.1f) / (%.1f %.1f %.1f)", tostring(currentWeaponID),
            grip.loc.X, grip.loc.Y, grip.loc.Z, grip.rot.Pitch, grip.rot.Yaw, grip.rot.Roll))
    else
        p.gameLeft = { none = true, v = GAME_LEFT_VERSION }
        logInfo(string.format("game LEFT grip %s: the game's left hand is not on the gun (%.1f %.1f %.1f) - grip point used",
            tostring(currentWeaponID), grip.loc.X, grip.loc.Y, grip.loc.Z))
    end
    leftProbe = { id = nil, since = 0, last = nil, stableSince = nil }
    saveParams()
    updateGameLeftLabel()
end

configui.onUpdate("th_game_left_remeasure", function(value)
    uevrUtils.setTimeout(1, function() -- draw thread -> game thread
        local p = currentWeaponID ~= nil and params[currentWeaponID] or nil
        if p == nil then updateGameLeftLabel("no weapon") return end
        p.gameLeft = nil
        saveParams()
        leftProbe = { id = nil, since = 0, last = nil, stableSince = nil }
        updateGameLeftLabel("re-measuring - hold the gun, stand still")
    end)
end)
configui.onUpdate("th_game_left_grip", function(value) updateGameLeftLabel() end)

-- World-space fore-grip point for the current weapon mesh (the game's left grip when measured)
local function getGripPoint(weaponMesh)
    local gameT = gameLeftGripT()
    if gameT ~= nil then
        return kismet_math_library:TransformLocation(unitT(weaponMesh), gameT.Translation)
    end
    local p = getWeaponParams(currentWeaponID) or { fraction = 0.55, offX = 0, offY = 0, offZ = 0 }
    local origin = weaponMesh:K2_GetComponentLocation()
    local fwd = weaponMesh:GetForwardVector()
    local right = weaponMesh:GetRightVector()
    local up = weaponMesh:GetUpVector()
    local muzzle = weaponMesh:GetSocketLocation(uevrUtils.fname_from_string("MuzzleFlashSocket"))
    local dx, dy, dz = muzzle.X - origin.X, muzzle.Y - origin.Y, muzzle.Z - origin.Z
    local barrelLen = math.sqrt(dx * dx + dy * dy + dz * dz)
    if barrelLen < 1.0 then
        barrelLen = 40.0 -- socket missing: assume a 40 cm weapon along the mesh's barrel axis (+Y on Hellraiser)
        fwd = right
    else
        -- Hellraiser weapon meshes point their barrel along +Y, not +X: take the axis from origin -> muzzle
        fwd = { X = dx / barrelLen, Y = dy / barrelLen, Z = dz / barrelLen }
    end
    local along = barrelLen * (p.fraction or 0.55) + (p.offX or 0)
    local oy, oz = (p.offY or 0), (p.offZ or 0)
    return uevrUtils.vector(
        origin.X + fwd.X * along + right.X * oy + up.X * oz,
        origin.Y + fwd.Y * along + right.Y * oy + up.Y * oz,
        origin.Z + fwd.Z * along + right.Z * oy + up.Z * oz)
end

local function distance(a, b)
    local dx, dy, dz = a.X - b.X, a.Y - b.Y, a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function updateMarker(weaponMesh, point)
    local show = configui.getValue("th_show_marker") == true and weaponMesh ~= nil and point ~= nil
    if show then
        if not alive(marker) then
            marker = nil
            pcall(function()
                marker = uevrUtils.createStaticMeshComponent("StaticMesh /Engine/EngineMeshes/Sphere.Sphere", { visible = true, collisionEnabled = false })
                if marker ~= nil then
                    uevrUtils.set_component_relative_transform(marker, nil, nil, { X = 0.02, Y = 0.02, Z = 0.02 })
                end
            end)
        end
        if alive(marker) then
            pcall(function() marker:K2_SetWorldLocation(point, false, getHitResult(), false) end)
        end
    elseif alive(marker) then
        pcall(function() uevrUtils.destroyComponent(marker, true, true) end)
        marker = nil
    end
end

local function snapshotHand(hand)
    local pmc = hands.getHandComponent(hand)
    if not alive(pmc) then return nil end
    local ok, snap = pcall(function()
        return {
            parent = pmc.AttachParent,
            socket = (pmc.AttachSocketName and pmc.AttachSocketName:to_string()) or "",
            loc = { X = pmc.RelativeLocation.X, Y = pmc.RelativeLocation.Y, Z = pmc.RelativeLocation.Z },
            rot = { Pitch = pmc.RelativeRotation.Pitch, Yaw = pmc.RelativeRotation.Yaw, Roll = pmc.RelativeRotation.Roll },
        }
    end)
    if ok then snapshots[hand] = snap end
    return pmc
end

-- Off-hand glide, Hands mode (2026-10-19; the accessory two-handing glide lives in libs/hands.lua / libs/ik.lua): the
-- left hand used to jump onto the grip point (and back to the controller on release). Now its relative transform is
-- eased from where it was to the target over th_offhand_glide (cubic ease-out, RLerp). The glide runs in the parent's
-- space, so the pivoting gun never makes the hand chase. IK modes need nothing here: two-handing tells libs/ik.lua
-- through "on_accessory_attach", which blends the IK target the same way. 0 = snap.
local leftGlide = nil -- { pmc, sLoc, sRot, eLoc, eRot, t0, dur }

local function glideTime()
    local v = configui.getValue("th_offhand_glide")
    return type(v) == "number" and v or 0.15
end

local function relativeOf(pmc)
    local l, r = pmc.RelativeLocation, pmc.RelativeRotation
    return { X = l.X, Y = l.Y, Z = l.Z }, { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll }
end

-- glide pmc's relative transform from (sLoc, sRot) to (eLoc, eRot); puts it at the start right away
local function startLeftGlide(pmc, sLoc, sRot, eLoc, eRot)
    local dur = glideTime()
    if dur <= 0 then leftGlide = nil return false end
    leftGlide = { pmc = pmc, sLoc = sLoc, sRot = sRot, eLoc = eLoc, eRot = eRot, t0 = os.clock(), dur = dur }
    pcall(function() uevrUtils.set_component_relative_transform(pmc, sLoc, sRot, { X = 1, Y = 1, Z = 1 }) end)
    return true
end

local function updateLeftGlide()
    local g = leftGlide
    if g == nil then return end
    if not alive(g.pmc) then leftGlide = nil return end
    local a = math.min(1.0, (os.clock() - g.t0) / g.dur)
    local e = 1 - (1 - a) ^ 3
    local ok = pcall(function()
        local loc = { X = g.sLoc.X + (g.eLoc.X - g.sLoc.X) * e, Y = g.sLoc.Y + (g.eLoc.Y - g.sLoc.Y) * e, Z = g.sLoc.Z + (g.eLoc.Z - g.sLoc.Z) * e }
        local rot = kismet_math_library:RLerp(uevrUtils.rotator(g.sRot.Pitch, g.sRot.Yaw, g.sRot.Roll), uevrUtils.rotator(g.eRot.Pitch, g.eRot.Yaw, g.eRot.Roll), e, true)
        uevrUtils.set_component_relative_transform(g.pmc, loc, rot, { X = 1, Y = 1, Z = 1 })
    end)
    if not ok or a >= 1.0 then leftGlide = nil end
end

local function restoreHand(hand)
    local pmc = hands.getHandComponent(hand)
    local snap = snapshots[hand]
    snapshots[hand] = nil
    if not alive(pmc) then return end
    if hand == Handed.Left then leftGlide = nil end
    pcall(function()
        if snap ~= nil and alive(snap.parent) and hand == Handed.Left and glideTime() > 0 then
            -- back onto the controller without moving, then glide home
            pmc:K2_AttachTo(snap.parent, uevrUtils.fname_from_string(snap.socket or ""), 1, false)
            local sLoc, sRot = relativeOf(pmc)
            startLeftGlide(pmc, sLoc, sRot, snap.loc, snap.rot)
        elseif snap ~= nil and alive(snap.parent) then
            pmc:K2_AttachTo(snap.parent, uevrUtils.fname_from_string(snap.socket or ""), 0, false)
            uevrUtils.set_component_relative_transform(pmc, snap.loc, snap.rot, { X = 1, Y = 1, Z = 1 })
        else
            -- fallback: back onto the controller
            pmc:DetachFromParent(false, false)
            controllers.attachComponentToController(hand, pmc)
        end
    end)
end

local function parentHandToWeapon(hand, weaponMesh, snapToPoint)
    local pmc = snapshotHand(hand)
    if not alive(pmc) then return nil end
    local preLoc, preRot = nil, nil
    pcall(function()
        -- 1 = KeepWorldPosition: the hand stays exactly where the controller put it at grab time
        pmc:K2_AttachTo(weaponMesh, uevrUtils.fname_from_string(""), 1, false)
        preLoc, preRot = relativeOf(pmc) -- where it is now, in the gun's space (glide start)
        if snapToPoint ~= nil then
            pmc:K2_SetWorldLocation(snapToPoint, false, getHitResult(), false)
        end
    end)
    return preLoc, preRot
end

-- ---------------------------------------------------------------------------------------------
-- Left hand pose while two-handing (captured from the game's own arm mesh, per attachment)
-- ---------------------------------------------------------------------------------------------
local leftTargetBone = nil
local function getLeftTargetBone()
    if leftTargetBone == nil then
        leftTargetBone = "hand_l"
        pcall(function()
            local cfg = json.load_file("hands_parameters.json")
            local profiles = cfg and cfg["profiles"]
            if profiles ~= nil then
                for _, profile in pairs(profiles) do
                    for _, meshDef in pairs(profile) do
                        if type(meshDef) == "table" and meshDef["Left"] ~= nil and meshDef["Left"]["Name"] ~= nil and meshDef["Left"]["Name"] ~= "" then
                            leftTargetBone = meshDef["Left"]["Name"]
                            return
                        end
                    end
                end
            end
        end)
    end
    return leftTargetBone
end

local function getLeftPose()
    local p = currentWeaponID ~= nil and params[currentWeaponID] or nil
    return p and p.leftPose or nil
end

local function updatePoseLabel()
    local pose = getLeftPose()
    local n = 0
    if pose ~= nil then for _ in pairs(pose) do n = n + 1 end end
    configui.setLabel("th_pose_label", pose ~= nil and ("Pose: " .. n .. " bones captured") or "Pose: none (uses the weapon's left grip pose)")
end

-- The mesh that carries the left hand's finger bones: the glove copy in glove mode, the IK rig mesh in
-- IK mode (Hands Mode panel). Both are PoseableMeshComponents copied from Pawn.Mesh, so the captured
-- bone-space rotations apply to either.
local ik = require('libs/ik')
local function leftHandMesh()
    local pmc = hands.getHandComponent(Handed.Left)
    if alive(pmc) then return pmc end
    if _G.getHandsMode ~= nil and _G.getHandsMode() == 2 then
        local rigMesh = ik.getCurrentMesh(1)
        if alive(rigMesh) then return rigMesh end
    end
    return nil
end

-- Apply the captured pose to the left hand (bone-space rotations, like the Cronos LH_GRIP_POSE)
local function applyLeftPose()
    if not active then return end
    if configui.getValue("th_apply_pose") == false then return end
    if gameLeftActive then return end -- the game's own finger pose is copied every tick (see the finger copy below)
    local pose = getLeftPose()
    local mesh = leftHandMesh()
    if pose == nil or not alive(mesh) then return end
    pcall(function() animation.initializeBones(mesh, pose) end)
end

local function scheduleLeftPose()
    for _, delayMs in ipairs({1, 150, 400}) do
        uevrUtils.setTimeout(delayMs, applyLeftPose)
    end
end

-- Runs on the game thread. Copies the game's FPV arm mesh into a temporary poseable mesh (so we
-- read the CURRENT animated pose - e.g. the left hand on the fore-grip), records the bone-space
-- rotation of every bone below the left cut-off bone, and stores it for the current attachment.
local function captureLeftPose()
    if currentWeaponID == nil then status("capture: no weapon attached") return end
    local source = pawnModule.getArmsMesh()
    if not alive(source) then status("capture: arms mesh not found") return end
    local temp = uevrUtils.createPoseableMeshFromSkeletalMesh(source, { useDefaultPose = false, showDebug = false })
    if temp == nil then status("capture: could not copy arms mesh") return end
    local pose = {}
    local count = 0
    local ok, err = pcall(function()
        local bones = animation.getDescendantBones(temp, getLeftTargetBone(), false)
        for _, boneName in ipairs(bones or {}) do
            local rot = animation.getBoneSpaceLocalTransform(temp, uevrUtils.fname_from_string(boneName), 0)
            if rot ~= nil then
                pose[boneName] = { rotation = { rot.Pitch, rot.Yaw, rot.Roll } }
                count = count + 1
            end
        end
    end)
    pcall(function() uevrUtils.destroyComponent(temp, true, true) end)
    if not ok then status("capture failed: " .. tostring(err)) return end
    if count == 0 then status("capture: no bones found below " .. tostring(getLeftTargetBone())) return end
    getWeaponParams(currentWeaponID).leftPose = pose
    saveParams()
    updatePoseLabel()
    status("captured " .. count .. " bones for " .. tostring(currentWeaponID))
    scheduleLeftPose()
end

configui.onUpdate("th_capture_pose", function(value)
    -- button callbacks run on the draw thread; the capture spawns a temp component -> defer
    uevrUtils.setTimeout(1, captureLeftPose)
end)

configui.onUpdate("th_clear_pose", function(value)
    local p = currentWeaponID ~= nil and params[currentWeaponID] or nil
    if p ~= nil then p.leftPose = nil; saveParams() end
    updatePoseLabel()
    if active then
        -- fall back to the weapon's left grip pose from the hands wizard
        local animName = attachments.getCurrentGripAnimation(Handed.Right)
        pcall(function() hands.setHoldingAttachment(Handed.Left, (type(animName) == "string" and animName) or true) end)
    end
end)

-- ---------------------------------------------------------------------------------------------
-- Left hand placement offsets while two-handing (relative to where the hand landed at grab time)
-- ---------------------------------------------------------------------------------------------
local leftBaseRel = nil   -- { loc={X,Y,Z}, rot={Pitch,Yaw,Roll} } captured right after parenting

-- forward declarations: the lhOff/lhRot slider handlers below re-issue the IK accessory attach, and the
-- IK helpers are defined further down (after the glove helpers they mirror)
local ikBase = nil
local applyIKAccessory = nil
local ikAim = nil -- IK pivot state (see "IK modes: weapon pivot"); attachIKLeftHand reads its frame

-- IK modes, two-hand frame (2026-10-28): both IK hands target this invisible SceneComponent (on the pawn, unattached),
-- placed each post-stereo at the two-handed gun pose computed from the controllers; the gun itself stays on the rig's
-- hand_r (weaponhook), so gun and hands come out of the same IK solve. Targeting the gun instead made the left hand
-- one frame behind the gun (the solve read the gun before / after the post-stereo move): lag + float.
-- Created ahead of the grab while an IK two-handable gun is held: libs/ik.lua only accepts a target that
-- UEVR_UObjectHook.exists() knows, which a freshly created component may not be yet.
local SCENE_COMPONENT_CLASS = "Class /Script/Engine.SceneComponent"
local twoHandFrame = nil
local twoHandFramePawn = nil -- the frame lives and dies with this pawn (save load = new pawn: never touch the old one)

local function frameUsable(frame)
    if frame == nil then return false end
    local ok, r = pcall(function() return UEVR_UObjectHook.exists(frame) end)
    return ok and r == true
end

local function ensureTwoHandFrame()
    local pawn = uevr.api:get_local_pawn(0)
    if pawn ~= twoHandFramePawn then twoHandFrame, twoHandFramePawn = nil, nil end
    if twoHandFrame ~= nil then return twoHandFrame end
    local class = uevr.api:find_uobject(SCENE_COMPONENT_CLASS)
    if pawn == nil or class == nil then return nil end
    local identityT = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local ok, created = pcall(function() return pawn:AddComponentByClass(class, true, identityT, false) end) -- manual attachment: stays unattached
    if not ok or created == nil or created == false then return nil end
    pcall(function() created:SetMobility(2) end) -- movable
    twoHandFrame, twoHandFramePawn = created, pawn
    return twoHandFrame
end

local function placeTwoHandFrame(frame, loc, rot)
    frame:K2_SetWorldLocationAndRotation(uevrUtils.vector(loc.X, loc.Y, loc.Z), rot, false, getHitResult(), true)
end

-- Hands mode, game grip: the glove (a child of the gun) placed so its hand_l bone lands exactly on the game's grip:
-- relative = bone^-1 * grip, both in the gun's frame. The bone is read in the glove's component space each call.
local function applyGameLeftHands(pmc, gripT)
    local bone = pmc:GetSocketTransform(fname(GAME_LEFT_BONE), RTS_COMPONENT)
    local rel = kismet_math_library:ComposeTransforms(kismet_math_library:InvertTransform(bone), gripT)
    local t = rel.Translation
    pmc:K2_SetRelativeLocationAndRotation(uevrUtils.vector(t.X, t.Y, t.Z), kismet_math_library:Quat_Rotator(rel.Rotation),
        false, getHitResult(), true)
end

local function applyLeftOffset()
    leftGlide = nil
    if not active or leftBaseRel == nil then return end
    local pmc = hands.getHandComponent(Handed.Left)
    if not alive(pmc) then return end
    if leftBaseRel.gameT ~= nil then
        -- the game's grip is exact: the per-weapon LH offsets belong to the grip-point placement
        local ok, err = pcall(applyGameLeftHands, pmc, leftBaseRel.gameT)
        if not ok then print("[two_handed] game left grip: " .. tostring(err)) end
        return
    end
    local o, r = leftHandOffset(getWeaponParams(currentWeaponID) or {}, false)
    pcall(function()
        uevrUtils.set_component_relative_transform(pmc,
            { X = leftBaseRel.loc.X + o.X, Y = leftBaseRel.loc.Y + o.Y, Z = leftBaseRel.loc.Z + o.Z },
            { Pitch = leftBaseRel.rot.Pitch + r.Pitch, Yaw = leftBaseRel.rot.Yaw + r.Yaw, Roll = leftBaseRel.rot.Roll + r.Roll },
            { X = 1, Y = 1, Z = 1 })
    end)
end

local function captureLeftBase(gameT)
    leftBaseRel = nil
    local pmc = hands.getHandComponent(Handed.Left)
    if not alive(pmc) then return end
    pcall(function()
        leftBaseRel = {
            loc = { X = pmc.RelativeLocation.X, Y = pmc.RelativeLocation.Y, Z = pmc.RelativeLocation.Z },
            rot = { Pitch = pmc.RelativeRotation.Pitch, Yaw = pmc.RelativeRotation.Yaw, Roll = pmc.RelativeRotation.Roll },
            gameT = gameT, -- the game's left grip (gun frame), or nil
        }
    end)
end

local function onLeftHandSlider(field, value)
    local p = getWeaponParams(currentWeaponID)
    if p == nil then return end
    seedIKLeftHand(p) -- an edit before the weapon's values were shown must not leave the other IK fields empty
    p[field] = value
    saveParams()
    uevrUtils.setTimeout(1, function()          -- draw thread -> game thread
        applyLeftOffset()                        -- glove path (no-op without a glove component)
        if ikBase ~= nil then applyIKAccessory() end -- IK path: re-issue the attach with the new offsets
    end)
end
for _, s in ipairs(LH_SLIDERS) do
    configui.onUpdate(s.id, function(value) onLeftHandSlider(s.field, value) end)
    configui.onUpdate(s.ikId, function(value) onLeftHandSlider(s.ik, value) end)
end

-- ---------------------------------------------------------------------------------------------
-- IK mode (Hands Mode panel = "IK arms"): there is no glove component to parent, so the left hand's IK
-- TARGET is redirected instead. libs/ik.lua listens for "on_accessory_attach"(hand, parentComponent,
-- socketName, attachType, localOffset, localRot) and then solves that hand towards
-- parent socket + offset (rotated into the parent's frame) with rotation = parent rot composed with
-- localRot, until "on_accessory_detach"(hand). We attach to the weapon mesh root ("" socket) with the
-- grip point converted to weapon-local space, and the controller's grab-time rotation relative to the
-- weapon so the hand keeps its grip orientation while the gun pivots. The per-weapon IK lhIkOff/lhIkRot
-- sliders are added on top (weapon-local), same as the glove path.
-- ---------------------------------------------------------------------------------------------
local function ikMode()
    return _G.getHandsMode ~= nil and _G.getHandsMode() == 2
end
local ikAccessoryAttached = false
-- ikBase (declared above): { weaponMesh, loc = {X,Y,Z}, rot = {Pitch,Yaw,Roll} } weapon-local, captured at grab

local function weaponLocalOffset(weaponMesh, worldPoint, worldRot)
    local loc = weaponMesh:K2_GetComponentLocation()
    local rot = weaponMesh:K2_GetComponentRotation()
    local scale = weaponMesh.K2_GetComponentScale ~= nil and weaponMesh:K2_GetComponentScale() or uevrUtils.vector(1, 1, 1)
    local xf = kismet_math_library:MakeTransform(loc, rot, scale)
    local lp = kismet_math_library:InverseTransformLocation(xf, worldPoint)
    local lr = worldRot ~= nil and kismet_math_library:InverseTransformRotation(xf, worldRot) or nil
    return lp, lr
end

applyIKAccessory = function()
    if not active or ikBase == nil or not alive(ikBase.parent) then return end
    local o, r = leftHandOffset(getWeaponParams(currentWeaponID) or {}, true)
    if ikBase.game then o, r = { X = 0, Y = 0, Z = 0 }, { Pitch = 0, Yaw = 0, Roll = 0 } end -- the game grip is exact
    pcall(function()
        uevrUtils.executeUEVRCallbacks("on_accessory_attach", Handed.Left, ikBase.parent, "", 0,
            { X = ikBase.loc.X + o.X, Y = ikBase.loc.Y + o.Y, Z = ikBase.loc.Z + o.Z },
            { Pitch = ikBase.rot.Pitch + r.Pitch, Yaw = ikBase.rot.Yaw + r.Yaw, Roll = ikBase.rot.Roll + r.Roll })
        ikAccessoryAttached = true
    end)
end

-- the left IK solver's end-bone offset (data/ik_parameters.json, the solver with end_control_type 0 = left controller):
-- ik.lua puts the end bone at target * (end_bone_offset, end_bone_rotation)
local function leftSolverOffsetT()
    local offT = nil
    pcall(function()
        local cfg = json.load_file("ik_parameters.json")
        local profileName = cfg and cfg["_profileState"] and cfg["_profileState"]["currentEditingProfile"] or "default"
        local profile = cfg and (cfg[profileName] or cfg["default"])
        for _, solver in pairs(profile and profile["solvers"] or {}) do
            if solver["end_control_type"] == 0 and solver["end_bone"] == GAME_LEFT_BONE then
                local o, r = solver["end_bone_offset"] or { 0, 0, 0 }, solver["end_bone_rotation"] or { 0, 0, 0 }
                offT = kismet_math_library:MakeTransform(uevrUtils.vector(o[1], o[2], o[3]), uevrUtils.rotator(r[1], r[2], r[3]), uevrUtils.vector(1, 1, 1))
            end
        end
    end)
    return offT
end

local function attachIKLeftHand(weaponMesh, gripPoint)
    ikBase = nil
    -- the game's left grip: target = offset^-1 * grip in the gun's frame (the two-hand frame sits at the un-pivoted
    -- gun pose, so the same gun-frame value works on it), so the solver's end bone (hand_l) lands on the grip
    local gameT = gameLeftGripT()
    local offT = gameT ~= nil and leftSolverOffsetT() or nil
    if gameT ~= nil and offT ~= nil then
        local okGame = pcall(function()
            local rel = kismet_math_library:ComposeTransforms(kismet_math_library:InvertTransform(offT), gameT)
            local t, r = rel.Translation, kismet_math_library:Quat_Rotator(rel.Rotation)
            local frame = ikAim ~= nil and ikAim.frame or nil
            ikBase = { weaponMesh = weaponMesh, parent = frame or weaponMesh, game = true,
                loc = { X = t.X, Y = t.Y, Z = t.Z }, rot = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } }
        end)
        if okGame and ikBase ~= nil then applyIKAccessory() return end
        ikBase = nil
    end
    local ok, err = pcall(function()
        local leftCtrl = controllers.getController(0, true)
        local ctrlLoc = alive(leftCtrl) and leftCtrl:K2_GetComponentLocation() or nil
        local ctrlRot = alive(leftCtrl) and leftCtrl:K2_GetComponentRotation() or nil
        local target = (configui.getValue("th_snap_left_hand") ~= false and gripPoint) or ctrlLoc or gripPoint
        if target == nil then return end
        -- two-hand frame (placed at the un-pivoted gun by beginIKAim): offsets relative to it; else to the gun
        local frame = ikAim ~= nil and ikAim.frame or nil
        local lp, lr
        if frame ~= nil then
            lp = kismet_math_library:InverseTransformLocation(ikAim.baseT, target)
            lr = ctrlRot ~= nil and kismet_math_library:InverseTransformRotation(ikAim.baseT, ctrlRot) or nil
        else
            lp, lr = weaponLocalOffset(weaponMesh, target, ctrlRot)
        end
        ikBase = {
            weaponMesh = weaponMesh,
            parent = frame or weaponMesh,
            loc = { X = lp.X, Y = lp.Y, Z = lp.Z },
            rot = lr ~= nil and { Pitch = lr.Pitch, Yaw = lr.Yaw, Roll = lr.Roll } or { Pitch = 0, Yaw = 0, Roll = 0 },
        }
    end)
    if not ok then print("[two_handed] IK attach failed: " .. tostring(err)) return end
    applyIKAccessory()
end

local function detachIKLeftHand()
    ikBase = nil
    if not ikAccessoryAttached then return end
    ikAccessoryAttached = false
    pcall(function() uevrUtils.executeUEVRCallbacks("on_accessory_detach", Handed.Left) end)
end

-- ---------------------------------------------------------------------------------------------
-- IK modes: weapon pivot
-- ---------------------------------------------------------------------------------------------
-- In IK modes the gun rides on the IK rig's hand_r bone (weaponhook.lua), not on UObjectHook, so nothing resets it each
-- frame and libs/two_handed_aiming.lua (a delta applied to the gun's CURRENT rotation) would compound the turn every
-- tick. Instead the gun is rebuilt each tick from its un-pivoted grip on the hand (_G.hrIKWeaponBase) and turned about
-- the hand bone so that the direction hand -> left controller keeps the gun-local direction it had at grab time: no
-- jump on grab, the fore-grip hand steers pitch/yaw, roll stays with the right hand.
-- The right IK hand turns with the gun too: its IK target is attached to the gun (libs/ik.lua "on_accessory_attach")
-- at the right controller's pose in the un-pivoted gun's local space. ik.lua reads that as a virtual controller, i.e.
-- the real controller swung about the hand with the gun, and applies the solver's end-bone offsets to it as usual, so
-- the hand stays on the grip and only rotates. (No feedback loop: the gun's base comes from the controller, not the bone.)
-- With the two-hand frame (normal case) the pivoted pose goes onto the frame, not the gun: both hands target the frame,
-- the gun stays on hand_r at its grip and so follows the right hand of the same solve (locked, like one-handed).
-- Without it (frame not usable yet) the gun itself is moved and targeted, as before.
-- ikAim (declared above) = { gripLocal = {X,Y,Z} (left controller at grab, un-pivoted gun space), baseT (un-pivoted
-- gun at grab), frame (two-hand frame or nil) }
local ikRightAttached = false
local activeInIKMode = false

local function ikWeaponBase(weaponMesh, refreshOffsets)
    if _G.hrIKWeaponBase == nil then return nil end
    local ok, baseT, pivot, ctrlT = pcall(_G.hrIKWeaponBase, weaponMesh, refreshOffsets)
    if not ok or baseT == nil or pivot == nil then return nil end
    return baseT, pivot, ctrlT
end

local function detachIKRightHand()
    if not ikRightAttached then return end
    ikRightAttached = false
    pcall(function() uevrUtils.executeUEVRCallbacks("on_accessory_detach", Handed.Right) end)
end

local function beginIKAim(weaponMesh, leftHand)
    ikAim = nil
    local baseT, _, ctrlT = ikWeaponBase(weaponMesh, true)
    if baseT == nil or not alive(leftHand) then return end
    pcall(function()
        local lp = kismet_math_library:InverseTransformLocation(baseT, leftHand:K2_GetComponentLocation())
        ikAim = { gripLocal = { X = lp.X, Y = lp.Y, Z = lp.Z }, baseT = baseT }
    end)
    if ikAim == nil or ctrlT == nil then return end
    local frame = ensureTwoHandFrame()
    if frameUsable(frame) then
        local ok = pcall(function()
            local bt = baseT.Translation
            placeTwoHandFrame(frame, bt, kismet_math_library:Quat_Rotator(baseT.Rotation)) -- no swing at grab
        end)
        if ok then ikAim.frame = frame end
    end
    pcall(function()
        local rel = kismet_math_library:MakeRelativeTransform(ctrlT, baseT)
        local t = rel.Translation
        local r = kismet_math_library:Quat_Rotator(rel.Rotation)
        uevrUtils.executeUEVRCallbacks("on_accessory_attach", Handed.Right, ikAim.frame or weaponMesh, "", 0,
            { X = t.X, Y = t.Y, Z = t.Z }, { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll })
        ikRightAttached = true
    end)
end

-- true when the gun was placed here (false: not on the IK hand yet - the caller falls back to the UObjectHook path)
local function applyIKAim(weaponMesh, leftHand)
    if ikAim == nil then
        beginIKAim(weaponMesh, leftHand) -- gun handed to the IK hand after the grab
        -- the left hand was attached to the gun at the grab: re-attach it to the frame
        if ikAim ~= nil and ikAim.frame ~= nil then pcall(function() attachIKLeftHand(weaponMesh, getGripPoint(weaponMesh)) end) end
    end
    if ikAim == nil then return false end
    local baseT, pivot = ikWeaponBase(weaponMesh)
    if baseT == nil then return false end
    local bt = baseT.Translation
    local baseLoc = { X = bt.X, Y = bt.Y, Z = bt.Z }
    local baseRot = kismet_math_library:Quat_Rotator(baseT.Rotation)
    local g = kismet_math_library:TransformLocation(baseT, uevrUtils.vector(ikAim.gripLocal.X, ikAim.gripLocal.Y, ikAim.gripLocal.Z))
    local l = leftHand:K2_GetComponentLocation()
    local bx, by, bz = g.X - pivot.X, g.Y - pivot.Y, g.Z - pivot.Z -- hand -> grab point (un-pivoted gun)
    local dx, dy, dz = l.X - pivot.X, l.Y - pivot.Y, l.Z - pivot.Z -- hand -> left controller now
    local bl = math.sqrt(bx * bx + by * by + bz * bz)
    local dl = math.sqrt(dx * dx + dy * dy + dz * dz)
    local newLoc, newRot = baseLoc, baseRot
    if bl > 1.0 and dl > 1.0 then
        bx, by, bz = bx / bl, by / bl, bz / bl
        dx, dy, dz = dx / dl, dy / dl, dz / dl
        local cx, cy, cz = by * dz - bz * dy, bz * dx - bx * dz, bx * dy - by * dx -- b x d
        local s = math.sqrt(cx * cx + cy * cy + cz * cz)
        local c = bx * dx + by * dy + bz * dz
        if s > 1e-5 then
            local r = kismet_math_library:RotatorFromAxisAndAngle(uevrUtils.vector(cx / s, cy / s, cz / s), math.deg(math.atan(s, c)))
            newRot = kismet_math_library:ComposeRotators(baseRot, r) -- base, then the swing
            local off = kismet_math_library:GreaterGreater_VectorRotator(uevrUtils.vector(baseLoc.X - pivot.X, baseLoc.Y - pivot.Y, baseLoc.Z - pivot.Z), r)
            newLoc = { X = pivot.X + off.X, Y = pivot.Y + off.Y, Z = pivot.Z + off.Z }
        end
    end
    -- weapon kick (weapon_recoil.lua) on top of the pivot, in the gun's frame
    if _G.hrKickWorld ~= nil then
        local ok, kLoc, kRot = pcall(_G.hrKickWorld, newLoc, newRot)
        if ok and kLoc ~= nil then newLoc, newRot = kLoc, kRot end
    end
    if ikAim.frame ~= nil and ikAim.frame == twoHandFrame then
        placeTwoHandFrame(ikAim.frame, newLoc, newRot) -- the hands follow it; the gun follows hand_r
    else
        weaponMesh:K2_SetWorldLocationAndRotation(uevrUtils.vector(newLoc.X, newLoc.Y, newLoc.Z), newRot, false, getHitResult(), false)
    end
    return true
end

-- ---------------------------------------------------------------------------------------------
-- Pivot application (every view)
-- ---------------------------------------------------------------------------------------------
-- UObjectHook re-places the gun from the right controller for EACH stereo view (probe 2026-10-09: the pivot written
-- after view 0 was already undone when view 1 was calculated), so a pivot applied once per frame never reached the
-- renderer. The pivot is therefore re-applied after every view's post-stereo; the last write before the frame is
-- rendered is ours. Both pivot paths start from the gun's freshly reset base each time, so repeating is idempotent.
local pivotArgs = nil -- { weaponMesh, rightHand, leftHand } while two-handing

local function applyPivot()
    local a = pivotArgs
    if a == nil or not alive(a.weaponMesh) then return end
    -- IK modes with the gun on the IK hand: pivot from the un-pivoted grip on the IK hand; otherwise (Hands mode, or
    -- an IK gun still on UObjectHook): the OW2 / Cronos turret rotation
    if not (ikMode() and applyIKAim(a.weaponMesh, a.leftHand)) then
        twoHandedAiming.applyTwoHandedRotation(a.weaponMesh, a.rightHand, a.leftHand)
        -- weapon kick (weapon_recoil.lua) on top of the pivot; both hands are parented to the gun meanwhile
        if _G.hrKickComponentWorld ~= nil then pcall(_G.hrKickComponentWorld, a.weaponMesh) end
    end
end

-- ---------------------------------------------------------------------------------------------
-- Game finger pose while on the game's grip (OW2 / BL4 port): every bone BELOW hand_l is copied from the game's
-- Pawn.Mesh onto the left hand - the glove in Hands mode, the IK rig in IK mode - relative to hand_l
-- (animation.copyDescendantTransforms), in the post-engine tick after the hands lib's own finger animation. On release
-- the target's bones below hand_l get back the local transforms they had before the first copy.
-- ---------------------------------------------------------------------------------------------
local fingerCopy = { active = false, target = nil, snapshot = nil }

local function snapshotLeftFingers(target)
    local saved = {}
    for _, name in ipairs(animation.getDescendantBones(target, GAME_LEFT_BONE, false) or {}) do
        local f = fname(name)
        local rot, loc, scale = animation.getBoneSpaceLocalTransform(target, f)
        if rot ~= nil and loc ~= nil and scale ~= nil then
            table.insert(saved, { fname = f, rot = uevrUtils.rotator(rot.Pitch, rot.Yaw, rot.Roll),
                loc = uevrUtils.vector(loc.X, loc.Y, loc.Z), scale = uevrUtils.vector(scale.X, scale.Y, scale.Z) })
        end
    end
    return saved
end

local function releaseFingerCopy()
    if not fingerCopy.active then fingerCopy.target, fingerCopy.snapshot = nil, nil return end
    local target, saved = fingerCopy.target, fingerCopy.snapshot
    fingerCopy = { active = false, target = nil, snapshot = nil }
    local ok, err = pcall(function()
        if not alive(target) then return end
        for _, b in ipairs(saved or {}) do
            animation.setBoneSpaceLocalTransform(target, b.fname, kismet_math_library:MakeTransform(b.loc, b.rot, b.scale))
        end
    end)
    if not ok then print("[two_handed] finger restore: " .. tostring(err)) end
end

uevr.sdk.callbacks.on_post_engine_tick(function(engine, delta)
    if not (active and gameLeftActive) then
        if fingerCopy.active then releaseFingerCopy() end
        return
    end
    local ok, err = pcall(function()
        local target = leftHandMesh()
        if fingerCopy.active and fingerCopy.target ~= target then releaseFingerCopy() end -- hand mode switched / rebuilt
        local pawn = uevr.api:get_local_pawn(0)
        local arms = pawn ~= nil and pawn.Mesh or nil
        if not alive(target) or not alive(arms) then return end
        if not fingerCopy.active then
            fingerCopy.snapshot = snapshotLeftFingers(target)
            fingerCopy.target = target
        end
        if animation.copyDescendantTransforms(arms, target, GAME_LEFT_BONE, false) then fingerCopy.active = true end
    end)
    if not ok then print("[two_handed] finger copy: " .. tostring(err)) fingerCopy.active = false end
end)

-- ---------------------------------------------------------------------------------------------
-- Activation
-- ---------------------------------------------------------------------------------------------
local function activate(weaponMesh, gripPoint)
    if active then return end
    -- the right hand's rest is snapshotted below: never a kicked one (weapon_recoil.lua)
    if _G.hrRecoilRestoreHand ~= nil then pcall(_G.hrRecoilRestoreHand) end
    active = true
    activeInIKMode = ikMode()
    local animName = attachments.getCurrentGripAnimation(Handed.Right)
    local gameT = gameLeftGripT()
    if ikMode() then
        beginIKAim(weaponMesh, controllers.getController(0, true)) -- first: places the two-hand frame
        attachIKLeftHand(weaponMesh, gripPoint)
        gameLeftActive = ikBase ~= nil and ikBase.game == true
    else
        parentHandToWeapon(Handed.Right, weaponMesh, nil)
        local preLoc, preRot = parentHandToWeapon(Handed.Left, weaponMesh, gameT == nil and configui.getValue("th_snap_left_hand") ~= false and gripPoint or nil)
        captureLeftBase(gameT)
        applyLeftOffset()
        gameLeftActive = leftBaseRel ~= nil and leftBaseRel.gameT ~= nil
        -- the final transform is now set: glide to it from where the hand was
        local pmc = hands.getHandComponent(Handed.Left)
        if preLoc ~= nil and alive(pmc) then
            pcall(function()
                local eLoc, eRot = relativeOf(pmc)
                startLeftGlide(pmc, preLoc, preRot, eLoc, eRot)
            end)
        end
    end
    -- left hand takes the weapon's left grip pose (left_grip_weapon_<animation>) and stays in it: the left
    -- trigger is the grab button, so the input-driven trigger lerp for that hand is locked while held
    pcall(function() hands.setHoldingAttachment(Handed.Left, (type(animName) == "string" and animName) or true) end)
    pcall(function() if hands.setInputLocked then hands.setInputLocked(Handed.Left, true) end end)
    _G.isTwoHandingActive = true
    status(gameLeftActive and "two-handing (game's left grip)" or "two-handing")
    scheduleLeftPose()
end

local function deactivate(reason)
    if not active then return end
    active = false
    gameLeftActive = false
    releaseFingerCopy() -- before the hands lib re-poses the left hand below
    leftBaseRel = nil
    ikAim = nil -- weaponhook re-asserts the un-pivoted grip once _G.isTwoHandingActive is false
    pivotArgs = nil
    detachIKRightHand()
    detachIKLeftHand()
    restoreHand(Handed.Left)
    restoreHand(Handed.Right)
    pcall(function() if hands.setInputLocked then hands.setInputLocked(Handed.Left, false) end end)
    pcall(function() hands.setHoldingAttachment(Handed.Left, nil) end)
    _G.isTwoHandingActive = false
    status("idle (" .. tostring(reason) .. ")")
end

-- suppress the left hand's mesh-driven animation while we own it
hands.registerIsAnimatingFromMeshCallback(function(hand)
    if hand == Handed.Left and active then return false end
    return nil
end)

-- weapon (attachment) changed on the right hand -> release before the mesh goes away
uevrUtils.registerUEVRCallback("attachment_grip_changed", function(id, gripHand, attachment)
    if gripHand == Handed.Right then
        deactivate("weapon changed")
        currentWeaponID = (id ~= nil and id ~= "") and id or nil
        configui.setLabel("th_weapon_label", "Weapon: " .. tostring(currentWeaponID or "none"))
        loadWeaponParamsToUI(currentWeaponID)
        updatePoseLabel()
        updateGameLeftLabel()
    end
end)

uevrUtils.registerPreLevelChangeCallback(function(level)
    active = false
    gameLeftActive = false
    fingerCopy = { active = false, target = nil, snapshot = nil } -- the hand / rig goes with the old world
    leftProbe = { id = nil, since = 0, last = nil, stableSince = nil }
    -- the IK accessory table in libs/ik.lua survives the rig rebuild: release the left hand or the new
    -- rig would keep targeting the old world's weapon mesh
    if ikAccessoryAttached then pcall(function() uevrUtils.executeUEVRCallbacks("on_accessory_detach", Handed.Left) end) end
    ikAccessoryAttached = false
    if ikRightAttached then pcall(function() uevrUtils.executeUEVRCallbacks("on_accessory_detach", Handed.Right) end) end
    ikRightAttached = false
    ikBase = nil
    ikAim = nil
    twoHandFrame, twoHandFramePawn = nil, nil -- went with the old world
    pivotArgs = nil
    snapshots = {}
    leftGlide = nil
    pcall(function() if hands.setInputLocked then hands.setInputLocked(Handed.Left, false) end end)
    marker = nil
    currentWeaponID = nil
    _G.isTwoHandingActive = false
end)

-- ---------------------------------------------------------------------------------------------
-- Input: track the raw left grip, optionally hide it from the game while two-handing
-- ---------------------------------------------------------------------------------------------
uevrUtils.registerOnPreInputGetStateCallback(function(retval, user_index, state)
    if user_index ~= 0 then return end
    local useTrigger = configui.getValue("th_grab_button") == 2
    if useTrigger then
        leftGripDown = (state.Gamepad.bLeftTrigger or 0) > 100
    else
        leftGripDown = uevrUtils.isButtonPressed(state, XINPUT_GAMEPAD_LEFT_SHOULDER)
    end
    -- any left button edge while two-handing triggers hand-animation lerps: re-assert our pose after them
    local leftButtons = (leftGripDown and 1 or 0) + (uevrUtils.isButtonPressed(state, XINPUT_GAMEPAD_LEFT_SHOULDER) and 2 or 0) + (((state.Gamepad.bLeftTrigger or 0) > 100) and 4 or 0)
    if active and leftButtons ~= lastLeftButtons then scheduleLeftPose() end
    lastLeftButtons = leftButtons
    if active and configui.getValue("th_suppress_left_grip") ~= false then
        if useTrigger then
            state.Gamepad.bLeftTrigger = 0
        else
            uevrUtils.unpressButton(state, XINPUT_GAMEPAD_LEFT_SHOULDER)
        end
    end
end, 5) -- after hands_animation (10) so the left hand still animates as "grip held"; before remap (0) and the game

-- ---------------------------------------------------------------------------------------------
-- Per-tick body (runs once per tick from the post-stereo callback, where controller and
-- weapon transforms are valid regardless of render mode)
-- ---------------------------------------------------------------------------------------------
uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta)
    updateLeftGlide()
    ranThisTick = false
end)

local function tick()
    if configui.getValue("th_enabled") == false then
        if active then deactivate("disabled") end
        updateMarker(nil, nil)
        return
    end

    local weaponMesh = attachments.getCurrentGrippedAttachment(Handed.Right)
    local twoHanded = alive(weaponMesh) and attachments.isActiveAttachmentTwoHanded(Handed.Right) == true
    if currentWeaponID == nil and alive(weaponMesh) then
        -- script loaded with a weapon already attached: no grip-changed event yet
        local id = attachments.getActiveAttachmentID(Handed.Right)
        if id ~= nil and id ~= "" then
            currentWeaponID = id
            configui.setLabel("th_weapon_label", "Weapon: " .. tostring(id))
            loadWeaponParamsToUI(id)
            updatePoseLabel()
            updateGameLeftLabel()
        end
    end
    -- Hands <-> IK switched mid-grab: release, so no IK accessory target outlives the grab (re-grab in the new mode)
    if active and activeInIKMode ~= ikMode() then deactivate("hands mode changed") end
    -- manual_reload.lua owns the left hand while it runs (magazine / rack): no two-handing meanwhile
    if _G.hrManualReloadBusy == true then
        if active then deactivate("manual reload") end
        updateMarker(nil, nil)
        return
    end
    if not twoHanded then
        if active then deactivate("not two-handed") end
        updateMarker(nil, nil)
        return
    end

    -- IK modes: have the two-hand frame ready before a grab (ik.lua needs it known to UObjectHook)
    if ikMode() then pcall(ensureTwoHandFrame) end

    local rightHand = controllers.getController(1, true)
    local leftHand = controllers.getController(0, true)
    if not alive(rightHand) or not alive(leftHand) then return end

    local ok, gripPoint = pcall(getGripPoint, weaponMesh)
    if not ok or gripPoint == nil then return end
    updateMarker(weaponMesh, gripPoint)

    local leftPos = leftHand:K2_GetComponentLocation()
    local dist = distance(leftPos, gripPoint)
    local force = configui.getValue("th_force") == true

    if not active then
        -- the game's own left grip: measured while the gun is held one-handed and the arms are settled
        local okProbe, errProbe = pcall(probeGameLeft)
        if not okProbe then print("[two_handed] game left grip probe: " .. tostring(errProbe)) end
        if force or (leftGripDown and dist <= (configui.getValue("th_grab_radius") or 14)) then
            activate(weaponMesh, gripPoint)
        else
            status(string.format("ready (%.0f cm from grip)", dist))
        end
    else
        local release = false
        if not force then
            if not leftGripDown then release = true end
            if dist > (configui.getValue("th_release_radius") or 35) then release = true end
        end
        if release then
            deactivate(leftGripDown and "too far" or "grip released")
        else
            -- IK modes: pivot from the un-pivoted grip on the IK hand; Hands mode (and an IK gun still on UObjectHook,
            -- which resets it every frame): the OW2 / Cronos turret rotation
            pivotArgs = { weaponMesh = weaponMesh, rightHand = rightHand, leftHand = leftHand }
            applyPivot()
            if leftBaseRel ~= nil and leftBaseRel.gameT ~= nil and leftGlide == nil then
                local pmc = hands.getHandComponent(Handed.Left)
                if alive(pmc) then pcall(applyGameLeftHands, pmc, leftBaseRel.gameT) end
            end
            -- safety net: re-assert the captured pose once a second (hand animation lerps can overwrite it)
            poseReapplyTimer = (poseReapplyTimer or 0) + 1
            if poseReapplyTimer >= 60 then poseReapplyTimer = 0; applyLeftPose() end
        end
    end
end

uevrUtils.registerPostCalculateStereoViewCallback(function(device, view_index, world_to_meters, position, rotation, is_double)
    if not vr.is_hmd_active() then return end
    if ranThisTick then
        -- later views this frame: UObjectHook has re-placed the gun again, re-apply the pivot (see applyPivot)
        if active and pivotArgs ~= nil then
            local ok, err = pcall(applyPivot)
            if not ok then print("[two_handed] pivot: " .. tostring(err)) end
        end
        return
    end
    ranThisTick = true
    local ok, err = pcall(tick)
    if not ok then print("[two_handed] " .. tostring(err)) end
end)

print("[two_handed] loaded")
