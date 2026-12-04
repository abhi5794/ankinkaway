--[[
Palm rejection for the AnkInkAway scratchpad on the Kindle Scribe (Wacom pen).

Adapted from ink-away.koplugin (MIT, (c) 2026 Emir Devlet Ertorer):
  ink/stylus.lua      -> classify(), rotate(), acceptMove()
  ink/view/input.lua  -> callback ownership, palm tracking, finger debounce,
                         pen-on-UI hand-off (penUiStart / penUiGesture)
  ink/penbridge.lua   -> ankink_penbridge.lua (unchanged): keeps the pen on its
                         own slot so a resting palm can't eat the pen's lift.

How it works:
  * KOReader calls our stylus callback before gesture detection for every slot
    whose tool is pen/eraser/highlighter or that sits on input.pen_slot.
    Returning true swallows the frame (it never becomes a gesture).
  * Only input.pen_slot is the pen. A stylus tool number on any other slot is a
    palm (Linux's MT_TOOL_PALM == 2 == eraser) or the panel guessing "pen" for a
    fingertip: swallowed, never drawn, and dropped from the gesture detector.
  * A pen contact that lands outside the canvas (toolbar) is handed to KOReader
    as a normal touch until it lifts; its own gestures get past fingerRejected().
  * Fingers are rejected while the pen touches or hovers, while a palm is down,
    and for LIFT_DEBOUNCE after everything lifts.

Usage (ScratchpadPopup):
  self.palm = Palm.new{ on_down=fn(x,y,eraser), on_move=fn(x,y), on_up=fn(), accept=fn(x,y) }
  self.palm:attach() / self.palm:detach()
  if self.palm:fingerRejected(ges.pos) then return true end
]]

local Device = require("device")
local UIManager = require("ui/uimanager")
local socket = require("socket")
local Screen = Device.screen

local ok_bridge, PenBridge = pcall(require, "ankink_penbridge")
if not ok_bridge then PenBridge = nil end

local TOOL_PEN, TOOL_ERASER, TOOL_HL = 1, 2, 3
local LIFT_DEBOUNCE = 0.35   -- s: a palm usually lifts a moment after the pen
local PEN_UI_LINGER = 0.6    -- s: a tap/hold gesture is emitted at or just after the lift
local HOVER_FRESH_MS = 1000  -- a hovering pen sends frames continuously; older = stale state
local PEN_UI_SLOP = 24       -- px (scaled): how far a gesture may sit from the pen's UI contact

local ROLE_PEN, ROLE_PEN_OUT, ROLE_PALM, ROLE_TOUCH = "pen", "pen_out", "palm", "touch"

local Palm = {}
Palm.__index = Palm

local function nowMs() return socket.gettime() * 1000 end

-- Scribe-only version of Stylus.classify: on a Wacom device with a known pen
-- slot, only that slot is the pen.
local function classify(slot, pen_slot)
    if not slot then return ROLE_TOUCH end
    local tool = slot.tool
    local stylus_tool = tool == TOOL_PEN or tool == TOOL_ERASER or tool == TOOL_HL
    local on_pen_slot = pen_slot ~= nil and slot.slot == pen_slot
    if on_pen_slot and not stylus_tool then return ROLE_PEN_OUT end   -- BTN_TOOL_PEN 0: left range
    if on_pen_slot then return ROLE_PEN end
    if stylus_tool then return ROLE_PALM end                          -- MT_TOOL_PALM / panel's guess
    return ROLE_TOUCH
end

-- The stylus callback runs before GestureDetector:translateCoordinates, so it
-- gets raw panel coordinates: apply the screen rotation ourselves.
local function screenXY(slot)
    local mode, S = 0, Screen
    if S.getTouchRotation then
        local r = S:getTouchRotation()
        if r == S.DEVICE_ROTATED_CLOCKWISE then mode = 1
        elseif r == S.DEVICE_ROTATED_UPSIDE_DOWN then mode = 2
        elseif r == S.DEVICE_ROTATED_COUNTER_CLOCKWISE then mode = 3 end
    end
    local x, y, w, h = slot.x, slot.y, S:getWidth(), S:getHeight()
    if mode == 1 then return w - y, x
    elseif mode == 2 then return w - x, h - y
    elseif mode == 3 then return y, h - x end
    return x, y
end

-- Time-aware jump filter (Stylus.acceptMove): a nib can't teleport. Returns keep, restart.
local function acceptMove(st, x, y, dt, scale)
    if st.x == nil or not (dt and dt >= 0) then st.x, st.y, st.drops = x, y, 0; return true end
    local base, speed, gap, limit = 48 * scale, 6, 120, 8
    local dx, dy = x - st.x, y - st.y
    local d2 = dx * dx + dy * dy
    if dt > gap and d2 > base * base then st.x, st.y, st.drops = x, y, 0; return true, true end
    local allowed = base + math.min(dt, gap) * speed * scale
    if d2 <= allowed * allowed then st.x, st.y, st.drops = x, y, 0; return true end
    st.drops = (st.drops or 0) + 1
    if st.drops >= limit then st.x, st.y, st.drops = x, y, 0; return true, true end
    return false
end

local function timevMs(tv)
    if type(tv) == "number" then return tv / 1000 end
    if type(tv) == "table" and (tv.sec or tv.tv_sec) then
        return (tv.sec or tv.tv_sec) * 1000 + (tv.usec or tv.tv_usec or 0) / 1000
    end
end

function Palm.new(o)
    local self = setmetatable(o or {}, Palm)
    self.down = false          -- pen touching and drawing on the canvas
    self.started = false       -- stroke opened (first frame with coordinates)
    self.ui = nil              -- {x, y, live}: pen contact handed to KOReader (toolbar)
    self.palms = {}            -- slot -> tracking id
    self.palm_count = 0
    self.reject = false        -- debounce latch
    self.last_pen_ms = 0       -- last frame of any kind from the pen slot
    self.stats = { palms = 0, dropped = 0, ui = 0 }
    self._clear = function() self.reject = false; self.palms = {}; self.palm_count = 0 end
    self._ui_end = function() self.ui = nil end
    return self
end

function Palm.supported()
    local inp = Device.input
    return inp ~= nil and type(inp.registerStylusCallback) == "function"
        and inp.wacom_protocol == true and inp.pen_slot ~= nil
end

function Palm:attach()
    if self.cb or not Palm.supported() then return false end
    local inp = Device.input
    self.prev_cb = inp.stylus_callback          -- InkAway's, if it is open underneath
    self.cb = function(i, slot) return self:onSlot(i or inp, slot) end
    inp:registerStylusCallback(self.cb)
    if PenBridge then
        -- returns nil when another bridge (InkAway's) is already installed; that one does the job
        local ok, h = pcall(PenBridge.install, inp)
        self.bridge = ok and h or nil
    end
    return true
end

function Palm:detach()
    local inp = Device.input
    if self.down and self.started and self.on_up then self.on_up() end
    UIManager:unschedule(self._clear)
    UIManager:unschedule(self._ui_end)
    if self.bridge then pcall(PenBridge.uninstall, self.bridge); self.bridge = nil end
    if self.cb and inp and inp.stylus_callback == self.cb then
        -- give the pen back instead of leaving nobody (or clobbering InkAway)
        if self.prev_cb then inp:registerStylusCallback(self.prev_cb)
        else inp:unregisterStylusCallback() end
    end
    self.cb, self.prev_cb = nil, nil
    self.down, self.started, self.ui = false, false, nil
    self:_clear()
end

-- Is the pen hovering over (or on) the screen? KOReader keeps the pen tool on its
-- slot while it is in range. Only trusted while the pen keeps sending frames, so a
-- lost "left range" can't lock fingers out of the toolbar for ever.
function Palm:penInRange()
    local inp = Device.input
    local p = inp and inp.ev_slots and inp.pen_slot and inp.ev_slots[inp.pen_slot]
    if not (p and (p.tool == TOOL_PEN or p.tool == TOOL_ERASER)) then return false end
    return nowMs() - self.last_pen_ms < HOVER_FRESH_MS
end

-- Is a gesture at `pos` the pen itself working the UI?
function Palm:penUiGesture(pos)
    local u = self.ui
    if not (u and pos and pos.x and pos.y) then return false end
    local slop = Screen:scaleBySize(PEN_UI_SLOP)
    return math.abs(pos.x - u.x) <= slop and math.abs(pos.y - u.y) <= slop
end

-- True when a finger gesture (at `pos`, if known) must be ignored.
function Palm:fingerRejected(pos)
    if not self.cb then return false end
    if self:penUiGesture(pos) then return false end
    return self.down or self.palm_count > 0 or self.reject or self:penInRange()
end

function Palm:holdReject()
    self.reject = true
    UIManager:unschedule(self._clear)
    UIManager:scheduleIn(LIFT_DEBOUNCE, self._clear)
end

-- A swallowed palm's frames (its lift too) never reach the gesture detector,
-- which would keep its contact for ever -> phantom two-finger taps later.
function Palm:forgetContact(input, key)
    local gd = input.gesture_detector
    local c = gd and gd.getContact and gd:getContact(key)
    if c and gd.dropContact then pcall(gd.dropContact, gd, c) end
end

function Palm:onPalm(input, slot)
    local key = slot.slot or 0
    self:forgetContact(input, key)
    local id = tonumber(slot.id)
    if id and id >= 0 then
        if self.palms[key] == nil then
            self.palm_count = self.palm_count + 1
            self.stats.palms = self.stats.palms + 1
        end
        self.palms[key] = id
    elseif self.palms[key] then
        self.palms[key] = nil
        self.palm_count = math.max(0, self.palm_count - 1)
    end
    self:holdReject()
end

function Palm:lift()
    if self.started and self.on_up then self.on_up() end
    self.down, self.started = false, false
    self:holdReject()
end

-- The pen contact on the UI ended: KOReader gets this frame (the lift), and its
-- tap/hold gesture still has to pass fingerRejected for a moment.
function Palm:uiLift()
    self.ui.live = false
    UIManager:unschedule(self._ui_end)
    UIManager:scheduleIn(PEN_UI_LINGER, self._ui_end)
    self:holdReject()
    return false
end

function Palm:onSlot(input, slot)
    local role = classify(slot, input.pen_slot)
    if role == ROLE_TOUCH then return false end
    if role == ROLE_PALM then self:onPalm(input, slot); return true end

    self.last_pen_ms = nowMs()
    local touching = role == ROLE_PEN and slot.id ~= nil and slot.id >= 0

    -- A pen contact handed to the UI stays with KOReader until it lifts.
    if self.ui and self.ui.live then
        if not touching then return self:uiLift() end
        if slot.x and slot.y then self.ui.x, self.ui.y = screenXY(slot) end
        return false
    end

    if not touching then
        if self.down then self:lift() end
        return true          -- hover / left range: never a gesture
    end

    if not self.down then
        self.down, self.started = true, false
        self.kin, self.last_ms = {}, nil
        self.reject = true
        UIManager:unschedule(self._clear)
    end
    if not (slot.x and slot.y) then return true end   -- contact announced before its coordinates
    local x, y = screenXY(slot)

    if not self.started then
        if self.accept and not self.accept(x, y) then
            -- landed on the toolbar (or outside): KOReader handles it as a touch
            self.down = false
            UIManager:unschedule(self._ui_end)
            self.ui = { x = x, y = y, live = true }
            self.stats.ui = self.stats.ui + 1
            return false
        end
        self.started = true
        local eraser = slot.tool == TOOL_ERASER or input.stylus_eraser_active == true
        self.eraser = eraser
        self.on_down(x, y, eraser)
        self.kin.x, self.kin.y, self.kin.drops = x, y, 0
        self.last_ms = timevMs(slot.timev)
        return true
    end

    local ms = timevMs(slot.timev)
    local dt = (ms and self.last_ms) and (ms - self.last_ms) or nil
    self.last_ms = ms
    local keep, restart = acceptMove(self.kin, x, y, dt, Screen:scaleBySize(1000) / 1000)
    if not keep then
        self.stats.dropped = self.stats.dropped + 1
        return true
    end
    if restart then
        self.on_up()
        self.on_down(x, y, self.eraser)
    else
        self.on_move(x, y)
    end
    return true   -- swallow: the pen never becomes a gesture
end

return Palm
