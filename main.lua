local Device = require("device")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local QRMessage = require("ui/widget/qrmessage")
local Event = require("ui/event")
local logger = require("logger")
local util = require("util")
local NetworkMgr = require("ui/network/manager")
local _ = require("gettext")
local T = require("ffi/util").template

-- KOReader only loads l10n/<lang>/koreader.mo at runtime, so standalone
-- plugins must inject their own translations into the global gettext catalog.
-- We parse our own .po directly: no gettext toolchain needed on device, and
-- the .po stays the single source of truth (editable on the device itself).
-- Only msgstr / msgstr[0] (plural form 0) entries are handled; Chinese has a
-- single plural form, so that covers zh_CN. Runs at module load time so that
-- _meta.lua (dofile'd after main.lua) is translated too.
local GetText = require("gettext")
do
    local plugin_dir = (debug.getinfo(1, "S").source or ""):match("@(.*/)") or "."
    local lang = GetText.current_lang or ""
    local po_path = plugin_dir .. "l10n/" .. lang .. "/kocloud.po"
    local f = io.open(po_path, "rb")
    if f then
        local content = f:read("*all")
        f:close()
        local function unescape(s)
            return (s:gsub("\\n", "\n"):gsub("\\t", "\t"):gsub('\\"', '"'):gsub("\\\\", "\\"))
        end
        local msgid, msgstr, plural
        local function flush()
            if msgid and msgid ~= "" and msgstr and msgstr ~= "" then
                local key = unescape(msgid)
                local val = unescape(msgstr)
                if plural then
                    local forms = GetText.translation[key]
                    if type(forms) ~= "table" then forms = {}; GetText.translation[key] = forms end
                    forms[plural] = val
                else
                    GetText.translation[key] = val
                end
            end
            msgid, msgstr, plural = nil, nil, nil
        end
        for line in content:gmatch("[^\r\n]+") do
            local id = line:match('^msgid%s+"(.*)"$')
            local str = line:match('^msgstr%s+"(.*)"$')
            local str_idx, str_val = line:match('^msgstr%s*%[%s*(%d+)%s*%]%s+"(.*)"$')
            local cont = line:match('^"(.*)"$')
            if id then
                flush()
                msgid = id
            elseif str_idx then
                plural = tonumber(str_idx)
                msgstr = str_val
            elseif str then
                msgstr = str
            elseif cont then
                if msgid then
                    if not msgstr then msgid = msgid .. cont
                    else msgstr = msgstr .. cont end
                end
            end
        end
        flush()
    end
end

local Sync = require("sync")

-- Mount the fancy highlight styles (reader-side rendering enhancement) at
-- startup. Failure must never break the rest of the plugin.
local ok_styles, styles_err = pcall(require, "highlightstyles")
if not ok_styles then
    logger.warn("KoCloud: fancy highlight styles mount failed:", styles_err)
end

-- Module-level guard: reloadDocument() closes the current ReaderUI and creates a
-- fresh plugin instance, so a per-instance flag would be lost and auto-sync
-- would reload forever. The flag must survive across instances.
local kocloud_reloading = false

local KOClOUD_VERSION = "1.1.0"

local KoCloud = WidgetContainer:extend{
    name = "KoCloud",
    is_doc_only = false,
}

-- Card widget showing the dashboard server status plus its QR code.
-- Mirrors ui/widget/qrmessage.lua's tap-to-close behaviour, with an extra
-- status line above the QR image.
local InputContainer = require("ui/widget/container/inputcontainer")
local DashboardInfoWidget = InputContainer:extend{
    info = nil,
    qr_text = nil,
}

function DashboardInfoWidget:init()
    local FrameContainer = require("ui/widget/container/framecontainer")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local TextWidget = require("ui/widget/textwidget")
    local QRWidget = require("ui/widget/qrwidget")
    local Geom = require("ui/geometry")
    local GestureRange = require("ui/gesturerange")
    local Screen = require("device").screen
    local Device = require("device")
    local Font = require("ui/font")
    local Blitbuffer = require("ffi/blitbuffer")
    local Size = require("ui/size")
    local Input = require("device/input")

    if Device:hasKeys() then
        self.key_events.AnyKeyPressed = { { Input.group.Any } }
    end
    if Device:isTouchDevice() then
        self.ges_events.TapClose = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{
                    x = 0, y = 0,
                    w = Screen:getWidth(),
                    h = Screen:getHeight(),
                }
            }
        }
    end

    local padding = Size.padding.fullscreen
    local qr_size = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.35)

    local group = VerticalGroup:new{ align = "center" }
    table.insert(group, TextWidget:new{
        text = self.info or "",
        face = Font:getFace("infofont"),
    })
    if self.qr_text then
        table.insert(group, VerticalSpan:new{ width = padding })
        table.insert(group, QRWidget:new{
            text = self.qr_text,
            width = qr_size,
            height = qr_size,
        })
    end

    local frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        padding = padding,
        group,
    }
    self[1] = CenterContainer:new{
        dimen = Screen:getSize(),
        frame,
    }
end

function DashboardInfoWidget:onTapClose()
    UIManager:close(self)
end

function DashboardInfoWidget:onAnyKeyPressed()
    UIManager:close(self)
end

local HTTP_RESPONSE_CODE = {
    [200] = "OK",
    [302] = "Found",
    [404] = "Not Found",
    [405] = "Method Not Allowed",
    [500] = "Internal Server Error",
}

local CTYPE = {
    CSS  = "text/css",
    HTML = "text/html",
    JS   = "application/javascript",
    JSON = "application/json",
    PNG  = "image/png",
    TEXT = "text/plain",
}

local EXT_TO_CTYPE = {
    [".html"] = CTYPE.HTML,
    [".css"]  = CTYPE.CSS,
    [".js"]   = CTYPE.JS,
    [".json"] = CTYPE.JSON,
    [".png"]  = CTYPE.PNG,
    [".svg"]  = "image/svg+xml",
}

function KoCloud:init()
    self.port = G_reader_settings:readSetting("kodashboard_port", "8686")
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

-- Make KoCloud actions available to KOReader's own action system
-- (gesture actions / menu “edit actions” lists), like other plugins.
-- Four actions mirror the two channels' manual entries: current-book and
-- sync-all for annotations and for reading progress.
function KoCloud:onDispatcherRegisterActions()
    local Dispatcher = require("dispatcher")
    Dispatcher:registerAction("kocloud_sync_current_annotations", {
        category = "none",
        event = "KoCloudSyncCurrentAnnotations",
        title = _("KoCloud: Sync current book (annotations)"),
        help = _("Sync the current book's annotations with the cloud."),
        general = true,
    })
    Dispatcher:registerAction("kocloud_sync_current_progress", {
        category = "none",
        event = "KoCloudSyncCurrentProgress",
        title = _("KoCloud: Sync current book (progress)"),
        help = _("Sync the current book's reading progress with the cloud."),
        general = true,
    })
    Dispatcher:registerAction("kocloud_sync_all_annotations", {
        category = "none",
        event = "KoCloudSyncAllAnnotations",
        title = _("KoCloud: Sync all books now (annotations)"),
        help = _("Sync every annotated book with the cloud."),
        general = true,
    })
    Dispatcher:registerAction("kocloud_sync_all_progress", {
        category = "none",
        event = "KoCloudSyncAllProgress",
        title = _("KoCloud: Sync all books now (progress)"),
        help = _("Sync every book's reading progress with the cloud."),
        general = true,
    })
end

function KoCloud:onKoCloudSyncCurrentAnnotations()
    self:dispatcherSync("annotations", "book")
end

function KoCloud:onKoCloudSyncCurrentProgress()
    self:dispatcherSync("progress", "book")
end

function KoCloud:onKoCloudSyncAllAnnotations()
    self:dispatcherSync("annotations", "all")
end

function KoCloud:onKoCloudSyncAllProgress()
    self:dispatcherSync("progress", "all")
end

-- Shared guard for gesture-triggered syncs. mode = "book" (current book) or
-- "all" (every annotated book).
function KoCloud:dispatcherSync(channel, mode)
    mode = mode or "book"
    local configured = (channel == "progress" and Sync.isProgressConfigured())
        or (channel == "annotations" and Sync.isConfigured())
        or false
    if not configured then
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = _("KoCloud cloud sync is not configured yet. Set it up in Tools → KoCloud."),
            timeout = 3,
        })
        return
    end
    if Sync.isBusy() then
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = _("KoCloud: a sync is already running."),
            timeout = 2,
        })
        return
    end
    if mode == "book" then
        if not self.document or not self.document.file then
            local InfoMessage = require("ui/widget/infomessage")
            UIManager:show(InfoMessage:new{
                text = _("KoCloud: no book is open."),
                timeout = 2,
            })
            return
        end
        self:syncCurrentBook(channel, true)
    else
        Sync.startJob(channel, false)
    end
end

function KoCloud:isRunning()
    return self.http_socket ~= nil
end

function KoCloud:onEnterStandby()
    Sync.cancelJob()
    if self:isRunning() then self:stop() end
end

function KoCloud:onSuspend()
    Sync.cancelJob()
    if self:isRunning() then self:stop() end
end

function KoCloud:onExit()
    Sync.cancelJob()
    if self:isRunning() then self:stop() end
end

function KoCloud:onCloseWidget()
    Sync.cancelJob()
    if self:isRunning() then self:stop() end
end

function KoCloud:start()
    if self:isRunning() then return end
    logger.dbg("KoCloud: Starting server...")

    if Device:isKindle() then
        -- Idempotent: clear any stale rules first, then add fresh ones
        os.execute(string.format(
            "iptables -D INPUT -p tcp --dport %s -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT",
            self.port))
        os.execute(string.format(
            "iptables -D OUTPUT -p tcp --sport %s -m conntrack --ctstate ESTABLISHED -j ACCEPT",
            self.port))
        os.execute(string.format(
            "iptables -A INPUT -p tcp --dport %s -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT",
            self.port))
        os.execute(string.format(
            "iptables -A OUTPUT -p tcp --sport %s -m conntrack --ctstate ESTABLISHED -j ACCEPT",
            self.port))
    end

    local ServerClass = require("ui/message/simpletcpserver")
    self.http_socket = ServerClass:new{
        host = "*",
        port = self.port,
        receiveCallback = function(data, id) return self:onRequest(data, id) end,
    }
    local ok, err = self.http_socket:start()
    if ok then
        self.http_messagequeue = UIManager:insertZMQ(self.http_socket)
        logger.dbg("KoCloud: Server listening on port " .. self.port)
    else
        logger.err("KoCloud: Failed to start server:", err)
        self.http_socket = nil
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = T(_("Failed to start KoCloud on port %1."), self.port) .. "\n\n" .. err,
        })
    end
end

function KoCloud:stop()
    logger.dbg("KoCloud: Stopping server...")

    if Device:isKindle() then
        os.execute(string.format(
            "iptables -D INPUT -p tcp --dport %s -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT",
            self.port))
        os.execute(string.format(
            "iptables -D OUTPUT -p tcp --sport %s -m conntrack --ctstate ESTABLISHED -j ACCEPT",
            self.port))
    end

    if self.http_socket then
        self.http_socket:stop()
        self.http_socket = nil
    end
    if self.http_messagequeue then
        UIManager:removeZMQ(self.http_messagequeue)
        self.http_messagequeue = nil
    end
    logger.dbg("KoCloud: Server stopped.")
end

function KoCloud:showQRCode()
    if not self:isRunning() then
        self:start()
    end
    if not self:isRunning() then
        return
    end
    local ip = self:getIP()
    if not ip then
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = _("No network IP detected. Connect to Wi-Fi and try again."),
        })
        return
    end
    local qr_size = math.floor(math.min(Device.screen:getWidth(), Device.screen:getHeight()) * 0.50)
    UIManager:show(QRMessage:new{
        text = T("http://%1:%2", ip, self.port),
        width = qr_size,
        height = qr_size,
    })
end

function KoCloud:dashboardStatusText()
    if not self:isRunning() then
        return _("Dashboard server: not running")
    end
    local ip = self:getIP()
    if ip then
        return T(_("Dashboard server: http://%1:%2"), ip, self.port)
    end
    return T(_("Dashboard server: listening on port %1"), self.port)
end

-- Combined dashboard info card: status line + QR code (when reachable).
function KoCloud:showDashboardInfo()
    local qr_text = nil
    if self:isRunning() then
        local ip = self:getIP()
        if ip then
            qr_text = T("http://%1:%2", ip, self.port)
        end
    end
    UIManager:show(DashboardInfoWidget:new{
        info = self:dashboardStatusText(),
        qr_text = qr_text,
    })
end

function KoCloud:portDialog(touchmenu_instance)
    local InputDialog = require("ui/widget/inputdialog")
    local InfoMessage = require("ui/widget/infomessage")
    local port_dialog
    port_dialog = InputDialog:new{
        title = _("Set custom port"),
        input = self.port,
        input_type = "number",
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(port_dialog) end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local new_port = port_dialog:getInputText()
                    UIManager:close(port_dialog)
                    local n = tonumber(new_port)
                    if n and n >= 1 and n <= 65535 and n == math.floor(n) then
                        self.port = tostring(n)
                        G_reader_settings:saveSetting("kodashboard_port", self.port)
                    else
                        UIManager:show(InfoMessage:new{
                            text = _("Invalid port. Use an integer between 1 and 65535."),
                            timeout = 3,
                        })
                    end
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
            },
        }},
    }
    UIManager:show(port_dialog)
end

function KoCloud:addToMainMenu(menu_items)
    menu_items.kocloud = {
        text = _("KoCloud"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text_func = function()
                    if self:isRunning() then
                        return _("Stop dashboard server")
                    else
                        return _("Start dashboard server")
                    end
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    if self:isRunning() then self:stop() else self:start() end
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
            },
            {
                text = _("Dashboard info"),
                keep_menu_open = true,
                callback = function() self:showDashboardInfo() end,
            },
            {
                text = _("One-tap sync"),
                keep_menu_open = true,
                callback = function() self:quickSync() end,
            },
            {
                text = _("Sync annotations"),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:syncWithChoice(touchmenu_instance, "annotations")
                end,
            },
            {
                text = _("Sync reading progress"),
                keep_menu_open = true,
                separator = true,
                callback = function(touchmenu_instance)
                    self:syncWithChoice(touchmenu_instance, "progress")
                end,
            },
            {
                text = _("Settings"),
                keep_menu_open = true,
                sub_item_table = self:settingsSubmenu(),
            },
            {
                text = _("About"),
                keep_menu_open = true,
                callback = function() self:showAbout() end,
            },
        },
    }
end

-- About card: version + project URL, opened from the main menu.
function KoCloud:showAbout()
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    dlg = ButtonDialog:new{
        title = "KoCloud",
        title_align = "center",
        buttons = {{
            {
                text = T(_("Version: KoCloud v%1"), KOClOUD_VERSION),
                enabled = false,
            },
            {
                text = "https://github.com/Arin-Chin/KoCloud.koplugin",
                enabled = false,
            },
            {
                text = _("Close"),
                callback = function() UIManager:close(dlg) end,
            },
        }},
    }
    UIManager:show(dlg)
end

-- "Settings" submenu, rebuilt per open so checked states stay fresh.
function KoCloud:settingsSubmenu()
    return {
        {
            text_func = function() return T(_("Dashboard port: %1"), self.port) end,
            keep_menu_open = true,
            callback = function(touchmenu_instance) self:portDialog(touchmenu_instance) end,
        },
        {
            text = _("One-tap sync settings"),
            keep_menu_open = true,
            sub_item_table = self:quickSettingsSubmenu(),
        },
        {
            text = _("Annotation sync settings"),
            keep_menu_open = true,
            sub_item_table = {
                self:cloudAccountItem("annotations"),
                self:autoToggleItem("annotations", "open", _("Auto-sync on book open")),
                self:autoToggleItem("annotations", "close", _("Auto-sync on book close")),
                self:autoToggleItem("annotations", "resume", _("Auto-sync on resume")),
            },
        },
        {
            text = _("Progress sync settings"),
            keep_menu_open = true,
            sub_item_table = {
                self:cloudAccountItem("progress"),
                {
                    text = _("Conflict resolution: use later progress"),
                    checked_func = function() return Sync.getProgressSettings().conflict ~= "earlier" end,
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        local s = Sync.getProgressSettings()
                        s.conflict = "later"
                        Sync.saveProgressSettings(s)
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                },
                {
                    text = _("Conflict resolution: use earlier progress"),
                    checked_func = function() return Sync.getProgressSettings().conflict == "earlier" end,
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        local s = Sync.getProgressSettings()
                        s.conflict = "earlier"
                        Sync.saveProgressSettings(s)
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                },
                self:autoToggleItem("progress", "open", _("Auto-sync progress on book open")),
                self:autoToggleItem("progress", "close", _("Auto-sync progress on book close")),
                self:autoToggleItem("progress", "resume", _("Auto-sync progress on resume")),
            },
        },
    }
end

-- One-tap sync preset: enable toggle + scope radio per channel.
function KoCloud:quickSettingsSubmenu()
    local function channelBlock(channel, label)
        return {
            {
                text = label,
                checked_func = function() return Sync.getQuickSettings()[channel].enabled end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local q = Sync.getQuickSettings()
                    q[channel].enabled = not q[channel].enabled
                    Sync.saveQuickSettings(q)
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
            },
            {
                text = _("Sync current book"),
                checked_func = function() return Sync.getQuickSettings()[channel].scope == "current" end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local q = Sync.getQuickSettings()
                    q[channel].scope = "current"
                    Sync.saveQuickSettings(q)
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
            },
            {
                text = _("Sync all books"),
                checked_func = function() return Sync.getQuickSettings()[channel].scope == "all" end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local q = Sync.getQuickSettings()
                    q[channel].scope = "all"
                    Sync.saveQuickSettings(q)
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
            },
        }
    end
    local out = {}
    for _, v in ipairs(channelBlock("annotations", _("Annotation sync"))) do table.insert(out, v) end
    table.insert(out, { separator = true })
    for _, v in ipairs(channelBlock("progress", _("Progress sync"))) do table.insert(out, v) end
    return out
end

-- One-tap sync: run the configured channels/scopes. Live (open) books sync
-- immediately; "all" and latest-book "current" jobs are serialized.
function KoCloud:quickSync()
    local InfoMessage = require("ui/widget/infomessage")
    if Sync.isBusy() then
        UIManager:show(InfoMessage:new{ text = _("KoCloud: a sync is already running."), timeout = 2 })
        return
    end
    local q = Sync.getQuickSettings()
    local live = {}
    local function markLive(channel)
        if q[channel].enabled and q[channel].scope == "current"
            and self.document and self.document.file
            and (channel == "progress" and Sync.isProgressConfigured()
                or channel == "annotations" and Sync.isConfigured()) then
            live[channel] = true
        end
    end
    markLive("annotations")
    markLive("progress")
    for channel, _ in pairs(live) do
        self:syncCurrentBook(channel, true)
    end
    local plan = Sync.quickPlan(live)
    if next(live) == nil and #plan == 0 then
        UIManager:show(InfoMessage:new{
            text = _("KoCloud: one-tap sync has nothing to do. Check its settings."),
            timeout = 3,
        })
        return
    end
    Sync.runQuickPlan(plan)
end

-- Pop a choice dialog (current vs all) then run that scope on one channel.
function KoCloud:syncWithChoice(touchmenu_instance, channel)
    local InfoMessage = require("ui/widget/infomessage")
    local configured = channel == "progress" and Sync.isProgressConfigured() or Sync.isConfigured()
    if not configured then
        UIManager:show(InfoMessage:new{
            text = _("KoCloud cloud sync is not configured yet. Set it up in Tools → KoCloud."),
            timeout = 3,
        })
        return
    end
    if Sync.isBusy() then
        UIManager:show(InfoMessage:new{ text = _("KoCloud: a sync is already running."), timeout = 2 })
        return
    end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    dlg = ButtonDialog:new{
        title = channel == "progress" and _("Sync reading progress") or _("Sync annotations"),
        buttons = {{
            {
                text = _("Sync current book"),
                callback = function()
                    UIManager:close(dlg)
                    self:dispatcherSync(channel, "book")
                end,
            },
            {
                text = _("Sync all books"),
                callback = function()
                    UIManager:close(dlg)
                    self:dispatcherSync(channel, "all")
                end,
            },
        }},
    }
    UIManager:show(dlg)
end

-- Shared menu item: current cloud account (tap to manage), per channel.
function KoCloud:cloudAccountItem(channel)
    return {
        text_func = function()
            if not Sync.available() then
                return _("Cloud sync unavailable")
            end
            local server
            if channel == "progress" then
                server = Sync.getProgressSettings().server
            else
                server = Sync.getSettings().sync_server
            end
            if server then
                local typ = server.type == "dropbox" and "Dropbox" or "WebDAV"
                return T(_("Cloud: %1 (%2)"), server.name or "?", typ)
            end
            return _("Configure cloud storage")
        end,
        enabled_func = function() return Sync.available() end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            self:cloudConfigure(touchmenu_instance, channel)
        end,
    }
end

-- Menu item: auto-sync toggle for one channel + trigger point.
function KoCloud:autoToggleItem(channel, key, text)
    return {
        text = text,
        checked_func = function()
            if channel == "progress" then
                return Sync.getProgressSettings().auto[key] == true
            end
            return Sync.getSettings()["sync_on_" .. key] == true
        end,
        callback = function()
            if channel == "progress" then
                local s = Sync.getProgressSettings()
                s.auto[key] = not (s.auto[key] == true)
                Sync.saveProgressSettings(s)
            else
                local s = Sync.getSettings()
                s["sync_on_" .. key] = not (s["sync_on_" .. key] == true)
                Sync.saveSettings(s)
            end
        end,
    }
end

-- Cloud server configuration dialog (KOReader's cloud storage widget), per
-- channel. 'annotations' keeps the legacy highlight_sync table; 'progress'
-- uses the kocloud_progress table.
function KoCloud:cloudConfigure(touchmenu_instance, channel)
    if not Sync.available() then return end
    local SyncServiceW = require("frontend/apps/cloudstorage/syncservice")
    local settings
    local function read()
        if channel == "progress" then
            settings = Sync.getProgressSettings()
        else
            settings = Sync.getSettings()
        end
    end
    read()
    local function persist()
        if channel == "progress" then
            Sync.saveProgressSettings(settings)
        else
            Sync.saveSettings(settings)
        end
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end
    local function open_editor()
        local editor = SyncServiceW:new{}
        editor.onClose = function(this) UIManager:close(this) end
        editor.onConfirm = function(sv)
            if channel == "progress" then
                settings.server = sv
            else
                settings.sync_server = sv
            end
            persist()
        end
        UIManager:show(editor)
    end
    local server = channel == "progress" and settings.server or settings.sync_server
    if not server then
        open_editor()
        return
    end
    local ConfirmBox = require("ui/widget/confirmbox")
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialogue = ButtonDialog:new{
        title = T(_("Cloud storage:\n%1\n\nFolder path:\n%2"),
            server.name or "",
            SyncServiceW.getReadablePath and SyncServiceW.getReadablePath(server) or ""),
        buttons = {{
            {
                text = _("Delete"),
                callback = function()
                    UIManager:close(dialogue)
                    UIManager:show(ConfirmBox:new{
                        text = _("Delete server info?"),
                        ok_text = _("Delete"),
                        ok_callback = function()
                            settings.sync_server = nil
                            if channel == "progress" then settings.server = nil end
                            persist()
                        end,
                    })
                end,
            },
            {
                text = _("Edit"),
                callback = function()
                    UIManager:close(dialogue)
                    open_editor()
                end,
            },
            {
                text = _("Close"),
                callback = function() UIManager:close(dialogue) end,
            },
        }},
    }
    UIManager:show(dialogue)
end

-- Dispatch GotoXPointer once the reader document is attached (exact CRE
-- position; PDFs simply have no handler for it, so it no-ops there).
function KoCloud:jumpToXPointer(xp)
    local ui2 = self.ui
    if not ui2 or not ui2.handleEvent or type(xp) ~= "string" or xp == "" then return end
    local tries = 0
    local attempt
    attempt = function()
        if ui2.document and ui2.document.file then
            ui2:handleEvent(Event:new("GotoXPointer", xp))
            return
        end
        tries = tries + 1
        if tries < 10 then
            UIManager:scheduleIn(0.15, attempt)
        end
    end
    attempt()
end

-- Dispatch GotoPercent once the reader document is attached. Reloading the
-- document just to change progress is slow and racy (ReaderRolling has no
-- .document mid-reload), so retry briefly instead of scheduling blindly.
function KoCloud:jumpToPercent(pct)
    local ui2 = self.ui
    if not ui2 or not ui2.handleEvent then return end
    local tries = 0
    local attempt
    attempt = function()
        if ui2.document and ui2.document.file then
            ui2:handleEvent(Event:new("GotoPercent", pct))
            return
        end
        tries = tries + 1
        if tries < 10 then
            UIManager:scheduleIn(0.15, attempt)
        end
    end
    attempt()
end

-- Live sync of the book open in this reader instance, per channel.
function KoCloud:syncCurrentBook(channel, reload)
    local ui = self.ui
    if not ui or not self.document or not self.document.file then return end
    local sidecar_dir = nil
    local dset = ui.doc_settings
    if dset and type(dset.getSidecarDir) == "function" then
        local ok_dir, dir = pcall(dset.getSidecarDir, dset, self.document.file)
        if ok_dir then sidecar_dir = dir end
    end
    local is_reload = reload
    if channel == "progress" then
        if not Sync.isProgressConfigured() then return end
        local sync_ui = ui
        -- Fresh exact position from the live document (CRE xpointer).
        local live_xp = nil
        if sync_ui.document and type(sync_ui.document.getXPointer) == "function" then
            local ok_xp, xp = pcall(sync_ui.document.getXPointer, sync_ui.document)
            if ok_xp and type(xp) == "string" and xp ~= "" then live_xp = xp end
        end
        Sync.syncBookProgress(self.document.file, {
            silent = false,
            sidecar_dir = sidecar_dir,
            live_xp = live_xp,
            apply_progress = function(percent, payload)
                local ds = sync_ui.doc_settings
                if ds and ds.data then
                    ds.data.percent_finished = percent
                    if type(ds.data.summary) == "table" then
                        ds.data.summary.percent_finished = percent
                    end
                    if type(payload.xp) == "string" then
                        ds.data.last_xpointer = payload.xp
                    end
                end
                if is_reload then
                    -- Jump to the synced position: xpointer first (exact CRE
                    -- resume), percentage fallback (metadata 0-1, event 0-100).
                    -- No reload needed: we are already inside the document.
                    local target_pct = math.floor((tonumber(percent) or 0) * 100 + 0.5)
                    UIManager:nextTick(function()
                        if type(payload.xp) == "string" then
                            self:jumpToXPointer(payload.xp)
                        elseif target_pct > 0 then
                            self:jumpToPercent(target_pct)
                        end
                    end)
                end
                return true
            end,
        })
        return
    end
    if not ui.annotation then return end
    Sync.syncBook(self.document.file, ui.annotation.annotations, {
        silent = false,
        sidecar_dir = sidecar_dir,
        apply_live = function(merged)
            ui.annotation.annotations = merged
            if is_reload then
                kocloud_reloading = true
                UIManager:tickAfterNext(function() ui:reloadDocument() end)
                -- self-heal: if the reload never reaches a fresh onReaderReady
                -- (e.g. file vanished), do not leave the module guard stuck.
                UIManager:scheduleIn(30, function() kocloud_reloading = false end)
            end
            return true
        end,
    })
end

-- Reader-context events: dispatch each configured channel per its own auto
-- toggles (annotations under highlight_sync, progress under kocloud_progress).
function KoCloud:onReaderReady()
    if kocloud_reloading then
        kocloud_reloading = false
        return
    end
    -- A progress value may have been applied by a background (closed-book)
    -- sync: offer to jump to it now that the book is open.
    local ready_dset = self.ui and self.ui.doc_settings
    if ready_dset and ready_dset.data and ready_dset.data.kocloud_pending_percent then
        local pending = tonumber(ready_dset.data.kocloud_pending_percent) or 0
        local pending_xp = ready_dset.data.kocloud_pending_xp
        ready_dset.data.kocloud_pending_percent = nil
        ready_dset.data.kocloud_pending_xp = nil
        if pending > 0 then
            local jump_pct = math.floor(pending * 100 + 0.5)
            local jump_xp = type(pending_xp) == "string" and pending_xp or nil
            UIManager:scheduleIn(0.5, function()
                local ConfirmBox = require("ui/widget/confirmbox")
                UIManager:show(ConfirmBox:new{
                    text = T(_("Synced reading progress is at %1%. Jump to it?"), jump_pct),
                    ok_text = _("Jump"),
                    ok_callback = function()
                        if jump_xp then
                            self:jumpToXPointer(jump_xp)
                        else
                            self:jumpToPercent(jump_pct)
                        end
                    end,
                })
            end)
        end
    end
    local s = Sync.getSettings()
    if s.sync_on_open and Sync.isConfigured() then
        UIManager:nextTick(function() self:syncCurrentBook("annotations", true) end)
    end
    local p = Sync.getProgressSettings()
    if p.auto.open and Sync.isProgressConfigured() then
        UIManager:nextTick(function() self:syncCurrentBook("progress", true) end)
    end
end

function KoCloud:onCloseDocument()
    if kocloud_reloading then return end
    local s = Sync.getSettings()
    if s.sync_on_close and Sync.isConfigured() then
        self:syncCurrentBook("annotations", false)
    end
    local p = Sync.getProgressSettings()
    if p.auto.close and Sync.isProgressConfigured() then
        self:syncCurrentBook("progress", false)
    end
end

function KoCloud:onResume()
    local s = Sync.getSettings()
    if s.sync_on_resume and Sync.isConfigured() and NetworkMgr:isWifiOn() and not Sync.isBusy() then
        UIManager:nextTick(function() self:syncCurrentBook("annotations", true) end)
    end
    local p = Sync.getProgressSettings()
    if p.auto.resume and Sync.isProgressConfigured() and NetworkMgr:isWifiOn() and not Sync.isBusy() then
        UIManager:nextTick(function() self:syncCurrentBook("progress", true) end)
    end
end
function KoCloud:getIP()
    local socket = require("socket")
    local s = socket.udp()
    s:setpeername("10.255.255.255", 1)
    local ip = s:getsockname()
    s:close()
    if ip and ip ~= "0.0.0.0" then
        return ip
    end
    return nil
end

function KoCloud:sendResponse(reqinfo, http_code, content_type, body)
    if not http_code then http_code = 400 end
    if not body then body = "" end
    if type(body) ~= "string" then body = tostring(body) end

    local response = {}
    table.insert(response, T("HTTP/1.0 %1 %2", http_code, HTTP_RESPONSE_CODE[http_code] or "Unspecified"))
    if content_type then
        local charset = ""
        if util.stringStartsWith(content_type, "text/") or content_type == CTYPE.JSON then
            charset = "; charset=utf-8"
        end
        table.insert(response, T("Content-Type: %1%2", content_type, charset))
    end
    if http_code == 302 then
        table.insert(response, T("Location: %1", body))
        body = ""
    end
    table.insert(response, "Access-Control-Allow-Origin: *")
    table.insert(response, "Cache-Control: no-store, no-cache, must-revalidate, max-age=0")
    table.insert(response, "Pragma: no-cache")
    table.insert(response, "Expires: 0")
    table.insert(response, T("Content-Length: %1", #body))
    table.insert(response, "Connection: close")
    table.insert(response, "")
    table.insert(response, body)
    response = table.concat(response, "\r\n")
    if self.http_socket then
        self.http_socket:send(response, reqinfo.request_id)
    end
    return Event:new("InputEvent")
end

function KoCloud:onRequest(data, request_id)
    local reqinfo = { request_id = request_id }
    local head, body = data:match("^(.-)\r?\n\r?\n(.*)$")
    head = head or data
    body = body or ""

    local method, uri = head:match("^(%u+)%s+([^%s]+)%s+HTTP/%d%.%d")
    if not method or not uri then
        return self:sendResponse(reqinfo, 400, CTYPE.TEXT, "Malformed request")
    end

    local headers = {}
    for line in head:gmatch("\r?\n([^\r\n]+)") do
        local k, v = line:match("^%s*([^:]+):%s*(.*)$")
        if k and v then
            headers[tostring(k):lower()] = v
        end
    end

    reqinfo.method = method
    reqinfo.headers = headers
    reqinfo.body = body

    if method == "POST" then
        local clen = tonumber(headers["content-length"] or "0") or 0
        if clen < 0 then clen = 0 end
        -- Cap declared size so a lying client cannot stall the UI loop reading
        -- forever or balloon memory. 8 MiB covers the 2 MiB cover upload limit.
        local MAX_BODY = 8 * 1024 * 1024
        if clen > MAX_BODY then
            return self:sendResponse(reqinfo, 413, CTYPE.TEXT, "Body too large")
        end
        if #reqinfo.body < clen and request_id and request_id.receive then
            local remain = clen - #reqinfo.body
            local chunks = { reqinfo.body }
            local deadline = os.time() + 30 -- bail out if the peer stalls
            while remain > 0 and os.time() < deadline do
                local part, err, partial = request_id:receive(remain)
                if part and #part > 0 then
                    table.insert(chunks, part)
                    remain = remain - #part
                elseif partial and #partial > 0 then
                    table.insert(chunks, partial)
                    remain = remain - #partial
                else
                    logger.warn("KoCloud: failed reading POST body:", err or "unknown")
                    break
                end
            end
            reqinfo.body = table.concat(chunks)
        end
    end

    if method ~= "GET" and method ~= "POST" then
        return self:sendResponse(reqinfo, 405, CTYPE.TEXT, "Only GET/POST supported")
    end

    uri = util.urlDecode(uri)
    -- strip query string for routing
    local path = uri:match("^([^?]*)") or uri

    -- API routes
    if util.stringStartsWith(path, "/api/") then
        local ok_api, api = pcall(require, "api")
        if not ok_api or type(api) ~= "table" then
            logger.err("KoCloud: failed to load api module:", tostring(api))
            return self:sendResponse(reqinfo, 500, CTYPE.JSON, '{"error":"api module load failed"}')
        end

        if type(api.handleRequest) == "function" then
            return api.handleRequest(self, reqinfo, path, uri)
        end

        -- Backward compatibility for mixed plugin files where api.lua is older.
        if type(api.route) == "function" then
            logger.warn("KoCloud: api.handleRequest missing, falling back to api.route")
            local JSON = require("json")
            local ok_route, payload = xpcall(function()
                return api.route(path, uri, reqinfo)
            end, function(err)
                return tostring(err) -- message only, strip the traceback
            end)
            if not ok_route then
                logger.err("KoCloud: legacy api.route error:", payload)
                local short = (tostring(payload):match("[^\n]*") or "internal error"):sub(1, 160)
                local enc_ok, err_body = pcall(JSON.encode, {
                    error = "internal server error",
                    detail = short,
                })
                if enc_ok then
                    return self:sendResponse(reqinfo, 500, CTYPE.JSON, err_body)
                end
                return self:sendResponse(reqinfo, 500, CTYPE.JSON,
                    '{"error":"internal server error","detail":"failed to encode error"}')
            end

            local enc_ok, json_str = pcall(JSON.encode, payload)
            if not enc_ok then
                logger.err("KoCloud: legacy api JSON encode error:", json_str)
                return self:sendResponse(reqinfo, 500, CTYPE.JSON, '{"error":"json encoding failed"}')
            end
            return self:sendResponse(reqinfo, 200, CTYPE.JSON, json_str)
        end

        logger.err("KoCloud: api module missing request handlers")
        return self:sendResponse(reqinfo, 500, CTYPE.JSON, '{"error":"api handler missing"}')
    end

    -- Static file serving from plugin's web/ directory
    if path == "/" then
        path = "/index.html"
    end
    if method ~= "GET" then
        return self:sendResponse(reqinfo, 405, CTYPE.TEXT, "Method not allowed")
    end
    -- Reject path traversal / non-rooted paths before touching the filesystem
    local path_ok = path:sub(1, 1) == "/"
    if path_ok then
        for seg in path:gmatch("[^/]+") do
            if seg == ".." then path_ok = false break end
        end
    end
    if not path_ok then
        return self:sendResponse(reqinfo, 400, CTYPE.TEXT, "Bad path")
    end
    local plugin_dir = self:getPluginDir()
    local filepath = plugin_dir .. "/web" .. path
    local f = io.open(filepath, "rb")
    if f then
        local content = f:read("*all")
        f:close()
        local ext = path:match("(%.[^.]+)$") or ""
        local ctype = EXT_TO_CTYPE[ext]
        return self:sendResponse(reqinfo, 200, ctype, content)
    end

    return self:sendResponse(reqinfo, 404, CTYPE.TEXT, "Not found: " .. path)
end

function KoCloud:getPluginDir()
    local info = debug.getinfo(1, "S")
    local plugin_path = info.source:match("@(.*/)")
    return plugin_path or "."
end

return KoCloud
