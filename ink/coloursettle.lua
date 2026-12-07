-- Serial MTK refresh ownership, used only while the notebook probe is active.
-- Drawing and input stay on the main loop, painting into a private copy.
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
        and not (screen.viewport or screen.full_bb or screen.forced_rotation or screen.night_mode)
        and (rotation == 0 or rotation == 2) and type(screen.mech_wait_update_complete) == "function"
        and (not screen.getMxcWaitForBypass or not screen:getMxcWaitForBypass())
end

function Settle.new(screen, ui, refresh, report, backend)
    local self = setmetatable({
        screen = screen, ui = ui, refresh = refresh, report = report,
        backend = backend or require("ink/colourworker"),
    }, Settle)
    self.tick = function() self:poll(false) end
    return self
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
    local ok, job = pcall(self.backend.start, screen, self.refresh, r)
    if not ok or not job then
        shadow:free()
        self.native, self.shadow = nil, nil
        self.disabled = true
        return false
    end
    self.job, self.active = job, r
    self:installHooks()
    self.report("worker dispatched")
    self.ui:scheduleIn(POLL_SEC, self.tick)
    return true
end

function Settle:poll(wait)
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
        self.report("worker lost framebuffer ownership")
        return false
    end
    if not fenced then
        if not self.recovering then
            local ok, recovery = pcall(self.backend.start, screen, self.refresh, nil, job.marker)
            if ok and recovery then
                self.job, self.recovering = recovery, true
                self.report("worker recovering completion")
                if wait then return self:poll(true) end
                self.ui:scheduleIn(POLL_SEC, self.tick)
                return false
            end
        end
        self.failed = true
        self.report("worker has no confirmed display completion")
        return false -- Preserve the shadow and do not write into still-owned memory.
    end

    screen.marker, screen.dont_wait_for_marker = job.marker, job.marker
    self.native:blitFrom(self.shadow, 0, 0, 0, 0, self.shadow:getWidth(), self.shadow:getHeight())
    self:release()
    if not refreshed or self.recovering then
        self.disabled = true
        self:queue(self.active)
    end
    local pending = self.pending
    self.job, self.active, self.pending, self.recovering = nil, nil, nil, nil
    self.report("worker fenced")
    if pending then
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

function Settle:drain()
    self.ui:unschedule(self.tick)
    return self:poll(true)
end

return Settle
