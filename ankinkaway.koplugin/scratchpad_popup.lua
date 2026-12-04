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

local has_stylus_api = Device.input and Device.input.registerStylusCallback ~= nil

local EXTRA_SWALLOW_GESTURES = {
    "double_tap", "hold", "hold_pan", "hold_release",
    "two_finger_tap", "two_finger_pan", "two_finger_pan_release", "two_finger_swipe",
    "inward_pan", "outward_pan", "spread", "pinch", "rotate", "multiswipe",
}

local POPUP_SWALLOW_GESTURES = {
    "two_finger_tap", "two_finger_pan", "two_finger_pan_release", "two_finger_swipe",
    "inward_pan", "outward_pan", "spread", "pinch", "rotate", "multiswipe",
}

local POPUP_OUTSIDE_GESTURES = {
    "tap", "pan", "pan_release", "swipe", "hold", "hold_pan", "hold_release", "double_tap", "touch",
}

local MAX_STROKE_JUMP_PX = 400

local mt_fds = {}
local pen_fds = {}
local active_scratchpad = nil
local hook_installed = false

-- Pen activity tracking. Used to reject palm/finger touches while the pen is near the screen.
local socket = require("socket")
local PEN_HOLD_MS = 800 -- keep rejecting touches this long after the pen last reported anything
local pen = { last_ms = 0, seen = 0, dropped = 0, fd_seen = false, stylus_cb = 0,
    tool = nil, erasers = 0, last_slot_tool = nil,
    pen_fd = nil, nopos = 0, begun = 0, outside = 0 }

local function now_ms()
    return math.floor(socket.gettime() * 1000)
end

local function markPen()
    pen.last_ms = now_ms()
    pen.seen = pen.seen + 1
end

local function penActive()
    return pen.seen > 0 and (now_ms() - pen.last_ms) < PEN_HOLD_MS
end

local function installScribeInputHook()
    if hook_installed or not Device.input or not Device.input.registerEventAdjustHook then
        return
    end
    hook_installed = true
    if Device.touch_dev and Device.input.opened_devices and Device.input.opened_devices[Device.touch_dev] then
        mt_fds[Device.input.opened_devices[Device.touch_dev]] = true
    end
    Device.input:registerEventAdjustHook(function(inp, ev)
        if not active_scratchpad then return end
        local fd = ev.fd
        if fd then pen.fd_seen = true end

        -- Pen proximity, detected from event codes alone (does not rely on ev.fd existing).
        if fd and ev.type == C.EV_KEY and (ev.code == C.BTN_TOOL_PEN or ev.code == C.BTN_TOOL_RUBBER) then
            pen.pen_fd = fd
        end
        if ev.type == C.EV_KEY and ev.code == C.BTN_TOOL_PEN then
            if ev.value ~= 0 then pen.tool = "pen" elseif pen.tool == "pen" then pen.tool = nil end
        elseif ev.type == C.EV_KEY and ev.code == C.BTN_TOOL_RUBBER then
            if ev.value ~= 0 then pen.tool = "rubber" elseif pen.tool == "rubber" then pen.tool = nil end
        end
        if (ev.type == C.EV_KEY and (ev.code == C.BTN_TOOL_PEN or ev.code == C.BTN_TOOL_RUBBER))
            or (ev.type == C.EV_ABS and ev.code == C.ABS_DISTANCE) then
            markPen()
        end

        -- Palm rejection: while the pen is active, drop finger contact data. Releases
        -- (tracking id -1) and slot switches still pass so no touch gets stuck down.
        -- Only drop events from a device other than the pen's own. The pen's coordinates may arrive as
        -- ABS_MT_* too, so dropping by code alone (as before) killed the pen. With no fd info, drop nothing.
        if has_stylus_api and fd and pen.pen_fd and fd ~= pen.pen_fd
            and penActive() and ev.type == C.EV_ABS and (
            ev.code == C.ABS_MT_POSITION_X
            or ev.code == C.ABS_MT_POSITION_Y
            or ev.code == C.ABS_MT_TOUCH_MAJOR
            or (ev.code == C.ABS_MT_TRACKING_ID and ev.value ~= -1)
        ) then
            ev.type = 0xFF
            pen.dropped = pen.dropped + 1
            return
        end

        if fd then
            if ev.type == C.EV_ABS and (
                ev.code == C.ABS_MT_SLOT
                or ev.code == C.ABS_MT_TRACKING_ID
                or ev.code == C.ABS_MT_POSITION_X
                or ev.code == C.ABS_MT_POSITION_Y
                or ev.code == C.ABS_MT_TOUCH_MAJOR
            ) then
                mt_fds[fd] = true
                pen_fds[fd] = nil
            elseif (ev.type == C.EV_KEY and (ev.code == C.BTN_TOOL_PEN or ev.code == C.BTN_TOOL_RUBBER))
                or (ev.type == C.EV_ABS and ev.code == C.ABS_DISTANCE) then
                pen_fds[fd] = true
                mt_fds[fd] = nil
            end
        end

        -- 1. Strip pt_mt's legacy ABS_X/ABS_Y/BTN_TOUCH so palm never writes into pen_slot (slot 4)
        if fd and mt_fds[fd] then
            if (ev.type == C.EV_ABS and (ev.code == C.ABS_X or ev.code == C.ABS_Y or ev.code == C.ABS_PRESSURE))
                or (ev.type == C.EV_KEY and ev.code == C.BTN_TOUCH) then
                ev.type = 0xFF
                return
            end
        end

        -- 2. Keep WacomDigitizer locked to pen_slot even when pt_mt switches cur_slot to 0/1
        if fd and pen_fds[fd] then
            if (ev.type == C.EV_ABS and (ev.code == C.ABS_X or ev.code == C.ABS_Y or ev.code == C.ABS_PRESSURE or ev.code == C.ABS_DISTANCE))
                or (ev.type == C.EV_KEY and ev.code == C.BTN_TOUCH) then
                if inp.setupSlotData and inp.pen_slot then
                    inp:setupSlotData(inp.pen_slot)
                end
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
    -- InputContainer dispatches a gesture as an Event named after the ges_events key, so each key
    -- needs a matching onXxx method; a `handler =` field is ignored (this was why these never swallowed).
    for i, ges_name in ipairs(EXTRA_SWALLOW_GESTURES) do
        local name = "SwallowPalm" .. i
        self.ges_events[name] = {
            GestureRange:new{ ges = ges_name, range = function() return self.dimen end },
        }
        self["on" .. name] = function() return true end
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
    local stride = math.max(1, half)
    local s = 0
    while true do
        local t = s / steps
        local px = math.max(ox, math.min(max_x, math.floor(x1 + dx * t) - half))
        local py = math.max(oy, math.min(max_y, math.floor(y1 + dy * t) - half))
        bb:paintRect(px, py, w, w, col)
        if s >= steps then break end
        s = math.min(steps, s + stride)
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
    if force_eraser then pen.erasers = pen.erasers + 1 end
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
            if self.jump_streak < 2 then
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
    local st = self.active_stroke
    if st and self.raw_last_pt and self.last_pt and #st.pts > 0 then
        local prev = st.pts[#st.pts]
        local pt = { x = self.raw_last_pt.x, y = self.raw_last_pt.y, p = prev.p }
        if math.abs(pt.x - prev.x) >= 1 or math.abs(pt.y - prev.y) >= 1 then
            table.insert(st.pts, pt)
            local w = math.max(1, math.floor(st.base_width * (pt.p or 1.0)))
            self:drawLiveSegment(prev, pt, w, st.eraser)
        end
    end
    self.active_stroke = nil
    self.last_pt = nil
    self.raw_last_pt = nil
    self.jump_streak = 0
end

-- Without the stylus API the pen arrives as plain touch. If we have seen pen proximity events at all,
-- only accept touch drawing while the pen is actually near; a resting palm then draws nothing.
function ScratchCanvas:touchGatedByPen()
    return (not has_stylus_api) and pen.seen > 0 and not penActive()
end

function ScratchCanvas:onDrawTap(arg, ges)
    if not self.allow_touch then return true end
    if self:touchGatedByPen() then return true end
    self:endStroke()
    self:beginStroke(ges.pos.x, ges.pos.y, ges.pressure, ges.tool == "rubber")
    self:endStroke()
    return true
end

function ScratchCanvas:onDrawPan(arg, ges)
    if not self.allow_touch then return true end
    if self:touchGatedByPen() then return true end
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
        local name = "SwallowPopupPalm" .. i
        self.ges_events[name] = {
            GestureRange:new{ ges = ges_name, range = function() return self.dimen end },
        }
        self["on" .. name] = function() return true end
    end
    -- Single-finger gestures outside the popup box are swallowed so a palm cannot hit the card behind it.
    -- Inside the box we return false and let the toolbar/canvas handle them.
    for i, ges_name in ipairs(POPUP_OUTSIDE_GESTURES) do
        local name = "PopupOutside" .. i
        self.ges_events[name] = {
            GestureRange:new{ ges = ges_name, range = function() return self.dimen end },
        }
        self["on" .. name] = function(_, arg, ges)
            local d = self.box and self.box.dimen
            if d and ges and ges.pos and d.x and d.w
                and ges.pos.x >= d.x and ges.pos.x < d.x + d.w
                and ges.pos.y >= d.y and ges.pos.y < d.y + d.h then
                return false
            end
            return true
        end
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
    local prev_eraser = self.canvas and self.canvas.eraser_mode or false
    self.canvas = ScratchCanvas:new{
        width = pw - 12,
        height = ph - 88,
        night_mode = self.night_mode,
        strokes = prev_strokes,
        allow_touch = (prev_touch ~= nil) and prev_touch or (not has_stylus_api),
        parent_popup = self,
        eraser_mode = prev_eraser,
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

    local pen_btn
    pen_btn = Button:new{
        text = self.canvas.eraser_mode and _("Mode:Erase") or _("Mode:Pen"),
        padding_h = btn_pad,
        show_parent = self,
        callback = function()
            self.canvas.eraser_mode = not self.canvas.eraser_mode
            pen_btn:setText(self.canvas.eraser_mode and _("Mode:Erase") or _("Mode:Pen"), pen_btn.width)
            UIManager:setDirty(self, "ui")
        end,
    }

    local toolbar = HorizontalGroup:new{
        pen_btn,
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
            text = _("?"),
            padding_h = btn_pad,
            show_parent = self,
            callback = function()
                UIManager:show(InfoMessage:new{
                    text = string.format(
                        "stylus API: %s\nevent hook: %s\nev.fd available: %s\npen events: %d\nstylus callbacks: %d\ntouch events dropped: %d\neraser strokes: %d\nlast slot.tool: %s\nBTN tool: %s\nstrokes begun: %d\nno x/y: %d\noutside canvas: %d\nlast outside xy: %s\ncanvas: %s",
                        tostring(has_stylus_api), tostring(hook_installed), tostring(pen.fd_seen),
                        pen.seen, pen.stylus_cb, pen.dropped,
                        pen.erasers, tostring(pen.last_slot_tool), tostring(pen.tool),
                        pen.begun, pen.nopos, pen.outside, tostring(pen.last_xy),
                        self.canvas and self.canvas.dimen
                            and string.format("x=%s y=%s w=%s h=%s", tostring(self.canvas.dimen.x),
                                tostring(self.canvas.dimen.y), tostring(self.canvas.dimen.w), tostring(self.canvas.dimen.h))
                            or "?"
                    ),
                })
            end,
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

    self.box = box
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
    installScribeInputHook()

    if has_stylus_api then
        Device.input:registerStylusCallback(function(inp, slot)
            if not self.canvas then return false end
            local is_pen_tool = (
                slot.tool == TOOL_TYPE_PEN
                or slot.tool == TOOL_TYPE_ERASER
                or slot.tool == TOOL_TYPE_HIGHLIGHTER
            )
            if is_pen_tool then
                markPen()
                pen.stylus_cb = pen.stylus_cb + 1
            end
            if not is_pen_tool or not slot.id or slot.id == -1 then
                if self.canvas.active_stroke then
                    self.canvas:endStroke()
                    return true
                end
                return false
            end
            if not slot.x or not slot.y then
                pen.nopos = pen.nopos + 1
                return false
            end
            pen.last_slot_tool = slot.tool
            -- Decide eraser from the explicit BTN_TOOL_RUBBER state when we have it; slot.tool alone
            -- flickered and turned pen strokes into erase strokes.
            local is_eraser
            if pen.tool == "rubber" then
                is_eraser = true
            elseif pen.tool == "pen" then
                is_eraser = false
            else
                is_eraser = (slot.tool == TOOL_TYPE_ERASER)
            end
            if self.canvas.active_stroke then
                if self.canvas:containsPoint(slot.x, slot.y) then
                    self.canvas:moveStroke(slot.x, slot.y, nil, is_eraser)
                else
                    self.canvas:endStroke()
                end
                return true
            elseif self.canvas:containsPoint(slot.x, slot.y) then
                pen.begun = pen.begun + 1
                self.canvas:beginStroke(slot.x, slot.y, nil, is_eraser)
                return true
            end
            pen.outside = pen.outside + 1
            pen.last_xy = string.format("%s,%s", tostring(slot.x), tostring(slot.y))
            return false
        end)
    end
end

function ScratchpadPopup:onCloseWidget()
    active_scratchpad = nil
    if self.canvas then
        self.canvas:endStroke()
    end
    if Device.input and Device.input.unregisterStylusCallback then
        Device.input:unregisterStylusCallback()
    end
    UIManager:setDirty("all", "ui")
end

function ScratchpadPopup:cycleMode()
    local next_mode = { floating = "docked", docked = "fullscreen", fullscreen = "floating" }
    self.mode = next_mode[self.mode] or "floating"
    UIManager:close(self)
    self:init()
    UIManager:show(self, "ui")
end

return ScratchpadPopup
