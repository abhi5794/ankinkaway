local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonTable = require("ui/widget/buttontable")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local InputContainer = require("ui/widget/container/inputcontainer")
local Screen = require("device").screen
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local _ = require("gettext")

local CardReviewWidget = InputContainer:extend{
    rpc = nil,
    card = nil,
    showing_answer = false,
    night_mode = false,
    font_size = 24,
    auto_clear_scratch = true,
    scratchpad = nil,
    on_toggle_scratchpad = nil,
    on_settings_changed = nil,
    on_exit = nil,
}

function CardReviewWidget:init()
    self:buildUI()
end

function CardReviewWidget:buildCardCss()
    local fg = self.night_mode and "#FFFFFF" or "#000000"
    local bg = self.night_mode and "#000000" or "#FFFFFF"
    local base_css = string.format([[
        body {
            background-color: %s;
            color: %s;
            line-height: 1.45;
            margin: 1em;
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

function CardReviewWidget:buildUI()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local counts = (self.card and self.card.counts) or { new = 0, learn = 0, review = 0 }

    local header = HorizontalGroup:new{
        Button:new{
            text = _("Decks"),
            callback = function()
                if self.on_exit then self.on_exit() end
            end,
        },
        TextWidget:new{
            text = string.format("  N:%d  L:%d  R:%d  ", counts.new or 0, counts.learn or 0, counts.review or 0),
            face = Font:getFace("smallinfofont"),
        },
        Button:new{
            text = _("A-"),
            callback = function()
                self.font_size = math.max(14, self.font_size - 2)
                if self.on_settings_changed then self.on_settings_changed(self.night_mode, self.font_size) end
                self:refresh()
            end,
        },
        Button:new{
            text = _("A+"),
            callback = function()
                self.font_size = math.min(44, self.font_size + 2)
                if self.on_settings_changed then self.on_settings_changed(self.night_mode, self.font_size) end
                self:refresh()
            end,
        },
        Button:new{
            text = self.night_mode and _("Day") or _("Night"),
            callback = function()
                self.night_mode = not self.night_mode
                if self.on_settings_changed then self.on_settings_changed(self.night_mode, self.font_size) end
                self:refresh()
            end,
        },
        Button:new{
            text = _("Bury"),
            callback = function()
                if self.card and self.card.has_card then
                    self.rpc:call("bury_card", { card_id = self.card.card_id })
                    self:loadNextCard()
                end
            end,
        },
        Button:new{
            text = _("Undo"),
            callback = function()
                self.rpc:call("undo")
                self:loadNextCard()
            end,
        },
        Button:new{
            text = _("Scratchpad"),
            callback = function()
                if self.on_toggle_scratchpad then self.on_toggle_scratchpad() end
            end,
        },
    }

    local media_dir = (self.card and self.card.media_dir) or "/mnt/us/anki_data/collection.media"
    local html_widget = ScrollHtmlWidget:new{
        html_body = self:buildCardHtml(),
        html_resource_directory = media_dir,
        css = self:buildCardCss(),
        default_font_size = Screen:scaleBySize(self.font_size),
        width = sw - 32,
        height = sh - 190,
        dialog = self,
    }

    local bottom_buttons
    if not self.card then
        bottom_buttons = ButtonTable:new{
            width = sw - 32,
            buttons = {{
                {
                    text = _("Back to Decks"),
                    callback = function()
                        if self.on_exit then self.on_exit() end
                    end,
                },
            }},
        }
    elseif not self.showing_answer then
        bottom_buttons = ButtonTable:new{
            width = sw - 32,
            buttons = {{
                {
                    text = _("Show Answer"),
                    callback = function()
                        self.showing_answer = true
                        self:refresh()
                    end,
                },
            }},
        }
    else
        local iv = self.card.intervals or {}
        bottom_buttons = ButtonTable:new{
            width = sw - 32,
            buttons = {{
                { text = _("Again\n") .. (iv.again or ""), callback = function() self:answer(1) end },
                { text = _("Hard\n") .. (iv.hard or ""), callback = function() self:answer(2) end },
                { text = _("Good\n") .. (iv.good or ""), callback = function() self:answer(3) end },
                { text = _("Easy\n") .. (iv.easy or ""), callback = function() self:answer(4) end },
            }},
        }
    end

    self[1] = FrameContainer:new{
        background = self.night_mode and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = Size.padding.default,
        VerticalGroup:new{
            align = "center",
            header,
            html_widget,
            bottom_buttons,
        },
    }
end

function CardReviewWidget:answer(ease)
    if self.card and self.card.has_card then
        self.rpc:call("answer_card", { card_id = self.card.card_id, ease = ease })
    end
    self:loadNextCard()
end

function CardReviewWidget:loadNextCard()
    local next_card, nerr = self.rpc:call("get_next_card")
    if not next_card then
        UIManager:show(require("ui/widget/infomessage"):new{ text = _("Could not load card: ") .. tostring(nerr) })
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

function CardReviewWidget:refresh()
    UIManager:close(self)
    self:buildUI()
    UIManager:show(self, "full")
end

return CardReviewWidget
