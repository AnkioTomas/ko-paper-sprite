-- SPDX-License-Identifier: MIT
--[[--
月读首页组件（只读视图，不在组件里玩）：
  attic     阁楼：当前阁楼画面（季节/夜晚、在家/出门、装饰、访客）+ 一行近况；点按打开阁楼
  postcards 明信片：「最近列表」或「迷你墙」两种模式（组件设置里切换）；点某张打开那张，点空白打开明信片墙
  cabinet   纪念物柜：已收集特产图标 + 数量（n/总数）；点按打开特产柜
尺寸档位 小 / 中 / 大 在组件设置里选，决定默认高度与行数。
图片走 ui/compose 的合成缓存。明信片和纪念物柜仍在绘制前比对签名。
阁楼不在绘制里结算：60 秒查一次，变了才重建。月读主题不可用时回落朴素样式。
--]]
--- 去边框去底色：拷一份主题样式，border / bg / shadow 全关（靠留白 / 细分隔线区分，底色关掉好融入月读首页背景）
local function noBorder(style)
    if type(style) ~= "table" then return style end
    local c = {} for kk, vv in pairs(style) do c[kk] = vv end
    c.border, c.bg, c.shadow = 0, nil, 0
    return c
end

local Data = require("papersprite.ui.widget_data")
local Compose = require("papersprite.ui.compose")

local tr = require("papersprite.l10n")

local M = {}

local function host() return require("papersprite.host.moon").new() end

local function setting(key, default)
    local ok, v = pcall(function() return host():getSetting(key, default) end)
    if ok and v ~= nil then return v end
    return default
end
local function setSetting(key, v) pcall(function() host():setSetting(key, v) end) end

function M.size(kind) local v = setting("w_" .. kind .. "_size", "medium") return Data.LIST_ROWS[v] and v or "medium" end
function M.mode() local v = setting("w_postcards_mode", "list") return (v == "grid") and "grid" or "list" end

--- 打开阁楼并跳到某页
function M.open(page, arg)
    local g = require("papersprite.game").new(host()):show()
    if page and page ~= "attic" then
        if page == "wall" then g.wall_page = 1 end
        g:go(page, arg)
    end
    return g
end

local function read()
    local h = host()
    local raw, dbg = nil, false
    pcall(function() raw = h:loadState() end)
    pcall(function() dbg = h:getSetting("debug_fast", false) end)
    local now = os.time()
    return Data.view(raw, now, dbg), now, dbg
end

--- 主题工具；拿不到主题时 T 为 nil
local function theme()
    local ok, T = pcall(function()
        local Theme = require("ui.themes")
        return { Theme = Theme, t = Theme.current(), Box = require("ui.themes.widgets.box"), Text = require("ui.themes.widgets.text") }
    end)
    return ok and T or nil
end

local function px(T, n) if T then return T.Theme.px(n) end return n end

--- 一行文字（主题 / 朴素）
local function line(T, role, text, width, tone)
    if T then
        local color = tone == "muted" and T.t.color.muted or tone == "faint" and T.t.color.faint or nil
        return T.Text.line(role, text, { width = width, color = color })
    end
    local Font = require("ui/font")
    local TextWidget = require("ui/widget/textwidget")
    local size = role == "title" and 20 or role == "caption" and 14 or 17
    return TextWidget:new{ text = text, face = Font:getFace("cfont", size), bold = role == "title", max_width = width }
end

local function lineH(T, role)
    local ok, h = pcall(function() return line(T, role, "阿", 100):getSize().h end)
    return ok and h or 24
end

--- 卡片外框；内容贴左上（Box 默认居中）
local function card(T, w, h, child)
    local Geom = require("ui/geometry")
    local OverlapGroup = require("ui/widget/overlapgroup")
    local pad = T and px(T, T.t.space.md) or 10
    local bd = T and px(T, (T.t.card and T.t.card.border) or 1) or 1
    child = OverlapGroup:new{ dimen = Geom:new{ w = math.max(1, w - pad * 2 - bd * 2), h = math.max(1, h - pad * 2 - bd * 2) }, child }
    if T then
        local ok, b = pcall(function() return T.Box:new{ style = noBorder(T.t.card), width = w, height = h, padding = px(T, T.t.space.md), child } end)
        if ok then return b end
    end
    local FrameContainer = require("ui/widget/container/framecontainer")
    return FrameContainer:new{ width = w, height = h, bordersize = 0, radius = 4, padding = 10, child }
end

local function padOf(T) return T and px(T, T.t.space.md) or 10 end
local function gapOf(T) return T and px(T, T.t.space.sm) or 6 end
local function borderOf(T) return T and px(T, (T.t.card and T.t.card.border) or 1) or 1 end

--- 组件标题行：左标题（title 字号），右灰色小字（数量 / 状态），同月读自带组件「书架 1 … 更多 ›」的排法
local function header(T, title, meta, inner, right)
    local Geom = require("ui/geometry")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local LeftContainer = require("ui/widget/container/leftcontainer")
    local RightContainer = require("ui/widget/container/rightcontainer")
    local r = right or (meta and meta ~= "" and line(T, "caption", meta, math.floor(inner * 0.5), "muted"))
    local rw = r and r:getSize().w or 0
    local hh = math.max(lineH(T, "title"), r and r:getSize().h or 0)
    local g = HorizontalGroup:new{ align = "center",
        LeftContainer:new{ dimen = Geom:new{ w = inner - rw, h = hh }, line(T, "title", title, inner - rw) } }
    if r then g[#g + 1] = RightContainer:new{ dimen = Geom:new{ w = rw, h = hh }, r } end
    return g, hh
end
M._header = header

--- 可点区域：rects 为相对卡片左上角的 {x,y,w,h,fn}；没命中走 fallback
local function tappable(w, h, content, rects, fallback, refresh, on_swipe)
    local Geom = require("ui/geometry")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local GestureRange = require("ui/gesturerange")
    local box = InputContainer:new{ dimen = Geom:new{ x = 0, y = 0, w = w, h = h }, content }
    box.rects = rects
    box.ges_events = { TapPaperSpriteWidget = { GestureRange:new{ ges = "tap", range = function() return box.dimen end } } }
    if on_swipe then
        box.ges_events.SwipePaperSpriteWidget = { GestureRange:new{ ges = "swipe", range = function() return box.dimen end } }
        function box:onSwipePaperSpriteWidget(_, ges)
            if ges and ges.direction == "south" then on_swipe() return true end
            return false -- 左右滑照旧交给月读翻页
        end
    end
    function box:onTapPaperSpriteWidget(_, ges)
        local x, y = ges.pos.x - self.dimen.x, ges.pos.y - self.dimen.y
        for _, r in ipairs(self.rects or {}) do
            if x >= r[1] and x < r[1] + r[3] and y >= r[2] and y < r[2] + r[4] then r[5]() return true end
        end
        fallback()
        return true
    end
    local paintTo = box.paintTo
    function box:paintTo(bb, x, y)
        if refresh then
            local ok, new = pcall(refresh)
            if ok and new then self[1], self.rects = new.content, new.rects end
        end
        return paintTo(self, bb, x, y)
    end
    return box
end

--- 签名变了才重建：返回 refresh 闭包。build(prev) 算出签名等于 prev 时直接返回 nil，不建控件树。
local function watcher(build, sig0)
    local cur = sig0
    return function()
        local content, rects, sig = build(cur)
        if not content then return nil end
        cur = sig
        return { content = content, rects = rects }
    end
end

--- 阁楼结算不进 paintTo。签名 60 秒查一次，变了才换控件。
--- 首页重建会 free 旧控件，定时器必须停，否则旧闭包继续结算。
local ATTIC_REFRESH_SEC = 60

local function armAtticRefresh(box, refresh)
    local ok_ui, UIManager = pcall(require, "ui/uimanager")
    if not ok_ui or type(UIManager) ~= "table" or type(UIManager.scheduleIn) ~= "function" then
        return box
    end
    local function tick()
        if box._attic_dead then return end
        local ok, new = pcall(refresh)
        if ok and new then
            box[1] = new.content
            box.rects = new.rects
            pcall(function() UIManager:setDirty("all", "ui") end)
        end
        if not box._attic_dead then UIManager:scheduleIn(ATTIC_REFRESH_SEC, tick) end
    end
    local orig_free = box.free
    function box:free()
        self._attic_dead = true
        pcall(function() UIManager:unschedule(tick) end)
        if orig_free then return orig_free(self) end
    end
    UIManager:scheduleIn(ATTIC_REFRESH_SEC, tick)
    return box
end

------------------------------------------------------------------ 阁楼
local function atticHeights(T, w)
    local inner = w - padOf(T) * 2 - borderOf(T) * 2
    local text = lineH(T, "body") + lineH(T, "caption") + gapOf(T)
    local size = M.size("attic")
    local head = lineH(T, "title") + gapOf(T)
    if size == "small" then
        local t3 = lineH(T, "caption") * 2 + lineH(T, "body") + px(T, 4)
        return math.max(math.floor(inner * 0.22), t3) + padOf(T) * 2 + borderOf(T) * 2, "row"
    end
    local img = math.floor(inner * (size == "large" and 0.5 or 0.42))
    return head + img + gapOf(T) + text + padOf(T) * 2 + borderOf(T) * 2, "col"
end

function M.atticBuild(w, h)
    local T = theme()
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local function build(prev)
        local s, now, dbg = read()
        local d = Data.attic(s, now, dbg)
        local sig = Data.sig(d) .. w .. "x" .. h .. M.size("attic")
        if sig == prev then return nil end
        local inner_w = w - padOf(T) * 2 - borderOf(T) * 2
        local inner_h = h - padOf(T) * 2 - borderOf(T) * 2
        local _, layout = atticHeights(T, w)
        local head_h = lineH(T, "title") + gapOf(T)
        local text_h = lineH(T, "body") + lineH(T, "caption") + gapOf(T)
        -- 被首页压矮、放不下「标题 + 通栏画面 + 两行字」时改成左图右字
        if layout == "col" and inner_h - head_h - text_h - gapOf(T) < inner_w * 0.25 then layout = "row" end
        local body
        if layout == "row" then
            local ih = inner_h
            local iw = math.min(math.floor(inner_w * 0.5), ih * 2)
            local tw = math.max(1, inner_w - iw - gapOf(T))
            body = HorizontalGroup:new{ align = "center", Compose.widget(d.scene, iw, ih),
                HorizontalSpan:new{ width = gapOf(T) },
                VerticalGroup:new{ align = "left", line(T, "caption", tr("阿页的阁楼"), tw, "muted"), VerticalSpan:new{ width = px(T, 2) },
                    line(T, "body", d.line, tw), VerticalSpan:new{ width = px(T, 2) }, line(T, "caption", d.sub, tw, "faint") } }
        else
            local text = lineH(T, "body") + lineH(T, "caption") + gapOf(T)
            local ih = math.max(1, inner_h - text - gapOf(T))
            ih = math.max(1, ih - head_h)
            body = VerticalGroup:new{ align = "left", (header(T, tr("阿页的阁楼"), nil, inner_w)), VerticalSpan:new{ width = gapOf(T) },
                Compose.widget(d.scene, inner_w, ih), VerticalSpan:new{ width = gapOf(T) },
                line(T, "body", d.line, inner_w), line(T, "caption", d.sub, inner_w, "faint") }
        end
        return card(T, w, h, body), {}, sig
    end
    local content, rects, sig = build()
    return armAtticRefresh(tappable(w, h, content, rects, function() M.open("attic") end), watcher(build, sig))
end

------------------------------------------------------------------ 明信片
local GRID_COLS = 4
M.cards_page = 1

--- 列表一行：地点 · 天气 / 短句 / 日期 三行，缩略图同高（2:1）
local function listRowH(T) return lineH(T, "body") + lineH(T, "caption") * 2 end

--- 标题行右侧的翻页条（月读 Pager，失败退回文字）
local function pagerWidget(T, width, page, pages, prev, next)
    if T then
        local ok, p = pcall(function()
            return require("ui.themes.widgets.pager").widget{ width = width, page = page, pages = pages, on_prev = prev, on_next = next }
        end)
        if ok and p then return p, true end
    end
    return line(T, "body", "‹  " .. page .. " / " .. pages .. "  ›", width, "muted"), false
end

local function headH(T)
    local ok, h = pcall(function() return pagerWidget(T, 300, 1, 2, function() end, function() end):getSize().h end)
    return math.max(lineH(T, "title"), ok and h or 0)
end

local function cardsHeights(T, w)
    local inner = w - padOf(T) * 2 - borderOf(T) * 2
    local size = M.size("postcards")
    local head = headH(T) + gapOf(T)
    if M.mode() == "grid" then
        local cw = math.floor((inner - gapOf(T) * (GRID_COLS - 1)) / GRID_COLS)
        local rows = Data.GRID_ROWS[size]
        return head + rows * math.floor(cw / 2) + (rows - 1) * gapOf(T) + padOf(T) * 2 + borderOf(T) * 2
    end
    local rows = Data.LIST_ROWS[size]
    local rh = listRowH(T)
    return head + rows * rh + (rows - 1) * gapOf(T) + padOf(T) * 2 + borderOf(T) * 2
end

function M.postcardsBuild(w, h)
    local T = theme()
    local Geom = require("ui/geometry")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local WidgetContainer = require("ui/widget/container/widgetcontainer")
    local function build(prev)
        local s = read()
        local size, mode = M.size("postcards"), M.mode()
        local pad, gap, bd = padOf(T), gapOf(T), borderOf(T)
        local inner = w - pad * 2 - bd * 2
        local hh = headH(T)
        local avail = h - pad * 2 - bd * 2 - hh - gap
        local rh = listRowH(T)
        local cw = math.floor((inner - gap * (GRID_COLS - 1)) / GRID_COLS)
        local ch = math.floor(cw / 2)
        local unit = mode == "grid" and ch or rh
        local rows = math.max(1, math.min(mode == "grid" and Data.GRID_ROWS[size] or Data.LIST_ROWS[size],
            math.floor((avail + gap + math.floor(pad * 0.6)) / (unit + gap))))
        local n = mode == "grid" and GRID_COLS * rows or rows
        local d = Data.postcards(s, n, M.cards_page)
        M.cards_page = d.page
        local sig = Data.sig({ d.total, d.new, d.page, size, mode, w, h, (function()
            local ks = {} for _, c in ipairs(d.cards) do ks[#ks + 1] = c.index .. (c.new and "n" or "") end return ks end)() })
        if sig == prev then return nil end
        local head = tr("明信片")
        local meta = (d.total == 0) and tr("还没有") or (d.new > 0 and tr("%d 张 · 新 %d", d.total, d.new) or tr("%d 张", d.total))
        local rects = {}
        local headRow
        if d.pages > 1 then
            local UIManager = require("ui/uimanager")
            local pw = math.floor(inner * 0.45)
            local function turn(dp) return function()
                M.cards_page = math.max(1, math.min(d.pages, d.page + dp))
                UIManager:setDirty("all", "ui")
            end end
            local pager, own = pagerWidget(T, pw, d.page, d.pages, turn(-1), turn(1))
            headRow = require("ui/widget/horizontalgroup"):new{ align = "center", line(T, "title", head, math.floor(inner * 0.25)),
                require("ui/widget/horizontalspan"):new{ width = gapOf(T) },
                line(T, "caption", meta, inner - pw - math.floor(inner * 0.25) - gapOf(T), "muted"), pager }
            if not own then -- 文字兜底：自己按左右半边分翻页（月读 Pager 的按钮自带回调，不能再算一次）
                rects[#rects + 1] = { pad + bd + inner - pw, pad + bd, math.floor(pw / 2), hh, turn(-1) }
                rects[#rects + 1] = { pad + bd + inner - math.floor(pw / 2), pad + bd, math.floor(pw / 2), hh, turn(1) }
            else -- 标题行其余位置点了不跳页
                rects[#rects + 1] = { pad + bd + inner - pw, pad + bd, pw, hh, function() end }
            end
        else
            headRow = (header(T, head, meta, inner))
        end
        local col = VerticalGroup:new{ align = "left", require("ui/widget/container/leftcontainer"):new{ dimen = Geom:new{ w = inner, h = hh }, headRow }, VerticalSpan:new{ width = gap } }
        local y0 = pad + bd + hh + gap
        local function open(i) return function() M.open("card", i) end end
        if d.total == 0 then
            local CenterContainer = require("ui/widget/container/centercontainer")
            col[#col + 1] = CenterContainer:new{ dimen = Geom:new{ w = inner, h = math.max(lineH(T, "body") * 2, avail - gap) },
                VerticalGroup:new{ align = "center", line(T, "body", tr("墙上还空着"), inner), line(T, "caption", tr("阿页旅行时会寄明信片回来"), inner, "faint") } }
            return card(T, w, h, col), rects, sig
        end
        if mode == "grid" then
            for r = 1, rows do
                local row = HorizontalGroup:new{ align = "top" }
                for c = 1, GRID_COLS do
                    local k = (r - 1) * GRID_COLS + c
                    local pc = d.cards[k]
                    if c > 1 then row[#row + 1] = HorizontalSpan:new{ width = gap } end
                    if pc then
                        local cell = Compose.widget(pc.scene, cw, ch)
                        if pc.new then
                            local OverlapGroup = require("ui/widget/overlapgroup")
                            local FrameContainer = require("ui/widget/container/framecontainer")
                            local Blitbuffer = require("ffi/blitbuffer")
                            cell = OverlapGroup:new{ dimen = Geom:new{ w = cw, h = ch }, cell,
                                FrameContainer:new{ bordersize = 0, padding = 2, margin = 0, background = Blitbuffer.COLOR_WHITE,
                                    line(T, "caption", tr("新"), cw) } }
                        end
                        row[#row + 1] = cell
                        rects[#rects + 1] = { pad + bd + (c - 1) * (cw + gap), y0 + (r - 1) * (ch + gap), cw, ch, open(pc.index) }
                    else
                        row[#row + 1] = WidgetContainer:new{ dimen = Geom:new{ w = cw, h = ch } }
                    end
                end
                if r > 1 then col[#col + 1] = VerticalSpan:new{ width = gap } end
                col[#col + 1] = row
            end
        else
            local tw2 = rh * 2
            local tw = math.max(1, inner - tw2 - gap)
            for k = 1, rows do
                local pc = d.cards[k]
                if k > 1 then col[#col + 1] = VerticalSpan:new{ width = gap } end
                if pc then
                    col[#col + 1] = HorizontalGroup:new{ align = "center", Compose.widget(pc.scene, tw2, rh), HorizontalSpan:new{ width = gap },
                        VerticalGroup:new{ align = "left",
                            line(T, "body", (pc.new and tr("新 · ") or "") .. pc.place .. " · " .. pc.weather, tw),
                            line(T, "caption", pc.line, tw, "muted"),
                            line(T, "caption", pc.date .. " " .. pc.time, tw, "faint") } }
                    rects[#rects + 1] = { pad + bd, y0 + (k - 1) * (rh + gap), inner, rh, open(pc.index) }
                else
                    col[#col + 1] = WidgetContainer:new{ dimen = Geom:new{ w = inner, h = rh } }
                end
            end
        end
        return card(T, w, h, col), rects, sig
    end
    local content, rects, sig = build()
    return tappable(w, h, content, rects, function() M.open("wall") end, watcher(build, sig))
end

------------------------------------------------------------------ 纪念物柜
local function cabMetrics(T, w)
    local inner = w - padOf(T) * 2 - borderOf(T) * 2
    local cell = px(T, 64)
    local cols = math.max(3, math.floor((inner + gapOf(T)) / (cell + gapOf(T))))
    cell = math.floor((inner - gapOf(T) * (cols - 1)) / cols)
    local cap = lineH(T, "caption")
    return inner, cols, cell, cap
end

local function cabHeights(T, w)
    local _, _, cell, cap = cabMetrics(T, w)
    local rows = Data.CAB_ROWS[M.size("cabinet")]
    return lineH(T, "title") + gapOf(T) + rows * (cell + cap) + (rows - 1) * gapOf(T) + padOf(T) * 2 + borderOf(T) * 2
end

function M.cabinetBuild(w, h)
    local T = theme()
    local Geom = require("ui/geometry")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local WidgetContainer = require("ui/widget/container/widgetcontainer")
    local function build(prev)
        local s = read()
        local d = Data.cabinet(s)
        local size = M.size("cabinet")
        local inner, cols, cell, cap = cabMetrics(T, w)
        local avail = h - padOf(T) * 2 - borderOf(T) * 2 - lineH(T, "title") - gapOf(T)
        local rows = math.max(1, math.min(Data.CAB_ROWS[size], math.floor((avail + gapOf(T) + math.floor(padOf(T) * 0.6)) / (cell + cap + gapOf(T)))))
        -- 被压缩到一行都放不下时，缩小格子
        if cell + cap > avail + padOf(T) * 0.6 then
            cell = math.max(16, math.floor(avail + padOf(T) * 0.6 - cap))
            cols = math.max(3, math.floor((inner + gapOf(T)) / (cell + gapOf(T))))
        end
        local sig = Data.sig({ d, size, w, h })
        if sig == prev then return nil end
        local col = VerticalGroup:new{ align = "left", (header(T, tr("纪念物柜"), tr("收集 %d / %d", d.have, d.total), inner)), VerticalSpan:new{ width = gapOf(T) } }
        if d.have == 0 then
            col[#col + 1] = CenterContainer:new{ dimen = Geom:new{ w = inner, h = math.max(lineH(T, "body") * 2, avail) },
                VerticalGroup:new{ align = "center", line(T, "body", tr("柜子还空着"), inner), line(T, "caption", tr("阿页每趟旅行回来都会带一件"), inner, "faint") } }
        end
        local show = rows * cols
        local more = d.have > show
        for r = 1, rows do
            if (r - 1) * cols >= math.min(d.have, show) then break end
            local row = HorizontalGroup:new{ align = "top" }
            for c = 1, cols do
                local k = (r - 1) * cols + c
                local it = d.items[k]
                if c > 1 then row[#row + 1] = HorizontalSpan:new{ width = gapOf(T) } end
                if it then
                    local label = (more and k == show) and ("+" .. (d.have - show + 1)) or ("×" .. it.count)
                    row[#row + 1] = VerticalGroup:new{ align = "center",
                        Compose.icon(it.icon, math.max(1, cell - px(T, 8))),
                        CenterContainer:new{ dimen = Geom:new{ w = cell, h = cap }, line(T, "caption", label, cell, "faint") } }
                else
                    row[#row + 1] = WidgetContainer:new{ dimen = Geom:new{ w = cell, h = cell + cap } }
                end
            end
            if r > 1 then col[#col + 1] = VerticalSpan:new{ width = gapOf(T) } end
            col[#col + 1] = row
        end
        return card(T, w, h, col), {}, sig
    end
    local content, rects, sig = build()
    return tappable(w, h, content, rects, function() M.open("cabinet") end, watcher(build, sig))
end

------------------------------------------------------------------ 设置
--- 编辑态设置：尺寸档位（明信片另有显示模式）
function M.settings(kind, desktop)
    local function refresh() pcall(function() desktop:onEvent("home_refresh") end) end
    local cur = M.size(kind)
    local items = { { buttons = {} } }
    for _, sz in ipairs(Data.SIZES) do
        table.insert(items[1].buttons, { text = (cur == sz and "✓ " or "") .. Data.SIZE_NAMES[sz],
            callback = function() setSetting("w_" .. kind .. "_size", sz) refresh() end })
    end
    if kind == "postcards" then
        local m = M.mode()
        items[2] = { buttons = {
            { text = (m == "list" and "✓ " or "") .. tr("最近列表"), callback = function() setSetting("w_postcards_mode", "list") refresh() end },
            { text = (m == "grid" and "✓ " or "") .. tr("迷你墙"), callback = function() setSetting("w_postcards_mode", "grid") refresh() end },
        } }
    end
    local title = ({ attic = tr("阁楼"), postcards = tr("明信片"), cabinet = tr("纪念物柜") })[kind]
    require("ui.themes.widgets.sheet"):new{ title = title, items = items }:show()
end

------------------------------------------------------------------ 阿页的下拉面板内容
--- KOReader 顶部菜单「阿页」Tab（ui/komenu）里的内容：通栏阁楼画面 + 近况一行 + 灵感小字；整块点按 on_tap
function M.panelContent(w, on_tap)
    local T = theme()
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local s, now, dbg = read()
    local d = Data.attic(s, now, dbg)
    local pad, gap, bd = padOf(T), gapOf(T), borderOf(T)
    local inner_w = w - pad * 2 - bd * 2
    local ih = math.floor(inner_w * 0.42)
    local h = ih + gap + lineH(T, "body") + lineH(T, "caption") + pad * 2 + bd * 2
    local body = VerticalGroup:new{ align = "left", Compose.widget(d.scene, inner_w, ih), VerticalSpan:new{ width = gap },
        line(T, "body", d.line, inner_w), line(T, "caption", d.sub, inner_w, "faint") }
    return tappable(w, h, card(T, w, h, body), {}, on_tap)
end

M.heights = { attic = function(w) return (atticHeights(theme(), w)) end, postcards = function(w) return cardsHeights(theme(), w) end,
    cabinet = function(w) return cabHeights(theme(), w) end }

return M
