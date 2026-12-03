local Blitbuffer = require("ffi/blitbuffer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local Screen = require("device").screen
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local _ = require("gettext")

local ScratchCanvas = InputContainer:extend{
    width = 1200,
    height = 700,
    night_mode = false,
    pen_width = 4,
    eraser_mode = false,
    stabilizer = 0.35,
    strokes = nil,
    active_stroke = nil,
    last_pt = nil,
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
    }
end

function ScratchCanvas:isStylusOrAllowed(ges)
    if ges.tool == "palm" then
        return false
    end
    return true
end

function ScratchCanvas:renderStrokesToBuffer(bb, ox, oy)
    local bg = self.night_mode and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
    local fg = self.night_mode and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK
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
            self:drawSegment(bb, ox + p1.x, oy + p1.y, ox + p2.x, oy + p2.y, w, col)
        end
    end
end

function ScratchCanvas:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    self:renderStrokesToBuffer(bb, x, y)
end

function ScratchCanvas:drawSegment(bb, x1, y1, x2, y2, w, col)
    local dx = x2 - x1
    local dy = y2 - y1
    local steps = math.max(1, math.floor(math.max(math.abs(dx), math.abs(dy))))
    local half = math.floor(w / 2)
    for s = 0, steps do
        local t = s / steps
        local px = math.floor(x1 + dx * t) - half
        local py = math.floor(y1 + dy * t) - half
        bb:paintRect(px, py, w, w, col)
    end
end

function ScratchCanvas:toLocalPoint(ges)
    local lx = math.max(0, math.min(self.width - 1, ges.pos.x - (self.dimen.x or 0)))
    local ly = math.max(0, math.min(self.height - 1, ges.pos.y - (self.dimen.y or 0)))
    local pressure = ges.pressure and math.max(0.4, math.min(2.2, ges.pressure * 1.8)) or 1.0
    if self.last_pt and self.stabilizer > 0 then
        local a = 1.0 - self.stabilizer
        lx = self.last_pt.x + (lx - self.last_pt.x) * a
        ly = self.last_pt.y + (ly - self.last_pt.y) * a
    end
    local pt = { x = lx, y = ly, p = pressure }
    self.last_pt = pt
    return pt
end

function ScratchCanvas:onDrawTap(arg, ges)
    if not self:isStylusOrAllowed(ges) then return false end
    self.last_pt = nil
    local pt = self:toLocalPoint(ges)
    local use_eraser = self.eraser_mode or (ges.tool == "rubber")
    table.insert(self.strokes, {
        base_width = use_eraser and (self.pen_width * 4) or self.pen_width,
        eraser = use_eraser,
        pts = { pt, { x = pt.x + 1, y = pt.y + 1, p = pt.p } },
    })
    UIManager:setDirty(self.parent_popup or self, function() return "fast", self.dimen end)
    return true
end

function ScratchCanvas:onDrawPan(arg, ges)
    if not self:isStylusOrAllowed(ges) then return false end
    if not self.active_stroke then
        self.last_pt = nil
        local use_eraser = self.eraser_mode or (ges.tool == "rubber")
        self.active_stroke = {
            base_width = use_eraser and (self.pen_width * 4) or self.pen_width,
            eraser = use_eraser,
            pts = {},
        }
        table.insert(self.strokes, self.active_stroke)
    end
    local pt = self:toLocalPoint(ges)
    table.insert(self.active_stroke.pts, pt)
    UIManager:setDirty(self.parent_popup or self, function() return "fast", self.dimen end)
    return true
end

function ScratchCanvas:onDrawPanRelease()
    self.active_stroke = nil
    self.last_pt = nil
    return true
end

function ScratchCanvas:undo()
    if #self.strokes > 0 then
        table.remove(self.strokes)
        UIManager:setDirty(self.parent_popup or self, function() return "ui", self.dimen end)
    end
end

function ScratchCanvas:clear()
    self.strokes = {}
    self.active_stroke = nil
    self.last_pt = nil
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
        pw = math.floor(sw * 0.92)
        ph = math.floor(sh * 0.36)
    end

    local prev_strokes = self.canvas and self.canvas.strokes or {}
    self.canvas = ScratchCanvas:new{
        width = pw - 12,
        height = ph - 78,
        night_mode = self.night_mode,
        strokes = prev_strokes,
        parent_popup = self,
    }

    local toolbar = HorizontalGroup:new{
        Button:new{
            text = _("Pen/Erase"),
            callback = function()
                self.canvas.eraser_mode = not self.canvas.eraser_mode
            end,
        },
        Button:new{
            text = _("Size"),
            callback = function()
                self.canvas.pen_width = (self.canvas.pen_width % 8) + 2
            end,
        },
        Button:new{
            text = _("Undo"),
            callback = function() self.canvas:undo() end,
        },
        Button:new{
            text = _("Clear"),
            callback = function() self.canvas:clear() end,
        },
        Button:new{
            text = _("Save"),
            callback = function()
                local ok, path = self.canvas:savePng(self.card_id)
                UIManager:show(InfoMessage:new{
                    text = ok and (_("Saved PNG:\n") .. path) or _("Could not write PNG."),
                    timeout = 2,
                })
            end,
        },
        Button:new{
            text = _("InkAway"),
            callback = function() self:openFullInkAway() end,
        },
        Button:new{
            text = _("Mode"),
            callback = function() self:cycleMode() end,
        },
        Button:new{
            text = _("X"),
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
end

function ScratchpadPopup:cycleMode()
    local next_mode = { floating = "docked", docked = "fullscreen", fullscreen = "floating" }
    self.mode = next_mode[self.mode] or "floating"
    UIManager:close(self)
    self:init()
    UIManager:show(self)
end

function ScratchpadPopup:openFullInkAway()
    local menu_items = self.ui and self.ui.menu and self.ui.menu.menu_items
    if menu_items then
        for _, item in pairs(menu_items) do
            if type(item) == "table" and type(item.text) == "string"
                and item.text:match("^Ink Away") and type(item.callback) == "function" then
                item.callback()
                return
            end
        end
    end
    UIManager:show(InfoMessage:new{
        text = _("Could not auto-launch Ink Away. Open it from Top Menu -> Tools -> Ink Away (drawing canvas)."),
        timeout = 3,
    })
end

return ScratchpadPopup
