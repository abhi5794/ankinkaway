local NetworkMgr = require("ui/network/manager")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local logger = require("logger")

-- Load our own modules defensively so a failure shows the real error instead of the plugin
-- silently vanishing ("Error when loading main.lua nil" in the KOReader log).
local load_errors = {}
local function safeRequire(name)
    local ok, mod = pcall(require, name)
    if ok and mod then return mod end
    local msg = name .. ": " .. tostring(mod)
    logger.err("AnkInkAway: failed to load module", msg)
    table.insert(load_errors, msg)
    return nil
end

local RPC = safeRequire("ankink_rpc")
local CardReviewWidget = safeRequire("card_view")
local ScratchpadPopup = safeRequire("scratchpad_popup")

local AnkInkAway = WidgetContainer:extend{
    name = "ankinkaway",
    is_doc_only = false,
}

local function readAnkiIni(paths)
    for _, path in ipairs(paths) do
        if path then
            local f = io.open(path, "r")
            if f then
                local cfg = {}
                for line in f:lines() do
                    line = line:gsub("\r$", "")
                    if not line:match("^%s*[#;%[]") then
                        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
                        if k and v and v ~= "" then
                            cfg[k:lower()] = v
                        end
                    end
                end
                f:close()
                if cfg.username and cfg.password
                    and cfg.username ~= "your_email@example.com"
                    and cfg.password ~= "your_ankiweb_password" then
                    return cfg
                end
            end
        end
    end
    return nil
end

function AnkInkAway:init()
    self.ui.menu:registerToMainMenu(self)
    self.settings = G_reader_settings:readSetting("ankinkaway") or {}
end

function AnkInkAway:addToMainMenu(menu_items)
    menu_items.ankinkaway = {
        text = _("AnkInkAway (Anki + Scratchpad)"),
        sorting_hint = "tools",
        callback = function()
            self:openDeckList()
        end,
    }
end

function AnkInkAway:ensureReady()
    local ok, err = RPC:ensureDaemon(self.path)
    if not ok then
        local f = io.open("/tmp/ankink-bridge.log", "r")
        local log_txt = f and f:read("*a") or "(no /tmp/ankink-bridge.log)"
        if f then f:close() end
        UIManager:show(InfoMessage:new{
            text = _("Could not start ankink-bridge daemon.\nRPC err: ") .. tostring(err) .. "\nLog: " .. log_txt,
        })
        return false
    end
    return true
end

function AnkInkAway:openDeckList()
    if #load_errors > 0 then
        UIManager:show(InfoMessage:new{
            text = _("AnkInkAway failed to load:\n") .. table.concat(load_errors, "\n"),
        })
        return
    end
    if not self:ensureReady() then return end
    local res, err = RPC:call("list_decks")
    if not res then
        UIManager:show(InfoMessage:new{ text = _("Failed to load decks: ") .. tostring(err) })
        return
    end

    local items = {
        {
            text = _("Sync with AnkiWeb"),
            callback = function() self:syncWithAnkiWeb() end,
        },
        {
            text = _("Reset AnkiWeb Login"),
            callback = function()
                self.settings.hkey = nil
                self.settings.endpoint = nil
                G_reader_settings:saveSetting("ankinkaway", self.settings)
                UIManager:show(InfoMessage:new{ text = _("Saved AnkiWeb token cleared.") })
            end,
        },
    }

    for _, d in ipairs(res.decks or {}) do
      if d.id ~= 0 then
        local indent = string.rep("  ", math.max(0, (d.level or 1) - 1))
        table.insert(items, {
            text = string.format(
                "%s%s  (N:%d L:%d R:%d)",
                indent, d.name, d.new_count or 0, d.learn_count or 0, d.review_count or 0
            ),
            callback = function()
                local sel, serr = RPC:call("select_deck", { deck_id = d.id })
                if not sel then
                    UIManager:show(InfoMessage:new{ text = _("Could not select deck: ") .. tostring(serr) })
                    return
                end
                if self.deck_menu then UIManager:close(self.deck_menu) end
                self:startReview()
            end,
        })
      end
    end

    if #items == 2 then
        table.insert(items, {
            text = _("(no decks found - tap Sync with AnkiWeb)"),
            callback = function() self:syncWithAnkiWeb() end,
        })
    end

    self.deck_menu = Menu:new{
        title = _("AnkInkAway Decks"),
        item_table = items,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
    }
    UIManager:show(self.deck_menu)
end

function AnkInkAway:syncWithAnkiWeb()
    if NetworkMgr:willRerunWhenOnline(function() self:syncWithAnkiWeb() end) then
        return
    end
    self:_doSyncWithAnkiWeb()
end

function AnkInkAway:_doSyncWithAnkiWeb()
    if not self.settings.hkey then
        local ini = readAnkiIni({
            "/mnt/us/anki_data/ankiweb.ini",
            self.path and (self.path .. "/ankiweb.ini") or nil,
        })
        if ini then
            local auth, lerr = RPC:call("sync_login", {
                username = ini.username,
                password = ini.password,
                endpoint = ini.endpoint,
            })
            if not auth then
                UIManager:show(InfoMessage:new{ text = _("Login failed: ") .. tostring(lerr) })
                return
            end
            self.settings.hkey = auth.hkey
            self.settings.endpoint = auth.endpoint or ini.endpoint
            G_reader_settings:saveSetting("ankinkaway", self.settings)
        end
    end

    if self.settings.hkey then
        self:_runSync()
        return
    end

    local dlg
    dlg = MultiInputDialog:new{
        title = _("AnkiWeb Login"),
        fields = {
            { hint = _("AnkiWeb Email") },
            { hint = _("Password"), text_type = "password" },
            { hint = _("Custom Sync URL (optional)") },
        },
        buttons = {{
            {
                text = _("Cancel"),
                callback = function() UIManager:close(dlg) end,
            },
            {
                text = _("Login & Sync"),
                callback = function()
                    local fields = dlg:getFields()
                    UIManager:close(dlg)
                    local endpoint = (fields[3] and fields[3] ~= "") and fields[3] or nil
                    local auth, lerr = RPC:call("sync_login", {
                        username = fields[1],
                        password = fields[2],
                        endpoint = endpoint,
                    })
                    if not auth then
                        UIManager:show(InfoMessage:new{ text = _("Login failed: ") .. tostring(lerr) })
                        return
                    end
                    self.settings.hkey = auth.hkey
                    self.settings.endpoint = auth.endpoint or endpoint
                    G_reader_settings:saveSetting("ankinkaway", self.settings)
                    self:_runSync()
                end,
            },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function AnkInkAway:_runSync()
    local busy = InfoMessage:new{ text = _("Syncing with AnkiWeb...\nThis can take a few minutes.") }
    UIManager:show(busy)
    UIManager:forceRePaint()
    -- Full downloads + media can take minutes on the Scribe; the default 30s RPC timeout was too short.
    local res, err = RPC:call("sync_collection", {
        hkey = self.settings.hkey,
        endpoint = self.settings.endpoint,
    }, 900)
    UIManager:close(busy)
    if err then
        UIManager:show(InfoMessage:new{ text = _("Sync error: ") .. tostring(err) })
        return
    end
    res = res or {}
    local msg = string.format(
        _("Sync complete (%s).\n%d deck(s), collection %d KB."),
        tostring(res.required or "?"), res.deck_count or -1,
        math.floor((res.collection_bytes or 0) / 1024)
    )
    if (res.deck_count or 0) <= 0 then
        msg = msg .. _("\nNo decks came down. Check the account/password and see /tmp/ankink-bridge.log.")
    end
    if self.deck_menu then UIManager:close(self.deck_menu) end
    self.deck_menu = nil
    -- Let the closes settle, then redraw once: avoids the stacked/half-redrawn screen.
    UIManager:nextTick(function()
        self:openDeckList()
        UIManager:nextTick(function()
            UIManager:show(InfoMessage:new{ text = msg, timeout = 4 })
        end)
    end)
end

function AnkInkAway:startReview()
    local card, cerr = RPC:call("get_next_card")
    if not card then
        UIManager:show(InfoMessage:new{ text = _("Could not load card: ") .. tostring(cerr) })
    end
    local scratchpad = nil
    local reviewer

    local function toggle_scratchpad()
        if scratchpad and scratchpad._open then
            scratchpad._open = false
            UIManager:close(scratchpad)
            UIManager:setDirty(reviewer, "ui")
        else
            scratchpad = ScratchpadPopup:new{
                ui = self.ui,
                mode = self.settings.scratch_mode or "floating",
                night_mode = reviewer.night_mode,
                auto_clear = true,
                card_id = (reviewer.card and reviewer.card.card_id) or nil,
                on_close = function()
                    scratchpad._open = false
                    UIManager:setDirty(reviewer, "ui")
                end,
            }
            scratchpad._open = true
            reviewer.scratchpad = scratchpad
            UIManager:show(scratchpad, "ui")
        end
    end

    reviewer = CardReviewWidget:new{
        rpc = RPC,
        card = (card and card.has_card) and card or nil,
        night_mode = self.settings.night_mode or false,
        font_size = self.settings.font_size or 24,
        on_settings_changed = function(night, fsize)
            self.settings.night_mode = night
            self.settings.font_size = fsize
            G_reader_settings:saveSetting("ankinkaway", self.settings)
        end,
        on_toggle_scratchpad = toggle_scratchpad,
        on_exit = function()
            if scratchpad and scratchpad._open then
                UIManager:close(scratchpad)
            end
            UIManager:close(reviewer)
            self:openDeckList()
        end,
    }
    UIManager:show(reviewer)
end

return AnkInkAway
