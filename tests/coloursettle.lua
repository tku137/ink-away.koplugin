-- Test display ownership without hardware. The fake worker remains busy while
-- the parent paints into its private buffer and queues a live refresh.
local Settle = require("ink/coloursettle")
local function buffer()
    return {
        copy = function(self)
            return setmetatable({ value = self.value }, { __index = self })
        end,
        blitFrom = function(self, other) self.value = other.value end,
        getWidth = function() return 100 end,
        getHeight = function() return 150 end,
        free = function(self) self.freed = true end,
    }
end
local native = buffer()
native.value = "blue"
local screen = {
    bb = native, fd = 9, data = {}, marker = 0,
    getRotationMode = function() return 0 end,
    waveform_fast = 1, waveform_a2 = 2, waveform_ui = 3, waveform_partial = 4,
    mech_wait_update_complete = function() return 0 end,
}
local shown = {}
function screen:mech_refresh(...) shown[#shown + 1] = { ... } end
local refresh = screen.mech_refresh
local jobs = {}
local backend = { start = function(fb, _, request, marker)
    local job = { marker = marker or fb.marker + 1, request = request }
    function job:poll(wait)
        if wait or self.ready then return not self.uncertain, true end
    end
    jobs[#jobs + 1] = job
    return job
end }
local ui = { scheduleIn = function() end, unschedule = function() end }
local settle = Settle.new(screen, ui, refresh, function() end, backend)
assert(settle:start({ false, 4, 10, 10, 20, 20, true }))
local shadow = screen.bb
assert(shadow ~= native and shadow.value == "blue")
shadow.value = "new blue ink"
screen:mech_refresh(false, 1, 0, 0, 10, 10)
screen:mech_refresh(false, 1, 5, 5, 20, 20)
assert(not settle:poll(false) and #shown == 0 and native.value == "blue")
jobs[1].ready = true
assert(settle:poll(false) and screen.bb == native and shadow.freed)
assert(screen.marker == 1 and screen.dont_wait_for_marker == 1 and native.value == "new blue ink")
assert(screen.mech_refresh == refresh and #shown == 1 and shown[1][5] == 25 and shown[1][6] == 25)

-- A failed acknowledgement keeps source ownership until recovery confirms
-- the same marker, then restores the normal refresh path.
assert(settle:start({ false, 4, 17, 18, 30, 30, true }))
jobs[2].ready, jobs[2].uncertain = true, true
assert(not settle:poll(false) and screen.bb ~= native and #shown == 1)
assert(jobs[3].marker == 2 and not jobs[3].request)
assert(settle:drain() and screen.bb == native and screen.marker == 2 and settle.disabled)
assert(#shown == 2 and shown[2][3] == 17 and shown[2][7])
print("coloursettle: 11 checks, 0 failures")
