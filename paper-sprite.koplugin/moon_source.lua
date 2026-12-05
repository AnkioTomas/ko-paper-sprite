-- SPDX-License-Identifier: MIT
--[[--
月读扩展描述：不是书源。首页组件（近况、阁楼、明信片、纪念物柜），外加锁屏背景「阿页的明信片」。
组件都是只读视图，点按全屏打开阁楼对应的页面。尺寸 / 模式在首页编辑态的组件设置里选。
category =「游戏」：添加组件列表单独成栏（与设置页 games 分组同名）；不写会掉进「扩展」。
契约见月读 examples/moonwidget-demo.koplugin/moon_source.lua（api = 1，id = ext.<name>）。
--]]

local PLUGIN_DIR = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
if not package.path:find(PLUGIN_DIR .. "/?.lua", 1, true) then
    package.path = PLUGIN_DIR .. "/?.lua;" .. package.path
end
local _ = require("papersprite.l10n")

local ID = "ext.papersprite"

-- 首页出现后稍等再查更新，不和首屏渲染抢网络；update.autoCheck 自己保证每进程一次、24h 一次
local function scheduleUpdateCheck()
    require("ui/uimanager"):scheduleIn(5, function() pcall(require("papersprite.update").autoCheck) end)
end

local function host() return require("papersprite.host.moon").new() end
local function openGame() require("papersprite.game").new(host()):show() end
local function loadSave() return host():loadState() end

local widget = {
    id = "home", -- 月读补成 ext.papersprite.home
    title = _("阿页"),
    icon = "bookmark",
    category = _("游戏"),
    hint = _("近况卡片，点开阁楼"),
    heightRange = function()
        local ok, Card = pcall(require, "papersprite.ui.moon_card")
        return { height = ok and Card.height() or 110 }
    end,
    build = function(_ctx, w, h)
        scheduleUpdateCheck()
        local ok, card = pcall(function() return require("papersprite.ui.moon_card").build(w, h, loadSave, openGame) end)
        if ok and card then return card end
        require("logger").err("papersprite home build", card)
        local Button = require("ui/widget/button")
        local CenterContainer = require("ui/widget/container/centercontainer")
        local Geom = require("ui/geometry")
        return CenterContainer:new{
            dimen = Geom:new{ w = w, h = h },
            Button:new{ text = _("阿页的阁楼"), width = math.floor(w * 0.8), callback = openGame },
        }
    end,
}

--- 只读图片组件：出错时退回一个打开阁楼的按钮
local function fallback(w, h, text, page)
    local Button = require("ui/widget/button")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Geom = require("ui/geometry")
    return CenterContainer:new{
        dimen = Geom:new{ w = w, h = h },
        Button:new{ text = text, width = math.floor(w * 0.8), callback = function()
            pcall(function() require("papersprite.ui.moon_widgets").open(page) end)
        end },
    }
end

local DEFAULT_H = { attic = 360, postcards = 300, cabinet = 240 }

local function imageWidget(kind, title, icon, hint, builder, page)
    return {
        id = kind,
        title = _(title),
        icon = icon,
        category = _("游戏"),
        hint = _(hint),
        heightRange = function(_ctx, opts)
            local ok, h = pcall(function() return require("papersprite.ui.moon_widgets").heights[kind]((opts and opts.width) or 1000) end)
            return { height = ok and h or DEFAULT_H[kind] }
        end,
        build = function(_ctx, w, h)
            scheduleUpdateCheck()
            local ok, wdg = pcall(function() return require("papersprite.ui.moon_widgets")[builder](w, h) end)
            if ok and wdg then return wdg end
            require("logger").err("papersprite widget build", builder, wdg)
            return fallback(w, h, _(title), page)
        end,
        settings = function(desktop, _id)
            pcall(function() require("papersprite.ui.moon_widgets").settings(kind, desktop) end)
        end,
    }
end

-- 不要用 for _, x：Lua 5.1 会盖住本文件的翻译函数 _()。
local function cornerOptions()
    local P = require("papersprite.ui.read_prefs")
    local options = {}
    for i, value in ipairs({ "sw", "se", "nw", "ne" }) do
        options[#options + 1] = { value = value, text = _(P.CORNER_NAME[value]) }
    end
    return options
end

-- 月读数值调节框：伴读大小，百分比，100% 为默认。
local function chooseCompanionSize(on_select)
    local P = require("papersprite.ui.read_prefs")
    local selected = P.size()
    require("ui.themes.widgets.spin"):new{
        title = _("伴读大小"),
        fields = { {
            value = selected, min = P.SIZE_MIN, max = P.SIZE_MAX, step = P.SIZE_STEP,
            format = function(v) return v .. "%" end,
        } },
        callback = function(value)
            if value == nil or value == selected then return end
            on_select(value)
        end,
    }:show()
end

-- 设置页里的大小预览：按阅读页同样的比例画一张阿页。
local function sizePreview(iw)
    local P = require("papersprite.ui.read_prefs")
    local Screen = require("device").screen
    local h = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * P.sizeScale())
    h = math.max(1, math.min(h, iw - 16))
    local pad = 8
    local CenterContainer = require("ui/widget/container/centercontainer")
    local ImageWidget = require("ui/widget/imagewidget")
    local Geom = require("ui/geometry")
    local file = require("papersprite.host.interface").pluginDir() .. "/assets/sprite/chair_read.png"
    return CenterContainer:new{
        dimen = Geom:new{ w = iw, h = h + pad * 2 },
        ImageWidget:new{ file = file, width = h, height = h, scale_factor = 0, alpha = true },
    }
end

-- 月读单选列表（带 radio），用于设置页和快捷面板。
local function chooseCompanionSetting(title, options, selected, on_select)
    require("ui.themes.widgets.list"):new{
        title = title,
        items = options,
        current = selected,
        centered = true,
        on_select = function(value)
            if value == nil or value == selected then return end
            on_select(value)
        end,
    }:show()
end

-- 月读数值调节框，0–100%，步进 5。
local function chooseCompanionFade(on_select)
    local P = require("papersprite.ui.read_prefs")
    local selected = P.fade()
    require("ui.themes.widgets.spin"):new{
        title = _("伴读透明度"),
        fields = { {
            value = selected, min = 0, max = 100, step = 5,
            format = function(v) return v .. "%" end,
        } },
        callback = function(value)
            if value == nil or value == selected then return end
            on_select(value)
        end,
    }:show()
end

-- 月读设置「游戏」组 → 三级页：自动 / 手动检查更新。
local function settingEntries(desktop)
    local Update = require("papersprite.update")
    local Row = require("ui.themes.widgets.row")
    local title = string.format("%s（%s）", _("阿页的阁楼"), Update.version())
    return { {
        group = "games",
        order = 30,
        id = "main",
        icon = "bookmark",
        title = title,
        page = {
            title = title,
            sections = function()
                return { { title = _("显示"), rows = {
                    function(iw)
                        local K = require("papersprite.ui.komenu")
                        local on = K.enabled()
                        return Row.widget({
                            width = iw, chevron = false, kind = "toggle", icon = "bookmark",
                            title = _("在顶部菜单显示"),
                            subtitle = _("KOReader 顶部菜单里的「阿页」页签"),
                            status = on and _("开") or _("关"), status_on = on,
                            callback = function()
                                K.setEnabled(not on)
                                desktop:updateView()
                            end,
                        })
                    end,
                } }, { title = _("生活"), rows = {
                    function(iw)
                        local P = require("papersprite.ui.read_prefs")
                        local on = P.autopilot()
                        return Row.widget({
                            width = iw, chevron = false, kind = "toggle", icon = "auto_mode",
                            title = _("托管模式"),
                            subtitle = _("有灵感时，阿页会自己买东西，也会自己出门旅行。两次出门至少隔 1 小时，每天最多 3 次。"),
                            status = on and _("开") or _("关"), status_on = on,
                            callback = function()
                                P.toggleAutopilot()
                                desktop:updateView()
                            end,
                        })
                    end,
                } }, { title = _("阅读"), rows = {
                    function(iw)
                        local P = require("papersprite.ui.read_prefs")
                        local on = P.disturb()
                        return Row.widget({
                            width = iw, chevron = false, kind = "toggle", icon = "mail",
                            title = _("允许打扰"),
                            subtitle = _("出门、回家、来客和明信片会叠在这一页上"),
                            status = on and _("开") or _("关"), status_on = on,
                            callback = function()
                                P.toggleDisturb()
                                desktop:updateView()
                            end,
                        })
                    end,
                    function(iw)
                        local P = require("papersprite.ui.read_prefs")
                        local on = P.companion()
                        return Row.widget({
                            width = iw, chevron = false, kind = "toggle", icon = "menu_book",
                            title = _("伴读"),
                            subtitle = _("阿页坐在角落里一起翻页"),
                            status = on and _("开") or _("关"), status_on = on,
                            callback = function()
                                P.toggleCompanion()
                                desktop:updateView()
                            end,
                        })
                    end,
                    function(iw)
                        local P = require("papersprite.ui.read_prefs")
                        local on = P.static()
                        return Row.widget({
                            width = iw, chevron = false, kind = "toggle", icon = "chair",
                            title = _("静态伴读"),
                            subtitle = _("只坐在椅子上看书，翻页时不抬手"),
                            status = on and _("开") or _("关"), status_on = on,
                            callback = function()
                                P.toggleStatic()
                                desktop:updateView()
                            end,
                        })
                    end,
                    function(iw)
                        local P = require("papersprite.ui.read_prefs")
                        return Row.choice({
                            width = iw, icon = "picture_in_picture",
                            title = _("伴读位置"),
                            subtitle = _("选择阿页显示的位置"),
                            items = cornerOptions(), current = P.corner(),
                            on_select = function(value)
                                P.setCorner(value)
                                desktop:updateView()
                            end,
                        })
                    end,
                    function(iw)
                        local P = require("papersprite.ui.read_prefs")
                        return Row.widget({
                            width = iw, kind = "nav", icon = "photo_size_select_large",
                            title = _("伴读大小"),
                            subtitle = _("用数值调节框调整百分比，100% 为默认大小"),
                            status = P.sizeName(), status_on = true,
                            callback = function()
                                chooseCompanionSize(function(value)
                                    P.setSize(value)
                                    desktop:updateView()
                                end)
                            end,
                        })
                    end,
                    function(iw) return sizePreview(iw) end,
                    function(iw)
                        local P = require("papersprite.ui.read_prefs")
                        return Row.widget({
                            width = iw, kind = "nav", icon = "opacity",
                            title = _("伴读透明度"),
                            subtitle = _("用数值调节框调整，数值越低越实"),
                            status = P.fadeName(), status_on = true,
                            callback = function()
                                chooseCompanionFade(function(value)
                                    P.setFade(value)
                                    desktop:updateView()
                                end)
                            end,
                        })
                    end,
                } }, { title = _("更新"), rows = {
                    function(iw)
                        local on = Update.autoEnabled()
                        return Row.widget({
                            width = iw, chevron = false, kind = "toggle", icon = "update",
                            title = _("自动检查更新"),
                            subtitle = _("每天最多一次，有新版本时提示"),
                            status = on and _("开") or _("关"), status_on = on,
                            callback = function()
                                Update.setAuto(not on)
                                desktop:updateView()
                            end,
                        })
                    end,
                    function(iw)
                        return Row.widget({
                            width = iw, chevron = false, kind = "action", icon = "system_update",
                            title = _("检查更新"),
                            status = Update.version(), status_on = true,
                            callback = function() Update.manualCheck() end,
                        })
                    end,
                } } }
            end,
        },
    } }
end

return {
    api = 1,
    id = ID,
    provides = { source = false,
    -- 顶部下拉快捷面板：月读只开放「动作开关」挂点（title / icon / run），不能放自定义画面，
    -- 所以这里放一个「阿页」开关，点一下全屏打开阁楼（画面在首页「阁楼」组件里看）。
    features = { setting = { entries = settingEntries }, lockscreen = "papersprite.ui.lock_card", panel = { actions = function()
        local P = require("papersprite.ui.read_prefs")
        return { {
            id = "attic", scope = "desktop", title = _("阿页"), category = _("阿页"), icon = "home",
            run = function() pcall(function() require("papersprite.ui.moon_widgets").open("attic") end) end,
        }, {
            id = "disturb", scope = "reader", title = _("允许打扰"), category = _("阿页"), icon = "mail", keep_open = true,
            active = function() return P.disturb() end,
            run = function() P.toggleDisturb() end,
        }, {
            id = "companion", scope = "reader", title = _("伴读"), category = _("阿页"), icon = "menu_book", keep_open = true,
            active = function() return P.companion() end,
            label = function() return P.companion() and P.cornerName() or nil end,
            run = function() P.toggleCompanion() end,
            hold = function()
                chooseCompanionSetting(_("伴读位置"), cornerOptions(), P.corner(), P.setCorner)
            end,
        }, {
            id = "companion_size", scope = "reader", title = _("伴读大小"), category = _("阿页"), icon = "photo_size_select_large", keep_open = true,
            active = function() return P.companion() end,
            label = function() return P.sizeName() end,
            run = function()
                chooseCompanionSize(P.setSize)
            end,
        }, {
            id = "companion_fade", scope = "reader", title = _("伴读透明度"), category = _("阿页"), icon = "opacity", keep_open = true,
            active = function() return P.companion() end,
            label = function() return P.fadeName() end,
            run = function()
                chooseCompanionFade(P.setFade)
            end,
        }, {
            id = "companion_static", scope = "reader", title = _("静态伴读"), category = _("阿页"), icon = "chair", keep_open = true,
            active = function() return P.companion() and P.static() end,
            run = function() P.toggleStatic() end,
        } }
    end } },
    home_widgets = {
        widget,
        imageWidget("attic", "阿页的阁楼", "home", "当前房间画面", "atticBuild", "attic"),
        imageWidget("postcards", "阿页的明信片", "image", "最近寄到的明信片", "postcardsBuild", "wall"),
        imageWidget("cabinet", "纪念物柜", "archive", "收藏的纪念品", "cabinetBuild", "cabinet"),
    } },
}
