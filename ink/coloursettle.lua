-- Serial MTK refreshes for notebook colour settling.
-- Drawing and input stay on the main loop, painting into a private copy.
local logger = require("logger")
local Settle = {}
Settle.__index = Settle
local POLL_SEC = 0.02
local mutations = {
    "setRotationMode", "setHWRotation", "reinit", "close", "setViewport",
    "toggleNightMode", "setHWNightmode", "toggleHWDithering", "toggleSWDithering",
}

function Settle.supported(screen)
    local rotation = screen:getRotationMode()
    return screen.fd and screen.fd >= 0 and screen.data and screen.bb and screen.bb.copy
        and type(screen.mech_refresh) == "function" and type(screen.marker) == "number"
        and not (screen.viewport or screen.full_bb or screen.forced_rotation or screen.night_mode)
        and (rotation == 0 or rotation == 2) and type(screen.mech_wait_update_complete) == "function"
        and (not screen.getMxcWaitForBypass or not screen:getMxcWaitForBypass())
end

function Settle.new(screen, ui, backend)
    local self = setmetatable({ screen = screen, ui = ui, backend = backend }, Settle)
    self.tick = function() self:poll(false) end
    return self
end

function Settle:disarm()
    local arm = self.armed
    if not arm then return end
    if self.screen.mech_refresh == arm.wrapper then self.screen.mech_refresh = arm.previous end
    self.ui:unschedule(arm.expire)
    self.armed = nil
end

-- UIManager invokes this after painting and then submits its ordinary refresh
-- queue. Match the dithered partial update for these pixels, including a
-- request UIManager has merged with a neighbouring rectangle.
function Settle:arm(rect)
    if self.job or self.disabled then return end
    self:disarm()
    local screen = self.screen
    local x, y, w, h = screen:calculateRealCoordinates(rect.x, rect.y, rect.w, rect.h)
    local original = screen.mech_refresh
    local arm = { previous = rawget(screen, "mech_refresh") }
    arm.wrapper = function(fb, flash, waveform, left, top, width, height, dither)
        if self.armed == arm and not flash and dither and waveform == screen.waveform_partial
                and left <= x and top <= y and left + width >= x + w and top + height >= y + h then
            self:disarm()
            self.refresh = original
            if self:start({ flash, waveform, left, top, width, height, dither }) then return end
        end
        return original(fb, flash, waveform, left, top, width, height, dither)
    end
    arm.expire = function() if self.armed == arm then self:disarm() end end
    self.armed, screen.mech_refresh = arm, arm.wrapper
    self.ui:nextTick(arm.expire)
end

function Settle:installHooks()
    local screen = self.screen
    local hooks = {}
    local function hook(name, wrap)
        local original = screen[name]
        if type(original) ~= "function" then return end
        local wrapper = function(fb, ...)
            if self.hooks == hooks then return wrap(original, fb, ...) end
            return original(fb, ...)
        end
        hooks[name] = { previous = rawget(screen, name), wrapper = wrapper }
        screen[name] = wrapper
    end
    hook("mech_refresh", function(_, _, ...) self:queue({ ... }) end)
    local function drain(original, fb, ...)
        assert(self:drain(), "Cannot establish completion of the colour refresh")
        return original(fb, ...)
    end
    hook("refreshWaitForLastImp", drain)
    for _, name in ipairs(mutations) do hook(name, drain) end
    self.hooks = hooks
    screen.bb = self.shadow
end

function Settle:release()
    local screen = self.screen
    self.ui:unschedule(self.tick)
    for name, hook in pairs(self.hooks) do
        if screen[name] == hook.wrapper then screen[name] = hook.previous end
    end
    self.hooks = nil
    screen.bb = self.native
    self.shadow:free()
    self.native, self.shadow = nil, nil
end

function Settle:queue(r)
    local p, screen = self.pending, self.screen
    if not p then self.pending = r; return end
    local x, y = math.min(p[3], r[3]), math.min(p[4], r[4])
    p[5] = math.max(p[3] + p[5], r[3] + r[5]) - x
    p[6] = math.max(p[4] + p[6], r[4] + r[6]) - y
    p[3], p[4] = x, y
    p[7] = p[7] or r[7]
    if p[1] or r[1] then
        p[1], p[2] = true, screen.waveform_full
    elseif (p[7] or p[2] == screen.waveform_partial or r[2] == screen.waveform_partial) then
        p[2] = screen.waveform_partial
    elseif p[2] ~= r[2] then
        p[2] = screen.waveform_ui
    end
end

function Settle:start(r)
    local screen = self.screen
    if self.disabled or self.job or not Settle.supported(screen) then return false end
    local copied, shadow = pcall(screen.bb.copy, screen.bb)
    if not copied then return false end
    self.native, self.shadow = screen.bb, shadow
    self.fd, self.data, self.rotation = screen.fd, screen.data, screen:getRotationMode()
    local ok, job = pcall(function()
        self.backend = self.backend or require("ink/colourworker")
        return self.backend.start(screen, self.refresh, r)
    end)
    if not ok or not job then
        shadow:free()
        self.native, self.shadow = nil, nil
        self.disabled = true
        logger.warn("Ink Away: could not start colour worker", not ok and job or "")
        return false
    end
    self.job, self.active = job, r
    self:installHooks()
    self.ui:scheduleIn(POLL_SEC, self.tick)
    return true
end

function Settle:poll(wait, discard)
    local job = self.job
    if not job then return true end
    if self.failed then return false end
    local fenced, refreshed = job:poll(wait)
    if fenced == nil then
        self.ui:scheduleIn(POLL_SEC, self.tick)
        return false
    end
    local screen = self.screen
    if screen.bb ~= self.shadow or screen.fd ~= self.fd or screen.data ~= self.data
            or screen:getRotationMode() ~= self.rotation then
        self.failed = true
        logger.warn("Ink Away: colour worker lost framebuffer ownership")
        return false
    end
    if not fenced then
        if not self.recovering then
            local ok, recovery = pcall(self.backend.start, screen, self.refresh, nil, job.marker)
            if ok and recovery then
                self.job, self.recovering = recovery, true
                if wait then return self:poll(true, discard) end
                self.ui:scheduleIn(POLL_SEC, self.tick)
                return false
            end
        end
        self.failed = true
        logger.warn("Ink Away: could not confirm colour refresh completion")
        return false -- Preserve the shadow and do not write into still-owned memory.
    end

    screen.marker, screen.dont_wait_for_marker = job.marker, job.marker
    if not discard then
        self.native:blitFrom(self.shadow, 0, 0, 0, 0, self.shadow:getWidth(), self.shadow:getHeight())
    end
    self:release()
    if not refreshed or self.recovering then
        self.disabled = true
        logger.warn("Ink Away: colour worker stopped after a failed or recovered refresh")
        if not discard then self:queue(self.active) end
    end
    local pending = self.pending
    self.job, self.active, self.pending, self.recovering = nil, nil, nil, nil
    if pending and not discard then
        -- DU catch-up is fast once the colour update is fenced. A pending
        -- quality update goes through the worker too during normal writes.
        local fast = not pending[1] and not pending[7]
            and (pending[2] == screen.waveform_fast or pending[2] == screen.waveform_a2)
        if fast or wait or not self:start(pending) then
            self.refresh(screen, unpack(pending, 1, 7))
        end
    end
    return true
end

function Settle:drain(discard)
    self:disarm()
    self.ui:unschedule(self.tick)
    return self:poll(true, discard)
end

return Settle
