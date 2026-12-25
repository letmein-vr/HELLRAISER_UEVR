-- Reticule while aiming down sights (Hellraiser 2026-12-25).
--
-- The VR weapon reticule is the game's own crosshair widget W_WeaponCrosshairs_C (libs/reticule.lua puts it on a
-- WidgetComponent at the aim point). When the player aims (left trigger = ADS) the game calls the widget's
-- FadeOutWeaponCrosshair, which animates Overlay_WeaponCrosshairSubWidget (the weapon's own crosshair, e.g.
-- W_Crosshair_Cross_C for the Colt) to RenderOpacity 0; FadeInWeaponCrosshair brings it back (MCP 2026-12-25: that
-- overlay 1.0 -> 0.0 in ADS, nothing else in the widget changed). Flat-screen that is right (iron sights); in VR the
-- reticule just vanishes.
--
-- Panel "Weapon Reticule" > "While aiming (left trigger)" (ret_ads_mode):
--   1 Hide (game default)  - nothing is changed
--   2 Keep the crosshair    - FadeOutWeaponCrosshair is skipped while the left trigger is held
--   3 Dot                   - the game's fade runs and a dot of our own is shown in the widget's centre
-- The dot: the widget's own Image_DefaultDot (texture T_UI_Dot) is forced back to Hidden by the game every frame, and
-- re-showing it after the widget's Tick / Update* functions did not work (tested 2026-12-25; the ProcessEvent
-- listener cannot hook on this game, so the code that hides it is unknown). So a separate Image with the same texture
-- is added to the widget's Overlay_Unblocked (centred, native texture size) - no game code knows it, so it stays as
-- set (proved live over MCP 2026-12-25: visible, stays in ADS). Found again by its texture after a script reset.
-- "ADS" = the game faded the crosshair out while the left trigger was held (the state the game itself received,
-- post input callback); it ends on FadeInWeaponCrosshair or when the trigger is released.

local uevrUtils = require('libs/uevr_utils')
local configui = require('libs/configui')

local WIDGET_CLASS = "WidgetBlueprintGeneratedClass /Game/Blueprints/Widgets/HUD/Crosshair/W_WeaponCrosshairs.W_WeaponCrosshairs_C"
local IMAGE_CLASS = "Class /Script/UMG.Image"
local DOT_TEXTURE = "Texture2D /Game/UI/CrossHairs/Textures/T_UI_Dot.T_UI_Dot"
local GAMEPLAY_PAWN = "CH_FirstPersonPlayable_C"
local MODE_HIDE, MODE_KEEP, MODE_DOT = 1, 2, 3
local LT_THRESHOLD = 30
local VIS_HIDDEN, VIS_SELF_HIT_TEST_INVISIBLE = 2, 4
local ALIGN_CENTER = 2
local CHECK_INTERVAL = 2.0

local ltHeld = false
local adsActive = false
local dotShown = nil        -- our dot Image while it is visible
local hookedClassAddr = nil
local nextCheck = 0

local function log(msg)
    print("[ads_reticule] " .. msg)
end

local function getMode()
    local v = configui.getValue("ret_ads_mode")
    return type(v) == "number" and v or MODE_DOT
end

local function sameObject(a, b)
    return a ~= nil and b ~= nil and a:get_address() == b:get_address()
end

-- our dot in this crosshair widget: an Image in Overlay_Unblocked showing T_UI_Dot that is not the game's
-- Image_DefaultDot (also finds the one an earlier script run added); created when missing
local function ensureDot(widget)
    local overlay = widget.Overlay_Unblocked
    local gameDot = widget.Image_DefaultDot
    if overlay == nil or gameDot == nil then return nil end
    local texture = nil
    pcall(function() texture = gameDot.Brush.ResourceObject end)
    for i = 0, overlay:GetChildrenCount() - 1 do
        local child = overlay:GetChildAt(i)
        if child ~= nil and not sameObject(child, gameDot) and child:is_a(uevrUtils.get_class(IMAGE_CLASS)) then
            local res = nil
            pcall(function() res = child.Brush.ResourceObject end)
            if res ~= nil and (texture == nil or sameObject(res, texture)) then return child end
        end
    end
    if texture == nil then texture = uevr.api:find_uobject(DOT_TEXTURE) end
    if texture == nil then return nil end
    local image = uevrUtils.spawn_object(IMAGE_CLASS, widget.WidgetTree)
    if image == nil then return nil end
    image:SetBrushFromTexture(texture, true)
    image:SetVisibility(VIS_HIDDEN)
    local slot = overlay:AddChildToOverlay(image)
    if slot ~= nil then
        slot:SetHorizontalAlignment(ALIGN_CENTER)
        slot:SetVerticalAlignment(ALIGN_CENTER)
    end
    log("added ADS dot to " .. widget:get_full_name())
    return image
end

local function hideDot()
    local dot = dotShown
    dotShown = nil
    if dot ~= nil then pcall(function() dot:SetVisibility(VIS_HIDDEN) end) end
end

local function endAds()
    adsActive = false
    hideDot()
end

-- FadeOutWeaponCrosshair (pre): returning false skips the game's fade
local function onFadeOut(fn, obj, locals, result)
    if not ltHeld then return true end
    local mode = getMode()
    if mode == MODE_HIDE then return true end
    adsActive = true
    if mode == MODE_KEEP then return false end
    local ok, err = pcall(function()
        local dot = ensureDot(obj)
        if dot ~= nil then
            dot:SetVisibility(VIS_SELF_HIT_TEST_INVISIBLE)
            dotShown = dot
        end
    end)
    if not ok then log("dot failed: " .. tostring(err)) end
    return true
end

local function onFadeIn(fn, obj, locals, result)
    endAds()
    return true
end

local function installHooks()
    local class = uevr.api:find_uobject(WIDGET_CLASS)
    if class == nil then return end
    local addr = class:get_address()
    if addr == hookedClassAddr then return end
    hookedClassAddr = addr
    local fadeOut = class:find_function("FadeOutWeaponCrosshair")
    local fadeIn = class:find_function("FadeInWeaponCrosshair")
    if fadeOut == nil or fadeIn == nil then
        log("fade functions not found on " .. WIDGET_CLASS)
        return
    end
    fadeOut:hook_ptr(onFadeOut, nil)
    fadeIn:hook_ptr(onFadeIn, nil)
    log("hooked FadeOut/FadeInWeaponCrosshair")
end

-- what the game receives (after every script's input changes)
uevrUtils.registerOnPostInputGetStateCallback(function(retval, user_index, state)
    local held = false
    pcall(function() held = state.Gamepad.bLeftTrigger > LT_THRESHOLD end)
    ltHeld = held
end)

uevrUtils.registerPreEngineTickCallback(function(engine, delta)
    if adsActive and (not ltHeld or (dotShown ~= nil and getMode() ~= MODE_DOT)) then endAds() end
    local now = os.clock()
    if now < nextCheck then return end
    nextCheck = now + CHECK_INTERVAL
    -- the widget class is only loaded with the gameplay pawn; a find_uobject miss costs 100+ ms, so never look it up
    -- at the main menu
    local ok, err = pcall(function()
        local pawn = uevr.api:get_local_pawn(0)
        if pawn == nil or pawn:get_class():get_fname():to_string() ~= GAMEPLAY_PAWN then return end
        installHooks()
    end)
    if not ok then log("hook check failed: " .. tostring(err)) end
end)

uevrUtils.registerPreLevelChangeCallback(function(level)
    adsActive = false
    dotShown = nil
end)
