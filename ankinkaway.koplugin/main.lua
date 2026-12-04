local ConfirmBox = require("ui/widget/confirmbox")
local NetworkMgr = require("ui/network/manager")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local RPC = require("ankink_rpc")
local CardReviewWidget = require("card_view")
local ScratchpadPopup = require("scratchpad_popup")

local AnkInkAway = WidgetContainer:extend{
    name = "ankinkaway",
    is_doc_only = false,
}

local function nonEmpty(s)
    return (type(s) == "string" and s ~= "") and s or nil
end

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
    if not self:ensureReady() then return 0 end
    local res, err = RPC:call("list_decks")
    if not res then
        UIManager:show(InfoMessage:new{ text = _("Failed to load decks: ") .. tostring(err) })
        return 0
    end

    local items = {
        {
            text = _("Sync with AnkiWeb"),
            callback = function() self:syncWithAnkiWeb(false) end,
        },
        {
            text = _("Force Download from AnkiWeb"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("Overwrite local Anki data with AnkiWeb collection?"),
                    ok_text = _("Download"),
                    ok_callback = function()
                        self:syncWithAnkiWeb(true)
                    end,
                })
            end,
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

    local deck_count = 0
    for _, d in ipairs(res.decks or {}) do
        if (d.id or 0) ~= 0 and d.name and d.name ~= "" then
            deck_count = deck_count + 1
            local indent = string.rep("  ", math.max(0, (d.level or 1) - 1))
            table.insert(items, {
                text = string.format(
                    "%s%s  (N:%d L:%d R:%d)",
                    indent, d.name, d.new_count or 0, d.learn_count or 0, d.review_count or 0
                ),
                callback = function()
                    RPC:call("select_deck", { deck_id = d.id })
                    if self.deck_menu then UIManager:close(self.deck_menu) end
                    self:startReview()
                end,
            })
        end
    end

    if self.deck_menu then
        UIManager:close(self.deck_menu)
        self.deck_menu = nil
    end

    self.deck_menu = Menu:new{
        title = _("AnkInkAway Decks"),
        item_table = items,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
    }
    UIManager:show(self.deck_menu)
    return deck_count
end

function AnkInkAway:syncWithAnkiWeb(force_download)
    if NetworkMgr:willRerunWhenOnline(function() self:syncWithAnkiWeb(force_download) end) then
        return
    end
    self:_doSyncWithAnkiWeb(force_download)
end

function AnkInkAway:_runSyncAndRefresh(force_download)
    local method = force_download and "full_download" or "sync_collection"
    local sync_res, err = RPC:call(method, {
        hkey = self.settings.hkey,
        endpoint = nonEmpty(self.settings.endpoint),
        force_download = force_download or false,
    })

    -- Fallback if running an older ankink-bridge binary without "full_download"
    if err and force_download and tostring(err):find("unknown method", 1, true) then
        sync_res, err = RPC:call("sync_collection", {
            hkey = self.settings.hkey,
            endpoint = nonEmpty(self.settings.endpoint),
            force_download = true,
        })
    end

    if not err and sync_res then
        local new_ep = nonEmpty(sync_res.new_endpoint) or nonEmpty(sync_res.endpoint)
        if new_ep then
            self.settings.endpoint = new_ep
            G_reader_settings:saveSetting("ankinkaway", self.settings)
        end
    end

    local deck_count = 0
    if not err then
        deck_count = self:openDeckList()
    end

    local status_str = (sync_res and sync_res.required) and tostring(sync_res.required) or "ok"
    local msg
    if err then
        msg = _("Sync error: ") .. tostring(err)
    else
        msg = string.format(_("Sync complete! (%s, decks: %d)"), status_str, deck_count)
    end
    UIManager:show(InfoMessage:new{ text = msg })
end

function AnkInkAway:_doSyncWithAnkiWeb(force_download)
    if not self.settings.hkey then
        local ini = readAnkiIni({
            "/mnt/us/anki_data/ankiweb.ini",
            self.path and (self.path .. "/ankiweb.ini") or nil,
        })
        if ini then
            local auth, lerr = RPC:call("sync_login", {
                username = ini.username,
                password = ini.password,
                endpoint = nonEmpty(ini.endpoint),
            })
            if not auth then
                UIManager:show(InfoMessage:new{ text = _("Login failed: ") .. tostring(lerr) })
                return
            end
            self.settings.hkey = auth.hkey
            self.settings.endpoint = nonEmpty(auth.endpoint) or nonEmpty(ini.endpoint)
            G_reader_settings:saveSetting("ankinkaway", self.settings)
        end
    end

    if self.settings.hkey then
        self:_runSyncAndRefresh(force_download)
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
                    local endpoint = nonEmpty(fields[3])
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
                    self.settings.endpoint = nonEmpty(auth.endpoint) or endpoint
                    G_reader_settings:saveSetting("ankinkaway", self.settings)
                    self:_runSyncAndRefresh(force_download)
                end,
            },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function AnkInkAway:startReview()
    local card = RPC:call("get_next_card")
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
