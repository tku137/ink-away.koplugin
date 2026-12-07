-- A native refresh can run long after the Lua request returned. Check that the
-- probe measures the actual wait and restores the native callbacks on stop.
local ms, log = 0, {}
package.loaded["ui/time"] = { now = function() return ms end, to_ms = function(t) return t end }
package.loaded.logger = { warn = function(...) log[#log + 1] = table.concat({ ... }, " ") end }
local Probe = require("ink/settleprobe")
local screen = {
    waveform_fast = 1,
    waveform_a2 = 2,
    calculateRealCoordinates = function(_, x, y, w, h) return x + 10, y, w, h end,
    mech_wait_update_complete = function() ms = ms + 320; return 0 end,
}
function screen:mech_refresh(_, waveform)
    if waveform == 3 then
        self.marker = 7
        return self:mech_wait_update_complete(self.marker)
    end
end
local refresh = screen.mech_refresh
local probe = Probe.start(screen, false)
probe:reconcile(40, 50, 20, 20, "partial")
screen:mech_refresh(false, 1, 50, 50, 20, 20)
screen:mech_refresh(false, 3, 10, 10, 20, 20)
assert(probe.expected, "unrelated refresh consumed the reconcile")
assert(screen:mech_refresh(false, 3, 48, 48, 24, 24, true) == 0)
probe:contact("down")
probe.points = 3
probe:contact("up")
probe:commit()
probe:finish("test")
assert(screen.mech_refresh == refresh)
local report = table.concat(log, "\n")
assert(report:find("refresh reconcile marker=7") and report:find("wait_complete marker=7 ms=320.00"))
assert(report:find("down=1 up=1 points=3 commits=1"))
probe = Probe.start(screen, true)
probe:reconcile(40, 50, 20, 20, "partial")
assert(not probe.expected and probe.events[1]:find("partial skipped"))
probe:finish("test")
print("settleprobe: 6 checks, 0 failures")
