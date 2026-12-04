-- Card review screen for AnkInkAway.
-- Compact layout: one slim header row, the card fills the rest, answer buttons at the bottom.
-- Optional gestures on the card: tap = show answer, swipe right = Good, swipe left = Again
-- (on the question side a sideways swipe shows the answer first).

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local Screen = require("device").screen
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local _ = require("gettext")

local GRADE_NAME = { _("Again"), _("Hard"), _("Good"), _("Easy") }
local EMPTY_AREA = Geom:new{ x = 0, y = 0, w = 0, h = 0 }

local CardReviewWidget = InputContainer:extend{
    rpc = nil,
    card = nil,
    showing_answer = false,
    night_mode = false,
    font_size = 24,
    gestures = true,
    auto_clear_scratch = true,
    scratchpad = nil,
    last_grade = nil,
    on_toggle_scratchpad = nil,
    on_settings_changed = nil,   -- function(night_mode, font_size, gestures)
    on_exit = nil,
    covers_fullscreen = true,
}

function CardReviewWidget:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    -- These run only when nothing inside the card handled the gesture first: the card's own
    -- scroll widget keeps vertical swipes, and taps that turn a long card's pages.
    self.ges_events = {
        CardTap = {
            GestureRange:new{ ges = "tap", range = function() return self:cardArea() end },
        },
        CardSwipe = {
            GestureRange:new{ ges = "swipe", range = function() return self:cardArea() end },
        },
    }
    self:buildUI()
end

-- The card's on-screen box (known once it has been painted).
function CardReviewWidget:cardArea()
    local d = self.html_widget and self.html_widget.dimen
    if d and d.x and d.y then return d end
    return EMPTY_AREA
end

function CardReviewWidget:saveSettings()
    if self.on_settings_changed then
        self.on_settings_changed(self.night_mode, self.font_size, self.gestures)
    end
end

function CardReviewWidget:buildCardCss()
    local fg = self.night_mode and "#FFFFFF" or "#000000"
    local bg = self.night_mode and "#000000" or "#FFFFFF"
    local base_css = string.format([[
        body {
            background-color: %s;
            color: %s;
            line-height: 1.4;
            margin: 0.6em;
            text-align: center;
        }
        img {
            max-width: 95%%;
            height: auto;
        }
    ]], bg, fg)
    return base_css .. "\n" .. ((self.card and self.card.css) or "")
end

function CardReviewWidget:buildCardHtml()
    if not self.card then
        return "<div><h2>All caught up for now!</h2></div>"
    end
    local body = self.showing_answer and self.card.back_html or self.card.front_html
    return body or ""
end

-- "3 new · 1 learn · 12 due", skipping zeros.
function CardReviewWidget:countsText()
    local c = (self.card and self.card.counts) or {}
    local parts = {}
    if (c.new or 0) > 0 then parts[#parts + 1] = string.format(_("%d new"), c.new) end
    if (c.learn or 0) > 0 then parts[#parts + 1] = string.format(_("%d learn"), c.learn) end
    if (c.review or 0) > 0 then parts[#parts + 1] = string.format(_("%d due"), c.review) end
    local txt = #parts > 0 and table.concat(parts, " · ") or _("done")
    if self.last_grade then txt = txt .. "   ·   " .. _("last: ") .. self.last_grade end
    return txt
end

function CardReviewWidget:headerButton(text, callback)
    return Button:new{
        text = text,
        callback = callback,
        text_font_size = 18,
        text_font_bold = false,
        bordersize = 0,
        radius = 0,
        margin = 0,
        padding_h = Size.padding.large,
        padding_v = Size.padding.small,
        show_parent = self,
    }
end

function CardReviewWidget:buildHeader(width)
    local back = self:headerButton("‹ " .. _("Decks"), function()
        if self.on_exit then self.on_exit() end
    end)
    local undo = self:headerButton(_("Undo"), function() self:undo() end)
    local pad = self:headerButton(_("Pad"), function()
        if self.on_toggle_scratchpad then self.on_toggle_scratchpad() end
    end)
    local more = self:headerButton("…", function() self:openMenu() end)

    local bh = back:getSize().h
    local used = back:getSize().w + undo:getSize().w + pad:getSize().w + more:getSize().w
    local mid_w = math.max(0, width - used)
    local counts = TextWidget:new{
        text = self:countsText(),
        face = Font:getFace("x_smallinfofont"),
        max_width = math.max(10, mid_w - 2 * Size.padding.default),
    }
    return HorizontalGroup:new{
        align = "center",
        back,
        CenterContainer:new{ dimen = Geom:new{ w = mid_w, h = bh }, counts },
        undo,
        pad,
        more,
    }
end

function CardReviewWidget:buildFooter(width)
    if not self.card then
        return ButtonTable:new{
            width = width,
            buttons = {{
                { text = _("Back to Decks"), callback = function()
                    if self.on_exit then self.on_exit() end
                end },
            }},
        }
    elseif not self.showing_answer then
        return ButtonTable:new{
            width = width,
            buttons = {{
                { text = _("Show Answer"), callback = function() self:showAnswer() end },
            }},
        }
    end
    local iv = self.card.intervals or {}
    local function label(ease, key)
        local t = iv[key]
        return (t and t ~= "") and (GRADE_NAME[ease] .. " · " .. t) or GRADE_NAME[ease]
    end
    return ButtonTable:new{
        width = width,
        buttons = {{
            { text = label(1, "again"), callback = function() self:answer(1) end },
            { text = label(2, "hard"), callback = function() self:answer(2) end },
            { text = label(3, "good"), callback = function() self:answer(3) end },
            { text = label(4, "easy"), callback = function() self:answer(4) end },
        }},
    }
end

function CardReviewWidget:buildUI()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local pad = Size.padding.small
    local inner_w = sw - 2 * pad
    local fg = self.night_mode and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK

    local header = self:buildHeader(inner_w)
    local line = LineWidget:new{
        dimen = Geom:new{ w = inner_w, h = Size.line.thin },
        background = fg,
    }
    local footer = self:buildFooter(inner_w)

    -- The card takes whatever height the header and footer leave.
    local html_h = sh - 2 * pad - header:getSize().h - line:getSize().h - footer:getSize().h - Size.padding.small
    if self.html_widget then pcall(function() self.html_widget:free() end) end
    local media_dir = (self.card and self.card.media_dir) or "/mnt/us/anki_data/collection.media"
    self.html_widget = ScrollHtmlWidget:new{
        html_body = self:buildCardHtml(),
        html_resource_directory = media_dir,
        css = self:buildCardCss(),
        default_font_size = Screen:scaleBySize(self.font_size),
        width = inner_w,
        height = math.max(100, html_h),
        dialog = self,
    }

    self[1] = FrameContainer:new{
        background = self.night_mode and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = pad,
        VerticalGroup:new{
            align = "center",
            header,
            line,
            self.html_widget,
            footer,
        },
    }
end

------------------------------------------------------------------------------------------
-- Options menu (the "…" button)
------------------------------------------------------------------------------------------
function CardReviewWidget:openMenu()
    local dlg
    local function closeThen(fn)
        return function() UIManager:close(dlg); fn() end
    end
    local has_card = self.card ~= nil and self.card.has_card
    dlg = ButtonDialog:new{
        title = self.gestures
            and _("Gestures on the card: tap to show the answer, swipe right for Good, swipe left for Again.")
            or _("Gestures are off."),
        buttons = {
            {
                -- these two keep the menu open so you can tap a few times
                { text = _("Smaller text"), callback = function() self:changeFont(-2) end },
                { text = _("Larger text"), callback = function() self:changeFont(2) end },
            },
            {
                { text = self.gestures and _("Turn gestures off") or _("Turn gestures on"),
                  callback = closeThen(function()
                      self.gestures = not self.gestures
                      self:saveSettings()
                  end) },
            },
            {
                { text = self.night_mode and _("Day mode") or _("Night mode"),
                  callback = closeThen(function()
                      self.night_mode = not self.night_mode
                      self:saveSettings()
                      self:refresh()
                  end) },
                { text = _("Bury card"), enabled = has_card,
                  callback = closeThen(function() self:bury() end) },
            },
        },
    }
    UIManager:show(dlg)
end

function CardReviewWidget:changeFont(delta)
    self.font_size = math.max(14, math.min(44, self.font_size + delta))
    self:saveSettings()
    self:refresh()
end

------------------------------------------------------------------------------------------
-- Actions
------------------------------------------------------------------------------------------
function CardReviewWidget:showAnswer()
    if not self.card or self.showing_answer then return end
    self.showing_answer = true
    self:refresh()
end

function CardReviewWidget:answer(ease)
    if self.card and self.card.has_card then
        self.rpc:call("answer_card", { card_id = self.card.card_id, ease = ease })
        self.last_grade = GRADE_NAME[ease]
    end
    self:loadNextCard()
end

function CardReviewWidget:bury()
    if self.card and self.card.has_card then
        self.rpc:call("bury_card", { card_id = self.card.card_id })
        self.last_grade = _("buried")
        self:loadNextCard()
    end
end

function CardReviewWidget:undo()
    self.rpc:call("undo")
    self.last_grade = _("undone")
    self:loadNextCard()
end

-- Gestures on the card. Return false to let the gesture go elsewhere.
function CardReviewWidget:onCardTap(_arg, ges)
    if not (self.gestures and self.card) or self.showing_answer then return false end
    self:showAnswer()
    return true
end

function CardReviewWidget:onCardSwipe(_arg, ges)
    if not (self.gestures and self.card) then return false end
    local dir = ges and ges.direction
    if dir ~= "east" and dir ~= "west" then return false end
    if not self.showing_answer then
        self:showAnswer()
    else
        self:answer(dir == "east" and 3 or 1)
    end
    return true
end

function CardReviewWidget:loadNextCard()
    local next_card, nerr = self.rpc:call("get_next_card")
    if not next_card then
        UIManager:show(InfoMessage:new{ text = _("Could not load card: ") .. tostring(nerr) })
    end
    self.card = (next_card and next_card.has_card) and next_card or nil
    self.showing_answer = false
    if self.scratchpad then
        self.scratchpad.card_id = self.card and self.card.card_id or nil
        if self.auto_clear_scratch and self.scratchpad.canvas then
            self.scratchpad.canvas:clear()
        end
    end
    self:refresh()
end

-- Rebuild in place. (Closing and re-showing put this screen on top of an open scratchpad.)
-- Marking it dirty repaints everything above it too, so the scratchpad stays drawn.
function CardReviewWidget:refresh()
    self:buildUI()
    UIManager:setDirty(self, "ui")
end

return CardReviewWidget
