-- "IK Arms + Body" hands mode: my body and legs (rewritten 2026-12-31 after Stalker 2's stalker2/ik_full_body.lua).
--
-- The first version (2026-10-08) showed the game's own animated Pawn.Mesh under the IK arms and pinned the arms to its
-- collarbones. The arm rig (libs/ik.lua) is a PoseableMesh copy of the WHOLE character with its body scaled away, so no
-- second mesh is needed: in this mode the rig keeps its full size and its body bones are posed here every tick, before
-- the arms are solved. One mesh, no seam at the shoulders, and the finger poses stay (only body bones are written).
--   * rig: stands on the floor; its shoulders hang below a neck point that is worked out from the headset (looking down
--     swings the eyes forward around the neck, the shoulders must not come along)
--   * spine: upright from the hips to the shoulders. Shoulders lower than the hips allow (crouching): the hips go down
--     and back, the spine leans, the knees bend
--   * hips: always over the same spot; height and rotation from the game's animation. While standing they stay put when
--     the head looks around (the game's capsule follows the head at once, the feet would swivel with every look)
--   * legs: the game's animation, solved again from the moved hips onto the animated feet
--   * crouched (capsule half height 54): the game has no usable legs there (measured 2026-12-31: hips 3 cm above the
--     floor, one foot 10 cm in the ground, nothing moves while walking), so stance and steps are made here
--   * neck and head scaled away (the head is the camera)
-- Pawn.Mesh stays hidden as in plain IK Arms and is only read. While the rig is hidden (is_hands_hidden: ladders, seated,
-- interactions) it is shown instead, arms included, without its head.
-- Measured live 2026-12-31: Pawn.Mesh faces its own +Y (relative yaw -90), its shoulders are always square to the capsule,
-- input.lua keeps it 21.5 cm behind the capsule (headOffset) - no matter here, only its pose is read.
-- _G.hrBodyFrame() = where the body is, for the holsters (holsters.lua) and the hip pouch (manual_reload.lua).

local uevrUtils = require('libs/uevr_utils')
local controllers = require('libs/controllers')
local configui = require('libs/configui')
local ik = require('libs/ik')

local MODE_IK_FULL_BODY = 3
local PRIORITY = 100          -- pawn.lua callbacks
local TICK_PRIORITY = 1100    -- post tick, before the arms are solved there (0)

local HIPS, CHEST, NECK = "pelvis", "spine_03", "neck_01"
local SPINE = { "spine_01", "spine_02", "spine_03" } -- parents before children
local CLAVICLES = { "clavicle_l", "clavicle_r" }
local LEGS = { -- hip, knee, ankle, toes, and the helper that turns with the thigh
    { "thigh_l", "calf_l", "foot_l", "ball_l", "thigh_twist_01_l" },
    { "thigh_r", "calf_r", "foot_r", "ball_r", "thigh_twist_01_r" },
}

local RTS_COMPONENT = 2
local MESH_YAW = -90                    -- the mesh faces its own +Y
local FLOOR_GAP = 2.0                   -- cm, the mesh's floor below the capsule's bottom
-- eyes -> neck point, cm
local NECK_BACK, NECK_DOWN = 8.0, 11.0
-- shoulders relative to the eyes looking straight ahead: the fit of the plain IK arms (ik_parameters mesh_location_offset
-- -11.8 / -34.9 from the capsule's top, the eyes are 7.9 below it)
local SHOULDERS_FWD, SHOULDERS_UP = -11.8, -27.0
local SPINE_MIN, SPINE_MAX = 0.8, 1.2   -- height of the spine relative to its length
local SPINE_MIN_CROUCHED = 0.6
local LEAN_MAX = 25.0                   -- cm, hips behind the shoulders
local HIPS_MIN_Z = 25.0
local HIPS_TURN_MAX = math.rad(15)      -- animated hips, walking
local HIP_TWIST_MAX = math.rad(50)      -- standing: looks up to this far to the side leave the hips alone
local HIP_TURN_RATE = 7.0               -- 1/s, how fast the hips catch up
local KNEE_TOE_PULL = 8.0               -- cm: a straight leg has no knee direction of its own, its toes give it
local WALK_SPEED = 15.0                 -- cm/s
local STANCE_RATE = 5.0                 -- 1/s, squared (standing) <-> animated (walking) hips
local STEEP_FROM, STEEP_TO = 50.0, 70.0 -- degrees of head pitch where the head's yaw stops being a direction
-- crouched
local CROUCHED_HALF_HEIGHT = 75.0       -- game: 92 standing, 54 crouched
local CROUCH_RATE = 9.0                 -- 1/s
local CROUCH_HIPS_Z = 34.0
local CROUCH_FEET = {                   -- cm from the hips: to the left, forward; heel raised by (degrees, cm); knee outwards
    { side = 15.0, fwd = 14.0, heel = 0.0, lift = 0.0, out = 0.25 },
    { side = -14.0, fwd = -8.0, heel = 35.0, lift = 8.0, out = 0.25 },
}
local CROUCH_STRIDE = 15.0              -- cm, a foot goes this far forward and back
local CROUCH_STEP_UP = 6.0

-- Legs: Pawn.Mesh has a real lower-body section whose material parameter OpacityStrength the game leaves at 0.0 in first
-- person. The rig shares Pawn.Mesh's dynamic materials, so setting it there shows the rig's legs. The game's value is
-- restored on leaving the mode. Done from Lua on purpose: mutating a live MID through MCP crashed Stalker 2.
-- The slots are found by material NAME ("LowerBody"), not index: SK_AidanFP has one (slot 1), SK_AidanFP_Naked of EP_1
-- has 13 slots with the head in slot 1 and the lower body in 4 and 8 (MCP 2026-10-08).
local LEGS_MATERIAL_MATCH = "lowerbody"
local LEGS_PARAM = "OpacityStrength"
local LEGS_RECHECK_S = 2.0 -- the game can re-create the MIDs (outfit change / reload) on the same mesh

_G.HR_SECTIONS = _G.HR_SECTIONS or {}
table.insert(_G.HR_SECTIONS, { order = 1.5, label = "IK Arms + Body", layout = {
    { widgetType = "text", label = "Only used when Hands = \"IK Arms + Body\"" },
    { widgetType = "slider_float", id = "ikb_body_forward", label = "Body forward / back (cm)", initialValue = -6.0, range = {-30.0, 30.0}, speed = 0.1 },
    { widgetType = "slider_float", id = "ikb_body_up", label = "Shoulder height (cm)", initialValue = 0.0, range = {-20.0, 20.0}, speed = 0.1 },
    { widgetType = "slider_float", id = "ikb_arm_width", label = "Shoulder width (cm added per side)", initialValue = 4.0, range = {-5.0, 15.0}, speed = 0.1 },
    { widgetType = "checkbox", id = "ikb_hip_twist", label = "Hips stay put while I look around", initialValue = true },
    { widgetType = "slider_float", id = "ikb_legs_opacity", label = "Legs opacity (game uses 0 in first person)", initialValue = 1.0, range = {0.0, 1.0} },
    { widgetType = "text", id = "ikb_status", label = "Body: -" },
}})

local function num(id, default)
    local v = configui.getValue(id)
    return type(v) == "number" and v or default
end

local function isAlive(object)
    if object == nil then return false end
    local ok, name = pcall(function() return object:get_full_name() end)
    return ok and name ~= nil
end

local function addressOf(object)
    local ok, address = pcall(function() return object:get_address() end)
    return ok and address or nil
end

local lastStatus = nil
local function setStatus(text)
    if lastStatus == text then return end
    lastStatus = text
    pcall(function() configui.setLabel("ikb_status", "Body: " .. text) end)
    if string.find(text, "ERROR", 1, true) then pcall(function() uevr.params.functions.log_info("[IKFullBody] " .. text) end) end
end

local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end

-- ---------------------------------------------------------------------------------------------
-- Vectors { x, y, z } and quaternions { x, y, z, w } as plain tables
-- ---------------------------------------------------------------------------------------------
local function vec(x, y, z) return { x = x, y = y, z = z } end
local function add(a, b) return vec(a.x + b.x, a.y + b.y, a.z + b.z) end
local function sub(a, b) return vec(a.x - b.x, a.y - b.y, a.z - b.z) end
local function scale(a, s) return vec(a.x * s, a.y * s, a.z * s) end
local function mix(a, b, t) return vec(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t) end
local function dot(a, b) return a.x * b.x + a.y * b.y + a.z * b.z end
local function cross(a, b) return vec(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x) end
local function len(a) return math.sqrt(dot(a, a)) end
local function normalize(a)
    local l = len(a)
    if l < 0.0001 then return nil end
    return scale(a, 1 / l)
end
local function flatten(a, dir) return sub(a, scale(dir, dot(a, dir))) end -- the part across dir
local function qmul(a, b) -- b first, then a (UE order)
    return { x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
             y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
             z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
             w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z }
end
local function qinv(q) return { x = -q.x, y = -q.y, z = -q.z, w = q.w } end
local function qnorm(q)
    local l = math.sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w)
    return { x = q.x / l, y = q.y / l, z = q.z / l, w = q.w / l }
end
local function qrot(q, v)
    local t = scale(cross(q, v), 2)
    return add(add(v, scale(t, q.w)), cross(q, t))
end
local function qaxis(x, y, z, angle)
    local s = math.sin(angle / 2)
    return { x = x * s, y = y * s, z = z * s, w = math.cos(angle / 2) }
end
local function yawOf(q) return math.atan(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z)) end
local function qpart(q, t) -- part t (0..1) of a rotation
    local s = q.w < 0 and -1 or 1
    return qnorm({ x = q.x * s * t, y = q.y * s * t, z = q.z * s * t, w = q.w * s * t + (1 - t) })
end
local function qmix(a, b, t)
    if t <= 0 then return a end
    if t >= 1 then return b end
    local s = (a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w) < 0 and -t or t
    return qnorm({ x = a.x * (1 - t) + b.x * s, y = a.y * (1 - t) + b.y * s, z = a.z * (1 - t) + b.z * s, w = a.w * (1 - t) + b.w * s })
end
local function qbetween(a, b) -- smallest rotation from direction a to direction b
    local na, nb = normalize(a), normalize(b)
    if na == nil or nb == nil or dot(na, nb) < -0.9999 then return { x = 0, y = 0, z = 0, w = 1 } end
    local c = cross(na, nb)
    return qnorm({ x = c.x, y = c.y, z = c.z, w = 1 + dot(na, nb) })
end
local function readTransform(t)
    local r, p = t.Rotation, t.Translation
    return { q = { x = r.X, y = r.Y, z = r.Z, w = r.W }, p = vec(p.X, p.Y, p.Z) }
end
local function wrap(angle) return (angle + math.pi) % (2 * math.pi) - math.pi end
local function clamp(v, low, high) return math.max(low, math.min(high, v)) end

-- ---------------------------------------------------------------------------------------------
-- State
-- ---------------------------------------------------------------------------------------------
local active = false
local source = nil          -- { address, asset }: the live Pawn.Mesh
local ref = nil             -- [bone] = { q, p }: reference pose in component space
local unsupported = nil     -- mesh asset address without the expected bones
local rigInstance = nil     -- libs/ik.lua Rig
local heading = nil         -- world yaw of the torso (degrees)
local square = 1            -- 1 = squared hips (standing), 0 = as animated
local hip = { angle = nil, turning = false } -- heading of the hips in the room (radians)
local crouch = { k = 0, phase = 0, walk = 0, x = 0, y = 1 } -- k: 0 standing .. 1 crouched; walk direction in the body's frame
local frame = nil           -- see _G.hrBodyFrame
local posedAt = 0
local headHiddenOn = nil    -- address of the Pawn.Mesh whose head was hidden
local legs = { mesh = nil, mids = nil, applied = nil, checkedAt = 0 }

-- straight off the pawn: UObjectHook.exists() can reject freshly loaded pawn parts
local PLAYER_PAWN_CLASS = "CH_FirstPersonPlayable_C"
local function getBodyMesh()
    local p = uevr.api:get_local_pawn(0)
    if p == nil then return nil, nil end
    local isPlayer = false
    pcall(function() isPlayer = p:get_class():get_fname():to_string() == PLAYER_PAWN_CLASS end)
    if not isPlayer then return nil, nil end
    local ok, mesh = pcall(function() return p.Mesh end)
    if ok and isAlive(mesh) then return mesh, p end
    return nil, nil
end

local function isWanted()
    return configui.getValue("hands_mode") == MODE_IK_FULL_BODY
end
_G.isIKFullBody = isWanted

local function isRigHidden()
    return uevrUtils.executeUEVRCallbacksWithPriorityBooleanResult("is_hands_hidden") == true
end

-- Rig hidden: the game's own body with its arms. Otherwise the answers of plain IK Arms (everything hidden).
for _, name in ipairs({ "is_pawn_body_hidden", "is_pawn_arms_hidden" }) do
    uevrUtils.registerUEVRCallback(name, function()
        if active and isRigHidden() then return false, PRIORITY end
        return nil, 0
    end)
end

-- ---------------------------------------------------------------------------------------------
-- The rig keeps its body
-- ---------------------------------------------------------------------------------------------
local ONE, TINY = nil, nil

local function showWholeRig(rig)
    if ONE == nil then ONE, TINY = uevrUtils.vector(1, 1, 1), uevrUtils.vector(0.001, 0.001, 0.001) end
    for _, mesh in ipairs(rig.meshList or {}) do
        if isAlive(mesh) then
            for _, bone in ipairs({ mesh:GetBoneName(0), fname(CHEST), fname(CLAVICLES[1]), fname(CLAVICLES[2]) }) do
                mesh:SetBoneScaleByName(bone, ONE, EBoneSpaces.ComponentSpace)
            end
            mesh:SetBoneScaleByName(fname(NECK), TINY, EBoneSpaces.ComponentSpace)
        end
    end
end

ik.registerOnMeshCreatedCallback(function(meshList, rig)
    if rig == nil or rig.updateBonesVisibility == nil then return end
    rigInstance = rig
    -- libs/ik.lua scales the body away here, on creation and a few times while the new mesh settles
    local hideBody = rig.updateBonesVisibility
    rawset(rig, "updateBonesVisibility", function(self)
        if active then return showWholeRig(self) end
        return hideBody(self)
    end)
    -- ... and turns the mesh like the capsule at the start of each solve
    local turnMesh = rig.updateEnhancedMeshRotation
    if turnMesh ~= nil then
        rawset(rig, "updateEnhancedMeshRotation", function(self, mesh, rootComponent, lockYaw)
            if active and heading ~= nil and mesh ~= nil then
                mesh:K2_SetWorldRotation(uevrUtils.rotator(0, heading + MESH_YAW, 0), false, reusable_hit_result, false)
                return
            end
            return turnMesh(self, mesh, rootComponent, lockYaw)
        end)
    end
    if active then showWholeRig(rig) end
end)
ik.registerOnDestroyCallback(function(rig)
    if rig == nil or rig == rigInstance then rigInstance, frame, heading = nil, nil, nil end
end)

-- ---------------------------------------------------------------------------------------------
-- Reference pose
-- ---------------------------------------------------------------------------------------------
local function readReference(comp)
    local result = {}
    local function get(bone)
        if result[bone] ~= nil then return result[bone] end
        local index = comp:GetBoneIndex(fname(bone))
        if index < 0 then return nil end
        local t = readTransform(comp:GetRefPoseTransform(index))
        if index > 0 then
            local parent = get(comp:GetParentBone(fname(bone)):to_string())
            if parent == nil then return nil end
            t = { q = qnorm(qmul(parent.q, t.q)), p = add(parent.p, qrot(parent.q, t.p)) }
        end
        result[bone] = t
        return t
    end
    local ok = get(HIPS) ~= nil and get(NECK) ~= nil
    for _, list in ipairs({ SPINE, CLAVICLES, LEGS[1], LEGS[2] }) do
        for _, bone in ipairs(list) do ok = get(bone) ~= nil and ok end
    end
    return ok and result or nil
end

-- ---------------------------------------------------------------------------------------------
-- Posing. Component axes: X = left, Y = forward, Z = up.
-- ---------------------------------------------------------------------------------------------
local boneTransform = nil

local function setBone(rigMesh, bone, q, p)
    if boneTransform == nil then boneTransform = uevrUtils.get_transform() end
    local r = boneTransform.Rotation
    r.X, r.Y, r.Z, r.W = q.x, q.y, q.z, q.w
    boneTransform.Translation = uevrUtils.vector(p.x, p.y, p.z)
    rigMesh:SetBoneTransformByName(fname(bone), boneTransform, EBoneSpaces.ComponentSpace)
end

-- forward and up of a rotator
local function axesOf(rot)
    local p, y, r = math.rad(rot.Pitch), math.rad(rot.Yaw), math.rad(rot.Roll)
    local sp, cp, sy, cy, sr, cr = math.sin(p), math.cos(p), math.sin(y), math.cos(y), math.sin(r), math.cos(r)
    return vec(cp * cy, cp * sy, sp), vec(-(cr * sp * cy + sr * sy), cy * sr - cr * sp * sy, cr * cp)
end

-- Heading of a look direction: when looking steeply down (at one's own body) the top of the head gives it
local function headingFrom(x, z)
    return math.atan(x.y - z.y * x.z, x.x - z.x * x.z)
end

-- The torso turns with the capsule, which follows the head's yaw at once. That yaw flips around when looking steeply down.
local function torsoHeading(capsuleYaw, headX, headZ, pitch)
    local steep = clamp((math.abs((pitch + 180) % 360 - 180) - STEEP_FROM) / (STEEP_TO - STEEP_FROM), 0, 1)
    if steep <= 0 then return capsuleYaw end
    return capsuleYaw + steep * math.deg(wrap(headingFrom(headX, headZ) - math.rad(capsuleYaw)))
end

-- Heading of the head in the room (radians): stick turns do not count, the hips go along with those
local poseVec, poseQuat = nil, nil
local function roomHeading()
    if poseVec == nil then poseVec, poseQuat = Vector3f.new(0, 0, 0), Quaternionf.new(0, 0, 0, 0) end
    local vr = uevr.params.vr
    vr.get_pose(vr.get_hmd_index(), poseVec, poseQuat)
    local q = { x = poseQuat.X, y = poseQuat.Y, z = poseQuat.Z, w = poseQuat.W } -- X right, Y up, Z back
    if q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w < 0.5 then return nil end
    local f, u = qrot(q, vec(0, 0, -1)), qrot(q, vec(0, 1, 0))
    return headingFrom(vec(-f.z, f.x, f.y), vec(-u.z, u.x, u.y))
end

-- How far the hips are turned away from the torso (radians)
local function hipTwist(moving, delta)
    local ok, head = pcall(roomHeading)
    if not ok or head == nil or configui.getValue("ikb_hip_twist") == false then
        hip.angle = nil
        return 0
    end
    if hip.angle == nil then hip.angle = head end
    local twist = wrap(hip.angle - head)
    if moving or math.abs(twist) > HIP_TWIST_MAX then hip.turning = true end
    if hip.turning then
        twist = twist * math.max(0, 1 - delta * HIP_TURN_RATE)
        if not moving and math.abs(twist) < 0.05 then hip.turning = false end
    end
    hip.angle = head + twist
    return twist
end

-- One leg from its hip onto the foot position `target`. A bent knee keeps its side, a straight one follows the toes;
-- `knee` (a direction) takes over by the share k. leg = { thigh, calf, foot, toes, thigh twist }
local function solveLeg(rigMesh, bones, leg, target, footQ, toesQ, kneeDir, k)
    local thigh, calf, foot, toes, roll = leg[1], leg[2], leg[3], leg[4], leg[5]
    local a, b = len(sub(calf.p, thigh.p)), len(sub(foot.p, calf.p))
    local line = sub(target, thigh.p)
    local dir = normalize(line)
    if dir == nil then return end
    local distance = clamp(len(line), math.abs(a - b) + 1, (a + b) * 0.998)
    local ahead = normalize(vec(toes.p.x - foot.p.x, toes.p.y - foot.p.y, 0))
    if ahead == nil or ahead.y <= 0 then ahead = vec(0, 1, 0) end -- a trailing foot points down / back
    local swing = qbetween(sub(foot.p, thigh.p), line) -- the whole leg first, so that the knee bends the same way
    local pole = normalize(flatten(add(flatten(qrot(swing, sub(calf.p, thigh.p)), dir), scale(qrot(swing, ahead), KNEE_TOE_PULL)), dir))
    local wanted = normalize(flatten(kneeDir, dir))
    if pole == nil or (k > 0 and wanted ~= nil) then pole = normalize(flatten(mix(pole or wanted or ahead, wanted or ahead, k), dir)) end
    if pole == nil then return end
    local along = (a * a + distance * distance - b * b) / (2 * distance)
    local out = math.sqrt(math.max(0, a * a - along * along))
    local knee = add(thigh.p, add(scale(dir, along), scale(pole, out)))
    local ankle = add(thigh.p, scale(dir, distance))
    local turn = qmul(qbetween(qrot(swing, sub(calf.p, thigh.p)), sub(knee, thigh.p)), swing)
    setBone(rigMesh, bones[1], qmul(turn, thigh.q), thigh.p)
    setBone(rigMesh, bones[5], qmul(turn, roll.q), add(thigh.p, qrot(turn, sub(roll.p, thigh.p))))
    setBone(rigMesh, bones[2], qmul(qbetween(qrot(turn, sub(foot.p, calf.p)), sub(ankle, knee)), qmul(turn, calf.q)), knee)
    setBone(rigMesh, bones[3], footQ, ankle)
    setBone(rigMesh, bones[4], toesQ, add(ankle, qrot(qmul(footQ, qinv(foot.q)), sub(toes.p, foot.p))))
end

-- A crouched foot relative to the hips in the hips' own directions: standing one ahead, one behind on its toes; walking,
-- both go forward and back in the walking direction, as fast as the ground
local function crouchedFoot(side)
    local rest = CROUCH_FEET[side]
    local phase = (crouch.phase + (side - 1) * 0.5) % 1
    local along, up
    if phase < 0.5 then along, up = 1 - 4 * phase, 0                      -- on the ground, left behind
    else along, up = 4 * phase - 3, math.sin((phase - 0.5) * 2 * math.pi) end -- brought forward
    local w = crouch.walk
    return { x = rest.side + w * crouch.x * along * CROUCH_STRIDE,
             y = rest.fwd * (1 - w) + w * (2 + crouch.y * along * CROUCH_STRIDE),
             up = rest.lift * (1 - w) + w * up * CROUCH_STEP_UP,
             heel = math.rad(rest.heel) * (1 - w), out = rest.out }
end

local function pose(pawn, comp, rigMesh, delta)
    local root = pawn.RootComponent
    local eye, rot = controllers.getControllerLocation(2), controllers.getControllerRotation(2)
    if eye == nil or rot == nil then return false end
    local base, halfHeight = root:K2_GetComponentLocation(), root.CapsuleHalfHeight or 92
    if math.abs(eye.X - base.X) > 80 or math.abs(eye.Y - base.Y) > 80 or math.abs(eye.Z - base.Z) > 200 then return false end -- not tracked yet
    delta = math.min(delta, 0.1)

    local headX, headZ = axesOf(rot)
    heading = torsoHeading(root:K2_GetComponentRotation().Yaw, headX, headZ, rot.Pitch)
    local yaw = math.rad(heading)
    local fx, fy = math.cos(yaw), math.sin(yaw)
    local floorZ = base.Z - halfHeight - FLOOR_GAP
    local forward, up = num("ikb_body_forward", -6.0), num("ikb_body_up", 0.0)

    -- the middle between the collarbones, below the neck
    local neck = sub(sub(vec(eye.X, eye.Y, eye.Z), scale(headX, NECK_BACK)), scale(headZ, NECK_DOWN))
    local ahead = NECK_BACK + SHOULDERS_FWD + forward
    local shoulderZ = neck.z + NECK_DOWN + SHOULDERS_UP + up - floorZ

    -- the rig: on the floor, its reference shoulders under the player's
    local refClavicle, refHips, refChest = ref[CLAVICLES[1]].p, ref[HIPS], ref[CHEST]
    local shift = ahead - refClavicle.y
    local ox, oy = neck.x + fx * shift, neck.y + fy * shift
    if rigInstance ~= nil then -- its own tick writes the height again, from this
        rigInstance.meshLocationOffset = uevrUtils.vector(0, 0, floorZ - base.Z - halfHeight)
    end
    rigMesh:K2_SetWorldLocationAndRotation(uevrUtils.vector(ox, oy, floorZ), uevrUtils.rotator(0, heading + MESH_YAW, 0), false, reusable_hit_result, false)

    -- what the player does
    local v = pawn.CharacterMovement.Velocity
    local speed = math.sqrt(v.X * v.X + v.Y * v.Y)
    local walking = speed > WALK_SPEED
    square = square + ((walking and 0 or 1) - square) * math.min(1, delta * STANCE_RATE)
    crouch.k = crouch.k + ((halfHeight < CROUCHED_HALF_HEIGHT and 1 or 0) - crouch.k) * math.min(1, delta * CROUCH_RATE)
    if crouch.k < 0.01 then crouch.k = 0 elseif crouch.k > 0.99 then crouch.k = 1 end
    crouch.walk = crouch.walk + ((walking and 1 or 0) - crouch.walk) * math.min(1, delta * CROUCH_RATE)
    if walking then
        crouch.x, crouch.y = (v.X * fy - v.Y * fx) / speed, (v.X * fx + v.Y * fy) / speed
        crouch.phase = (crouch.phase + speed * delta / (4 * CROUCH_STRIDE)) % 1
    end
    local k = crouch.k
    local twist = hipTwist(walking, delta)

    -- hips: height from the animation as far as the spine allows, over the same spot, leaning back when it is short
    local anim = readTransform(comp:GetSocketTransform(fname(HIPS), RTS_COMPONENT))
    local animFloor = comp:K2_GetComponentLocation().Z - floorZ -- the game moves its mesh when crouching
    local wantedZ = (anim.p.z + animFloor) * (1 - k) + CROUCH_HIPS_Z * k
    local spineLength = refChest.p.z - refHips.p.z
    local chestZ = math.max(40, shoulderZ - (refClavicle.z - refChest.p.z))
    local shortest = SPINE_MIN + (SPINE_MIN_CROUCHED - SPINE_MIN) * k
    local hipsZ = clamp(wantedZ, chestZ - spineLength * SPINE_MAX, chestZ - spineLength * shortest)
    hipsZ = math.max(HIPS_MIN_Z, math.min(hipsZ, math.max(wantedZ, refHips.p.z)))
    local lean = math.min(LEAN_MAX, 3 * math.max(0, spineLength * 0.97 - (chestZ - hipsZ)))
    local leanAngle = math.atan(lean, math.max(1, chestZ - hipsZ))

    local animYaw = yawOf(qmul(anim.q, qinv(refHips.q)))
    local turn = qaxis(0, 0, 1, clamp(animYaw, -HIPS_TURN_MAX, HIPS_TURN_MAX) * (1 - square) - animYaw + twist)
    local twisted = qaxis(0, 0, 1, twist)
    local hipsTurned = qmix(qnorm(qmul(turn, anim.q)), qmul(twisted, refHips.q), k)
    local hipsP = vec(refHips.p.x, refHips.p.y - lean, hipsZ)
    setBone(rigMesh, HIPS, qnorm(qmul(qaxis(1, 0, 0, -leanAngle * 0.7), hipsTurned)), hipsP)

    -- spine: the turn of the hips fades out on the way up, the lean too (upright chest)
    local hipDelta = qmul(hipsTurned, qinv(refHips.q))
    for _, bone in ipairs(SPINE) do
        local b = ref[bone]
        local f = (b.p.z - refHips.p.z) / spineLength
        local q = qmul(qaxis(1, 0, 0, -leanAngle * (1 - f)), qmul(qpart(hipDelta, 1 - f), b.q))
        setBone(rigMesh, bone, qnorm(q), vec(b.p.x, b.p.y - lean * (1 - f), hipsZ + f * (chestZ - hipsZ)))
    end
    local lift, width = chestZ - refChest.p.z, num("ikb_arm_width", 4.0)
    for i, bone in ipairs(CLAVICLES) do
        local b = ref[bone]
        setBone(rigMesh, bone, b.q, vec(b.p.x + (i == 1 and width or -width), b.p.y, b.p.z + lift))
    end

    -- legs: turned with the hips about the spot the hips stand over, feet at their animated height; crouched: made here
    local spot, animSpot = vec(refHips.p.x, refHips.p.y, 0), vec(anim.p.x, anim.p.y, 0)
    local animLift = vec(0, 0, animFloor)
    local moveHips = vec(0, -lean, hipsZ - (anim.p.z + animFloor)) -- the foot stays
    for side, bones in ipairs(LEGS) do
        local leg, target = {}, nil
        for i, bone in ipairs(bones) do
            local t = readTransform(comp:GetSocketTransform(fname(bone), RTS_COMPONENT))
            local p = add(add(spot, qrot(turn, sub(t.p, animSpot))), animLift)
            if i == 3 then target = p end
            leg[i] = { q = qnorm(qmul(turn, t.q)), p = add(p, moveHips) }
            if k > 0 then
                local b = ref[bone]
                leg[i].p = mix(leg[i].p, add(hipsP, qrot(twisted, sub(b.p, refHips.p))), k)
                leg[i].q = qmix(leg[i].q, qmul(twisted, b.q), k)
            end
        end
        local footQ, toesQ, kneeDir = leg[3].q, leg[4].q, vec(0, 1, 0)
        if k > 0 then
            local foot, b = crouchedFoot(side), ref[bones[3]]
            local at = add(vec(hipsP.x, hipsP.y, 0), qrot(twisted, vec(foot.x, foot.y, b.p.z + foot.up)))
            target = mix(target, at, k)
            local heelUp = qmul(twisted, qaxis(1, 0, 0, -foot.heel))
            footQ = qmix(footQ, qmul(heelUp, b.q), k)
            toesQ = qmix(toesQ, qmul(twisted, ref[bones[4]].q), k)
            kneeDir = qrot(twisted, vec(side == 1 and foot.out or -foot.out, 1, 0))
        end
        solveLeg(rigMesh, bones, leg, target, footQ, toesQ, kneeDir, k)
    end

    -- the body as a frame for the zones on it: the point where the eyes are when looking straight ahead
    local eyeAhead = NECK_BACK + forward
    frame = { x = neck.x + fx * eyeAhead, y = neck.y + fy * eyeAhead, yaw = heading, chest = floorZ + shoulderZ - SHOULDERS_UP,
              hipsYaw = heading + math.deg(twist), lean = lean,
              hips = floorZ + hipsZ + (refClavicle.z - SHOULDERS_UP - refHips.p.z) }
    posedAt = os.clock()
    return true
end

-- Where the visible body is, or nil (no body: use the head). x, y = below the eyes looking straight ahead. Two heights and
-- directions, because the hips go down less than the head and do not follow every look:
--   chest, yaw = eye height of the chest and shoulders; hips, hipsYaw = the same for the hips; lean = hips this far back
_G.hrBodyFrame = function()
    if not active or frame == nil or os.clock() - posedAt > 0.5 then return nil end
    return frame
end

-- ---------------------------------------------------------------------------------------------
-- Legs opacity
-- ---------------------------------------------------------------------------------------------
local function restoreLegs()
    for _, entry in ipairs(legs.mids or {}) do
        pcall(function()
            if isAlive(entry.mid) and entry.original ~= nil then entry.mid:SetScalarParameterValue(fname(LEGS_PARAM), entry.original) end
        end)
    end
    legs.mesh, legs.mids, legs.applied = nil, nil, nil
end

-- the mesh's lower-body MIDs (material name contains "LowerBody"), with the game's OpacityStrength on each
local function collectLegs(mesh)
    local list = {}
    pcall(function()
        for i = 0, mesh:GetNumMaterials() - 1 do
            local mid = mesh:GetMaterial(i)
            if mid ~= nil and mid.SetScalarParameterValue ~= nil
                and string.find(string.lower(mid:get_full_name() or ""), LEGS_MATERIAL_MATCH, 1, true) ~= nil then
                table.insert(list, { mid = mid, original = mid:K2_GetScalarParameterValue(fname(LEGS_PARAM)) })
            end
        end
    end)
    return list
end

local function applyLegs(mesh)
    local want, now = num("ikb_legs_opacity", 1.0), os.clock()
    local first = legs.mids == nil or legs.mesh ~= addressOf(mesh)
    if first or now - legs.checkedAt > LEGS_RECHECK_S then
        legs.checkedAt = now
        local changed = first
        if not first then -- same mesh: collect again only if its lower-body MIDs are no longer the ones we hold
            for _, entry in ipairs(legs.mids) do
                local ok, still = pcall(function()
                    for i = 0, mesh:GetNumMaterials() - 1 do
                        if mesh:GetMaterial(i) == entry.mid then return true end
                    end
                    return false
                end)
                if not (ok and still) then changed = true break end
            end
        end
        if changed then
            if not first then restoreLegs() end
            legs.mesh, legs.mids, legs.applied = addressOf(mesh), collectLegs(mesh), nil
        end
    end
    if legs.applied ~= want then
        for _, entry in ipairs(legs.mids or {}) do
            pcall(function() entry.mid:SetScalarParameterValue(fname(LEGS_PARAM), want) end)
        end
        legs.applied = want
    end
end

-- ---------------------------------------------------------------------------------------------
-- On / off
-- ---------------------------------------------------------------------------------------------
-- Loading a save can reset the hidden bones on the SAME mesh (MCP 2026-10-08), so the mesh itself is asked
local function hideHead(mesh)
    local address = addressOf(mesh)
    if headHiddenOn == address then
        local ok, hidden = pcall(function() return mesh:IsBoneHiddenByName(fname(NECK)) end)
        if ok and hidden == true then return end
    end
    if pcall(function() mesh:HideBoneByName(fname(NECK), 0) end) then headHiddenOn = address end
end

local function showHead()
    local mesh = getBodyMesh()
    if mesh ~= nil and headHiddenOn == addressOf(mesh) then
        pcall(function() mesh:UnHideBoneByName(fname(NECK)) end)
    end
    headHiddenOn = nil
end

local function deactivate(status)
    if not active then return end
    active, frame, heading = false, nil, nil
    showHead()
    restoreLegs()
    source, ref = nil, nil
    hip.angle, hip.turning = nil, false
    if ik.exists() then ik.destroyAll() end -- rebuilt without a body within ~1 s
    setStatus(status or "off")
end

local nextCheck = 0
local function update(delta)
    if not isWanted() then deactivate() return end
    local comp, pawn = getBodyMesh()
    if comp == nil then return end
    local asset = comp.SkeletalMesh
    if asset == nil then return end
    local assetAddress = addressOf(asset)
    if source == nil or source.address ~= addressOf(comp) or source.asset ~= assetAddress then -- new pawn or outfit
        if assetAddress == unsupported then deactivate() return end
        source, ref = nil, readReference(comp)
        if ref == nil then
            unsupported = assetAddress
            deactivate()
            setStatus("this character's skeleton is not supported (" .. asset:get_full_name() .. ")")
            return
        end
        source = { address = addressOf(comp), asset = assetAddress }
        nextCheck = 0
    end
    if not active then
        active, square = true, 1
        if rigInstance ~= nil then pcall(showWholeRig, rigInstance) end
    end
    if os.clock() >= nextCheck then
        nextCheck = os.clock() + 0.1
        hideHead(comp)
        applyLegs(comp)
    end
    if isRigHidden() then hip.angle = nil setStatus("the game's own (interaction)") return end
    local rigMesh = ik.getCurrentMesh()
    if not isAlive(rigMesh) then return end -- being rebuilt
    setStatus(pose(pawn, comp, rigMesh, delta) and "shown" or "waiting for the headset")
end

local lastError = nil
uevrUtils.registerPostEngineTickCallback(function(engine, delta)
    local ok, err = pcall(update, delta or 0.014)
    if not ok and lastError ~= tostring(err) then
        lastError = tostring(err)
        setStatus("ERROR " .. lastError)
    end
end, TICK_PRIORITY)

uevrUtils.registerPreLevelChangeCallback(function()
    -- the level takes the pawn, its mesh and its materials with it
    source, ref, headHiddenOn, frame, heading = nil, nil, nil, nil, nil
    legs = { mesh = nil, mids = nil, applied = nil, checkedAt = 0 }
    hip.angle, hip.turning = nil, false
end)

uevr.sdk.callbacks.on_script_reset(function()
    pcall(showHead)
    pcall(restoreLegs)
end)
