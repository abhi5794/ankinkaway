-- Scratchpad popup for AnkInkAway (Kindle Scribe).
-- Stylus-only: the pen is read through ankink_palm (adapted from ink-away.koplugin), which keeps the
-- pen on its own input slot and swallows palm contacts. Fingers never draw, and while the pen is
-- busy (or just lifted) finger gestures are dropped before they reach the toolbar (handleEvent).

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
local logger = require("logger")

local ok_palm, Palm = pcall(require, "ankink_palm")
if not ok_palm then
    logger.err("AnkInkAway: could not load ankink_palm:", tostring(Palm))
    Palm = nil
end

-- Every gesture a finger/palm can make is swallowed inside the canvas: fingers never draw.
local CANVAS_SWALLOW_GESTURES = {
    "touch", "tap", "double_tap", "hold", "hold_pan", "hold_release",
    "pan", "pan_release", "swipe",
    "two_finger_tap", "two_finger_pan", "two_finger_pan_release", "two_finger_swipe",
    "inward_pan", "outward_pan", "spread", "pinch", "rotate", "multiswipe",
}

-- Outside the popup box single-finger gestures are swallowed too, so a palm can't reach the card behind.
local POPUP_OUTSIDE_GESTURES = {
    "touch", "tap", "double_tap", "hold", "hold_pan", "hold_release", "pan", "pan_release", "swipe",
}

local POPUP_MULTI_GESTURES = {
    "two_finger_tap", "two_finger_pan", "two_finger_pan_release", "two_finger_swipe",
    "inward_pan", "outward_pan", "spread", "pinch", "rotate", "multiswipe",
}

------------------------------------------------------------------------------------------
-- Canvas
------------------------------------------------------------------------------------------
local ScratchCanvas = InputContainer:extend{
    width = 1200,
    height = 700,
    night_mode = false,
    pen_width = 4,
    eraser_mode = false,
    stabilizer = 0.25,
    strokes = nil,
    active_stroke = nil,
    last_pt = nil,
    raw_last_pt = nil,
    parent_popup = nil,
}

function ScratchCanvas:init()
    self.strokes = self.strokes or {}
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {}
    -- InputContainer dispatches a gesture as an Event named after the ges_events key, so every key
    -- needs a matching onXxx method.
    for i, ges_name in ipairs(CANVAS_SWALLOW_GESTURES) do
        local name = "CanvasSwallow" .. i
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
    self.last_pt = nil
    self.raw_last_pt = nil
    local use_eraser = self.eraser_mode or force_eraser or false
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

-- Jump/teleport filtering is done upstream by ankink_palm (time-aware), so every point we get is real.
function ScratchCanvas:moveStroke(sx, sy, pressure)
    if not self.active_stroke then return end
    local lx, ly = self:toLocalCoords(sx, sy)
    local prev = self.active_stroke.pts[#self.active_stroke.pts]
    local pt = self:makeLocalPoint(lx, ly, pressure)
    table.insert(self.active_stroke.pts, pt)
    local w = math.max(1, math.floor(self.active_stroke.base_width * (pt.p or 1.0)))
    self:drawLiveSegment(prev, pt, w, self.active_stroke.eraser)
end

-- Finish at the real pen position (the smoothing otherwise leaves every stroke slightly short).
function ScratchCanvas:endStroke()
    local st = self.active_stroke
    if st and self.raw_last_pt and #st.pts > 0 then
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

------------------------------------------------------------------------------------------
-- Popup
------------------------------------------------------------------------------------------
local ScratchpadPopup = InputContainer:extend{
    ui = nil,
    mode = "floating",
    night_mode = false,
    auto_clear = true,
    card_id = nil,
    on_close = nil,
    on_outside_gesture = nil,   -- function(ges): taps/swipes outside the box, for the card behind
}

function ScratchpadPopup:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ w = sw, h = sh }
    self.stats = self.stats or { down = 0, move = 0, up = 0 }

    self.ges_events = self.ges_events or {}
    for i, ges_name in ipairs(POPUP_MULTI_GESTURES) do
        local name = "PopupMulti" .. i
        self.ges_events[name] = {
            GestureRange:new{ ges = ges_name, range = function() return self.dimen end },
        }
        self["on" .. name] = function() return true end
    end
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
            -- Outside the box: a tap or swipe goes to the review screen underneath (handleEvent
            -- has already dropped it if the pen is busy or a palm is down); the rest is swallowed.
            if self.on_outside_gesture and ges and (ges.ges == "tap" or ges.ges == "swipe") then
                self.on_outside_gesture(ges)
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
    local prev_eraser = self.canvas and self.canvas.eraser_mode or false
    local prev_width = self.canvas and self.canvas.pen_width or nil
    self.canvas = ScratchCanvas:new{
        width = pw - 12,
        height = ph - 88,
        night_mode = self.night_mode,
        strokes = prev_strokes,
        eraser_mode = prev_eraser,
        pen_width = prev_width or 4,
        parent_popup = self,
    }

    local btn_pad = Size.padding.small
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
            callback = function() self:showDiagnostics() end,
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

    self:attachPen()
end

function ScratchpadPopup:attachPen()
    if self.palm then
        self.palm:detach()
        self.palm = nil
    end
    if not Palm then
        self.pen_error = "ankink_palm failed to load (see crash.log)"
        return
    end
    if not Palm.supported() then
        self.pen_error = "pen input unsupported (needs stylus API + Wacom protocol + pen slot)"
        UIManager:show(InfoMessage:new{
            text = _("Pen drawing is not available on this device/KOReader build.\nTap ? for details."),
            timeout = 4,
        })
        return
    end
    self.pen_error = nil
    self.palm = Palm.new{
        on_down = function(x, y, eraser)
            self.stats.down = self.stats.down + 1
            if self.canvas then self.canvas:beginStroke(x, y, nil, eraser) end
        end,
        on_move = function(x, y)
            self.stats.move = self.stats.move + 1
            local c = self.canvas
            if not c then return end
            -- Off the canvas the stroke pauses (no line along the border); back on, a new one starts.
            if not c:containsPoint(x, y) then
                if c.active_stroke then c:endStroke() end
            elseif not c.active_stroke then
                c:beginStroke(x, y, nil, self.palm and self.palm.eraser)
            else
                c:moveStroke(x, y, nil)
            end
        end,
        on_up = function()
            self.stats.up = self.stats.up + 1
            if self.canvas then self.canvas:endStroke() end
        end,
        accept = function(x, y)
            return self.canvas ~= nil and self.canvas:containsPoint(x, y)
        end,
    }
    self.palm:attach()
end

-- Every gesture reaches the popup before its children (toolbar buttons, canvas). While the pen
-- touches or hovers, a palm is down, or just after a lift, finger gestures are dropped here, so a
-- palm can neither press a button nor reach the card behind. The pen's own toolbar taps pass.
function ScratchpadPopup:handleEvent(event)
    if event.handler == "onGesture" and self.palm then
        local ges = event.args and event.args[1]
        if self.palm:fingerRejected(ges and ges.pos) then return true end
    end
    return InputContainer.handleEvent(self, event)
end

function ScratchpadPopup:showDiagnostics()
    local inp = Device.input
    local palm = self.palm
    UIManager:show(InfoMessage:new{
        text = string.format(
            "stylus API: %s\nwacom protocol: %s\npen slot: %s\nstylus path attached: %s\npen bridge: %s\nstrokes down/move/up: %d/%d/%d\npalms rejected: %d\njumps dropped: %d\npen toolbar taps: %d\nerror: %s",
            tostring(inp and inp.registerStylusCallback ~= nil),
            tostring(inp and inp.wacom_protocol),
            tostring(inp and inp.pen_slot),
            tostring(palm ~= nil and palm.cb ~= nil),
            tostring(palm ~= nil and palm.bridge ~= nil),
            self.stats.down, self.stats.move, self.stats.up,
            palm and palm.stats.palms or 0, palm and palm.stats.dropped or 0, palm and palm.stats.ui or 0,
            tostring(self.pen_error)
        ),
    })
end

function ScratchpadPopup:onCloseWidget()
    if self.palm then
        self.palm:detach()
        self.palm = nil
    end
    if self.canvas then
        self.canvas:endStroke()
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
