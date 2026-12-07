-- Development-only timing probe for the Libra Colour. The normal run observes
-- the display calls; the control suppresses only the idle reconcile refresh.
local Time = require("ui/time")
local logger = require("logger")
local Probe = {}
Probe.__index = Probe

function Probe:record(message, at)
    if #self.events < 512 then
        self.events[#self.events + 1] = string.format("t=%.2f %s", (at or self:now()) - self.started_at, message)
    else
        self.omitted = self.omitted + 1
    end
end

function Probe:now()
    return Time.to_ms(Time.now())
end

function Probe:reconcile(x, y, w, h, mode)
    self:record("reconcile " .. mode .. (self.skip and " skipped" or " requested"))
    if not self.skip then
        x, y, w, h = self.screen:calculateRealCoordinates(x, y, w, h)
        self.expected = { x = x, y = y, w = w, h = h, time = self:now() }
    end
end

function Probe.start(screen, mode, owner)
    local self = setmetatable({
        screen = screen, mode = mode, skip = mode == "skip", hooks = {}, events = {}, omitted = 0,
        downs = 0, ups = 0, points = 0, commits = 0, active = true,
    }, Probe)
    self.started_at = self:now()
    local function hook(name, wrap)
        local original = screen[name]
        if type(original) ~= "function" then return end
        local wrapper = function(fb, ...)
            if self.active then return wrap(original, fb, ...) end
            return original(fb, ...)
        end
        self.hooks[name] = { previous = rawget(screen, name), wrapper = wrapper }
        screen[name] = wrapper
    end
    for _, kind in ipairs({ "submission", "complete" }) do
        hook("mech_wait_update_" .. kind, function(original, fb, marker, ...)
            local started = self:now()
            local result = original(fb, marker, ...)
            local elapsed = self:now() - started
            if self.reconciling or elapsed >= 20 then
                self:record(string.format("wait_%s marker=%s ms=%.2f rc=%s", kind,
                    tostring(marker), elapsed, tostring(result)), started)
            end
            return result
        end)
    end
    hook("mech_refresh", function(original, fb, flash, waveform, x, y, w, h, dither)
        local started, r = self:now(), self.expected
        local matched = r and started - r.time < 350
            and x <= r.x and y <= r.y and x + w >= r.x + r.w and y + h >= r.y + r.h
            and waveform ~= fb.waveform_fast and waveform ~= fb.waveform_a2
        if matched then self.expected = nil end
        if mode == "worker" and matched and not flash and dither and waveform == fb.waveform_partial
                and not (owner.closing or owner.capturing or (owner._pen_state and owner._pen_state.down)) then
            if not self.settle then
                local Settle = require("ink/coloursettle")
                self.settle = Settle.new(screen, require("ui/uimanager"), original, function(event)
                    self:record(event)
                    if event == "worker dispatched" then self.worker_busy = true end
                    if event == "worker fenced" then self.worker_busy = false end
                end)
            end
            if self.settle:start({ flash, waveform, x, y, w, h, dither }) then return end
            self:record("worker unavailable; using normal refresh")
        end
        self.reconciling = matched
        local result = original(fb, flash, waveform, x, y, w, h, dither)
        self.reconciling = nil
        local elapsed = self:now() - started
        if matched or elapsed >= 20 then
            self:record(string.format("refresh %s marker=%s waveform=%s dither=%s ms=%.2f",
                matched and "reconcile" or "other", tostring(fb.marker), tostring(waveform),
                tostring(dither), elapsed), started)
        end
        return result
    end)
    return self
end

function Probe:contact(action)
    if action == "down" then self.downs = self.downs + 1
    elseif action == "up" then self.ups = self.ups + 1
    else return end
    self:record("pen " .. action .. (self.worker_busy and " during worker" or ""))
end

function Probe:commit()
    self.commits = self.commits + 1
    self:record("stroke committed points_total=" .. self.points)
end

function Probe:finish(reason)
    if self.settle then assert(self.settle:drain(), "Cannot close the colour probe before a confirmed refresh") end
    self.active = false
    for name, hook in pairs(self.hooks) do
        if self.screen[name] == hook.wrapper then self.screen[name] = hook.previous end
    end
    self.hooks = {}
    local prefix = "Ink Away settle probe"
    logger.warn(prefix, self.skip and "control" or self.mode, reason,
        string.format("down=%d up=%d points=%d commits=%d omitted=%d", self.downs, self.ups,
            self.points, self.commits, self.omitted))
    -- Keep output out of the input and refresh paths while measuring.
    for _, event in ipairs(self.events) do logger.warn(prefix, event) end
end

return Probe
