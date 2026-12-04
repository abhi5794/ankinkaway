local Blitbuffer = require("ffi/blitbuffer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local Screen = Device.screen
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local _ = require("gettext")

local ffi = require("ffi")
local C = ffi.C
require("ffi/linux_input_h")

local TOOL_TYPE_PEN = 1
local TOOL_TYPE_ERASER = 2
local TOOL_TYPE_HIGHLIGHTER = 3

-- Linux input-event-codes.h: MT_TOOL_FINGER=0, MT_TOOL_PEN=1, MT_TOOL_PALM=2
local MT_TOOL_PALM = 2
-- Touch major threshold for broad palm contacts when firmware reports tool=0
local PALM_TOUCH_MAJOR_THRESHOLD = 180
-- Brief grace window after pen leaves hover so resting palm doesn't register on lift
local PEN_PALM_GRACE_SEC = 0.55

local has_stylus_api = Device.input and Device.input.registerStylusCallback ~= nil

local EXTRA_SWALLOW_GESTURES = {
    "double_tap", "hold", "hold_pan", "hold_release",
    "two_finger_tap", "two_finger_hold", "two_finger_hold_pan", "two_finger_hold_release",
    "two_finger_pan", "two_finger_pan_release", "two_finger_swipe",
    "inward_pan", "outward_pan", "spread", "pinch", "rotate", "multiswipe",
}

-- Block single-finger & multi-finger gestures outside toolbar/canvas so palm
-- contacts cannot tap CardReviewWidget buttons behind the floating/docked popup.
local POPUP_SWALLOW_GESTURES = {
    "tap", "double_tap", "hold", "hold_pan", "hold_release",
    "pan", "pan_release", "swipe",
    "two_finger_tap", "two_finger_hold", "two_finger_hold_pan", "two_finger_hold_release",
    "two_finger_pan", "two_finger_pan_release", "two_finger_swipe",
    "inward_pan", "outward_pan", "spread", "pinch", "rotate", "multiswipe",
}

local MAX_STROKE_JUMP_PX = 120

local mt_fds = {}
local pen_fds = {}
local active_scratchpad = nil
local hook_installed = false

local pen_in_range = false
local pen_last_seen = 0
local mt_driver_slot = 0
local mt_slot_is_palm = {}
local saved_prev_stylus_callback = nil
local has_saved_prev_stylus_callback = false

local function dropPhantomTouchSlot(inp, slot_idx)
    if not inp or not inp.ev_slots or slot_idx == inp.pen_slot then
        return
    end
    local s = inp.ev_slots[slot_idx]
    if s and s.id and s.id ~= -1 and inp.setMtSlot then
        -- Sets ev_slots[slot_idx].id = -1 and queues lift in MTSlots for next SYN_REPORT
        inp:setMtSlot(slot_idx, "id", -1)
    end
end

local function dropAllPhantomTouchSlots(inp)
    if not inp or not inp.ev_slots then
        return
    end
    for slot_idx, _ in pairs(inp.ev_slots) do
        dropPhantomTouchSlot(inp, slot_idx)
    end
end

local function seedOpenedDeviceFds()
    if not Device.input or not Device.input.opened_devices then
        return
    end
    local touch_fd = Device.touch_dev and Device.input.opened_devices[Device.touch_dev] or nil
    if touch_fd then
        mt_fds[touch_fd] = true
    end
    local stylus_fd = Device.stylus_dev and Device.input.opened_devices[Device.stylus_dev] or nil
    if stylus_fd and stylus_fd ~= touch_fd then
        pen_fds[stylus_fd] = true
    end
    for dev_path, fd in pairs(Device.input.opened_devices) do
        if fd and fd ~= touch_fd and type(dev_path) == "string" then
            local lower = dev_path:lower()
            if lower:find("wacom", 1, true)
                or lower:find("stylus", 1, true)
                or lower:find("digitizer", 1, true)
                or lower:find("pen", 1, true) then
                pen_fds[fd] = true
            end
        end
    end
end

local function installScribeInputHook()
    if hook_installed or not Device.input or not Device.input.registerEventAdjustHook then
        return
    end
    hook_installed = true
    seedOpenedDeviceFds()

    Device.input:registerEventAdjustHook(function(inp, ev)
        if not active_scratchpad then return end
        local fd = ev.fd

        -- Dynamically classify devices even if pen was already hovering when popup opened
        if fd then
            if ev.type == C.EV_ABS and (
                ev.code == C.ABS_MT_SLOT
                or ev.code == C.ABS_MT_TRACKING_ID
                or ev.code == C.ABS_MT_POSITION_X
                or ev.code == C.ABS_MT_POSITION_Y
                or ev.code == C.ABS_MT_TOUCH_MAJOR
                or ev.code == C.ABS_MT_TOOL_TYPE
            ) then
                mt_fds[fd] = true
                pen_fds[fd] = nil
            elseif (ev.type == C.EV_KEY and (
                ev.code == C.BTN_TOOL_PEN
                or ev.code == C.BTN_TOOL_RUBBER
                or ev.code == C.BTN_STYLUS
                or ev.code == C.BTN_STYLUS2
            )) or (ev.type == C.EV_ABS and (
                ev.code == C.ABS_DISTANCE
                or ev.code == C.ABS_X
                or ev.code == C.ABS_Y
                or ev.code == C.ABS_PRESSURE
            )) then
                if not mt_fds[fd] then
                    pen_fds[fd] = true
                end
            end
        end

        -- 1. Wacom / Stylus device: track proximity and keep locked to pen_slot
        if fd and pen_fds[fd] then
            if ev.type == C.EV_KEY and (ev.code == C.BTN_TOOL_PEN or ev.code == C.BTN_TOOL_RUBBER) then
                pen_in_range = (ev.value == 1)
                pen_last_seen = os.clock()
                if pen_in_range then
                    dropAllPhantomTouchSlots(inp)
                end
                if inp.setupSlotData and inp.pen_slot then
                    inp:setupSlotData(inp.pen_slot)
                end
            elseif (ev.type == C.EV_ABS and (
                ev.code == C.ABS_X
                or ev.code == C.ABS_Y
                or ev.code == C.ABS_PRESSURE
                or ev.code == C.ABS_DISTANCE
            )) or (ev.type == C.EV_KEY and (
                ev.code == C.BTN_TOUCH
                or ev.code == C.BTN_STYLUS
                or ev.code == C.BTN_STYLUS2
            )) then
                pen_in_range = true
                pen_last_seen = os.clock()
                dropAllPhantomTouchSlots(inp)
                if inp.setupSlotData and inp.pen_slot then
                    inp:setupSlotData(inp.pen_slot)
                end
            end
            return
        end

        -- 2. Capacitive touch panel (pt_mt): detect palms, drop phantom contacts cleanly
        if fd and mt_fds[fd] then
            -- Never suppress EV_SYN so SYN_REPORT always flushes queued slot lifts
            if ev.type == C.EV_SYN then
                return
            end

            if ev.type == C.EV_ABS then
                if ev.code == C.ABS_MT_SLOT then
                    mt_driver_slot = ev.value
                elseif ev.code == C.ABS_MT_TRACKING_ID and ev.value == -1 then
                    mt_slot_is_palm[mt_driver_slot] = nil
                elseif ev.code == C.ABS_MT_TOOL_TYPE then
                    if ev.value >= MT_TOOL_PALM then
                        mt_slot_is_palm[mt_driver_slot] = true
                    elseif ev.value == 0 then
                        -- Only clear if not previously flagged by major size in same contact
                    end
                elseif ev.code == C.ABS_MT_TOUCH_MAJOR and ev.value >= PALM_TOUCH_MAJOR_THRESHOLD then
                    mt_slot_is_palm[mt_driver_slot] = true
                end
            end

            -- Strip any stray legacy events from pt_mt so they can't stomp pen_slot
            if (ev.type == C.EV_ABS and (ev.code == C.ABS_X or ev.code == C.ABS_Y or ev.code == C.ABS_PRESSURE))
                or (ev.type == C.EV_KEY and ev.code == C.BTN_TOUCH) then
                ev.type = 0xFF
                return
            end

            local pen_recent = pen_in_range or ((os.clock() - pen_last_seen) < PEN_PALM_GRACE_SEC)
            local is_palm = mt_slot_is_palm[mt_driver_slot] == true

            if pen_recent or is_palm then
                -- Release any already-down touch slot by explicit slot index (never via cur_slot!)
                -- so GestureDetector does not keep a phantom finger after palm rejection kicks in.
                if pen_recent then
                    dropAllPhantomTouchSlots(inp)
                else
                    dropPhantomTouchSlot(inp, mt_driver_slot)
                end
                ev.type = 0xFF
                return
            end
        end
    end)
end

local ScratchCanvas = InputContainer:extend{
    width = 1200,
    height = 700,
    night_mode = false,
    pen_width = 4,
    eraser_mode = false,
    allow_touch = not has_stylus_api,
    stabilizer = 0.25,
    strokes = nil,
    active_stroke = nil,
    last_pt = nil,
    raw_last_pt = nil,
    jump_streak = 0,
    parent_popup = nil,
}

function ScratchCanvas:init()
    self.strokes = self.strokes or {}
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {
        DrawTap = {
            GestureRange:new{ ges = "tap", range = function() return self.dimen end },
        },
        DrawPan = {
            GestureRange:new{ ges = "pan", range = function() return self.dimen end },
        },
        DrawPanRelease = {
            GestureRange:new{ ges = "pan_release", range = function() return self.dimen end },
        },
        DrawSwipe = {
            GestureRange:new{ ges = "swipe", range = function() return self.dimen end },
        },
    }
    for i, ges_name in ipairs(EXTRA_SWALLOW_GESTURES) do
        self.ges_events["SwallowPalm" .. i] = {
            GestureRange:new{ ges = ges_name, range = function() return self.dimen end },
            handler = function() return true end,
        }
    end
end

function ScratchCanvas:containsPoint(x, y)
    if not self.dimen or not self.dimen.x or not self.dimen.y then
        return false
    end
    return x >= self.dimen.x and x < (self.dimen.x + self.width)
       and y >= self.dimen.y and y < (self.dimen.y + self.height)
end

function ScratchCanvas:colors(eraser)
    local bg = self.night_mode and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
    local fg = self.night_mode and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
    return eraser and bg or fg, bg, fg
end

function ScratchCanvas:renderStrokesToBuffer(bb, ox, oy)
    local _, bg, fg = self:colors(false)
    bb:paintRect(ox, oy, self.width, self.height, bg)

    local dot_col = self.night_mode and Blitbuffer.COLOR_GRAY_4 or Blitbuffer.COLOR_GRAY_C
    local step = Screen:scaleBySize(32)
    for gx = step, self.width - step, step do
        for gy = step, self.height - step, step do
            bb:paintRect(ox + gx, oy + gy, 2, 2, dot_col)
        end
    end

    for _, stroke in ipairs(self.strokes) do
        local col = stroke.eraser and bg or fg
        for i = 2, #stroke.pts do
            local p1 = stroke.pts[i - 1]
            local p2 = stroke.pts[i]
            local w = math.max(1, math.floor(stroke.base_width * (p2.p or 1.0)))
            self:drawSegment(bb, ox + p1.x, oy + p1.y, ox + p2.x, oy + p2.y, w, col, ox, oy)
        end
    end
end

function ScratchCanvas:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    self:renderStrokesToBuffer(bb, x, y)
end

function ScratchCanvas:drawSegment(bb, x1, y1, x2, y2, w, col, ox, oy)
    ox = ox or self.dimen.x or 0
    oy = oy or self.dimen.y or 0
    local max_x = ox + self.width - w
    local max_y = oy + self.height - w
    local dx = x2 - x1
    local dy = y2 - y1
    local steps = math.max(1, math.floor(math.max(math.abs(dx), math.abs(dy))))
    local half = math.floor(w / 2)
    for s = 0, steps do
        local t = s / steps
        local px = math.max(ox, math.min(max_x, math.floor(x1 + dx * t) - half))
        local py = math.max(oy, math.min(max_y, math.floor(y1 + dy * t) - half))
        bb:paintRect(px, py, w, w, col)
    end
    local minx = math.max(ox, math.floor(math.min(x1, x2)) - half - 1)
    local miny = math.max(oy, math.floor(math.min(y1, y2)) - half - 1)
    local maxx = math.min(ox + self.width, math.ceil(math.max(x1, x2)) + w + 1)
    local maxy = math.min(oy + self.height, math.ceil(math.max(y1, y2)) + w + 1)
    return minx, miny, math.max(1, maxx - minx), math.max(1, maxy - miny)
end

function ScratchCanvas:drawLiveSegment(p1, p2, w, eraser)
    if not self.dimen.x or not self.dimen.y then return end
    local col = self:colors(eraser)
    local rx, ry, rw, rh = self:drawSegment(
        Screen.bb,
        self.dimen.x + p1.x, self.dimen.y + p1.y,
        self.dimen.x + p2.x, self.dimen.y + p2.y,
        w, col, self.dimen.x, self.dimen.y
    )
    Screen:refreshFast(rx, ry, rw, rh)
end

function ScratchCanvas:toLocalCoords(sx, sy)
    local lx = math.max(0, math.min(self.width - 1, sx - (self.dimen.x or 0)))
    local ly = math.max(0, math.min(self.height - 1, sy - (self.dimen.y or 0)))
    return lx, ly
end

function ScratchCanvas:makeLocalPoint(lx, ly, pressure)
    self.raw_last_pt = { x = lx, y = ly }
    local p = pressure and math.max(0.4, math.min(2.2, pressure * 1.8)) or 1.0
    if self.last_pt and self.stabilizer > 0 then
        local a = 1.0 - self.stabilizer
        lx = self.last_pt.x + (lx - self.last_pt.x) * a
        ly = self.last_pt.y + (ly - self.last_pt.y) * a
    end
    local pt = { x = lx, y = ly, p = p }
    self.last_pt = pt
    return pt
end

function ScratchCanvas:beginStroke(sx, sy, pressure, force_eraser)
    self.last_pt = nil
    self.raw_last_pt = nil
    self.jump_streak = 0
    local use_eraser = self.eraser_mode or force_eraser
    local lx, ly = self:toLocalCoords(sx, sy)
    local pt = self:makeLocalPoint(lx, ly, pressure)
    local bw = use_eraser and (self.pen_width * 4) or self.pen_width
    self.active_stroke = {
        base_width = bw,
        eraser = use_eraser,
        pts = { pt },
    }
    table.insert(self.strokes, self.active_stroke)
    self:drawLiveSegment(pt, { x = pt.x + 1, y = pt.y + 1, p = pt.p }, bw, use_eraser)
end

function ScratchCanvas:moveStroke(sx, sy, pressure, force_eraser)
    if not self.active_stroke then return end
    local lx, ly = self:toLocalCoords(sx, sy)
    if self.raw_last_pt then
        local dx = math.abs(lx - self.raw_last_pt.x)
        local dy = math.abs(ly - self.raw_last_pt.y)
        if dx > MAX_STROKE_JUMP_PX or dy > MAX_STROKE_JUMP_PX then
            self.jump_streak = self.jump_streak + 1
            if self.jump_streak < 3 then
                return
            end
            self:beginStroke(sx, sy, pressure, force_eraser)
            return
        end
    end
    self.jump_streak = 0
    local prev = self.active_stroke.pts[#self.active_stroke.pts]
    local pt = self:makeLocalPoint(lx, ly, pressure)
    table.insert(self.active_stroke.pts, pt)
    local w = math.max(1, math.floor(self.active_stroke.base_width * (pt.p or 1.0)))
    self:drawLiveSegment(prev, pt, w, self.active_stroke.eraser)
end

function ScratchCanvas:endStroke()
    self.active_stroke = nil
    self.last_pt = nil
    self.raw_last_pt = nil
    self.jump_streak = 0
end

function ScratchCanvas:onDrawTap(arg, ges)
    if not self.allow_touch then return true end
    self:endStroke()
    self:beginStroke(ges.pos.x, ges.pos.y, ges.pressure, ges.tool == "rubber")
    self:endStroke()
    return true
end

function ScratchCanvas:onDrawPan(arg, ges)
    if not self.allow_touch then return true end
    if not self.active_stroke then
        self:beginStroke(ges.pos.x, ges.pos.y, ges.pressure, ges.tool == "rubber")
    else
        self:moveStroke(ges.pos.x, ges.pos.y, ges.pressure, ges.tool == "rubber")
    end
    return true
end

function ScratchCanvas:onDrawPanRelease()
    if not self.allow_touch then return true end
    self:endStroke()
    return true
end

function ScratchCanvas:onDrawSwipe()
    if not self.allow_touch then return true end
    self:endStroke()
    return true
end

function ScratchCanvas:undo()
    self:endStroke()
    if #self.strokes > 0 then
        table.remove(self.strokes)
        UIManager:setDirty(self.parent_popup or self, function() return "ui", self.dimen end)
    end
end

function ScratchCanvas:clear()
    self:endStroke()
    self.strokes = {}
    UIManager:setDirty(self.parent_popup or self, function() return "ui", self.dimen end)
end

function ScratchCanvas:savePng(card_id)
    local dir = "/mnt/us/anki_data/scratchpads"
    os.execute(string.format('mkdir -p "%s"', dir))
    local path = string.format("%s/card_%s_%d.png", dir, tostring(card_id or "note"), os.time())
    local bb = Blitbuffer.new(self.width, self.height, Blitbuffer.TYPE_BB8)
    self:renderStrokesToBuffer(bb, 0, 0)
    local ok = pcall(function() bb:writePNG(path) end)
    bb:free()
    return ok, path
end

local ScratchpadPopup = InputContainer:extend{
    ui = nil,
    mode = "floating",
    night_mode = false,
    auto_clear = true,
    card_id = nil,
    on_close = nil,
}

function ScratchpadPopup:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ w = sw, h = sh }

    self.ges_events = self.ges_events or {}
    for i, ges_name in ipairs(POPUP_SWALLOW_GESTURES) do
        self.ges_events["SwallowPopupPalm" .. i] = {
            GestureRange:new{ ges = ges_name, range = function() return self.dimen end },
            handler = function() return true end,
        }
    end

    local pw, ph
    if self.mode == "fullscreen" then
        pw, ph = sw - 20, sh - 20
    elseif self.mode == "docked" then
        if sw > sh then
            pw, ph = math.floor(sw * 0.46), sh - 120
        else
            pw, ph = sw - 24, math.floor(sh * 0.42)
        end
    else
        pw = math.floor(sw * 0.94)
        ph = math.floor(sh * 0.36)
    end

    local prev_strokes = self.canvas and self.canvas.strokes or {}
    local prev_touch = self.canvas and self.canvas.allow_touch
    local prev_width = self.canvas and self.canvas.pen_width
    local prev_eraser = self.canvas and self.canvas.eraser_mode
    self.canvas = ScratchCanvas:new{
        width = pw - 12,
        height = ph - 88,
        night_mode = self.night_mode,
        pen_width = prev_width or 4,
        eraser_mode = prev_eraser or false,
        strokes = prev_strokes,
        allow_touch = (prev_touch ~= nil) and prev_touch or (not has_stylus_api),
        parent_popup = self,
    }

    local btn_pad = Size.padding.small
    local touch_btn
    touch_btn = Button:new{
        text = self.canvas.allow_touch and _("Touch:On") or _("Touch:Off"),
        padding_h = btn_pad,
        show_parent = self,
        callback = function()
            self.canvas.allow_touch = not self.canvas.allow_touch
            touch_btn:setText(self.canvas.allow_touch and _("Touch:On") or _("Touch:Off"), touch_btn.width)
            UIManager:setDirty(self, "ui")
        end,
    }

    local toolbar = HorizontalGroup:new{
        Button:new{
            text = _("Pen/Erase"),
            padding_h = btn_pad,
            show_parent = self,
            callback = function()
                self.canvas.eraser_mode = not self.canvas.eraser_mode
            end,
        },
        Button:new{
            text = _("Size"),
            padding_h = btn_pad,
            show_parent = self,
            callback = function()
                self.canvas.pen_width = (self.canvas.pen_width % 8) + 2
            end,
        },
        touch_btn,
        Button:new{
            text = _("Undo"),
            padding_h = btn_pad,
            show_parent = self,
            callback = function() self.canvas:undo() end,
        },
        Button:new{
            text = _("Clear"),
            padding_h = btn_pad,
            show_parent = self,
            callback = function() self.canvas:clear() end,
        },
        Button:new{
            text = _("Save"),
            padding_h = btn_pad,
            show_parent = self,
            callback = function()
                local ok, path = self.canvas:savePng(self.card_id)
                UIManager:show(InfoMessage:new{
                    text = ok and (_("Saved PNG:\n") .. path) or _("Could not write PNG."),
                    timeout = 2,
                })
            end,
        },
        Button:new{
            text = _("Mode"),
            padding_h = btn_pad,
            show_parent = self,
            callback = function() self:cycleMode() end,
        },
        Button:new{
            text = _("X"),
            padding_h = btn_pad,
            show_parent = self,
            callback = function()
                UIManager:close(self)
                if self.on_close then self.on_close() end
            end,
        },
    }

    local box = FrameContainer:new{
        background = self.night_mode and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
        bordersize = Size.border.window,
        radius = Size.radius.window,
        padding = 4,
        VerticalGroup:new{
            align = "center",
            toolbar,
            self.canvas,
        },
    }

    if self.mode == "floating" then
        self[1] = BottomContainer:new{
            dimen = Geom:new{ w = sw, h = sh },
            box,
        }
    else
        self[1] = CenterContainer:new{
            dimen = Geom:new{ w = sw, h = sh },
            box,
        }
    end

    active_scratchpad = self
    pen_in_range = false
    mt_slot_is_palm = {}
    installScribeInputHook()

    if has_stylus_api then
        if not has_saved_prev_stylus_callback then
            saved_prev_stylus_callback = Device.input.stylus_callback
            has_saved_prev_stylus_callback = true
        end
        Device.input:registerStylusCallback(function(inp, slot)
            if not self.canvas then return false end
            local is_pen_tool = (
                slot.tool == TOOL_TYPE_PEN
                or slot.tool == TOOL_TYPE_ERASER
                or slot.tool == TOOL_TYPE_HIGHLIGHTER
            )
            if not is_pen_tool then
                return false
            end

            -- Pen is hovering or just lifted: end any active stroke and dominate
            -- so pen_slot never falls through to GestureDetector.
            if not slot.id or slot.id == -1 then
                if self.canvas.active_stroke then
                    self.canvas:endStroke()
                end
                return true
            end

            if not slot.x or not slot.y then
                return true
            end

            local is_eraser = (slot.tool == TOOL_TYPE_ERASER)
            if self.canvas.active_stroke then
                if self.canvas:containsPoint(slot.x, slot.y) then
                    self.canvas:moveStroke(slot.x, slot.y, slot.pressure, is_eraser)
                else
                    self.canvas:endStroke()
                end
                return true
            elseif self.canvas:containsPoint(slot.x, slot.y) then
                self.canvas:beginStroke(slot.x, slot.y, slot.pressure, is_eraser)
                return true
            end

            -- Even outside canvas, let pen tap toolbar buttons only if needed?
            -- Returning true prevents pen hover/edge drags from firing page gestures.
            return true
        end)
    end
end

function ScratchpadPopup:onCloseWidget()
    active_scratchpad = nil
    pen_in_range = false
    mt_slot_is_palm = {}
    dropAllPhantomTouchSlots(Device.input)
    if self.canvas then
        self.canvas:endStroke()
    end
    if not self._cycling_mode and Device.input then
        if has_saved_prev_stylus_callback then
            if saved_prev_stylus_callback and Device.input.registerStylusCallback then
                Device.input:registerStylusCallback(saved_prev_stylus_callback)
            elseif Device.input.unregisterStylusCallback then
                Device.input:unregisterStylusCallback()
            end
            saved_prev_stylus_callback = nil
            has_saved_prev_stylus_callback = false
        elseif Device.input.unregisterStylusCallback then
            Device.input:unregisterStylusCallback()
        end
    end
    UIManager:setDirty("all", "ui")
end

function ScratchpadPopup:cycleMode()
    local next_mode = { floating = "docked", docked = "fullscreen", fullscreen = "floating" }
    self.mode = next_mode[self.mode] or "floating"
    self._cycling_mode = true
    UIManager:close(self)
    self._cycling_mode = nil
    self:init()
    UIManager:show(self, "ui")
end

return ScratchpadPopup
