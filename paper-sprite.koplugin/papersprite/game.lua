-- SPDX-License-Identifier: MIT
--[[--
阁楼游戏控制器：读存档 → 按真实时间结算 →（可选）AI 文案请求 → 生成 view 交给 host 显示。
界面开着时只按「下一件有意义事件」的真实到期时刻调度一次刷新，到点结算后重排；
内容没变就不重建界面。关掉、休眠或被其他界面挡住时停计时、不重绘。
旅行结算不依赖定时器，也不用系统唤醒闹钟；唤醒或再次打开会按当前时钟一次性补算。
页面：attic 阁楼 / basket 收拾行囊 / shop 小铺 / wall 明信片墙 / card 单张 / cabinet 特产柜
      / scrapbook 地点剪贴簿 / place 地点页 / guestbook 来客簿 / guest 来客页
view.scene = { bg, overlays = { {img, x, y, h} } }：分层画面（x/y 为中心点占比，h 为高度占比）
view.icons = { 资源路径... }：一行小图标
--]]
local T = require("papersprite.l10n")
local State = require("papersprite.core.state")
local Travel = require("papersprite.core.travel")
local Album = require("papersprite.core.album")
local Story = require("papersprite.core.story")
local Pool = require("papersprite.core.pool")
local Festival = require("papersprite.core.festival")
local Quest = require("papersprite.core.quest")
local Errand = require("papersprite.core.errand")
local Achievements = require("papersprite.data.achievements")
local Items = require("papersprite.data.items")
local Postcards = require("papersprite.data.postcards")
local Vault = require("papersprite.core.vault")

local Game = {}
Game.__index = Game

local SLOT_NAME = { food = T("干粮"), charm = T("护身物"), book = T("随身小书") }

local unpack = unpack or table.unpack

-- 只比较会显示出来的字段；callback / on_close 等函数每次重建都是新的，不能算「变了」。
local function viewKey(v)
    local buf = {}
    local seen = {}
    local function emit(x)
        local typ = type(x)
        if typ == "table" then
            if seen[x] then buf[#buf + 1] = "@" return end
            seen[x] = true
            buf[#buf + 1] = "{"
            local n = #x
            for i = 1, n do
                buf[#buf + 1] = "#"
                emit(x[i])
                buf[#buf + 1] = ","
            end
            local keys = {}
            for k in pairs(x) do
                if type(k) == "string" then
                    keys[#keys + 1] = k
                elseif type(k) == "number" and (k < 1 or k > n or k % 1 ~= 0) then
                    keys[#keys + 1] = k
                end
            end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            for _, k in ipairs(keys) do
                local val = x[k]
                local vt = type(val)
                if vt ~= "function" and vt ~= "userdata" and vt ~= "thread" then
                    buf[#buf + 1] = tostring(k)
                    buf[#buf + 1] = "="
                    emit(val)
                    buf[#buf + 1] = ","
                end
            end
            buf[#buf + 1] = "}"
        elseif typ == "function" or typ == "userdata" or typ == "thread" or typ == "nil" then
            return
        else
            buf[#buf + 1] = typ == "boolean" and (x and "t" or "f") or tostring(x)
        end
    end
    emit(v)
    return table.concat(buf)
end

function Game.new(host)
    -- 同一时刻只留一个阁楼实例（菜单和月读卡片都能打开）
    if Game.current and not Game.current.closed then Game.current:close() end
    local self = setmetatable({ host = host, page = "attic", wall_page = 1, thoughts_failed = {} }, Game)
    self.debug = host:getSetting("debug_fast", false)
    self.state = State.load(host:loadState(), host:now())
    Game.current = self
    return self
end

function Game:tick(opts)
    -- 以落盘的为准（首页卡片 / AI 回调 / 其他入口可能改过）
    self.state = State.load(self.host:loadState() or self.state, self.host:now())
    local ok, Reading = pcall(require, "papersprite.core.reading")
    if ok then
        local collected, err = pcall(Reading.collect, self.state, opts)
        if not collected then require("logger").err("papersprite reading collect:", err) end
    else
        require("logger").err("papersprite reading module:", Reading)
    end
    local ev = Travel.settle(self.state, self.host:now(), self.debug)
    require("papersprite.core.autopilot").tick(self.state, self.host:now(), self.debug)
    local function fresh(cur)
        if self.closed or self.asleep then return end
        self.state = cur
        if self.page == "attic" then self:render() end
    end
    Story.maybeRequest(self.host, self.state, function(cur) if not self.closed then self.state = cur end end)
    Story.maybeRecap(self.host, self.state, fresh)
    Story.maybeDaily(self.host, self.state, fresh)
    Story.maybeGuest(self.host, self.state, fresh)
    Story.maybeThoughts(self.host, self.state, fresh, self.thoughts_failed)
    Pool.maybeFill(self.host, self.state, fresh)
    -- 同步段只落盘一次。maybe* 若发起异步请求，回调里会自己再存。
    self.host:saveState(self.state)
    return ev
end

function Game:_cancelTimer()
    if self.timer then self.host:unschedule(self.timer) self.timer = nil end
end

function Game:_disarm()
    self:_cancelTimer()
    if self._peek then self.host:unschedule(self._peek) self._peek = nil end
    if self._almanac_timer then
        self.host:unschedule(self._almanac_timer)
        self._almanac_timer = nil
    end
end

--- 阁楼还开着、没在休眠、也没被其他界面挡住。
function Game:_front()
    if self.closed or self.asleep or self.hidden then return false end
    local fn = self.host.isScreenForeground
    if type(fn) == "function" then
        local ok, vis = pcall(fn, self.host)
        if ok and vis == false then return false end
    end
    return true
end

-- 被 Toast / 弹窗挡住时跳过的重绘：挡住的窗口关掉后没有事件通知，只能隔一会儿看一眼栈顶。
Game.PEEK_S = 3

function Game:_watchFront()
    if self._peek then return end
    self._peek = function()
        self._peek = nil
        if self.closed or self.asleep then return end
        if self:_front() then self:render() else self:_watchFront() end
    end
    self.host:schedule(Game.PEEK_S, self._peek)
end

function Game:setHidden(hidden)
    hidden = not not hidden
    if self.hidden == hidden then return end
    self.hidden = hidden
    if self.closed or self.asleep then return end
    if hidden then
        -- 被挡住时仍按真实事件到期结算（不丢进度），但不重建界面。
        return
    end
    -- 用户回到阁楼：按当前时钟补算后再画。
    self._overdue_at = nil
    local ok, err = pcall(function() self:tick() end)
    if not ok then pcall(function() require("logger").err("papersprite reveal tick:", err) end) end
    if self.closed or self.asleep then return end
    self:render(true)
end

function Game:onSuspend()
    if self.closed then return end
    self.asleep = true
    self:_disarm()
end

function Game:onResume()
    if self.closed then return end
    self.asleep = false
    self._overdue_at = nil
    local ok, err = pcall(function() self:tick() end)
    if not ok then pcall(function() require("logger").err("papersprite resume tick:", err) end) end
    if self.closed or self.asleep then return end
    self:render(self:_front())
end

function Game:show()
    self.asleep = false
    self.hidden = false
    self._view_key = nil
    self._overdue_at = nil
    local ok, err = pcall(function() self:tick({ moon = true }) end)
    if not ok then pcall(function() require("logger").err("papersprite show tick:", err) end) end
    self:render(true)
    self:_almanac()
    return self
end

--- 界面出来后再取一次今天的节日 / 节气（一天一次，失败静默）；先让界面上屏，网络慢也不挡着
function Game:_almanac()
    if type(self.host.almanac) ~= "function" or not Festival.needsFetch(self.state, self.host:now()) then return end
    if self._almanac_timer then self.host:unschedule(self._almanac_timer) self._almanac_timer = nil end
    self._almanac_timer = function()
        self._almanac_timer = nil
        if self.closed or self.asleep then return end
        local now = self.host:now()
        local cur = State.load(self.host:loadState() or self.state, now)
        if not Festival.refresh(self.host, cur, now, function(daily)
            cur = State.load(self.host:loadState() or cur, now)
            local stored = Festival.store(cur, daily, now)
            if not stored then cur.almanac_try = now end
            self.host:saveState(cur)
            if self.closed or self.asleep then return end
            self.state = cur
            -- 只有拿到可用节日数据才整页重绘，避免失败/空结果再闪一次屏。
            if stored then self:render() end
        end) then return end
        self.host:saveState(cur)
    end
    self.host:schedule(2, self._almanac_timer)
end

function Game:close()
    self.closed = true
    self:_disarm()
    self.host:closeScreen()
    -- 阁楼关掉后，阅读页角落要马上跟上在家/出门，不等下一次翻页或 45 秒定时器。
    -- 只在阅读页已经挂上伴读时才同步，避免无阅读界面时去碰另一套宿主存档。
    pcall(function()
        local Overlay = require("papersprite.ui.reader_overlay")
        if Overlay.ui then Overlay.syncFlags() end
    end)
end

function Game:_applyDue()
    if self.closed or self.asleep or self._in_apply then return end
    self._in_apply = true
    local due = Travel.nextAt(self.state)
    local ok, err = pcall(function() self:tick() end)
    if not ok then pcall(function() require("logger").err("papersprite tick:", err) end) end
    if self.closed or self.asleep then
        self._in_apply = false
        return
    end
    self:render()
    self._in_apply = false
    -- tick 已跑过仍停在同一个过期时刻：停表，避免 0/1 秒空转；交互或唤醒再试。
    local nxt = Travel.nextAt(self.state)
    if nxt and nxt <= self.host:now() and nxt == due then
        self._overdue_at = due
        self:_cancelTimer()
    end
end

function Game:_arm()
    self:_cancelTimer()
    if self.closed or self.asleep then return end
    local at = Travel.nextAt(self.state)
    if not at then
        self._overdue_at = nil
        return
    end
    local wait = at - self.host:now()
    if wait <= 0 then
        if self._overdue_at == at or self._in_apply then
            if self._in_apply then self._overdue_at = at end
            return
        end
        self._overdue_at = at
        self:_applyDue()
        return
    end
    self._overdue_at = nil
    local function fire()
        if self.timer ~= fire then return end
        self.timer = nil
        if self.closed or self.asleep then return end
        self:_applyDue()
    end
    self.timer = fire
    self.host:schedule(wait, fire)
end


local function dailyKey(now)
    return os.date("%Y-%m-%d", now) .. Story.band(os.date("*t", now).hour)
end

local function fmtDur(sec, debug)
    if debug then return T("%d 秒", sec) end
    if sec >= 3600 then return T("%d 小时", math.floor(sec / 3600)) end
    return T("%d 分钟", math.max(1, math.floor(sec / 60)))
end

function Game:go(page, arg)
    -- 进明信片墙时记下「上次看到哪」，这一趟翻页 / 切视图 / 看单张回来，「新」角标都还在
    if page == "wall" and self.page ~= "wall" and self.page ~= "card" then self._wall_seen0 = self.state.wall_seen or 0 end
    -- 进读书墙先按名册指纹对账再渲染；指纹没变时只拉轻量名册，不取封面和摘录。
    if page == "bookwall" then
        local ok, Reading = pcall(require, "papersprite.core.reading")
        if ok then
            local collected, err = pcall(Reading.collect, self.state, { moon = true })
            if not collected then require("logger").err("papersprite reading collect:", err) end
            self.host:saveState(self.state)
        end
    end
    self.page, self.arg = page, arg
    self.hidden = false
    self:render(true)
end

local VISITOR_POS = { -- 访客在阁楼图里的位置（中心占比 x, y, 高）；书桌面约 y=.55，地板约 y=.85
    inkbug = { 0.34, 0.51, 0.08 }, clip_snail = { 0.55, 0.88, 0.10 },
    lampfly = { 0.62, 0.30, 0.12 }, stamp_turtle = { 0.62, 0.86, 0.16 },
    eraser_rabbit = { 0.52, 0.85, 0.14 }, pin_hedgehog = { 0.68, 0.88, 0.12 },
    page_fish = { 0.55, 0.22, 0.14 }, ink_octopus = { 0.33, 0.50, 0.10 },
    tape_caterpillar = { 0.58, 0.90, 0.10 }, shaving_bird = { 0.50, 0.18, 0.12 },
    staple_crab = { 0.62, 0.90, 0.10 }, seal_bear = { 0.60, 0.84, 0.20 },
}
--- 阁楼里摆特产的 4 个位置（右墙矮架：架顶两处 + 中层两格）
Game.DECOR_POS = { { 0.83, 0.50, 0.11 }, { 0.93, 0.50, 0.11 }, { 0.85, 0.69, 0.09 }, { 0.94, 0.69, 0.09 } }
Game.DECOR_MAX = #Game.DECOR_POS
Game.FEST_POS = { 0.29, 0.80, 0.16 } -- 节日应景小物摆在左边

--- 阁楼：季节 × 时段 × 天气（窗外）；缺图时回落到更粗的旧名
Game.ATTIC_WEATHERS = { "clear", "drizzle", "snow", "mist" }

function Game.atticSeason(t)
    local m = os.date("*t", t).month
    if m >= 3 and m <= 5 then return "spring" end
    if m >= 6 and m <= 8 then return "summer" end
    if m >= 9 and m <= 11 then return "autumn" end
    return "winter"
end

function Game.atticTod(t)
    local h = os.date("*t", t).hour
    if h >= 21 or h < 6 then return "night" end
    if h >= 17 then return "dusk" end
    return "day"
end

--- 按日期 + 钟点稳定挑窗外天气（冬天偏雪，春天偏雨雾）
function Game.atticWeather(t)
    local d = os.date("*t", t)
    local season = Game.atticSeason(t)
    local pool = ({
        spring = { "clear", "drizzle", "mist", "clear" },
        summer = { "clear", "clear", "drizzle", "mist" },
        autumn = { "clear", "mist", "drizzle", "clear" },
        winter = { "clear", "snow", "snow", "mist" },
    })[season]
    local i = ((tonumber(os.date("%j", t)) or 0) * 24 + d.hour) % #pool + 1
    return pool[i]
end

local function atticAssetExists(rel)
    local ok, Interface = pcall(require, "papersprite.host.interface")
    if not ok then return true end -- headless：假定新名可用，测试会点名断言
    local root = Interface.pluginDir and Interface.pluginDir()
    if not root then return true end
    local f = io.open(root .. "/assets/" .. rel, "rb")
    if f then f:close() return true end
    return false
end

function Game.atticBg(t, away)
    local season, tod, weather = Game.atticSeason(t), Game.atticTod(t), Game.atticWeather(t)
    local suf = away and "_empty" or ""
    local cands = {
        "attic/attic_" .. season .. "_" .. tod .. "_" .. weather .. suf .. ".png",
        "attic/attic_" .. season .. "_" .. tod .. "_clear" .. suf .. ".png",
        "attic/attic_" .. season .. "_day_clear" .. suf .. ".png",
        -- 旧版：夜不带季节；四季只有白天感
        (tod == "night") and ("attic/attic_night" .. suf .. ".png") or ("attic/attic_" .. season .. suf .. ".png"),
        "attic/attic" .. suf .. ".png",
    }
    for _, rel in ipairs(cands) do if atticAssetExists(rel) then return rel end end
    return cands[#cands]
end

--- 纯函数：阁楼画面（季节/夜晚背景、在家/出门、装饰、访客）。首页组件也用它。
function Game.atticScene(s, now)
    local sp = s.sprite
    local scene = { bg = Game.atticBg(now, sp.status == "away"), overlays = {} }
    for i, id in ipairs(s.decor or {}) do
        local pos = Game.DECOR_POS[i]
        if pos and Postcards.souvenirs[id] then
            scene.overlays[#scene.overlays + 1] = { img = "souvenirs/" .. id .. ".png", x = pos[1], y = pos[2], h = pos[3] }
        end
    end
    local fest = Festival.at(s, now)
    if fest and sp.status ~= "away" then
        scene.overlays[#scene.overlays + 1] = { img = "props/fest_" .. fest.id .. ".png", x = Game.FEST_POS[1], y = Game.FEST_POS[2], h = Game.FEST_POS[3] }
    end
    if s.visitor and sp.status ~= "away" then -- 阿页出门时阁楼是空的，不招待客人
        local v = Travel.visitor(s.visitor.id)
        if v then
            local pos = VISITOR_POS[v.id] or { 0.5, 0.6, 0.12 }
            scene.overlays[#scene.overlays + 1] = { img = "visitors/" .. v.id .. (s.visitor.pose or "") .. ".png", x = pos[1], y = pos[2], h = pos[3] }
        end
    end
    return scene
end

function Game:_attic()
    local s, now = self.state, self.host:now()
    local sp = s.sprite
    local scene = Game.atticScene(s, now)
    local st = { icon = "sprite/carry.png" }
    local fest = Festival.at(s, now)
    if sp.status == "home" then
        st.title, st.caption = T("阿页在家"), T("坐在书桌边，油灯亮着。收拾好行囊，它就会出门。")
        local daily = s.daily and s.daily.key == dailyKey(now) and s.daily.text
        if not daily then -- 没有 AI 的纸条：按钟点从本地池里按天稳定地挑一句
            local h = os.date("*t", now).hour
            local pool = require("papersprite.data.notes")[(h >= 5 and h < 9) and "dawn" or (h >= 9 and h < 17) and "day" or (h >= 17 and h < 21) and "dusk" or "night"]
            daily = pool[((tonumber(os.date("%j", now)) or 0) * 31 + math.floor(h / 2)) % #pool + 1]
        end
        st.caption = daily
        if fest then
            local alts = fest.here_alt
            local day = tonumber(os.date("%j", now)) or 0
            st.title = T("阿页在家 · %s", fest.name)
            st.caption = (alts and #alts > 0 and day % (#alts + 1) > 0) and alts[day % (#alts + 1)] or fest.here
        end
    elseif sp.status == "packed" then
        st.title, st.caption = T("快要出门了"), T("藤筐收拾好了，阿页在窗边发呆。")
        if fest then st.title = T("快要出门了 · %s", fest.name) end
    else
        local p = sp.place and Travel.place(sp.place)
        st.title = T("阿页在路上 · 已出门 %s", fmtDur(now - sp.left_at, self.debug))
        st.caption = T("书桌上压着一张纸条：「%s」", s.note or "")
        st.icon = nil
        if p then st.title = st.title end
    end
    local ncards = Vault.cardCount()
    local unseen = ncards - (s.wall_seen or 0)
    st.meta = T("灵感 ✦ %d　·　明信片 %d", s.inspiration, ncards) .. (unseen > 0 and T("（新 %d）", unseen) or "")
    local ids = {}
    for id in pairs(Vault.all("souvenirs")) do if Postcards.souvenirs[id] then ids[#ids + 1] = id end end
    table.sort(ids)
    local last = ncards > 0 and Vault.card(ncards)
    local _, places_done, places_total = Album.places(s)
    local _, guests_have, guests_total = Album.visitors(s)
    local cells = {
        { icon = "sprite/carry.png", title = T("收拾行囊"), meta = sp.status == "away" and T("阿页在路上") or (sp.status == "packed" and T("已收拾好") or T("还没收拾")),
          caption = T("干粮 · 护身物 · 随身小书"), dim = sp.status == "away",
          callback = function() if sp.status == "away" then self.host:notify(T("阿页还在路上")) else self:go("basket") end end },
        { icon = "items/paper_umbrella.png", title = T("小铺"), meta = T("灵感 ✦ %d", s.inspiration), caption = T("用灵感换行囊里的东西"),
          callback = function() self:go("shop") end },
        { scene = last and Game.cardScene(last), icon = (not last) and "sprite/carry.png" or nil, title = T("明信片墙"),
          meta = T("%d 张", ncards) .. (unseen > 0 and T("　新 %d", unseen) or ""), badge = unseen > 0 and T("新") or nil,
          caption = last and T("最近：%s", (Travel.place(last.place) or {}).name or "") or T("还没有寄回来的"),
          callback = function() self.wall_page = 1 self:go("wall") end },
        { icon = ids[1] and ("souvenirs/" .. ids[1] .. ".png") or "sprite/carry.png", title = T("特产柜"),
          meta = T("%d / %d 种", #ids, Game.souvenirTotal()), caption = T("摆在阁楼 %d / %d", #(s.decor or {}), Game.DECOR_MAX),
          callback = function() self:go("cabinet") end },
        { icon = "items/travel_diary.png", title = T("剪贴簿"), meta = T("%d / %d 页", places_done, places_total),
          caption = T("按地点收齐特产"), callback = function() self.scrap_page = 1 self:go("scrapbook") end },
        { icon = "sprite/peek.png", title = T("来客簿"), meta = T("%d / %d 位", guests_have, guests_total),
          caption = T("来过的小客人"), callback = function() self.guest_page = 1 self:go("guestbook") end },
    }
    -- 三个页签：阁楼（画面 + 状态 + 行囊 / 小铺 / 委托）、收藏（六本册子）、动态（来客 + 最近，不分页）
    local acts = { cells[1], cells[2], self:_questCell() }
    local keeps = { cells[3], cells[4], cells[5], cells[6], self:_bookCell(), self:_achCell() }
    local page = math.max(1, math.min(self.attic_page or 1, 3))
    self.attic_page = page
    local tabbar = { active = page, on_tab = function(id) self.attic_page = id self:render() end, tabs = {
        { id = 1, text = T("阁楼"), icon = "home" }, { id = 2, text = T("收藏"), icon = "bookmark" },
        { id = 3, text = T("动态"), icon = "history" } } }
    local v
    if page == 1 then
        v = { title = T("阿页的阁楼"), scene = scene, scene_wide = true, status = st,
            shelf = { cols = 3, icon = 40, compact = true, cells = acts } }
        local vis = s.visitor and sp.status ~= "away" and Travel.visitor(s.visitor.id)
        if vis then -- 来客在家时，状态卡换成客人，招待就在首页
            v.status = { icon = "visitors/" .. vis.id .. (s.visitor.pose or "") .. ".png", icon_size = 72, title = T("来客 · %s", vis.name),
                caption = s.visitor.line or vis.here, meta = s.visitor.fed and T("已招待，还会待一会儿") or T("交情 %d　·　还会待一会儿", Quest.bond(s, vis.id)) }
            if not s.visitor.fed then v.buttons = { { text = T("招待客人"), callback = function() self.gh_page = 1 self:go("guest_here") end } } end
        end
    elseif page == 2 then
        v = { title = T("阿页的阁楼"),
            status = { icon = "items/pocket_dict.png", title = T("收藏"), caption = T("明信片、特产、地点、客人、读过的书和成就。"),
                meta = T("明信片 %d　·　读完 %d 本", Vault.cardCount(), require("papersprite.core.shelf").count()) },
            shelf = { cols = 3, icon = 56, compact = true, cells = keeps } }
    else
        v = self:_feed(now, sp, s)
    end
    v.tabbar = tabbar
    return v
end

function Game:_feed(now, _sp, s)
    local logs = {}
    local texts, ats = Vault.logList()
    for i = #texts, 1, -1 do logs[#logs + 1] = { text = texts[i], at = ats[i] } end
    local rows, pager, per = self:_slice("feed", logs, 6)
    local first = (pager.page - 1) * per + 1
    local v = { title = T("阿页的阁楼"), pager = pager, lines = {} }
    v.lines[1] = { text = T("最近") .. (#logs > 0 and T("（%d–%d / %d）", first, first + #rows - 1, #logs) or ""), label = true }
    if #logs == 0 then v.empty = { title = T("还没有什么新鲜事"), caption = T("阿页出门、回家、来客都会记在这里。") } end
    local out = {}
    for _, l in ipairs(rows) do out[#out + 1] = { text = l.text, meta = Game.when(l.at, now) } end
    v.notes = { rows = out, per = per, fit = self:fitter("feed", true) }
    return v
end

function Game.souvenirTotal()
    local n = 0
    for _ in pairs(Postcards.souvenirs) do n = n + 1 end
    return n
end


function Game:_basket()
    local s = self.state
    local slot = self.basket_slot or "food"
    local filled = 0
    local cells = {}
    for _, sl in ipairs(Travel.SLOTS) do
        local cur = s.basket[sl] and Travel.item(s.basket[sl])
        if cur then filled = filled + 1 end
        cells[#cells + 1] = { icon = cur and ("items/" .. cur.id .. ".png") or "props/basket.png", title = SLOT_NAME[sl],
            meta = cur and cur.name or T("（空）"), caption = cur and (Game.itemEffect(cur)) or T("点这里挑一样"), check = sl == slot,
            callback = function() self.basket_slot = sl self.basket_page = 1 self:render() end }
    end
    local st = { icon = "sprite/carry.png", title = T("藤筐 %d / 3", filled),
        caption = s.sprite.status == "packed" and T("收拾好了，阿页过一会儿就出门。") or T("三格都放好，阿页就会出门。"),
        meta = T("带的东西决定它爱去哪儿、走多久") }
    -- 当前格可放的物品（有存货的 + 常备）
    local list = {}
    for _, it in ipairs(Items) do
        if it.slot == slot and Travel.count(s, it.id) > 0 then list[#list + 1] = it end
    end
    local per = self:per("basket", 6)
    local pages = math.max(1, math.ceil(#list / per))
    local page = math.max(1, math.min(self.basket_page or 1, pages))
    self.basket_page = page
    local picks = {}
    for i = (page - 1) * per + 1, math.min(#list, page * per) do
        local it = list[i]
        local n = Travel.count(s, it.id)
        picks[#picks + 1] = { icon = "items/" .. it.id .. ".png", title = it.name, check = s.basket[slot] == it.id,
            meta = n == math.huge and T("常备") or T("有 %d", n), caption = (Game.itemEffect(it)),
            callback = function()
                Travel.put(s, it.id, self.host:now(), self.debug)
                -- 放好后自动跳到下一个空格
                for _, sl in ipairs(Travel.SLOTS) do if not s.basket[sl] then self.basket_slot, self.basket_page = sl, 1 break end end
                self.host:saveState(self.state)
                self:render()
            end }
    end
    -- 两组卡片：三格 + 可选物品；用 lines 标签分隔
    return { title = T("收拾行囊"), status = st,
        shelf = { cols = 3, icon = 48, compact = true, cells = cells },
        lines2 = { { text = T("放进「%s」", SLOT_NAME[slot]), label = true } },
        shelf2 = { cols = 2, cells = picks, per = per, fit = self:fitter("basket") },
        empty2 = #picks == 0 and { title = T("这一格没有可放的东西"), caption = T("去小铺看看") } or nil,
        pager = { page = page, pages = pages, go = function(n) self.basket_page = n self:render() end, prev = function() self.basket_page = page - 1 self:render() end,
            next = function() self.basket_page = page + 1 self:render() end } }
end

Game.SHOP_COLS, Game.SHOP_ROWS = 2, 3
Game.SHOP_TABS = { { id = "all", name = T("全部") }, { id = "food", name = T("干粮") }, { id = "charm", name = T("护身物") }, { id = "book", name = T("随身小书") } }
local TAG_NAME = { water = T("水边"), forest = T("森林"), market = T("集市"), indoor = T("屋里"), town = T("小镇"), travel = T("车站"), snow = T("雪地"),
    sky = T("天上"), mountain = T("山里"), desert = T("沙丘"), sea = T("海边"), garden = T("花园"), night = T("夜里"), underground = T("地下") }
Game.TAG_NAME = TAG_NAME

--- 纯函数：由数据算出物品的实际效果（tags 让目的地更偏向这些地方；hours_bias 加减旅程小时）
function Game.itemEffect(it)
    local places = {}
    for _, t in ipairs(it.tags or {}) do places[#places + 1] = TAG_NAME[t] or t end
    local h = it.hours_bias or 0
    local short = T("爱去%s", table.concat(places, "·"))
    if h > 0 then short = short .. T(" · 旅程+%d时", h) elseif h < 0 then short = short .. T(" · 旅程%d时", h) end
    local long = { T("放进藤筐后，阿页更常去%s的地方。", table.concat(places, T("、"))) }
    if h > 0 then long[#long + 1] = T("旅程平均长 %d 小时，回家得晚一些。", h)
    elseif h < 0 then long[#long + 1] = T("旅程平均短 %d 小时，早点回家。", -h)
    else long[#long + 1] = T("不影响旅程长短。") end
    long[#long + 1] = it.price == 0 and T("常备物品，不会用完。") or T("出门时带走一个，用掉就没了。")
    return short, long
end

--- 纯函数：小铺某一页（只列可买的；tab = all|food|charm|book）
function Game.shopPage(tab, page, per_override)
    local list = {}
    for _, it in ipairs(Items) do
        if it.price > 0 and (tab == nil or tab == "all" or it.slot == tab) then list[#list + 1] = it end
    end
    local per = per_override or Game.SHOP_COLS * Game.SHOP_ROWS
    local pages = math.max(1, math.ceil(#list / per))
    page = math.max(1, math.min(page or 1, pages))
    local out = {}
    for i = (page - 1) * per + 1, math.min(#list, page * per) do out[#out + 1] = list[i] end
    return out, page, pages, #list
end

function Game:_buy(it)
    local s = self.state
    if s.inspiration < it.price then self.host:notify(T("灵感不够")) return end
    s.inspiration = s.inspiration - it.price
    s.inventory[it.id] = (s.inventory[it.id] or 0) + 1
    self.host:saveState(self.state)
    self.host:notify(T("买下了%s", it.name))
    self:render()
end

function Game:_shop()
    local s = self.state
    local tab = self.shop_tab or "all"
    local sper = self:per("shop", Game.SHOP_COLS * Game.SHOP_ROWS)
    local items, page, pages = Game.shopPage(tab, self.shop_page, sper)
    self.shop_page = page
    local cells = {}
    for _, it in ipairs(items) do
        local short = Game.itemEffect(it)
        cells[#cells + 1] = { icon = "items/" .. it.id .. ".png", name = it.name, price = "✦ " .. it.price,
            owned = T("有 %d", s.inventory[it.id] or 0), desc = short, dim = s.inspiration < it.price,
            callback = function() self:go("shop_item", it.id) end }
    end
    local tabs = {}
    for _, t in ipairs(Game.SHOP_TABS) do
        tabs[#tabs + 1] = { text = t.name, active = t.id == tab, callback = function() self.shop_tab, self.shop_page = t.id, 1 self:render() end }
    end
    return { title = T("小铺"), status = { icon = "items/paper_clip.png", icon_size = 48, title = T("图钉小铺"), caption = T("老板是一枚不爱说话的图钉。点一件看看。"),
            meta = T("灵感 ✦ %d", s.inspiration) },
        tabs = tabs, shelf = { cols = Game.SHOP_COLS, cells = cells, per = sper, fit = self:fitter("shop") },
        pager = { page = page, pages = pages, go = function(n) self.shop_page = n self:render() end,
            prev = function() self.shop_page = page - 1 self:render() end, next = function() self.shop_page = page + 1 self:render() end },
        buttons = {} }
end

function Game:_shop_item()
    local s = self.state
    local it = Travel.item(self.arg)
    if not it then self.page = "shop" return self:_shop() end
    local _, long = Game.itemEffect(it)
    local lines = { { text = T("效果"), label = true } }
    for _, l in ipairs(long) do lines[#lines + 1] = "· " .. l end
    return { title = it.name, status = { icon = "items/" .. it.id .. ".png", icon_size = 96, title = it.name, caption = it.desc or "",
            meta = T("✦ %d　·　已有 %d　·　灵感 ✦ %d", it.price, s.inventory[it.id] or 0, s.inspiration) }, lines = lines,
        buttons = { { text = T("买一个（✦ %d）", it.price), callback = function() self:_buy(it) end } } }
end

--- 明信片墙：一页一张，正反都在这一页上。page 从 1 起。
function Game.cardIndex(n, page)
    if n == 0 then return nil, 1, 1 end
    page = math.max(1, math.min(page or 1, n))
    return n - page + 1, page, n
end

Game.ALBUM_VIEWS = { "card", "list", "wall" }
Game.ALBUM_VIEW_NAME = { card = T("明信片"), list = T("列表"), wall = T("明信片墙") }
Game.ALBUM_VIEW_ICON = { card = "photo", list = "view_list", wall = "grid_view" }
Game.ALBUM_LIST_PER = 8
Game.ALBUM_GRID_PER = 9

function Game:albumView()
    local v = self._album_view
    if not v then
        v = self.host:getSetting("album_view", "card")
    end
    if v ~= "card" and v ~= "list" and v ~= "wall" then
        v = "card"
    end
    self._album_view = v
    return v
end

function Game:setAlbumView(mode)
    if mode ~= "card" and mode ~= "list" and mode ~= "wall" then
        return
    end
    local prev = self:albumView()
    local n = Vault.cardCount()
    local sel = math.max(1, math.min(self.wall_page or 1, math.max(n, 1)))
    self.wall_page = sel
    if mode == "list" and prev ~= "list" then
        local per = self:per("album_list", Game.ALBUM_LIST_PER)
        self.album_list_page = math.ceil(sel / math.max(per, 1))
    elseif mode == "wall" and prev ~= "wall" then
        local per = self:per("album_grid", Game.ALBUM_GRID_PER)
        self.album_grid_page = math.ceil(sel / math.max(per, 1))
    end
    self._album_view = mode
    self.host:setSetting("album_view", mode)
    if self.page == "wall" then
        self:render()
    end
end

function Game:_albumViewSwitch()
    local cur = self:albumView()
    local order = Game.ALBUM_VIEWS
    local next_i = 1
    for i, m in ipairs(order) do
        if m == cur then
            next_i = i % #order + 1
            break
        end
    end
    local nxt = order[next_i]
    return {
        icon = Game.ALBUM_VIEW_ICON[cur],
        text = Game.ALBUM_VIEW_NAME[cur],
        callback = function()
            self:setAlbumView(nxt)
            self.host:notify(T("已切换到%s", Game.ALBUM_VIEW_NAME[nxt]))
        end,
    }
end

function Game:_albumShare(i)
    local s = self.state
    local c = i and Vault.card(i)
    if not c then return nil end
    local seen_before = self._wall_seen0 or s.wall_seen or 0
    local face = require("papersprite.ui.cardface").of(c)
    face.new = i > (seen_before or 0)
    face.index = i
    face.line = c.line or ""
    face.sign = T("——阿页")
    return { icon = "share", text = T("分享"), callback = function()
        require("papersprite.ui.postcard").share(face, self.host)
    end }
end

function Game:_openAlbumCard(i)
    local n = Vault.cardCount()
    if not i or i < 1 or i > n then return end
    self.wall_page = n - i + 1
    self:go("card", i)
end

function Game:_postcardView(i, seen_before, pager)
    local c = i and Vault.card(i)
    if not c then return { title = T("明信片墙"), empty = { title = T("墙上还空着"), caption = T("等阿页寄第一张回来。") } } end
    local face = require("papersprite.ui.cardface").of(c)
    face.new = i > (seen_before or 0)
    face.index = i
    face.line = c.line or ""
    face.sign = T("——阿页")
    return {
        title = face.place ~= "" and face.place or T("明信片墙"),
        postcard = face,
        pager = pager.pages > 1 and pager or nil,
        switch = { icon = "share", text = T("分享"), callback = function()
            require("papersprite.ui.postcard").share(face, self.host)
        end },
    }
end

function Game:_albumCard()
    local s = self.state
    local seen_before = self._wall_seen0 or s.wall_seen or 0
    local i, page, pages = Game.cardIndex(Vault.cardCount(), self.wall_page)
    self.wall_page = page
    local v = self:_postcardView(i, seen_before, {
        page = page, pages = pages,
        prev = function() self.wall_page = page - 1 self:render() end,
        next = function() self.wall_page = page + 1 self:render() end,
        go = function(n) self.wall_page = n self:render() end,
    })
    v.extra = self:_albumViewSwitch()
    return v
end

function Game:_albumList()
    local n = Vault.cardCount()
    local per = self:per("album_list", Game.ALBUM_LIST_PER)
    local sel = math.max(1, math.min(self.wall_page or 1, n))
    self.wall_page = sel
    local pages = math.max(1, math.ceil(n / per))
    local want = math.ceil(sel / math.max(per, 1))
    local page = math.max(1, math.min(self.album_list_page or want, pages))
    self.album_list_page = page
    local rows = {}
    local now = self.host:now()
    for k, c in ipairs(Vault.cardsNewest((page - 1) * per, per)) do
        local p, i = (page - 1) * per + k, c.index
        local place = ((c.place and Travel.place(c.place)) or {}).name or c.place or T("明信片")
        local weather = (Postcards.weather_names and Postcards.weather_names[c.weather]) or c.weather or ""
        local when = Game.when(c.at, now)
        local bits = {}
        if when then bits[#bits + 1] = when end
        if weather ~= "" then bits[#bits + 1] = weather end
        if c.line and c.line ~= "" then bits[#bits + 1] = c.line end
        local selected = p == sel
        rows[#rows + 1] = {
            text = (selected and "✓ " or "") .. place,
            meta = table.concat(bits, "　"),
            callback = function() self:_openAlbumCard(i) end,
        }
    end
    local i_sel = n - sel + 1
    return {
        title = T("明信片墙"),
        extra = self:_albumViewSwitch(),
        switch = self:_albumShare(i_sel),
        notes = { rows = rows, per = per, fit = self:fitter("album_list", true) },
        pager = pages > 1 and {
            page = page, pages = pages,
            prev = function() self.album_list_page = page - 1 self:render() end,
            next = function() self.album_list_page = page + 1 self:render() end,
            go = function(n) self.album_list_page = n self:render() end,
        } or nil,
    }
end

function Game:_albumGrid()
    local s = self.state
    local n = Vault.cardCount()
    local per = self:per("album_grid", Game.ALBUM_GRID_PER)
    local sel = math.max(1, math.min(self.wall_page or 1, n))
    self.wall_page = sel
    local pages = math.max(1, math.ceil(n / per))
    local want = math.ceil(sel / math.max(per, 1))
    local page = math.max(1, math.min(self.album_grid_page or want, pages))
    self.album_grid_page = page
    local cells = {}
    local seen_before = self._wall_seen0 or s.wall_seen or 0
    -- 只为当前页可见项生成缩略图，走 compose 缓存，避免一次合成整本收藏。
    for k, c in ipairs(Vault.cardsNewest((page - 1) * per, per)) do
        local p, i = (page - 1) * per + k, c.index
        local place = ((c.place and Travel.place(c.place)) or {}).name or c.place or T("明信片")
        cells[#cells + 1] = {
            scene = Game.cardScene(c),
            title = place,
            check = p == sel,
            new = i > (seen_before or 0),
            meta = Game.when(c.at, self.host:now()) or "",
            callback = function() self:_openAlbumCard(i) end,
        }
    end
    local i_sel = n - sel + 1
    return {
        title = T("明信片墙"),
        extra = self:_albumViewSwitch(),
        switch = self:_albumShare(i_sel),
        shelf = { cols = 3, icon = 56, compact = true, cells = cells, per = per, fit = self:fitter("album_grid", true) },
        pager = pages > 1 and {
            page = page, pages = pages,
            prev = function() self.album_grid_page = page - 1 self:render() end,
            next = function() self.album_grid_page = page + 1 self:render() end,
            go = function(n) self.album_grid_page = n self:render() end,
        } or nil,
    }
end

function Game:_wall()
    local s = self.state
    local seen_before = self._wall_seen0 or s.wall_seen or 0
    local n = Vault.cardCount()
    if s.wall_seen ~= n then s.wall_seen = n self.host:saveState(self.state) end
    if n == 0 then
        return { title = T("明信片墙"), extra = self:_albumViewSwitch(),
            empty = { title = T("墙上还空着"), caption = T("等阿页寄第一张回来。") } }
    end
    local mode = self:albumView()
    if mode == "list" then return self:_albumList() end
    if mode == "wall" then return self:_albumGrid() end
    return self:_albumCard()
end

--- 明信片的分层画面
function Game.cardScene(c)
    local L = Postcards.layers(c)
    local ov = { { img = L.pose, x = 0.42, y = 0.70, h = 0.50 } }
    if L.prop then ov[#ov + 1] = { img = L.prop, x = 0.62, y = 0.80, h = 0.28 } end
    if L.weather then ov[#ov + 1] = { img = L.weather, x = 0.5, y = 0.5, h = 1.0, full = true } end
    return { bg = L.bg, overlays = ov, frame = true }
end

function Game:_card()
    local s = self.state
    local i = self.arg
    local n = Vault.cardCount()
    if not i or i < 1 or i > n then self.page = "wall" return self:_wall() end
    local page = n - i + 1
    return self:_postcardView(i, s.wall_seen or 0, {
        page = page, pages = n,
        prev = function() self.arg = i + 1 self:render() end,
        next = function() self.arg = i - 1 self:render() end,
        go = function(pg) self.arg = n - pg + 1 self:render() end,
    })
end

local function indexOf(t, x) for i, y in ipairs(t) do if y == x then return i end end end

Game.CAB_PER = 6

function Game:_toggleDecor(id)
    local s = self.state
    local i = indexOf(s.decor, id)
    if i then table.remove(s.decor, i)
    elseif #s.decor >= Game.DECOR_MAX then self.host:notify(T("阁楼摆满了，先收起一样")) return
    else s.decor[#s.decor + 1] = id end
    self.host:saveState(self.state)
    self:render()
end

function Game:_cabinet()
    local s = self.state
    s.decor = s.decor or {}
    local ids = {}
    local have = Vault.all("souvenirs")
    for id in pairs(have) do if Postcards.souvenirs[id] then ids[#ids + 1] = id end end
    table.sort(ids, function(a, b) return Postcards.souvenirs[a].name < Postcards.souvenirs[b].name end)
    local cper = self:per("cabinet", Game.CAB_PER)
    local pages = math.max(1, math.ceil(#ids / cper))
    local page = math.max(1, math.min(self.cab_page or 1, pages))
    self.cab_page = page
    local cells = {}
    for k = (page - 1) * cper + 1, math.min(#ids, page * cper) do
        local id = ids[k]
        local sv = Postcards.souvenirs[id]
        local on = indexOf(s.decor, id)
        cells[#cells + 1] = { icon = "souvenirs/" .. id .. ".png", title = sv.name, check = on ~= nil,
            meta = "×" .. have[id] .. (on and T("　摆在阁楼") or ""), caption = (s.souvenir_notes and s.souvenir_notes[id]) or sv.note,
            callback = function() self:go("souvenir", id) end }
    end
    return { title = T("特产柜"),
        status = { icon = s.decor[1] and ("souvenirs/" .. s.decor[1] .. ".png") or nil, title = T("收集 %d / %d 种", #ids, Game.souvenirTotal()),
            caption = T("阿页带回来的东西都在这里。点一件看看，可以摆到阁楼里。"), meta = T("阁楼里摆了 %d / %d", #s.decor, Game.DECOR_MAX) },
        empty = #ids == 0 and { title = T("柜子还空着"), caption = T("每趟旅行回来，阿页都会带一样特产。") } or nil,
        shelf = { cols = 2, cells = cells, per = cper, fit = self:fitter("cabinet") },
        pager = { page = page, pages = pages, go = function(n) self.cab_page = n self:render() end, prev = function() self.cab_page = page - 1 self:render() end,
            next = function() self.cab_page = page + 1 self:render() end } }
end

function Game:_souvenir()
    local s = self.state
    s.decor = s.decor or {}
    local id = self.arg
    local sv = Postcards.souvenirs[id]
    local count = sv and Vault.get("souvenirs", id)
    if not count then self.page = "cabinet" return self:_cabinet() end
    local on = indexOf(s.decor, id)
    return { title = sv.name,
        status = { icon = "souvenirs/" .. id .. ".png", icon_size = 120, title = sv.name, caption = (s.souvenir_notes and s.souvenir_notes[id]) or sv.note,
            meta = T("收着 ×%d　·　%s", count, on and T("摆在阁楼里") or T("收在柜子里")) },
        lines = { { text = T("阁楼右墙的矮架上能摆 %d 样，现在摆了 %d 样。", Game.DECOR_MAX, #s.decor), muted = true, small = true } },
        buttons = { { text = on and T("从阁楼收起") or T("摆到阁楼里"), callback = function() self:_toggleDecor(id) end } } }
end

Game.SCRAP_PER = 6
Game.GUEST_PER = 6

function Game:_scrapbook()
    local s = self.state
    local list, done, total = Album.places(s)
    local per = self:per("scrapbook", Game.SCRAP_PER)
    local pages = math.max(1, math.ceil(#list / per))
    local page = math.max(1, math.min(self.scrap_page or 1, pages))
    self.scrap_page = page
    local cells = {}
    for i = (page - 1) * per + 1, math.min(#list, page * per) do
        local row = list[i]
        local p = row.place
        local meta = row.trips > 0 and T("去过 %d 次 · 特产 %d / %d", row.trips, row.have, row.total) or T("还没去过")
        if row.wished then meta = T("惦记中　·　") .. meta end
        cells[#cells + 1] = {
            icon = "places/" .. p.id .. ".png", title = p.name, check = row.done, dim = row.trips == 0,
            meta = meta, caption = row.cards > 0 and T("明信片 %d 张", row.cards) or T("按地点收齐特产"),
            callback = function() self:go("place", p.id) end,
        }
    end
    return { title = T("地点剪贴簿"),
        status = { icon = "items/travel_diary.png", title = T("收齐 %d / %d 页", done, total),
            caption = T("每一页是一个地点。特产收齐、去过一次，这一页就算收齐。"),
            meta = s.wish_place and T("正惦记：%s", (Travel.place(s.wish_place) or {}).name or s.wish_place) or T("灵感 ✦ %d", s.inspiration) },
        shelf = { cols = 2, cells = cells, per = per, fit = self:fitter("scrapbook") },
        pager = { page = page, pages = pages, go = function(n) self.scrap_page = n self:render() end,
            prev = function() self.scrap_page = page - 1 self:render() end, next = function() self.scrap_page = page + 1 self:render() end } }
end

function Game:_place()
    local s = self.state
    local p = Travel.place(self.arg)
    if not p then self.page = "scrapbook" return self:_scrapbook() end
    local row = Album.place(s, p)
    local lines = { { text = T("特产"), label = true } }
    for _, id in ipairs(p.souvenirs or {}) do
        local have = (Vault.get("souvenirs", id) or 0) > 0
        local name = Album.souvenirName(id)
        lines[#lines + 1] = (have and "✓ " or "· ") .. name
    end
    lines[#lines + 1] = { text = T("明信片"), label = true }
    lines[#lines + 1] = row.cards > 0 and T("墙上有 %d 张来自这里。", row.cards) or T("还没有寄回这里的明信片。")
    if row.trips > 0 then lines[#lines + 1] = T("阿页来过 %d 次。", row.trips)
    else lines[#lines + 1] = T("阿页还没来过。用灵感惦记这里，下一趟会直达。") end
    local cost = Album.WISH_COST
    local buttons = {}
    if row.wished then
        buttons[#buttons + 1] = { text = T("取消惦记（不退灵感）"), callback = function()
            s.wish_place = nil self.host:saveState(self.state) self.host:notify(T("不惦记了")) self:render()
        end }
    else
        buttons[#buttons + 1] = { text = T("惦记这里（✦ %d）", cost), callback = function() self:_wish(p.id) end }
    end
    return { title = p.name,
        status = { icon = "places/" .. p.id .. ".png", icon_size = 96, title = p.name,
            caption = row.done and T("这一页收齐了。") or T("特产 %d / %d", row.have, row.total),
            meta = T("灵感 ✦ %d", s.inspiration) },
        lines = lines, buttons = buttons }
end

function Game:_wish(place_id)
    local s = self.state
    local cost = Album.WISH_COST
    if s.wish_place == place_id then return end
    if s.inspiration < cost then self.host:notify(T("灵感不够")) return end
    s.inspiration = s.inspiration - cost
    s.wish_place = place_id
    self.host:saveState(self.state)
    local p = Travel.place(place_id)
    self.host:notify(T("阿页会惦记着去%s", p and p.name or place_id))
    self:render()
end

function Game:_guestbook()
    local s = self.state
    local list, have, total = Album.visitors(s)
    local per = self:per("guestbook", Game.GUEST_PER)
    local pages = math.max(1, math.ceil(#list / per))
    local page = math.max(1, math.min(self.guest_page or 1, pages))
    self.guest_page = page
    local cells = {}
    for i = (page - 1) * per + 1, math.min(#list, page * per) do
        local row = list[i]
        local v = row.visitor
        cells[#cells + 1] = {
            icon = row.seen and ("visitors/" .. v.id .. ".png") or "sprite/peek.png",
            title = row.seen and v.name or T("？？？"),
            check = row.seen, dim = not row.seen,
            meta = row.seen and T("留下 ✦ %d", v.gift) or T("还没来过"),
            caption = row.seen and (Game.when(row.at, self.host:now()) or T("来过")) or T("回家后有时会来串门"),
            callback = function() self:go("guest", v.id) end,
        }
    end
    return { title = T("来客簿"),
        status = { icon = "sprite/peek.png", title = T("见过 %d / %d 位", have, total),
            caption = T("小客人来过一次就会记在这里。稀有的来得少，多等几次。"),
            meta = T("%d / %d", have, total) },
        shelf = { cols = 2, cells = cells, per = per, fit = self:fitter("guestbook") },
        pager = { page = page, pages = pages, go = function(n) self.guest_page = n self:render() end,
            prev = function() self.guest_page = page - 1 self:render() end, next = function() self.guest_page = page + 1 self:render() end } }
end

function Game:_guest()
    local s = self.state
    local v = Travel.visitor(self.arg)
    if not v then self.page = "guestbook" return self:_guestbook() end
    local at = Vault.get("seen_visitors", v.id)
    local seen = at ~= nil
    local lines
    if seen then
        lines = {
            { text = T("来访"), label = true },
            v.arrive or "",
            { text = T("离开"), label = true },
            v.leave or "",
        }
        if at and at > 0 then lines[#lines + 1] = T("第一次来是 %s。", os.date("%Y-%m-%d %H:%M", at)) end
    else
        lines = { T("见过面之后，这里会记下它的样子和留下的灵感。") }
    end
    return { title = seen and v.name or T("？？？"),
        status = { icon = seen and ("visitors/" .. v.id .. ".png") or "sprite/peek.png", icon_size = 120,
            title = seen and v.name or T("还没见过的客人"),
            caption = seen and (v.here or "") or T("小客人会在阿页回家后来串门。"),
            meta = seen and T("初次来访　·　留下 ✦ %d", v.gift) or T("待发现") },
        lines = lines }
end

--- 通用分页：按 key 记住每页条数与当前页；返回当前页的切片和 pager
--- 分页器；total 是总条数，返回 (起始下标从 1 起, 分页器, 每页条数)
function Game:_pager(key, total, default)
    local per = self:per(key, default)
    local pages = math.max(1, math.ceil(total / per))
    local page = math.max(1, math.min(self[key .. "_page"] or 1, pages))
    self[key .. "_page"] = page
    return (page - 1) * per + 1, { page = page, pages = pages, go = function(n) self[key .. "_page"] = n self:render() end,
        prev = function() self[key .. "_page"] = page - 1 self:render() end, next = function() self[key .. "_page"] = page + 1 self:render() end }, per
end

function Game:_slice(key, list, default)
    local first, pager, per = self:_pager(key, #list, default)
    local out = {}
    for i = first, math.min(#list, first + per - 1) do out[#out + 1] = list[i] end
    return out, pager, per
end

--- 阁楼第 2 页状态：阿页的阶与成长进度
function Game:_growth()
    local s = self.state
    local lv, name, next_exp, exp = Quest.level(s)
    return { icon = "sprite/carry.png", title = T("阿页 · %s（%d 阶）", name, lv),
        caption = next_exp and T("成长 %d / %d：回家、收信、读书、待客都会长大。", exp, next_exp) or T("已经长到最大了。"),
        meta = T("灵感 ✦ %d", s.inspiration) }
end

function Game:_questCell()
    local claim = Errand.claimable(self.state)
    local open = #Errand.open(self.state)
    return { icon = "items/travel_diary.png", title = T("委托"), meta = claim > 0 and T("可领取 %d", claim) or T("%d 张纸条", open), badge = claim > 0 and T("新") or nil,
        caption = T("客人留下的纸条"), callback = function() self.quest_page = 1 self:go("quests") end }
end

function Game:_achCell()
    local n = 0
    n = Vault.size("achieved")
    return { icon = "items/paper_clip.png", title = T("成就"), meta = T("%d / %d", n, #Achievements), caption = T("达成自动记入"),
        callback = function() self.ach_page = 1 self:go("achievements") end }
end

function Game:_bookCell()
    return { icon = "items/pocket_dict.png", title = T("读书墙"), meta = T("%d 本", require("papersprite.core.shelf").count()), caption = T("读完的书会变成书签"),
        callback = function() self.book_page = 1 self:go("bookwall") end }
end

function Game:_quests()
    local s = self.state
    local idx = {}
    for i = #(s.errands or {}), 1, -1 do if not s.errands[i].claimed then idx[#idx + 1] = i end end
    local rows, pager, per = self:_slice("quest", idx, 6)
    local cells = {}
    for _, i in ipairs(rows) do
        local e = s.errands[i]
        local vis = Travel.visitor(e.visitor)
        local here = Errand.here(s, e)
        cells[#cells + 1] = { icon = vis and ("visitors/" .. vis.id .. ".png") or "items/travel_diary.png",
            title = vis and vis.name or e.visitor, caption = e.aside or e.say, meta = Errand.hint(s, e),
            check = Errand.done(s, e), dim = not here and not Errand.done(s, e),
            callback = function()
                local ok, n = Errand.claim(s, i, self.host:now())
                if ok then self.host:saveState(self.state) self.host:notify(T("灵感 +%d", n)) self:render()
                elseif n == "away" then self.host:notify(T("做到了，等%s再来", vis and vis.name or "")) end
            end }
    end
    return { title = T("委托"), status = { icon = "items/travel_diary.png", title = T("访客的纸条"),
            caption = T("做到了才能领。人在才能给。"), meta = T("灵感 ✦ %d", s.inspiration) },
        empty = #idx == 0 and { title = T("还没有客人留下委托。等一位小客人来串门。") } or nil,
        shelf = { cols = 1, cells = cells, per = per, fit = self:fitter("quest", true) }, pager = pager }
end

function Game:_achievements()
    local s = self.state
    local counts = Quest.counts(s)
    local ordered, done = {}, 0
    local got = Vault.all("achieved")
    for _, a in ipairs(Achievements) do if got[a.id] then ordered[#ordered + 1] = a done = done + 1 end end
    for _, a in ipairs(Achievements) do if not got[a.id] then ordered[#ordered + 1] = a end end
    local rows, pager, per = self:_slice("ach", ordered, 6)
    local cells = {}
    for _, a in ipairs(rows) do
        local at = got[a.id]
        local progress, target = a.progress(counts)
        cells[#cells + 1] = { icon = "achievements/" .. a.id .. ".png", title = at and (a.voice or a.name) or a.name,
            check = at ~= nil, dim = at == nil,
            meta = at and T("盖章于 %s · 灵感 +%d", os.date("%Y-%m-%d", at), a.reward)
                or T("%d / %d · 达成得灵感 +%d", progress, target, a.reward),
            caption = a.desc }
    end
    return { title = T("成就"), status = { icon = "items/paper_clip.png", title = T("达成 %d / %d", done, #Achievements), caption = T("达成后自动发灵感。") },
        shelf = { cols = 1, cells = cells, per = per, fit = self:fitter("ach", true) }, pager = pager }
end

function Game:_bookwall()
    local s = self.state
    local Quests = require("papersprite.data.quests")
    local Shelf = require("papersprite.core.shelf")
    local lfs = require("libs/libkoreader-lfs")
    local MoonBooks = require("papersprite.core.moon_books")
    self._cover_tried = self._cover_tried or {}
    self._cover_pending = self._cover_pending or 0
    local total = Shelf.count()
    local first, pager, per = self:_pager("book", total, 6)
    local rows = Shelf.page(first - 1, per)
    local cells = {}
    for _, b in ipairs(rows) do
        local tag = b.tag and Quests.TAG_NAME[b.tag]
        -- 月读清缓存会删封面文件，库里的路径可能已失效；缺文件时 ImageWidget 画棋盘格
        local cover = b.cover and lfs.attributes(b.cover, "mode") == "file" and b.cover or nil
        if not cover then
            cover = MoonBooks.cover(b.id)
            if not cover and b.id and not self._cover_tried[b.id] then
                self._cover_tried[b.id] = true
                local page = self.page
                self._cover_pending = self._cover_pending + 1 -- 回调可能同步触发，先占位
                local ok, started = pcall(MoonBooks.refetchCover, b.id, function(path)
                    self._cover_pending = self._cover_pending - 1
                    self._cover_landed = self._cover_landed or path ~= nil
                    -- 一页最多 6 本，等全部结束只重画一次（墨水屏重画贵）
                    if self._cover_pending == 0 and self._cover_landed then
                        self._cover_landed = false
                        if self.page == page and not self.hidden then self:render() end
                    end
                end)
                if not (ok and started) then self._cover_pending = self._cover_pending - 1 end
            end
        end
        cells[#cells + 1] = { icon = "items/pocket_dict.png", file = cover, title = b.title, check = true,
            meta = (b.at and b.at > 0 and os.date("%Y-%m-%d", b.at) or "") .. (tag and ((b.at and b.at > 0 and "　·　" or "") .. T("这本书把阿页往「%s」带", tag)) or ""),
            caption = b.thought or T("阿页还在慢慢想这本书。") }
    end
    local now_tag = s.read_tag and Quests.TAG_NAME[s.read_tag]
    return { title = T("读书墙"), status = { icon = "items/pocket_dict.png", title = T("读完 %d 本书", total),
            caption = now_tag and T("最近读的书把阿页往「%s」带。", now_tag) or T("读完的书会留下一句，也会把阿页往书里的地方带。") },
        empty = total == 0 and { title = T("墙上还空着"), caption = T("读完一本书试试。") } or nil,
        shelf = { cols = 1, cells = cells, per = per, fit = self:fitter("book", true) }, pager = pager }
end

function Game:_guest_here()
    local s = self.state
    local v = s.visitor and Travel.visitor(s.visitor.id)
    if not v or s.visitor.fed or s.sprite.status == "away" then self.page = "attic" return self:_attic() end
    local ids = {}
    local have = Vault.all("souvenirs")
    for id in pairs(have) do if Postcards.souvenirs[id] then ids[#ids + 1] = id end end
    table.sort(ids, function(a, b) return Postcards.souvenirs[a].name < Postcards.souvenirs[b].name end)
    local rows, pager, per = self:_slice("gh", ids, 6)
    local cells = {}
    for _, id in ipairs(rows) do
        local sv = Postcards.souvenirs[id]
        local want = s.visitor.request == id
        cells[#cells + 1] = { icon = "souvenirs/" .. id .. ".png", title = sv.name, check = want,
            meta = Quest.rarity(id).name .. " ×" .. have[id] .. (want and T("　它想要这个") or ""), caption = sv.note,
            callback = function()
                local ok, msg = Quest.give(s, id, self.host:now())
                Quest.check(s, self.host:now())
                self.host:saveState(self.state)
                self.host:notify(msg)
                if ok then self:go("attic") else self:render() end
            end }
    end
    local req = s.visitor.request and Postcards.souvenirs[s.visitor.request]
    return { title = T("招待 %s", v.name),
        status = { icon = "visitors/" .. v.id .. (s.visitor.pose or "") .. ".png", icon_size = 72, title = T("%s　·　交情 %d", v.name, Quest.bond(s, v.id)),
            caption = req and T("想要：%s（送对加倍）", req.name) or T("送一件特产，交情 +1；交情到 3 / 5 / 8 有回礼。"),
            meta = T("每位客人只能招待一次") },
        empty = #ids == 0 and { title = T("柜子里没有特产"), caption = T("等阿页带回来一些。") } or nil,
        shelf = { cols = 2, cells = cells, per = per, fit = self:fitter("gh", true) }, pager = pager }
end

--- 每页数量：默认值，界面按屏幕剩余高度回报实际能放的数量（fit）后记住
function Game:per(key, default) self.per_page = self.per_page or {} return self.per_page[key] or default end
--- 事件时间：1 分钟内「刚刚」，1 小时内「N 分钟前」，当天内「N 小时前」，更早用明信片同款「MM-DD HH:MM」；没时间返回 nil
function Game.when(at, now)
    if not at or at <= 0 then return nil end
    now = now or os.time()
    local d = now - at
    if d < 0 then return os.date("%m-%d %H:%M", at) end
    if d < 60 then return T("刚刚") end
    if d < 3600 then return T("%d 分钟前", math.floor(d / 60)) end
    if d < 86400 then return T("%d 小时前", math.floor(d / 3600)) end
    return os.date("%m-%d %H:%M", at)
end

--- 各页卡片高矮不一，量出的条数会随翻页来回跳（页数 4/5 ↔ 4/5 死循环）；shrink 为真时只许往小收，不回弹
function Game:fitter(key, shrink)
    return function(n)
        self.per_page = self.per_page or {}
        local cur = self.per_page[key]
        if shrink and cur and n > cur then return end
        if cur == n or self.closed then return end
        self.per_page[key] = n
        self:render()
    end
end

Game.PARENT = {
    basket = "attic", shop = "attic", wall = "attic", cabinet = "attic",
    scrapbook = "attic", guestbook = "attic",
    shop_item = "shop", card = "wall", souvenir = "cabinet",
    place = "scrapbook", guest = "guestbook",
    quests = "attic", achievements = "attic", bookwall = "attic", guest_here = "attic",
}

function Game:view()
    if self.page == "basket" and self.state.sprite.status == "away" then self.page, self.attic_page = "attic", 1 end
    local v = self["_" .. self.page](self)
    -- 子页面不再放「回阁楼」按钮：标题栏左侧是返回（无 back 时关闭）；右侧是 switch，收藏册另有 extra 切视图。
    local parent = Game.PARENT[self.page]
    if parent then v.back = function() self:go(parent) end end
    v.on_close = function() self.closed = true self:_disarm() end
    return v
end

function Game:render(force)
    if self.closed or self.asleep then return end
    if not force and not self:_front() then
        -- setHidden(true) 由 setHidden(false) 负责补画；栈顶被别的窗口占着则自己盯。
        if not self.hidden then self:_watchFront() end
        self:_arm()
        return
    end
    local Timing = require("papersprite.ui.timing")
    local page = self.page
    local v = Timing.span("view", page, function()
        return self:view()
    end)
    local key = viewKey(v)
    -- 定时器或补算后文案/画面没变，就不走 Host:showScreen，避免无条件重建。
    if not force and key == self._view_key then
        self:_arm()
        return
    end
    self._view_key = key
    self.host:showScreen(v)
    self:_arm()
    local sh = Timing.last.showScreen
    local vw = Timing.last.view
    local miss = Timing.last.compose_miss
    Timing.record("render_total", (vw and vw.ms or 0) + (sh and sh.ms or 0), string.format(
        "page=%s view=%.1fms show=%.1fms compose_miss=%s",
        tostring(page), vw and vw.ms or -1, sh and sh.ms or -1,
        miss and string.format("%.1fms", miss.ms) or "none"))
end

return Game
