-- Empty hands stop at walls, furniture, doors and people instead of passing through them, and push what hangs or lies
-- loose (hanging bodies, bottles). For the gloves and for the IK arms. 2026-12-31, after Stalker 2's hand_collision.lua.
--
-- World: two small spheres on the pawn are moved with sweeps against the VISIBLE triangles (bTraceComplexOnMove; the rough
-- collision boxes were up to 41 cm off here): one for the palm, one for the fingertips, knuckles and the wrist. Where they
-- stop, the hand stops, sliding along the surface.
-- People: the engine cannot be asked. The club crowd has no shapes at all, those of the corpses are not where the corpses
-- are seen, and every character stands in a wide movement capsule. So bodies are tested here, as capsules on their
-- visible bones (hellraiser/people_shapes.lua, taken from the game's own physics assets). Characters without an entry
-- there (monsters of other chapters) are asked for their own shapes, one by one (K2_SphereTraceComponent).
-- Hanging bodies: tested the same way, with shapes fitted to what is seen of them (the game's are round, a body is flat);
-- the push still goes to the game's physics.
-- The controllers are left alone: grabbing, holsters, reloads and punches work from the real hand; only what is drawn moves
-- (gloves: relative location, IK: ik.setControllerTargetFilter, the arm bends after it).
-- A hand that holds something or works on the gun is not stopped, one left far behind is let go.
local uevrUtils = require('libs/uevr_utils')
local controllers = require('libs/controllers')
local configui = require('libs/configui')
local hands = require('libs/hands')
local ik = require('libs/ik')
local attachments = require('libs/attachments')
local SHAPES = require('hellraiser/people_shapes')

local PALM_R, FINGER_R = 1.8, 0.9    -- cm
local NEAR_R = 13.0                  -- the whole hand: nothing inside this = no need to look closer
local TIP = 1.8                      -- the fingertip beyond its last joint
local LEAVE_BEHIND = 28.0            -- the controller this far past the surface: the hand goes back to it
local JUMP = 60.0                    -- moved this far in one frame: a snap turn or teleport
local RETRY_S = 0.15                 -- a hand not known to be free: how often that is looked at again
local PLACES_S = 0.1                 -- how often the fingers are looked at (a fist is shorter than an open hand)
local GLIDE = 120.0                  -- cm/s the drawn hand may move over a surface on top of the real one's speed: no hops over folds
local EASE = 14.0                    -- 1/s, back to the controller after leaving a surface behind
local PUSH_FROM = 8.0                -- cm/s towards the thing; slower only rests on it
local PUSH_MAX = 350.0
local LEAN = 5.0                     -- 1/s: leaning into a thing pushes it too (cm past the surface -> cm/s)
local ARM_KG = 10.0                  -- what the hand puts behind a push: lighter things move with it, heavier ones slower
local LIST_S = 3.0                   -- how often the level's skeletal meshes are listed
local LIST_STEP = 12                 -- how many of them are looked at per tick
local PEOPLE_NEAR = 350.0            -- cm from the player
local PEOPLE_MAX = 4
local BODY_SIZE = 130.0              -- cm: no part of a body is further from its hips
local BODY_SPEED = 300.0             -- cm/s that a limb is expected to come closer at most
local HAND_REACH = 24.0              -- cm from the palm: a body further away than this cannot be touched this tick

local WORLD_STATIC, WORLD_DYNAMIC, PAWN, PHYSICS_BODY, VEHICLE, DESTRUCTIBLE = 0, 1, 2, 5, 6, 7
-- hand bones without their side: the palm lies between the knuckles; tips stick out beyond the last joint
local KNUCKLES = { "index_01", "pinky_01" }
local TIPS = { { "index_02", "index_03" }, { "middle_02", "middle_03" }, { "pinky_02", "pinky_03" }, { "thumb_02", "thumb_03" } }

_G.HR_SECTIONS = _G.HR_SECTIONS or {}
table.insert(_G.HR_SECTIONS, { order = 1.7, label = "Hand Collision", layout = {
    { widgetType = "checkbox", id = "hc_enabled", label = "Empty hands stop at walls, objects and people", initialValue = false },
    { widgetType = "checkbox", id = "hc_people", label = "Stop at people and corpses", initialValue = true },
    { widgetType = "checkbox", id = "hc_push", label = "Push hanging bodies and loose objects", initialValue = true },
    { widgetType = "slider_float", id = "hc_strength", label = "Push strength", initialValue = 1.0, range = { 0.2, 5.0 }, speed = 0.05 },
    { widgetType = "text", id = "hc_status", label = "Status: -" },
}})

local pawn, pawnAddress = nil, nil
local palmBall, fingerBall, nearBall = nil, nil, nil
local ballsPawn, madeAt = nil, 0
local ignored = {}           -- [address of a component or actor] = true: the balls pass through it
local tick, dt = 0, 0.011
local stepped = false        -- gloves: the view callback runs once per eye
local noneName = nil
local errors = 0
local logged = {}           -- faults already reported

local function newState()
    return { free = false, retry = 0, ease = { 0, 0, 0 }, off = { 0, 0, 0 }, shown = { 0, 0, 0 }, sum = { 0, 0, 0 }, placesAt = 0, tick = -1 }
end
local state = { [Handed.Left] = newState(), [Handed.Right] = newState() }

local function log(text) pcall(function() uevr.params.functions.log_info("[HandCollision] " .. text) end) end

local function exists(object)
    if object == nil then return false end
    local ok, r = pcall(UEVR_UObjectHook.exists, object)
    return ok and r == true
end

local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end

-- ---------------------------------------------------------------------------------------------
-- Plain vectors { x, y, z }
-- ---------------------------------------------------------------------------------------------
local function add(a, b, k) k = k or 1 return { a[1] + b[1] * k, a[2] + b[2] * k, a[3] + b[3] * k } end
local function sub(a, b) return { a[1] - b[1], a[2] - b[2], a[3] - b[3] } end
local function dot(a, b) return a[1] * b[1] + a[2] * b[2] + a[3] * b[3] end
local function len(a) return math.sqrt(dot(a, a)) end
local function of(v) return { v.X, v.Y, v.Z } end
local function vector(a) return uevrUtils.vector(a[1], a[2], a[3]) end

local function axes(r) -- of an FRotator
    local p, y, l = math.rad(r.Pitch), math.rad(r.Yaw), math.rad(r.Roll)
    local sp, cp, sy, cy, sr, cr = math.sin(p), math.cos(p), math.sin(y), math.cos(y), math.sin(l), math.cos(l)
    return { cp * cy, cp * sy, sp },
        { sr * sp * cy - cr * sy, sr * sp * sy + cr * cy, -sr * cp },
        { -(cr * sp * cy + sr * sy), cy * sr - cr * sp * sy, cr * cp }
end
local function toWorld(v, fx, fy, fz) return add(add({ fx[1] * v[1], fx[2] * v[1], fx[3] * v[1] }, fy, v[2]), fz, v[3]) end
local function toLocal(v, fx, fy, fz) return { dot(v, fx), dot(v, fy), dot(v, fz) } end
local function qrot(q, v) -- q = FQuat
    local x, y, z, w = q.X, q.Y, q.Z, q.W
    local tx, ty, tz = 2 * (y * v[3] - z * v[2]), 2 * (z * v[1] - x * v[3]), 2 * (x * v[2] - y * v[1])
    return { v[1] + w * tx + y * tz - z * ty, v[2] + w * ty + z * tx - x * tz, v[3] + w * tz + x * ty - y * tx }
end

-- ---------------------------------------------------------------------------------------------
-- The balls
-- ---------------------------------------------------------------------------------------------
local function dropBalls()
    for _, c in ipairs({ palmBall or false, fingerBall or false, nearBall or false }) do
        if c and exists(c) then pcall(function() c:K2_DestroyComponent(c) end) end
    end
    palmBall, fingerBall, nearBall, ballsPawn, ignored = nil, nil, nil, nil, {}
end

-- On the player's own actor: their moves then ignore the player's body.
local function makeBall(radius)
    local c = uevrUtils.create_component_of_class("Class /Script/Engine.SphereComponent", true, nil, false, pawn)
    if c == nil then return nil end
    c:SetVisibility(false, false)
    c:SetSphereRadius(radius, false)
    c.bGenerateOverlapEvents = false
    c:SetCollisionObjectType(WORLD_DYNAMIC)
    c:SetCollisionResponseToAllChannels(0)
    for _, channel in ipairs({ WORLD_STATIC, WORLD_DYNAMIC, PHYSICS_BODY, VEHICLE, DESTRUCTIBLE }) do c:SetCollisionResponseToChannel(channel, 2) end
    c.bTraceComplexOnMove = true -- the triangles that are seen, not the rough boxes
    c:SetCollisionEnabled(1)     -- found and swept only, nothing bumps into it
    return c
end

local function haveBalls()
    if pawn == nil then return false end
    if palmBall ~= nil and ballsPawn == pawnAddress and (os.clock() - madeAt < 3 or (exists(palmBall) and exists(fingerBall) and exists(nearBall))) then return true end
    if os.clock() - madeAt < 1 then return false end
    dropBalls()
    madeAt = os.clock()
    palmBall, fingerBall, nearBall = makeBall(PALM_R), makeBall(FINGER_R), makeBall(NEAR_R)
    if palmBall == nil or fingerBall == nil or nearBall == nil then dropBalls() return false end
    ballsPawn = pawnAddress
    return true
end

local function ignore(object, isActor)
    if object == nil or palmBall == nil then return end
    local key = object:get_address()
    if ignored[key] then return end
    ignored[key] = true
    for _, c in ipairs({ palmBall, fingerBall, nearBall }) do
        if isActor then c:IgnoreActorWhenMoving(object, true) else c:IgnoreComponentWhenMoving(object, true) end
    end
end

local function whatWasHit()
    local r = {}
    for i = 1, 18 do r[i] = {} end -- all of them: one short and the call throws
    Statics:BreakHitResult(reusable_hit_result, table.unpack(r))
    return r[10].result, r[11].result, r[6].result, r[12].result -- actor, component, point, bone
end

-- Walls that are not there to be seen (they keep the player in) do not stop a hand
local seen = {} -- [component address] = true / false
local function isSeen(component)
    if component == nil then return true end
    local key = component:get_address()
    if seen[key] == nil then
        local visible = true
        pcall(function()
            local class = component:get_class():get_fname():to_string()
            if string.find(class, "Landscape", 1, true) then return end
            local profile = component:GetCollisionProfileName():to_string()
            visible = class ~= "BrushComponent" and string.find(profile, "InvisibleWall", 1, true) == nil and component:IsVisible() == true
        end)
        seen[key] = visible
    end
    return seen[key]
end

-- Moves a ball from a to b. Returns where it got to, and what was in the way:
-- { n = normal, deep = cm inside it, actor, component, point, bone }.
local worldClear = false -- this hand, this tick: nothing of the world near it, only bodies tested here
local function sweep(ball, a, b)
    if worldClear or len(sub(b, a)) < 0.01 then return b, nil end
    local hit = nil
    for _ = 1, 4 do
        ball:K2_SetWorldLocation(vector(a), false, reusable_hit_result, true)
        ball:K2_SetWorldLocation(vector(b), true, reusable_hit_result, false)
        local at = of(ball:K2_GetComponentLocation())
        if len(sub(at, b)) < 0.01 then return b, nil end
        local n, deep = of(reusable_hit_result.ImpactNormal), nil
        if reusable_hit_result.bStartPenetrating == true then
            n = of(reusable_hit_result.Normal)
            deep = reusable_hit_result.PenetrationDepth or 0
        end
        hit = { deep = deep }
        local l = len(n)
        if l > 0.5 then hit.n = { n[1] / l, n[2] / l, n[3] / l } end
        hit.actor, hit.component, hit.point, hit.bone = whatWasHit()
        if isSeen(hit.component) then return at, hit end
        ignore(hit.component, false)
    end
    return b, nil
end

-- ---------------------------------------------------------------------------------------------
-- People
-- ---------------------------------------------------------------------------------------------
local BY_ASSET = { -- physics asset -> shapes
    PA_Cultist_Muscular = "cultist_m", PA_Cultist_Female = "cultist_f", PA_Cultist_Bruiser_01 = "bruiser", PA_Zora_Body = "zora",
    SK_Bruno_New_PhysicsAsset = "bruno", PHYS_DeadBody_M_Fat = "fat",
}
local HANGING = { -- skeletal mesh -> shapes
    SK_HangingCorpse = "hang_f", SK_HangingCorpseWithDecal = "hang_f", SK_HangingCorpseMale = "hang_m", SK_HangingManCorpse = "hang_man",
}
local kinds = {}             -- [skeletal mesh asset's name] = shapes name / "own" / false
local list, listAt, listNext = {}, 0, 1
local near = {}              -- [component address] = { mesh, actor, shapes / own, at }

local function nameOf(object)
    return object ~= nil and object:get_fname():to_string() or ""
end

local function fits(mesh, shapes)
    for _, e in ipairs(shapes) do
        if mesh:GetBoneIndex(fname(e[1])) < 0 then return false end
        if type(e[2]) == "string" and mesh:GetBoneIndex(fname(e[2])) < 0 then return false end
    end
    return true
end

-- What a skeletal mesh is: the name of its shapes, "own" = a character to be asked itself, false = not a person
local function kindOf(mesh, asset)
    local name = nameOf(asset)
    if kinds[name] ~= nil then return kinds[name] end
    if HANGING[name] ~= nil and fits(mesh, SHAPES[HANGING[name]]) then
        kinds[name] = HANGING[name]
        return kinds[name]
    end
    local tries = {}
    local part = string.find(name, "Hair", 1, true) or string.find(name, "Face", 1, true) or string.find(name, "Brow", 1, true)
    if part then kinds[name] = false return false end
    if mesh:GetBoneIndex(fname("spine_01")) >= 0 then
        tries = { BY_ASSET[nameOf(asset.PhysicsAsset)] or "cultist_m", "cultist_m", "cultist_f" }
    elseif mesh:GetBoneIndex(fname("C_Pelvis_Jnt")) >= 0 then
        local own = BY_ASSET[nameOf(asset.PhysicsAsset)]
        if own == nil and string.find(name, "Bruiser", 1, true) then own = "bruiser" end
        if own == nil then own = (string.find(name, "_F_", 1, true) or string.find(name, "Girl", 1, true)) and "club_f" or "club_m" end
        tries = { own, "club_m", "club_f" }
    end
    local kind = false
    for _, try in ipairs(tries) do
        if kind == false and fits(mesh, SHAPES[try]) then
            -- the giants of other chapters share bone names with people, not their size
            local a, b = mesh:GetSocketLocation(fname(SHAPES[try][1][1])), nil
            for _, e in ipairs(SHAPES[try]) do if string.lower(e[1]):find("head", 1, true) then b = mesh:GetSocketLocation(fname(e[1])) end end
            local tall = b ~= nil and len(sub(of(b), of(a))) or 0
            if tall > 15 and tall < (try == "bruiser" and 160 or try == "bruno" and 150 or 100) then kind = try end
        end
    end
    if kind == false and mesh:GetCollisionEnabled() ~= 0 and mesh:GetCollisionObjectType() == PAWN then kind = "own" end
    kinds[name] = kind
    return kind
end

local function lookAt(mesh, here)
    if not exists(mesh) then return end
    local key = mesh:get_address()
    local at = mesh:K2_GetComponentLocation()
    local dx, dy, dz = at.X - here[1], at.Y - here[2], at.Z - here[3]
    if dx * dx + dy * dy + dz * dz > PEOPLE_NEAR * PEOPLE_NEAR then near[key] = nil return end
    if near[key] ~= nil then
        near[key].visible = mesh:IsVisible() == true
        return
    end
    local actor = mesh:GetOwner()
    local asset = mesh.SkeletalMesh
    if actor == nil or asset == nil or actor:get_address() == pawnAddress then return end
    if string.find(nameOf(actor:get_class()), "FirstPersonPlayable", 1, true) then return end
    local kind = kindOf(mesh, asset)
    if not kind then return end
    local hangs = HANGING[nameOf(asset)] ~= nil
    if not hangs and configui.getValue("hc_people") == false then return end
    near[key] = { room = {}, hangs = hangs, middleBone = kind ~= "own" and (hangs and "corps_C0_2_jnt" or SHAPES[kind][1][1]) or nil,
        mesh = mesh, actor = actor, own = kind == "own", shapes = SHAPES[kind], visible = mesh:IsVisible() == true }
end

local function lookForPeople()
    if pawn == nil then near = {} return end
    if configui.getValue("hc_people") == false then
        for key, person in pairs(near) do if not person.hangs then near[key] = nil end end
    end
    local now = os.clock()
    if listNext > #list and now - listAt > LIST_S then
        list, listAt, listNext = uevrUtils.find_all_of("Class /Script/Engine.SkeletalMeshComponent", false) or {}, now, 1
    end
    local here = of(pawn:K2_GetActorLocation())
    for _ = 1, math.min(LIST_STEP, #list - listNext + 1) do
        pcall(lookAt, list[listNext], here)
        listNext = listNext + 1
    end
end

-- The bodies within reach of `at` this tick, their capsules in the world: { a, b, ra, rb }
local function capsulesOf(person)
    if person.tick == tick then return person.capsules end
    person.tick = tick
    local bones, out = {}, {}
    local function bone(name)
        if bones[name] == nil then bones[name] = person.mesh:GetSocketTransform(fname(name), 0) end
        return bones[name]
    end
    for i, e in ipairs(person.shapes) do
        local t = bone(e[1])
        local p = of(t.Translation)
        if type(e[2]) == "string" then
            out[i] = { p, of(bone(e[2]).Translation), e[3], e[4] }
        else
            local s = t.Scale3D.X
            out[i] = { add(p, qrot(t.Rotation, { e[2] * s, e[3] * s, e[4] * s })), add(p, qrot(t.Rotation, { e[5] * s, e[6] * s, e[7] * s })), e[8] * s, e[8] * s }
        end
    end
    if person.hangs then
        for i, e in ipairs(person.shapes) do out[i].person, out[i].bone = person, e[1] end
    end
    person.capsules = out
    return out
end

-- s: the hand's state, at: its palm. Asking a body where it is costs a dozen calls, so each hand remembers how much room
-- there was to each body: until that can be used up, the body is not asked again.
local function peopleAround(at, s)
    local found = {}
    local now = os.clock()
    local reach = HAND_REACH + (s.at ~= nil and len(sub(at, s.at)) or 0)
    for key, person in pairs(near) do
        local room = person.room[s]
        if person.visible and (room == nil or room.cm - len(sub(at, room.at)) - BODY_SPEED * (now - room.time) <= reach) then
            if not exists(person.mesh) then near[key] = nil
            else
                local ok, d = pcall(function()
                    if person.middleTick ~= tick then
                        person.middleTick = tick
                        person.middle = of(person.own and person.mesh:K2_GetComponentLocation() or person.mesh:GetSocketLocation(fname(person.middleBone)))
                    end
                    return len(sub(person.middle, at))
                end)
                if ok then
                    if d < 250 then
                        if person.hangs then pcall(ignore, person.mesh, false) -- not its rope and hook
                        else pcall(ignore, person.actor, true) end -- its movement capsule, hair and own shapes
                    end
                    person.room[s] = { cm = d - (person.own and 300 or BODY_SIZE), at = at, time = now }
                    if person.room[s].cm <= reach then found[#found + 1] = { d = d, person = person } end
                end
            end
        end
    end
    if #found == 0 then return nil end
    table.sort(found, function(a, b) return a.d < b.d end)
    local out = { capsules = {}, own = {} }
    for i = 1, math.min(#found, PEOPLE_MAX) do
        local person = found[i].person
        if person.own then out.own[#out.own + 1] = person
        else
            local ok, capsules = pcall(capsulesOf, person)
            if ok then
                local closest = 1000
                for _, c in ipairs(capsules) do -- only those the hand can come near this tick
                    local p, q = c[1], c[2]
                    local x, y, z = (p[1] + q[1]) / 2 - at[1], (p[2] + q[2]) / 2 - at[2], (p[3] + q[3]) / 2 - at[3]
                    local gap = math.sqrt(x * x + y * y + z * z) - len(sub(q, p)) / 2 - math.max(c[3], c[4])
                    if gap < closest then closest = gap end
                    if gap <= reach then out.capsules[#out.capsules + 1] = c end
                end
                person.room[s].cm = closest
            end
        end
    end
    if #out.capsules == 0 and #out.own == 0 then return nil end
    return out
end

-- How far p (a ball of radius r) has to go to be out of the bodies, or nil when it is; and the first it was in
local function outOf(people, p, r)
    local moved, first = nil, nil
    for _ = 1, 8 do
        local deepest, way, met = 0.01, nil, nil
        for _, c in ipairs(people.capsules) do
            local along = sub(c[2], c[1])
            local l2 = dot(along, along)
            local t = l2 > 0.0001 and math.max(0, math.min(1, dot(sub(p, c[1]), along) / l2)) or 0
            local from = sub(p, add(c[1], along, t))
            local d = len(from)
            local deep = c[3] + (c[4] - c[3]) * t + r - d
            if deep > deepest then
                deepest = deep
                met = c
                way = d > 0.01 and { from[1] / d, from[2] / d, from[3] / d } or { 0, 0, 1 }
            end
        end
        if way == nil then break end
        first = first or met
        p = add(p, way, deepest)
        moved = add(moved or { 0, 0, 0 }, way, deepest)
    end
    return moved, first
end

-- How deep p (a ball of radius r) is in capsule c, and the way out of it
local function depth(c, p, r)
    local a, b = c[1], c[2]
    local ux, uy, uz = b[1] - a[1], b[2] - a[2], b[3] - a[3]
    local l2 = ux * ux + uy * uy + uz * uz
    local t = l2 > 0.0001 and ((p[1] - a[1]) * ux + (p[2] - a[2]) * uy + (p[3] - a[3]) * uz) / l2 or 0
    t = t < 0 and 0 or t > 1 and 1 or t
    local x, y, z = p[1] - a[1] - ux * t, p[2] - a[2] - uy * t, p[3] - a[3] - uz * t
    local d = math.sqrt(x * x + y * y + z * z)
    return c[3] + (c[4] - c[3]) * t + r - d, x, y, z, d
end

-- Where a ball going from a to b first meets a body: that place, the way out there and the capsule, or nil. The depth along the way
-- rises to one highest point and falls again, so that point is found by thirds and the first contact by halves.
local function meets(people, a, b, r)
    local way = sub(b, a)
    local length = len(way)
    if length < 0.01 then return nil end
    local first, met = nil, nil
    for _, c in ipairs(people.capsules) do
        local middle, axis = { (c[1][1] + c[2][1]) / 2, (c[1][2] + c[2][2]) / 2, (c[1][3] + c[2][3]) / 2 }, len(sub(c[2], c[1]))
        if len(sub(middle, a)) < length + axis / 2 + math.max(c[3], c[4]) + r and depth(c, a, r) <= 0 then
            local low, high = 0, 1
            for _ = 1, 12 do
                local t1, t2 = low + (high - low) / 3, high - (high - low) / 3
                if depth(c, add(a, way, t1), r) < depth(c, add(a, way, t2), r) then low = t1 else high = t2 end
            end
            local deepest = (low + high) / 2
            if depth(c, add(a, way, deepest), r) > 0.02 then
                low, high = 0, deepest
                for _ = 1, 12 do
                    local t = (low + high) / 2
                    if depth(c, add(a, way, t), r) > 0 then high = t else low = t end
                end
                if first == nil or low < first then first, met = low, c end
            end
        end
    end
    if first == nil then return nil end
    local at = add(a, way, first)
    local _, x, y, z, d = depth(met, at, r)
    d = math.max(d, 0.01)
    return at, { x / d, y / d, z / d }, met
end

-- Characters without shapes of ours: from a to b against each one's own
local function askOwn(people, a, b, r)
    for _, person in ipairs(people.own) do
        local got, hitAt, n = pcall(function()
            local at, normal, bone = uevrUtils.vector(0, 0, 0), uevrUtils.vector(0, 0, 0), {}
            if person.mesh:K2_SphereTraceComponent(vector(a), vector(b), r, false, false, false, at, normal, bone, reusable_hit_result) ~= true then return nil end
            return of(reusable_hit_result.Location), of(reusable_hit_result.ImpactNormal)
        end)
        if got and hitAt ~= nil and len(n) > 0.5 then return add(hitAt, n, 0.1), { n = n } end
        if not got and not logged[person.mesh:get_full_name()] then
            logged[person.mesh:get_full_name()] = true
            log("cannot ask " .. person.mesh:get_full_name() .. ": " .. tostring(hitAt))
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------------------------
-- Pushing. Only what the game itself has moving freely: nothing is woken up.
-- ---------------------------------------------------------------------------------------------
-- speed: the hand's, cm/s; past: how far the real hand is beyond the drawn one (world)
local function touch(s, hit, speed, past)
    if s.touched == tick or hit.component == nil then return end
    s.touched = tick
    local ok, err = pcall(function()
        local component = hit.component
        if noneName == nil then noneName = fname("None") end
        local bone = hit.bone ~= nil and component.SkeletalMesh ~= nil and hit.bone or noneName
        if component:IsSimulatingPhysics(bone) ~= true then return end
        local kg = component.SkeletalMesh ~= nil and component:GetBoneMass(bone, true) or component:GetMass()
        if configui.getValue("hc_push") == false or hit.n == nil or kg <= 0 then return end
        local towards = math.max(0, -dot(speed, hit.n)) + math.min(LEAVE_BEHIND, math.max(0, -dot(past, hit.n))) * LEAN
        if towards < PUSH_FROM then return end
        component:WakeAllRigidBodies()
        -- only as much as brings it to the hand's speed: it is asked again every frame they still touch
        local away = -dot(of(component:GetPhysicsLinearVelocity(bone)), hit.n)
        local missing = math.min(towards, PUSH_MAX) - away
        if missing <= 0 then return end
        local strength = tonumber(configui.getValue("hc_strength")) or 1.0
        local k = -missing * math.min(kg, ARM_KG * strength)
        local point = hit.point ~= nil and of(hit.point) or s.at
        component:AddImpulseAtLocation(uevrUtils.vector(hit.n[1] * k, hit.n[2] * k, hit.n[3] * k), vector(point), bone)
    end)
    if not ok and not logged[tostring(err)] then
        logged[tostring(err)] = true
        log("touch failed: " .. tostring(err))
    end
end

-- The same for a contact with our own shapes: only hanging bodies are pushed, people are not
local function touchBody(s, capsule, at, n, speed, past)
    if capsule == nil or capsule.person == nil then return end
    touch(s, { component = capsule.person.mesh, bone = fname(capsule.bone), n = n, point = { X = at[1], Y = at[2], Z = at[3] } }, speed, past)
end

-- ---------------------------------------------------------------------------------------------
-- When
-- ---------------------------------------------------------------------------------------------
local function yes(f) return f ~= nil and f() == true end

local blocked, blockedTick = true, -1
local function isBlocked() -- both hands
    if blockedTick == tick then return blocked end
    blockedTick = tick
    blocked = pawn == nil or _G.hrCutsceneActive == true or yes(_G.hrIsInMenu) or yes(_G.hrIsOnLadder) or yes(_G.hrIsSeated) or yes(_G.hrIsInFocusPuzzle)
        or yes(_G.hrIsVideoPlaying) or yes(_G.hrIsCutscene) or yes(_G.hrIsStrangled)
        or uevrUtils.executeUEVRCallbacksWithPriorityBooleanResult("is_hands_hidden") == true
    return blocked
end

local function isEmpty(hand)
    if configui.getValue("hc_enabled") ~= true or isBlocked() then return false end
    if attachments.getCurrentGrippedAttachment(hand) ~= nil then return false end
    if _G.isTwoHandingActive == true then return false end
    if hand == Handed.Left then
        if _G.hrManualReloadBusy == true or yes(_G.hrIsCubeHeld) or yes(_G.hrIsHoldingItem) then return false end
    end
    return true
end

-- ---------------------------------------------------------------------------------------------
-- One hand
-- ---------------------------------------------------------------------------------------------
-- Where palm, knuckles, fingertips and wrist are, in the controller's axes. at, r: where the controller was when the
-- hand was put there; where(bone name) -> world location.
local function readPlaces(hand, s, at, r, where)
    local now = os.clock()
    if now < s.placesAt then return end
    s.placesAt = now + PLACES_S
    pcall(function()
        local side = hand == Handed.Left and "_l" or "_r"
        local fx, fy, fz = axes(r)
        local function get(bone) return toLocal(sub(of(where(bone .. side)), at), fx, fy, fz) end
        local wrist, a, b = get("hand"), get(KNUCKLES[1]), get(KNUCKLES[2])
        if len(wrist) > 25 or len(sub(a, wrist)) > 20 or len(sub(a, wrist)) < 2 then return end
        local knuckles = add(a, sub(b, a), 0.5)
        local found = { a, b, add(wrist, sub(knuckles, wrist), 0.15) }
        for _, tip in ipairs(TIPS) do
            local before, last = get(tip[1]), get(tip[2])
            local d = sub(last, before)
            found[#found + 1] = add(last, d, TIP / math.max(len(d), 0.1))
        end
        found.palm = add(wrist, sub(knuckles, wrist), 0.65)
        s.places = found
    end)
end

local PROBE = { { 0, 0, -1 }, { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, { -1, 0, 0 }, { 0, -1, 0 } }

local function release(s)
    s.ease = add(s.shown, s.ease)
    s.off, s.shown = { 0, 0, 0 }, { 0, 0, 0 }
    s.free, s.at = false, nil
    s.retry = os.clock() + RETRY_S
end

-- The palm from `here` towards `goal`: as far as it goes, then along the surface
local function slide(s, here, goal, speed, past)
    for _ = 1, 3 do
        local hit
        here, hit = sweep(palmBall, here, goal)
        if hit == nil then break end
        touch(s, hit, speed, past)
        if hit.n == nil then break end
        if hit.deep ~= nil then here = add(here, hit.n, math.min(hit.deep, 5) + 0.1) end
        local beyond = dot(sub(goal, here), hit.n)
        if beyond < 0 then goal = add(goal, hit.n, -beyond + 0.02) end
    end
    return here
end

local function solve(s, at, fx, fy, fz)
    worldClear = false
    local places = s.places
    if places == nil then return end
    local palm = add(at, toWorld(places.palm, fx, fy, fz))
    local before = s.palm
    s.palm = palm
    if before == nil or len(sub(palm, before)) > JUMP then
        if s.free then release(s) end
        return
    end
    local people = peopleAround(palm, s)

    if not s.free then
        -- free once nothing is between the head and the hand
        if os.clock() < s.retry then return end
        s.retry = os.clock() + RETRY_S
        local head = controllers.getControllerLocation(2)
        if head == nil then return end
        if people ~= nil and outOf(people, palm, PALM_R) ~= nil then return end
        local _, hit = sweep(palmBall, of(head), palm)
        if hit ~= nil then return end
        s.free, s.at = true, palm
        return
    end

    local k = 1 / math.max(dt, 0.004)
    local speed = sub(palm, before)
    speed = { speed[1] * k, speed[2] * k, speed[3] * k }
    local here = s.at
    local past = sub(palm, here)

    -- nothing anywhere near: the hand is where the controller is
    if people == nil then
        -- (a sweep does not see what it moves away from: a hand at rest feels around itself, one direction a tick)
        local way = PROBE[tick % 6 + 1]
        local _, hit = sweep(nearBall, here, len(past) > 0.3 and palm or add(here, way, 0.3))
        if hit == nil then
            s.at, s.off = palm, { 0, 0, 0 }
            return
        end
        here = slide(s, here, palm, speed, past)
    else
        -- the world is only looked at closely while something of it is near
        local _, hit = sweep(nearBall, here, add(here, PROBE[tick % 6 + 1], 0.3))
        if hit == nil and len(past) > 0.3 then _, hit = sweep(nearBall, here, palm) end
        if hit ~= nil then s.worldNear = tick + 12 end
        worldClear = tick > (s.worldNear or 0)
        local way, inside = outOf(people, here, PALM_R) -- they move too
        if way ~= nil then
            local l = len(way)
            if l > 0.05 then touchBody(s, inside, here, { way[1] / l, way[2] / l, way[3] / l }, speed, past) end
            here = slide(s, here, add(here, way), speed, past)
        end
        local goal, stop = palm, nil
        for _ = 1, 6 do
            local n, met
            stop, n, met = meets(people, here, goal, PALM_R)
            if stop == nil then break end
            touchBody(s, met, stop, n, speed, past)
            here = slide(s, here, add(stop, n, 0.02), speed, past)
            local beyond = dot(sub(goal, here), n)
            if beyond < 0 then goal = add(goal, n, -beyond + 0.02) end
        end
        if stop ~= nil then goal = here end -- wedged between two of them
        here = slide(s, here, askOwn(people, here, goal, PALM_R) or goal, speed, past)
    end

    -- the rest of the hand, from the palm; once more when surfaces of different directions moved it: a later finger can press an earlier one in
    for _ = 1, 2 do
        local first, moved = nil, false
        local function movedBy(n, cm)
            if cm < 0.1 then return end
            first = first or n
            if dot(first, n) < 0.95 then moved = true end
        end
        for _, p in ipairs(places) do
            local place = add(here, toWorld(sub(p, places.palm), fx, fy, fz))
            local got, hit = sweep(fingerBall, here, place)
            if hit ~= nil and hit.n ~= nil then
                touch(s, hit, speed, past)
                local beyond = -dot(sub(place, got), hit.n)
                if beyond > 0 then
                    here = sweep(palmBall, here, add(here, hit.n, beyond))
                    movedBy(hit.n, beyond)
                end
            end
            if people ~= nil then
                place = add(here, toWorld(sub(p, places.palm), fx, fy, fz))
                local stopped, n, met = meets(people, here, place, FINGER_R)
                if stopped ~= nil then
                    touchBody(s, met, stopped, n, speed, past)
                    local beyond = -dot(sub(place, stopped), n)
                    if beyond > 0 then
                        here = sweep(palmBall, here, add(here, n, beyond))
                        movedBy(n, beyond)
                        place = add(here, toWorld(sub(p, places.palm), fx, fy, fz))
                    end
                end
                local stop, own = askOwn(people, here, place, FINGER_R)
                if stop ~= nil then
                    local beyond = -dot(sub(place, stop), own.n)
                    if beyond > 0 then
                        here = sweep(palmBall, here, add(here, own.n, beyond))
                        movedBy(own.n, beyond)
                    end
                end
            end
        end
        if not moved then break end
    end

    s.at = here
    s.off = sub(here, palm)
    if len(s.off) > LEAVE_BEHIND then release(s) end
end

local function step(hand, at, r)
    local s = state[hand]
    if s.tick == tick then return s.sum end
    s.tick = tick
    if isEmpty(hand) and haveBalls() then
        solve(s, at, axes(r))
        local k = math.exp(-dt * EASE)
        s.ease = { s.ease[1] * k, s.ease[2] * k, s.ease[3] * k }
        if len(s.ease) < 0.05 then s.ease = { 0, 0, 0 } end
        -- (a flat surface never moves the hand further than the hand itself moved)
        local tip = s.places ~= nil and add(at, toWorld(s.places[5] or s.places.palm, axes(r))) or at
        local most = math.max(len(sub(at, s.lastAt or at)), len(sub(tip, s.lastTip or tip))) + GLIDE * dt
        s.lastAt, s.lastTip = at, tip
        local d = sub(s.off, s.shown)
        local l = len(d)
        s.shown = l > most and add(s.shown, d, most / l) or s.off
        s.sum = add(s.shown, s.ease)
    else -- at once: what is put into the hand is placed by where the hand is
        if s.free then release(s) end
        s.palm, s.ease, s.sum, s.shown, s.lastAt, s.lastTip = nil, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, nil, nil
    end
    return s.sum
end

-- A fault must never take the hands away.
local function safely(f, ...)
    if errors >= 5 then return nil end
    local ok, result = pcall(f, ...)
    if ok then return result end
    errors = errors + 1
    log("error: " .. tostring(result) .. (errors >= 5 and " - switched off" or ""))
    state = { [Handed.Left] = newState(), [Handed.Right] = newState() }
    return nil
end

local function isIK() return _G.getHandsMode ~= nil and _G.getHandsMode() == 2 end

-- IK arms: asked for by the solver
ik.setControllerTargetFilter(function(hand, loc, rot)
    if state[hand] == nil or configui.getValue("hc_enabled") ~= true then return end
    local sum = safely(step, hand, of(loc), rot)
    if sum == nil then return end
    local moved = add(of(loc), sum)
    local s = state[hand]
    s.last, s.lastTick = moved, tick
    s.lastRot = { Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll }
    if len(sum) > 0 then loc.X, loc.Y, loc.Z = moved[1], moved[2], moved[3] end -- the solver calculates with this very object
end)

-- ... and right after it the fingers are where the solver put them
uevrUtils.registerPostEngineTickCallback(function()
    if configui.getValue("hc_enabled") ~= true or not isIK() or errors >= 5 then return end
    local mesh = ik.getCurrentMesh()
    if not exists(mesh) then return end
    for hand, s in pairs(state) do
        if s.last ~= nil and s.lastTick == tick then
            readPlaces(hand, s, s.last, s.lastRot, function(bone) return mesh:GetBoneLocationByName(fname(bone), EBoneSpaces.WorldSpace) end)
        end
    end
end, -100)

-- Gloves: once the controllers are at their real pose. The glove is moved from the place it has on its controller.
local function unshift(s)
    local g = s.glove
    s.glove = nil
    if g == nil or not exists(g.component) then return end
    local now = of(g.component.RelativeLocation)
    if len(sub(now, g.set)) < 0.01 then g.component:K2_SetRelativeLocation(vector(g.base), false, reusable_hit_result, false) end
end

local function glove(hand)
    local s = state[hand]
    local controller = controllers.getController(hand, true)
    local component = hands.getHandComponent(hand)
    if controller == nil or not exists(component) then unshift(s) return end
    local parent = component.AttachParent
    if parent == nil or parent:get_address() ~= controller:get_address() then -- on a gun or an item
        s.glove = nil
        s.free, s.palm = false, nil
        return
    end
    local at, rot = of(controller:K2_GetComponentLocation()), controller:K2_GetComponentRotation()
    readPlaces(hand, s, add(at, s.glove ~= nil and s.sum or { 0, 0, 0 }), rot, function(bone) return component:GetSocketLocation(fname(bone)) end)
    local sum = step(hand, at, rot)
    if len(sum) <= 0 then unshift(s) return end
    local now = of(component.RelativeLocation)
    local g = s.glove
    if g == nil or g.address ~= component:get_address() or len(sub(now, g.set)) > 0.01 then -- fresh, or placed anew by someone else
        g = { component = component, address = component:get_address(), base = now }
        s.glove = g
    end
    g.set = add(g.base, toLocal(sum, axes(rot)))
    component:K2_SetRelativeLocation(vector(g.set), false, reusable_hit_result, false)
end

uevrUtils.registerPostCalculateStereoViewCallback(function()
    if stepped then return end
    stepped = true
    if isIK() then return end
    if configui.getValue("hc_enabled") ~= true then
        for _, s in pairs(state) do if s.glove ~= nil then pcall(unshift, s) end end
        return
    end
    safely(glove, Handed.Left)
    safely(glove, Handed.Right)
end)

local statusAt = 0
uevrUtils.registerPreEngineTickCallback(function(engine, delta)
    tick = tick + 1
    stepped = false
    dt = math.min(math.max(delta or 0.011, 0.001), 0.1)
    if configui.getValue("hc_enabled") ~= true then return end
    pawn = uevr.api:get_local_pawn(0)
    pawnAddress = pawn ~= nil and pawn:get_address() or nil
    safely(lookForPeople)
    if os.clock() > statusAt then
        statusAt = os.clock() + 1
        local people = 0
        for _ in pairs(near) do people = people + 1 end
        pcall(function()
            configui.setLabel("hc_status", errors >= 5 and "Status: switched off after errors (see log.txt)"
                or string.format("Status: left %s, right %s, bodies near: %d", isEmpty(Handed.Left) and "on" or "off", isEmpty(Handed.Right) and "on" or "off", people))
        end)
    end
end, 1000)

local function forget()
    dropBalls()
    pawn, pawnAddress = nil, nil
    list, listAt, listNext, near, seen, logged = {}, 0, 1, {}, {}, {}
    state = { [Handed.Left] = newState(), [Handed.Right] = newState() }
end
uevrUtils.registerPreLevelChangeCallback(forget)
uevr.params.sdk.callbacks.on_script_reset(function()
    for _, s in pairs(state) do pcall(unshift, s) end
    forget()
end)
