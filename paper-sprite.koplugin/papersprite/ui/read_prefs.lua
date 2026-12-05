-- SPDX-License-Identifier: MIT
--[[-- 用户开关：允许打扰、伴读（角落 / 透明度 / 静态）、托管。存在宿主设置里，不进游戏存档。 --]]
local P = {}

local CORNERS = { "sw", "se", "nw", "ne" }
P.CORNER_NAME = { sw = "左下", se = "右下", nw = "左上", ne = "右上" }

-- 伴读大小：百分比，100% = 短边的 28%（旧版「大」，默认，老用户不变）。
P.SIZE_BASE = 0.28
P.SIZE_MIN, P.SIZE_MAX, P.SIZE_STEP = 30, 200, 5
local LEGACY_SIZE = { s = 57, m = 79, l = 100 }

-- 宿主无状态，伴读每帧要读好几个设置：共用一个实例。
local host
function P.host()
    host = host or require("papersprite.host.moon").new()
    return host
end

function P.get(key, default) return P.host():getSetting(key, default) end

function P.set(key, value) P.host():setSetting(key, value) end

function P.disturb() return P.get("disturb", false) == true end

function P.companion() return P.get("companion", false) == true end

function P.static() return P.get("companion_static", false) == true end

function P.autopilot() return P.get("autopilot", false) == true end

function P.corner()
    local c = P.get("companion_corner", "sw")
    for _, x in ipairs(CORNERS) do if x == c then return c end end
    return "sw"
end

function P.cornerName()
    return require("papersprite.l10n")(P.CORNER_NAME[P.corner()] or "左下")
end

local function clampSize(n)
    n = math.floor(n)
    if n < P.SIZE_MIN then return P.SIZE_MIN end
    if n > P.SIZE_MAX then return P.SIZE_MAX end
    return n
end

-- 兼容旧版 "s" / "m" / "l"。
function P.size()
    local v = P.get("companion_size", 100)
    if LEGACY_SIZE[v] then return LEGACY_SIZE[v] end
    local n = tonumber(v)
    return n and clampSize(n) or 100
end

function P.sizeScale(percent)
    return P.SIZE_BASE * (percent or P.size()) / 100
end

function P.sizeName()
    return string.format("%d%%", P.size())
end

function P.fade()
    local n = tonumber(P.get("companion_fade", 20))
    if not n then return 20 end
    if n < 0 then return 0 end
    if n > 100 then return 100 end
    return math.floor(n)
end

function P.fadeName()
    return string.format("%d%%", P.fade())
end

local function refresh()
    pcall(function()
        local M = require("papersprite.ui.reader_overlay")
        M.refreshCompanion()
        M.poke()
        M.applyAvoid()
    end)
end

function P.toggleDisturb()
    local on = not P.disturb()
    P.set("disturb", on)
    if on then
        local h = P.host()
        local State = require("papersprite.core.state")
        local s = State.load(h:loadState(), h:now())
        require("papersprite.core.disturb").arm(s)
        h:saveState(s)
    end
    refresh()
    return on
end

function P.toggleCompanion()
    P.set("companion", not P.companion())
    refresh()
    return P.companion()
end

function P.toggleStatic()
    P.set("companion_static", not P.static())
    refresh()
    return P.static()
end

function P.toggleAutopilot()
    P.set("autopilot", not P.autopilot())
    refresh()
    return P.autopilot()
end

function P.setCorner(corner)
    for _, value in ipairs(CORNERS) do
        if value == corner then
            P.set("companion_corner", value)
            refresh()
            return
        end
    end
    error("invalid companion corner: " .. tostring(corner))
end

function P.setSize(size)
    local n = tonumber(size)
    if not n then
        error("invalid companion size: " .. tostring(size))
    end
    P.set("companion_size", clampSize(n))
    refresh()
end

function P.setFade(fade)
    local n = tonumber(fade)
    if not n then
        error("invalid companion fade: " .. tostring(fade))
    end
    n = math.floor(n)
    if n < 0 then n = 0 end
    if n > 100 then n = 100 end
    P.set("companion_fade", n)
    refresh()
end

return P
