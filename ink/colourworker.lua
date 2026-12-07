-- One regional MTK update in a subprocess. The caller retains the native
-- framebuffer until poll() returns proof of the expected marker's completion.
local ffi = require("ffi")
require("ffi/posix_h")
local util = require("ffi/util")
local Time = require("ui/time")

local C = ffi.C
ffi.cdef[[int socketpair(int domain, int type, int protocol, int sv[2]);]]
local MSG_NOSIGNAL, MSG_DONTWAIT = 0x4000, 0x40 -- Linux socket flags
local Worker = {}

function Worker.start(screen, refresh, request, marker)
    local fds = ffi.new("int[2]")
    if C.socketpair(C.AF_UNIX, C.SOCK_SEQPACKET + C.SOCK_CLOEXEC, 0, fds) ~= 0 then return end
    local parent, child = tonumber(fds[0]), tonumber(fds[1])
    local expected = marker or (screen.marker % 0xffffffff + 1)
    local spawned, pid = pcall(util.runInSubProcess, function()
        C.close(parent)
        -- The parent may fail in an after-fork hook. It must explicitly
        -- authorize the child before anything reaches the driver.
        local gate = ffi.new("char[1]")
        local count
        repeat count = C.read(child, gate, 1) until count >= 0 or ffi.errno() ~= C.EINTR
        if count ~= 1 then return end
        local native_wait = screen.mech_wait_update_complete
        local fenced
        function screen:mech_wait_update_complete(value, ...)
            local started = Time.now()
            local rc = native_wait(self, value, ...)
            if value == expected then
                -- A timed-out driver can consume the marker without completing it.
                fenced = tonumber(rc) == 0 and Time.to_ms(Time.now() - started) < 10000
            end
            return rc
        end
        local ok = true
        if request then
            ok = pcall(refresh, screen, unpack(request, 1, 7))
        end
        -- A FULL Kaleido update already waits in refresh(). Both the regular
        -- partial path and recovery still need a native fence here.
        if not request or (fenced == nil and screen.marker == expected) then
            screen:mech_wait_update_complete(expected)
        end
        local reply = ffi.new("uint32_t[2]", { fenced and expected or 0, ok and 1 or 0 })
        C.send(child, reply, ffi.sizeof(reply), MSG_NOSIGNAL)
        C.close(child)
    end)
    C.close(child)
    if not spawned or type(pid) ~= "number" or pid <= 0 then
        C.close(parent)
        return
    end

    local sent
    repeat sent = C.send(parent, "G", 1, MSG_NOSIGNAL) until sent >= 0 or ffi.errno() ~= C.EINTR
    if sent ~= 1 then C.close(parent) end
    local job = { marker = expected }
    function job:poll(wait)
        while true do
            ffi.errno(0)
            local done = util.isSubProcessDone(pid, wait)
            local errno = ffi.errno()
            if not done then return nil end
            if errno == 0 or errno == 10 then break end -- ECHILD: already reaped
            if errno ~= C.EINTR then error("Cannot reap colour worker: errno " .. errno) end
            if not wait then return nil end
        end
        if sent ~= 1 then return false end
        local reply = ffi.new("uint32_t[2]")
        local n
        repeat n = C.recv(parent, reply, ffi.sizeof(reply), MSG_DONTWAIT)
        until n >= 0 or ffi.errno() ~= C.EINTR
        C.close(parent)
        if n ~= ffi.sizeof(reply) or reply[0] ~= expected then return false end
        -- The fence can succeed even when a refresh raised. Keep the two
        -- results distinct so the controller can repaint a failed update.
        return true, reply[1] == 1
    end
    return job
end

return Worker
