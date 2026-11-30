-- Hellraiser manual reload, step 1: automatic per-gun reload analysis (2026-11-30, port of the Cronos / The Outer
-- Worlds 2 / Borderlands 4 reload_analyzer). The analysis itself lives in hellraiser/reload_learn.lua (pure Lua); this
-- file is the Hellraiser game access + the recording. The first native TACTICAL and EMPTY reload of each gun are
-- recorded and learned; manual_reload.lua then plays them by hand.
--
-- Hellraiser facts (MCP 2026-10-19 / 2026-11-30):
--   * The player is CH_FirstPersonPlayable_C. Its ONE skeletal mesh Pawn.Mesh (CharacterMesh0, SK_AidanFP2) is the
--     first-person body (mannequin skeleton: hand_l / hand_r, fingers *_01..03_l/r). It is hidden through the
--     render-pass flags only and ticks with VisibilityBasedAnimTickOption 0, so its bones stay live in VR.
--   * The gun = pawn.CurrentEquipment.RootComponent (SkeletalMeshComponent "FirstPersonEqupable", SK_Colt_1911, SK_SMG,
--     SK_AK-47 ...). The flat game hangs it on Pawn.Mesh weapon_jnt_r1Socket with zero relative (weaponhook.lua); in VR
--     it is on the controller / the IK rig's hand_r, but its own anim blueprint still plays the gun's reload montage.
--     So gun component space = that socket's frame on the body, and the hands are the body's hand_l / hand_r in it.
--   * Gun frame: barrel +Y, up +Z, X across (right side -X).
--   * Reload = a pawn montage with "Reload" in its name (tactical "..._HalfClip", empty without), plus one on the gun.
--     Ammo: CurrentEquipment.ItemInfo (ItemInfoRangedWeapon).AmmoInClip / ClipSizeInfo; reserve =
--     CurrentEquipment:GetAmmoInInventory(). GA_Reload_C.Reload moves the ammo from a notify of the montage (the AK one
--     tick after its montages end).
--   * Clip upgrades show a second magazine bone (Magazine_Extended_jnt / extended_magazine_jnt): the key carries it.
--   * Every gun is manual since 2026-11-30 (revolver: speedloader, shotgun: shell by shell); NATIVE_ONLY lists none.
--
-- API: _G.hrReloadAnalyzer = { getProfile(), keyFor(), context(), isRecording(), wantsReload(), relearn(),
--   reloadMontage(), gunMontage(), profiles() }.

local uevrUtils = require('libs/uevr_utils')
local configui = require('libs/configui')
local learn = require('hellraiser/reload_learn')

local PROFILE_FILE = "hr_manual_reload_auto.json"
local RTS_COMPONENT, RTS_WORLD = 2, 0
local END_TAIL = 0.35          -- s without a reload montage before a recording ends (the AK's ammo lands after its montage)
local REST_REFRESH = 0.5       -- s between idle rest-pose snapshots
local FINGER_EVERY = 0.08      -- s between finger snapshots while recording
local MAX_FRAMES = 900
local PROP_NEAR_CM = 20.0      -- a mesh this close to a hand during the reload is a hand prop candidate
-- dev: write every recording's raw frames to data/hr_reload_frames_<key>.json (OFF for release)
local DUMP_FRAMES = false
local GUN_SOCKET = "weapon_jnt_r1Socket"
local HAND_L, HAND_R = "hand_l", "hand_r"
-- guns that keep the game's own reload (lower-case mesh name fragments)
local NATIVE_ONLY = {}   -- revolver (speedloader) + shotgun (shell by shell) went manual 2026-11-30

_G.HR_SECTIONS = _G.HR_SECTIONS or {}
table.insert(_G.HR_SECTIONS, { order = 5.81, label = "Manual Reload - Analysis", layout = {
    { widgetType = "text", id = "mr_auto_status", label = "Reload analysis: -" },
    { widgetType = "button", id = "mr_auto_relearn", label = "Re-learn this gun (next native reloads)", size = {320, 24} },
    { widgetType = "checkbox", id = "mr_auto_log", label = "Detailed analysis log (log.txt)", initialValue = false },
}})

local function info(s) pcall(function() uevr.params.functions.log_info("[reload_analyzer] " .. s) end) end
local function detail(s) if configui.getValue("mr_auto_log") == true then info(s) end end

local relT, copyT, dist = learn.relT, learn.copyT, learn.dist
local function fmtV(v) return string.format("(%.2f,%.2f,%.2f)", v.X, v.Y, v.Z) end
local fnames = {}
local function fname(s)
    if fnames[s] == nil then fnames[s] = uevrUtils.fname_from_string(s) end
    return fnames[s]
end
local function shortName(obj)
    if obj == nil then return "-" end
    local ok, s = pcall(function() return obj:get_fname():to_string() end)
    return ok and s or "-"
end
local function className(obj)
    local ok, s = pcall(function() return obj:get_class():get_fname():to_string() end)
    return ok and s or "?"
end
local function addrOf(obj)
    local ok, a = pcall(function() return obj:get_address() end)
    return ok and a or nil
end

-- -------------------------------------------------------------------------------------------------------------------
-- profiles
-- -------------------------------------------------------------------------------------------------------------------
local profiles = {}
pcall(function()
    local p = json.load_file(PROFILE_FILE)
    if type(p) == "table" then profiles = p end
end)
-- (No Cronos "rack the hand never comes near" drop on load: Hellraiser's empty reloads release the slide by thumb, the
-- learned grip is 13.9 cm off the Colt's Slide_jnt - that rule deleted the rack at every script load, 2026-11-30.)
local function saveProfiles() pcall(function() json.dump_file(PROFILE_FILE, profiles, 1) end) end

-- -------------------------------------------------------------------------------------------------------------------
-- Hellraiser game access
-- -------------------------------------------------------------------------------------------------------------------
local function getPawn()
    local p = nil
    pcall(function() p = uevr.api:get_local_pawn(0) end)
    return p
end

-- a clip upgrade shows its own magazine bone: part of the key (the learned item bone differs)
local extendedCache = {}   -- mesh asset name -> { fnames of the "extended" bones }
local function extendedBones(wmesh, meshName)
    local e = extendedCache[meshName]
    if e ~= nil then return e end
    e = {}
    pcall(function()
        local n = wmesh:GetNumBones()
        for i = 0, n - 1 do
            local f = wmesh:GetBoneName(i)
            if f:to_string():lower():find("extended", 1, true) then e[#e + 1] = f end
        end
    end)
    extendedCache[meshName] = e
    return e
end
local function hasExtendedClip(wmesh, meshName)
    for _, f in ipairs(extendedBones(wmesh, meshName)) do
        local hidden = true
        pcall(function() hidden = wmesh:IsBoneHiddenByName(f) end)
        if not hidden then return true end
    end
    return false
end

local function prettyName(meshName)
    return (meshName:gsub("^SK_", ""):gsub("_", " "))
end

-- the live weapon context: { pawn, body, equipment, info, wmesh, meshName, key, display, nativeOnly }
local function gameContext(pawn)
    if pawn == nil then return nil end
    local c = { pawn = pawn }
    local ok = pcall(function()
        c.body = pawn.Mesh
        c.equipment = pawn.CurrentEquipment
        local root = c.equipment and c.equipment.RootComponent or nil
        if root ~= nil and (root.SkeletalMesh ~= nil or root.SkinnedAsset ~= nil) then c.wmesh = root end
        c.info = c.equipment and c.equipment.ItemInfo or nil
    end)
    if not ok or c.body == nil or c.wmesh == nil or c.info == nil then return nil end
    -- ranged weapons only (melee items have no clip)
    if not className(c.info):find("Ranged", 1, true) then return nil end
    pcall(function()
        local asset = c.wmesh.SkeletalMesh or c.wmesh.SkinnedAsset
        c.meshName = asset:get_fname():to_string()
    end)
    if c.meshName == nil then return nil end
    local low = c.meshName:lower()
    for _, w in ipairs(NATIVE_ONLY) do if low:find(w, 1, true) then c.nativeOnly = true end end
    c.extended = hasExtendedClip(c.wmesh, c.meshName)
    c.key = c.meshName .. "|" .. (c.extended and "extended" or "standard")
    c.display = prettyName(c.meshName) .. (c.extended and " (extended clip)" or "")
    return c
end

-- reload montage = "reload" in its name; empty = without "half" (AM_Colt_1911_Reload_halfClip / AM_..._Reload).
-- Read from the name every time: /Game assets are freed and reloaded at new addresses (00_class_cache_guard.lua), so
-- an address-keyed cache could answer for a different montage.
local function reloadFieldOf(montage)
    if montage == nil then return nil end
    local low = shortName(montage):lower()
    if not low:find("reload", 1, true) then return nil end
    return low:find("half", 1, true) and "tactical" or "empty"
end

local function bodyMontage(c)
    local m, pos = nil, nil
    pcall(function()
        local ai = c.body.AnimScriptInstance
        m = ai:GetCurrentActiveMontage()
        if m ~= nil then pos = ai:Montage_GetPosition(m) end
    end)
    return m, pos
end
local function gunMontage(c)
    local m, pos = nil, nil
    pcall(function()
        local ai = c.wmesh.AnimScriptInstance
        m = ai:GetCurrentActiveMontage()
        if m ~= nil then pos = ai:Montage_GetPosition(m) end
    end)
    return m, pos
end

local function getClip(c)
    local n = nil
    pcall(function() n = c.info.AmmoInClip end)
    return n
end

-- -------------------------------------------------------------------------------------------------------------------
-- live state
-- -------------------------------------------------------------------------------------------------------------------
local cur = nil       -- current weapon context + bones
local rec = nil       -- active recording
local clock = 0
local relearnKey = nil

local function setStatus(text) pcall(function() configui.setLabel("mr_auto_status", "Reload analysis: " .. text) end) end

local function profileSummary(p)
    if cur ~= nil and cur.nativeOnly then return "native reload (no manual reload for this gun)" end
    if p == nil or p.item == nil then
        if p ~= nil and p.failed then return "could not learn (" .. tostring(p.failed) .. ") - native reload" end
        return "not learned yet - do a normal reload (one with rounds left, one from empty)"
    end
    local parts = { p.style or "?", (p.hand or "?") .. " hand" }
    if p.item.bone then parts[#parts + 1] = "item " .. p.item.bone end
    if p.item.prop then parts[#parts + 1] = "prop " .. tostring(p.item.prop.asset) end
    if p.rack then parts[#parts + 1] = "rack " .. p.rack.bone end
    parts[#parts + 1] = "learned: " .. (p.recorded and p.recorded.tactical and "tactical " or "") ..
        (p.recorded and p.recorded.empty and "empty" or "")
    if p.recorded and p.hasEmptyReload and not p.recorded.empty then parts[#parts + 1] = "(empty reload still to learn)" end
    return table.concat(parts, ", ")
end

local function updateStatus()
    if cur == nil then setStatus("no gun") return end
    if rec ~= nil then setStatus(cur.display .. ": recording the reload...") return end
    setStatus(cur.display .. ": " .. profileSummary(profiles[cur.key]))
end

local function readBones(wmesh, bones)
    local out = {}
    for i, b in ipairs(bones) do
        pcall(function() out[i] = copyT(wmesh:GetSocketTransform(b.f, RTS_COMPONENT)) end)
    end
    return out
end

local bodyCache = { body = nil }
local function bodyInfo(body)
    if bodyCache.body == body and bodyCache.l ~= nil then return bodyCache end
    local c = { body = body, fingers = { l = {}, r = {} } }
    pcall(function()
        c.l, c.r, c.s = fname(HAND_L), fname(HAND_R), fname(GUN_SOCKET)
        c.hasSocket = body:DoesSocketExist(c.s)
        local n = body:GetNumBones()
        for i = 0, n - 1 do
            local f = body:GetBoneName(i)
            local s = f:to_string()
            local low = s:lower()
            local finger = (low:find("index", 1, true) or low:find("middle", 1, true) or low:find("ring", 1, true)
                or low:find("pinky", 1, true) or low:find("thumb", 1, true)) and not low:find("socket", 1, true)
                and not low:find("ik", 1, true) and not low:find("twist", 1, true)
            if finger then
                if body:BoneIsChildOf(f, c.l) then c.fingers.l[#c.fingers.l + 1] = { name = s, f = f }
                elseif body:BoneIsChildOf(f, c.r) then c.fingers.r[#c.fingers.r + 1] = { name = s, f = f } end
            end
        end
    end)
    info(string.format("body fingers: %d left, %d right; gun socket %s %s", #c.fingers.l, #c.fingers.r, GUN_SOCKET,
        c.hasSocket and "found" or "MISSING (hands will be wrong)"))
    bodyCache = c
    return c
end

local function setupWeapon(c)
    cur = c
    cur.bones, cur.byName, cur.nextRest = {}, {}, 0
    cur.hasEmpty = true   -- every Hellraiser gun has its own empty reload (Colt, AK, SMG: AM_*_Reload)
    cur.bodyInfo = bodyInfo(c.body)
    pcall(function()
        local n = c.wmesh:GetNumBones()
        for i = 0, n - 1 do
            local f = c.wmesh:GetBoneName(i)
            local p = "None"
            pcall(function() p = c.wmesh:GetParentBone(f):to_string() end)
            local b = { name = f:to_string(), f = f, parent = p, index = #cur.bones + 1 }
            cur.bones[#cur.bones + 1] = b
            cur.byName[b.name] = b
        end
    end)
    cur.rest = readBones(c.wmesh, cur.bones)
    pcall(function() cur.magSize = math.floor((c.info.ClipSizeInfo or 0) + 0.5) end)
    info(string.format("weapon %s key %s, %d bones, clip %s, profile %s%s", cur.display, cur.key, #cur.bones,
        tostring(cur.magSize), profiles[cur.key] and "yes" or "no", cur.nativeOnly and " (native only)" or ""))
    updateStatus()
end

local function isEmptyVariant(clip) return clip == 0 and cur ~= nil and cur.hasEmpty end

local function needsRecording(clip)
    if cur == nil or cur.key == nil or cur.nativeOnly then return false end
    if relearnKey == cur.key then return true end
    local p = profiles[cur.key]
    if p == nil or p.recorded == nil then return true end
    if p.failed then return false end
    if p.style == "rounds" and (p.recorded.tactical ~= nil or p.recorded.empty ~= nil) then return false end
    if isEmptyVariant(clip) then return p.recorded.empty == nil end
    return p.recorded.tactical == nil
end

-- -------------------------------------------------------------------------------------------------------------------
-- recording
-- -------------------------------------------------------------------------------------------------------------------
local function socketT(body)
    local t = nil
    pcall(function() t = copyT(body:GetSocketTransform(cur.bodyInfo.s, RTS_COMPONENT)) end)
    return t
end

-- a mesh near a hand that is not the gun / body parts: the game's hand prop (none known on Hellraiser's guns)
-- (Sphere / Cube: manual_reload.lua's own seat marker on the gun)
local IGNORE_ASSETS = { Sphere = true, Cube = true }
local function findHandProp(sBody, bodyW)
    local best, bestD = nil, PROP_NEAR_CM
    local handsW = {}
    pcall(function()
        handsW.l = copyT(cur.body:GetSocketTransform(cur.bodyInfo.l, RTS_WORLD))
        handsW.r = copyT(cur.body:GetSocketTransform(cur.bodyInfo.r, RTS_WORLD))
    end)
    if handsW.l == nil then return nil end
    local function scan(parent, depth)
        local ch = nil
        pcall(function() ch = parent.AttachChildren end)
        if ch == nil then return end
        for i = 1, #ch do
            local c = ch[i]
            if c ~= nil and c ~= cur.wmesh then
                local cls = className(c)
                if cls:find("MeshComponent", 1, true) and not cls:find("Poseable", 1, true) then
                    local asset = nil
                    pcall(function() asset = c.StaticMesh end)
                    if asset == nil then pcall(function() asset = c.SkeletalMesh end) end
                    local an = shortName(asset)
                    local vis = false
                    pcall(function() vis = c:IsVisible() and not c.bHiddenInGame end)
                    if asset ~= nil and vis and not IGNORE_ASSETS[an] then
                        local w = nil
                        pcall(function() w = copyT(c:K2_GetComponentToWorld()) end)
                        if w ~= nil then
                            for hk, h in pairs(handsW) do
                                local d = dist(w.loc, h.loc)
                                if d < bestD then best, bestD = { comp = c, w = w, asset = an, cls = cls, hand = hk }, d end
                            end
                        end
                    end
                end
                if depth < 2 then scan(c, depth + 1) end
            end
        end
    end
    scan(cur.body, 0)
    scan(cur.wmesh, 1)
    if best == nil then return nil end
    local socket = "None"
    pcall(function() socket = best.comp.AttachSocketName:to_string() end)
    return { T = relT(sBody, relT(bodyW, best.w)), asset = best.asset, cls = best.cls, socket = socket, hand = best.hand,
             vis = (function() local v = nil pcall(function() v = best.comp:IsVisible() end) return v end)() }
end

local function startRecording(field)
    rec = { t0 = clock, lastActive = clock, frames = {}, fingers = {}, nextFinger = 0 }
    rec.clip0 = getClip(cur)
    -- empty = the clip really is empty. The montage name only tells the variants apart on guns that have a "halfClip"
    -- one (Colt / AK / SMG); the revolver plays one reload montage for both (2026-11-30: clip 5 recorded as "empty")
    rec.empty = (rec.clip0 ~= nil and isEmptyVariant(rec.clip0)) or (rec.clip0 == nil and field == "empty")
    rec.field = field
    rec.key = cur.key
    rec.rest = cur.rest
    updateStatus()
    local mname = "-"
    pcall(function() mname = bodyMontage(cur):get_fname():to_string() end)
    info("recording " .. (rec.empty and "EMPTY" or "TACTICAL") .. " reload of " .. cur.display .. " (" .. mname .. ", clip " .. tostring(rec.clip0) .. ")")
end

local function recordFrame()
    local clipNow = getClip(cur)
    if clipNow ~= nil then
        if rec.maxClip ~= nil and clipNow < rec.maxClip then rec.fired = true return end
        if rec.maxClip == nil or clipNow > rec.maxClip then rec.maxClip = clipNow end
    end
    local s = socketT(cur.body)
    if s == nil then return end
    local bi = cur.bodyInfo
    local fr = { t = clock - rec.t0, clip = clipNow, bones = readBones(cur.wmesh, cur.bones) }
    local bm, bpos = bodyMontage(cur)
    local active = bm ~= nil and reloadFieldOf(bm) ~= nil
    if active then
        fr.apos = bpos
        -- the montage section: a looping reload ("Loop", the shotgun's one shell per pass) is round by round
        pcall(function() fr.section = cur.body.AnimScriptInstance:Montage_GetCurrentSection(bm):to_string() end)
    end
    local gm, gpos = gunMontage(cur)
    if gm ~= nil then fr.gpos = gpos end
    pcall(function() fr.l = relT(s, copyT(cur.body:GetSocketTransform(bi.l, RTS_COMPONENT))) end)
    pcall(function() fr.r = relT(s, copyT(cur.body:GetSocketTransform(bi.r, RTS_COMPONENT))) end)
    pcall(function()
        local bodyW = copyT(cur.body:K2_GetComponentToWorld())
        local p = findHandProp(s, bodyW)
        if p ~= nil then
            fr.prop = p
            if not rec.propInfo then
                rec.propInfo = true
                info(string.format("hand prop: %s %s on %s (%s hand, visible %s)", p.cls, tostring(p.asset), tostring(p.socket), p.hand, tostring(p.vis)))
            end
        end
    end)
    if #rec.frames < MAX_FRAMES then rec.frames[#rec.frames + 1] = fr end
    if clock >= rec.nextFinger then
        rec.nextFinger = clock + FINGER_EVERY
        local snap = { t = fr.t, l = {}, r = {} }
        for _, side in ipairs({ "l", "r" }) do
            local hand = nil
            pcall(function() hand = copyT(cur.body:GetSocketTransform(bi[side], RTS_COMPONENT)) end)
            if hand ~= nil then
                for _, fb in ipairs(bi.fingers[side]) do
                    pcall(function() snap[side][fb.name] = relT(hand, copyT(cur.body:GetSocketTransform(fb.f, RTS_COMPONENT))) end)
                end
            end
        end
        rec.fingers[#rec.fingers + 1] = snap
    end
    if active then rec.lastActive = clock end
end

local function hiddenBones()
    local out = {}
    for _, b in ipairs(cur.bones) do
        pcall(function()
            if cur.wmesh:IsBoneHiddenByName(b.f) then out[b.name] = true return end
            local sc = cur.wmesh:GetSocketTransform(b.f, RTS_COMPONENT).Scale3D
            if (sc.X or sc.x or 1) < 0.1 then out[b.name] = true end
        end)
    end
    return out
end

local function mergeProfile(res)
    local p = profiles[rec.key]
    if p == nil or relearnKey == rec.key or p.failed then p = { recorded = {} } end
    p.name = cur.display
    p.mesh = cur.meshName
    p.poolSize = cur.magSize
    p.hasEmptyReload = cur.hasEmpty
    learn.merge(p, res, os.time())
    profiles[rec.key] = p
    saveProfiles()
    if relearnKey == rec.key then relearnKey = nil end
    return p
end

local function endRecording()
    local hidden = hiddenBones()
    if DUMP_FRAMES and rec ~= nil then
        pcall(function()
            local names, parents = {}, {}
            for i, b in ipairs(cur.bones) do names[i] = b.name parents[i] = b.parent end
            local hl = {}
            for n in pairs(hidden) do hl[#hl + 1] = n end
            json.dump_file("hr_reload_frames_" .. rec.key:gsub("[|%s]", "_") .. "_" .. (rec.empty and "empty" or "tactical") .. ".json",
                { gun = cur.display, key = rec.key, bones = names, parents = parents, rest = rec.rest, frames = rec.frames,
                  fingers = rec.fingers, hiddenAtEnd = hl, field = rec.field }, 0)
        end)
    end
    local lctx = { bones = cur.bones, byName = cur.byName, rest = rec.rest, frames = rec.frames,
        fingers = rec.fingers, empty = rec.empty, hasEmpty = cur.hasEmpty, key = rec.key, hiddenAtEnd = hidden,
        profiles = profiles, info = info }
    -- a reload montage that passes a "Loop" section loads round by round (shotgun), however many rounds this one took
    for _, fr in ipairs(rec.frames) do
        if fr.section ~= nil and fr.section:lower():find("loop", 1, true) then lctx.looped = true break end
    end
    if lctx.looped then info("reload montage loops (section Loop): round by round") end
    -- Hellraiser: the rest pose after the reload + the ammo step moved to the seat (reload_learn.lua M.prepare)
    local okP, errP = pcall(learn.prepare, lctx)
    if not okP then info("prepare error: " .. tostring(errP)) end
    local ok, res, why = pcall(learn.analyze, lctx)
    if not ok then
        info("analysis error: " .. tostring(res))
    elseif res == nil then
        info("no profile from this reload of " .. cur.display .. ": " .. tostring(why))
        -- remember a failure so the gun is not recorded again every reload (re-learn retries it); a recording without
        -- ammo (cancelled, shot) is not a failure
        if why ~= "no ammo landed (cancelled?)" and why ~= "too short" then
            local p = profiles[rec.key]
            if p == nil or p.item == nil then
                profiles[rec.key] = { failed = why, name = cur.display, mesh = cur.meshName, recorded = {} }
                saveProfiles()
            end
        end
    else
        local p = mergeProfile(res)
        info(cur.display .. " learned (" .. (res.empty and "empty" or "tactical") .. "): " .. profileSummary(p))
        if res.item and res.item.bone then
            detail(string.format("  item %s, grip %s via %s %.2f-%.2f s, rest %s, approach depth %s axis %s",
                res.item.bone, res.item.grip and fmtV(res.item.grip.loc) or "-", res.item.gripSource or "?",
                res.item.gripT[1], res.item.gripT[2], res.item.rest and fmtV(res.item.rest.loc) or "-",
                tostring(res.item.depth), res.item.axis and fmtV(res.item.axis) or "-"))
            for _, g in ipairs(res.item.group or {}) do detail("  rides with the item: " .. g.bone) end
        elseif res.item and res.item.prop then
            detail("  prop " .. tostring(res.item.prop.asset) .. ", dock " .. (res.item.dock and fmtV(res.item.dock.loc) or "-"))
        end
        if res.rack then detail(string.format("  rack %s travel %.2f hand %s", res.rack.bone, res.rack.travel or 0, tostring(res.rack.hand))) end
        for _, m in ipairs(res.mechanisms or {}) do
            detail(string.format("  mechanism %s %.1f deg %.2f cm%s", m.bone, m.maxDeg or 0, m.maxCm or 0, m.opener and " (opener)" or ""))
        end
        detail("  ammo at " .. table.concat(res.ammo or {}, ", ") .. (res.perRound and " (per round)" or ""))
    end
    rec = nil
    updateStatus()
end

-- -------------------------------------------------------------------------------------------------------------------
-- tick
-- -------------------------------------------------------------------------------------------------------------------
-- a new key is only taken after it has held for 0.3 s (equip / clip-upgrade swaps settle first)
local pendingKey, pendingSince = nil, 0
local function stableKey(c)
    if cur ~= nil and c.key == cur.key then pendingKey = nil return true end
    if c.key ~= pendingKey then pendingKey, pendingSince = c.key, clock return false end
    return clock - pendingSince >= 0.3
end

local lastKeyCheck = 0
uevrUtils.registerPreEngineTickCallback(function(engine, delta)
    clock = clock + (delta or 0)
    local c = nil
    -- the context (equipment, extended-clip flags) is re-read every frame only while it matters; idle 4x a second
    if rec ~= nil or cur == nil or clock - lastKeyCheck >= 0.25 or (cur.body ~= nil and bodyMontage(cur) ~= nil) then
        lastKeyCheck = clock
        c = gameContext(getPawn())
        if c == nil then
            if rec ~= nil then rec = nil end
            if cur ~= nil then cur = nil updateStatus() end
            return
        end
        -- the same gun mid-reload keeps its key: the clip-upgrade bone's hidden flag reads differently while a reload
        -- plays (SMG 2026-11-30: "extended" 0.4 s into a manual reload -> "weapon changed", the reload was dropped)
        if cur ~= nil and c.key ~= cur.key and c.wmesh == cur.wmesh and c.info == cur.info then
            local bm = bodyMontage(cur)
            if rec ~= nil or _G.hrManualReloadBusy == true or (bm ~= nil and reloadFieldOf(bm) ~= nil) then
                c.key, c.extended, c.display = cur.key, cur.extended, cur.display
            end
        end
        if cur == nil or cur.key ~= c.key or cur.wmesh ~= c.wmesh or cur.info ~= c.info then
            if rec ~= nil then
                info("recording dropped: the weapon changed")
                rec = nil
            end
            if not stableKey(c) then return end
            setupWeapon(c)
        else
            cur.pawn, cur.body, cur.equipment = c.pawn, c.body, c.equipment
        end
    end
    if cur == nil then return end
    if rec ~= nil then
        local ok, err = pcall(recordFrame)
        if not ok then info("record error: " .. tostring(err)) rec = nil updateStatus() return end
        if rec.fired or clock - rec.lastActive > END_TAIL then endRecording() end
        return
    end
    local clip = getClip(cur)
    local wants = needsRecording(clip)
    local bm = bodyMontage(cur)
    local field = bm ~= nil and reloadFieldOf(bm) or nil
    if field ~= nil and not cur.lastReload then
        cur.lastReload = true
        detail("reload montage " .. shortName(bm) .. " (" .. field .. "), clip " .. tostring(clip) .. ", needs recording " .. tostring(wants))
        if wants and not _G.hrManualReloadBusy then
            startRecording(field)
            pcall(recordFrame)
            return
        end
    elseif field == nil then
        cur.lastReload = false
    end
    -- idle: keep the rest pose current (not while a reload / manual reload runs)
    if field == nil and clock >= cur.nextRest and not _G.hrManualReloadBusy then
        cur.nextRest = clock + REST_REFRESH
        cur.rest = readBones(cur.wmesh, cur.bones)
    end
end)

uevrUtils.registerPreLevelChangeCallback(function()
    rec, cur = nil, nil
end)

configui.onUpdate("mr_auto_relearn", function()
    uevrUtils.setTimeout(1, function()
        if cur == nil or cur.key == nil then setStatus("no gun") return end
        if cur.nativeOnly then updateStatus() return end
        relearnKey = cur.key
        if profiles[cur.key] ~= nil and profiles[cur.key].failed then profiles[cur.key] = nil end
        setStatus(cur.display .. ": re-learning - do a normal reload (with rounds left, then from empty)")
        info("re-learn requested for " .. cur.key)
    end)
end)

_G.hrReloadAnalyzer = {
    getProfile = function()
        if cur == nil or cur.nativeOnly then return nil end
        local p = profiles[cur.key]
        if p ~= nil and p.item ~= nil then return p end
        return nil
    end,
    keyFor = function() return cur ~= nil and cur.key or nil end,
    -- the analyzer's live context (pawn, body, equipment, info, wmesh, meshName, key, display, nativeOnly, magSize)
    context = function() return cur end,
    isRecording = function() return rec ~= nil end,
    -- does the analyzer want the reload that is starting (not learned / empty variant missing / re-learn pending)?
    wantsReload = function()
        if rec ~= nil then return true end
        if cur == nil then return false end
        return needsRecording(getClip(cur))
    end,
    relearn = function() if cur ~= nil and not cur.nativeOnly then relearnKey = cur.key end end,
    -- the pawn montage playing now, the reload kind it plays ("tactical" / "empty" or nil) and its position
    reloadMontage = function()
        if cur == nil then return nil end
        local m, pos = bodyMontage(cur)
        if m == nil then return nil end
        return m, reloadFieldOf(m), pos
    end,
    gunMontage = function() if cur == nil then return nil end return gunMontage(cur) end,
    clip = function() if cur == nil then return nil end return getClip(cur) end,
    profiles = function() return profiles end,
}

info("loaded, " .. (function() local n = 0 for _ in pairs(profiles) do n = n + 1 end return n end)() .. " gun profiles")
