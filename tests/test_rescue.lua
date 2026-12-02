-- THE FLEET RESCUE (the user's ruling, 2026-12-01; the Head Engineer's design review). An unsaved kill strands a
-- turtle flying away from any loaded chunk: its chunky ticket does not come back and its computer never runs again
-- (T2 w1-flight-kill-crash-d; replay-k's node_269/449/461/487, payload-i's four). The server notices a turtle it has
-- not heard for RESCUE_SILENT_MS -- counted from when it could have heard it -- outside the base, and sends an idle
-- support to follow the turtle's own route until it meets it or hears it; its chunky ticket wakes it.
local stub = require("tests.stub_cc")
local proto

local NOW = 5000000000

local function server()
    stub.install({})
    proto = require("protocol")
    local savedEpoch = os.epoch
    local clock = NOW
    os.epoch = function() return clock end
    _G.__CC_SERVER_TEST = true
    package.loaded["central_server"] = nil
    package.loaded["waypoints"] = nil
    local T = require("central_server")._test
    T.sent = {}
    T.state.modem = { isOpen = function() return true end, open = function() end,
        transmit = function(ch, reply, body) T.sent[#T.sent + 1] = { channel = ch, body = body } end }
    T.state.startedAt = NOW - 3600000          -- the server has been up an hour
    local function at(ms) clock = NOW + ms end
    local restore = function() os.epoch = savedEpoch; _G.__CC_SERVER_TEST = nil; package.loaded["central_server"] = nil end
    return T, at, restore
end

-- A miner silent `silentS` at `pos`, on a MINE job flying to sector (sx, sz).
local function miner(T, id, pos, silentS, sx, sz)
    T.state.registry[id] = { id = id, role = proto.ROLE.MINER, status = proto.STATUS.IDLE, online = false, fuel = 90000,
        lastSeen = NOW - silentS * 1000, position = pos }
    local jid = "job_" .. id
    T.state.jobs[jid] = { id = jid, type = proto.JOB.MINE, status = "IN_PROGRESS", assignedTo = id, params = {},
        history = {}, updatedAt = NOW }
    T.state.miningZones[jid] = { lastAssignments = { [id] = { x = sx, z = sz } } }
    return jid
end

local function support(T, id, dx)
    T.state.registry[id] = { id = id, role = proto.ROLE.SUPPORT, status = proto.STATUS.IDLE, online = true, fuel = 90000,
        lastSeen = NOW, dock = { x = 154 + dx, z = -2793, bay = 1, row = "B" }, position = { x = 154 + dx, y = 67, z = -2793 },
        dockedSinceJob = true }
end

-- A delivery and its own support out together at 250,60,-2728, both halves of their job live; heard, or silent 300 s.
local function ownPair(T, heard)
    local seen = heard and NOW or NOW - 300000
    T.state.registry["node_34"] = { id = "node_34", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = heard,
        fuel = 90000, lastSeen = seen, dock = { x = 154, y = 67, z = -2810, bay = 1, row = "B" }, position = { x = 250, y = 60, z = -2728 } }
    T.state.registry["node_52"] = { id = "node_52", role = proto.ROLE.SUPPORT, status = proto.STATUS.IDLE, online = heard,
        fuel = 90000, lastSeen = seen, dock = { x = 153, y = 67, z = -2793, bay = 1, row = "B" }, position = { x = 250, y = 60, z = -2729 } }
    T.state.jobs["job_1"] = { id = "job_1", type = proto.JOB.DELIVER, status = "IN_PROGRESS", assignedTo = "node_34",
        linkedJob = "job_2", params = { destination = { x = 250, y = 67, z = -2700 } }, history = {}, updatedAt = NOW }
    T.state.jobs["job_2"] = { id = "job_2", type = proto.JOB.SUPPORT_FOLLOW, status = "IN_PROGRESS", assignedTo = "node_52",
        params = { partnerId = "node_34", masterJobId = "job_1" }, history = {}, updatedAt = NOW }
end

local function assigns(T, mtype)
    local out = {}
    for _, m in ipairs(T.sent) do
        local ok, d = pcall(textutils.unserialise, m.body)
        if ok and type(d) == "table" and d.type == (mtype or proto.MSG.JOB_ASSIGN) then out[#out + 1] = d end
    end
    return out
end

return {
    ["a miner silent 2 min on a sky lane gets a rescue, given to an idle support, along its own route"] = function(assert_eq)
        local T, at, restore = server()
        miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 130, 544, -1664)
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local a = assigns(T)
        restore()
        assert_eq(#a, 1, "one rescue sent (" .. #a .. ")")
        local p = a[1] and a[1].payload and a[1].payload.params or {}
        assert_eq(a[1] and a[1].to, "node_301", "to the idle support")
        assert_eq(a[1] and a[1].payload.jobType, proto.JOB.RESCUE, "a RESCUE job")
        assert_eq(p.targets and p.targets[1], "node_269", "for the silent miner")
        assert_eq(p.y, 210, "at its height")
        assert_eq(p.via, "sky", "by the sky")
        assert_eq((p.toX or 0) .. "," .. (p.toZ or 0), "552,-1656", "towards its sector's stand (its route's far end)")
    end,

    ["silence is counted from the server's own start"] = function(assert_eq)
        local T, at, restore = server()
        T.state.startedAt = NOW - 60000             -- up a minute: it could not have heard it for longer
        miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 600, 544, -1664)
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local n = #assigns(T)
        restore()
        assert_eq(n, 0, "no rescue a minute after a restart (" .. n .. ")")
    end,

    ["a turtle in the base with no job, or one still heard, is not rescued"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_10"] = { id = "node_10", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = false,
            fuel = 90000, lastSeen = NOW - 300000, position = { x = 154, y = 67, z = -2810 } }   -- on its dock: no route out
        miner(T, "node_11", { x = 552, y = 210, z = -2425 }, 30, 544, -1664)      -- heard 30 s ago
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local n = #assigns(T)
        restore()
        assert_eq(n, 0, "no rescue (" .. n .. ")")
    end,

    ["two stranded in one chunk get one rescue"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_213"] = { id = "node_213", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = false,
            fuel = 90000, lastSeen = NOW - 300000, position = { x = 233, y = 60, z = -2785 } }
        T.state.registry["node_234"] = { id = "node_234", role = proto.ROLE.SUPPORT, status = proto.STATUS.IDLE, online = false,
            fuel = 90000, lastSeen = NOW - 300000, position = { x = 232, y = 60, z = -2785 } }
        T.state.jobs["job_9"] = { id = "job_9", type = proto.JOB.DELIVER, status = "IN_PROGRESS", assignedTo = "node_213",
            params = { destination = { x = 250, y = 67, z = -2700 } }, history = {}, updatedAt = NOW }
        support(T, "node_301", 0); support(T, "node_302", 1)
        T.registry.strandCheck(os.epoch("utc"))
        local a = assigns(T)
        restore()
        assert_eq(#a, 1, "one rescue (" .. #a .. ")")
        local p = a[1] and a[1].payload.params or {}
        assert_eq(#(p.targets or {}), 2, "for both")
        assert_eq(p.via, "tunnel", "through the tunnel")
        assert_eq(p.y, 60, "at its height")
    end,

    ["at most three rescues at once; the rest wait their turn"] = function(assert_eq)
        local T, at, restore = server()
        for i = 1, 4 do miner(T, "node_" .. (260 + i), { x = 552, y = 210, z = -2400 + 64 * i }, 300, 544, -1664) end
        for i = 1, 4 do support(T, "node_" .. (300 + i), i) end
        T.registry.strandCheck(os.epoch("utc"))
        local first = #assigns(T)
        -- one rescue ends: the next goes
        local jid
        for id, j in pairs(T.state.jobs) do if j.type == proto.JOB.RESCUE and j.assignedTo then jid = id; break end end
        T.sent = {}
        T.jobQueue.complete(jid)
        at(5000); T.registry.strandCheck(os.epoch("utc"))
        local next = #assigns(T)
        restore()
        assert_eq(first, 3, "three at once (" .. first .. ")")
        assert_eq(next, 1, "the fourth goes when one ends (" .. next .. ")")
    end,

    ["a stranded turtle heard again: its rescuer is told, again until it is done"] = function(assert_eq)
        local T, at, restore = server()
        miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 130, 544, -1664)
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        T.sent = {}
        at(60000); T.registry.rescueHeard("node_269")
        local done1 = #assigns(T, proto.MSG.RESCUE_DONE)
        at(75000); T.registry.rescueHeard("node_301")          -- the rescuer reports: told again
        local done2 = #assigns(T, proto.MSG.RESCUE_DONE)
        restore()
        assert_eq(done1, 1, "RESCUE_DONE to the rescuer when it is heard (" .. done1 .. ")")
        assert_eq(done2, 2, "and again while the rescue is open (" .. done2 .. ")")
    end,

    ["a queued rescue is dropped when its turtle is heard"] = function(assert_eq)
        local T, at, restore = server()
        miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 130, 544, -1664)   -- no support idle: it waits
        T.registry.strandCheck(os.epoch("utc"))
        T.registry.rescueHeard("node_269")
        support(T, "node_301", 0)
        at(5000); T.registry.strandCheck(os.epoch("utc"))
        local n = #assigns(T)
        restore()
        assert_eq(n, 0, "nothing sent once it was heard (" .. n .. ")")
    end,

    -- Sim w3_rescue_flyer (2026-12-01): an unsaved kill restarts the server too, and the server keeps its jobs across a
    -- restart but not its turtles; a turtle that never registers again was unknown to it, so it was never found.
    -- The last places are kept on disk (positions.dat, every 30 s) and a turtle known only from them is a candidate.
    ["a turtle the server knows only from before its restart is rescued"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_9"] = { id = "node_9", role = proto.ROLE.MINER, status = proto.STATUS.TRAVELLING, online = true,
            fuel = 90000, lastSeen = NOW, position = { x = 552, y = 210, z = -2425 } }
        T.registry.savePositions(NOW)
        -- the restart: the registry is empty, the positions are read back
        T.state.registry["node_9"] = nil
        T.state.lastKnown = nil
        T.registry.loadPositions()
        T.state.startedAt = NOW
        local jid = "job_node_9"
        T.state.jobs[jid] = { id = jid, type = proto.JOB.MINE, status = "IN_PROGRESS", assignedTo = "node_9", params = {},
            history = {}, updatedAt = NOW }
        T.state.miningZones[jid] = { lastAssignments = { node_9 = { x = 544, z = -1664 } } }
        support(T, "node_301", 0)
        at(60000);  T.registry.strandCheck(os.epoch("utc"))
        local early = #assigns(T)
        at(130000); T.registry.strandCheck(os.epoch("utc"))
        local a = assigns(T)
        restore()
        assert_eq(early, 0, "not within 120 s of the restart (" .. early .. ")")
        assert_eq(#a, 1, "rescued 120 s after it (" .. #a .. ")")
        local p = a[1] and a[1].payload.params or {}
        assert_eq(p.targets and p.targets[1], "node_9", "the turtle known from before")
        assert_eq(p.y, 210, "at its remembered height")
    end,

    ["a remembered turtle that registers after the restart is not rescued"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_9"] = { id = "node_9", role = proto.ROLE.MINER, status = proto.STATUS.TRAVELLING, online = true,
            fuel = 90000, lastSeen = NOW, position = { x = 552, y = 210, z = -2425 } }
        T.registry.savePositions(NOW)
        T.state.registry["node_9"] = nil
        T.state.lastKnown = nil
        T.registry.loadPositions()
        T.state.startedAt = NOW
        at(20000); T.registry.rescueHeard("node_9")
        support(T, "node_301", 0)
        at(130000); T.registry.strandCheck(os.epoch("utc"))
        local n = #assigns(T)
        restore()
        assert_eq(n, 0, "heard after the restart: no rescue (" .. n .. ")")
    end,

    -- Sim w3_rescue_tunnel (2026-12-01): a pair killed in the tunnel at 250,60,-2728 had last been saved (every 30 s) on the
    -- leg along z -2813, inside the base box -- and was never found. A silent turtle with a job has a route out of
    -- the base whatever its stale place says; one really in the loaded base would have been heard.
    ["a silent turtle on a job is rescued even when its remembered place is inside the base"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_34"] = { id = "node_34", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = false,
            fuel = 90000, lastSeen = NOW - 300000, position = { x = 200, y = 60, z = -2813 } }
        T.state.jobs["job_1"] = { id = "job_1", type = proto.JOB.DELIVER, status = "IN_PROGRESS", assignedTo = "node_34",
            params = { destination = { x = 250, y = 67, z = -2700 } }, history = {}, updatedAt = NOW }
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local a = assigns(T)
        restore()
        assert_eq(#a, 1, "rescued (" .. #a .. ")")
        local p = a[1] and a[1].payload.params or {}
        assert_eq((p.toX or 0) .. "," .. (p.toZ or 0), "250,-2700", "along its route to its destination")
    end,

    -- T2 w3-rescue-flight-kill-a (2026-12-02): node_183 was last saved climbing the dispatch hole's column, at
    -- 143,148,-2813, and killed on its lane at 211,200,-2813. The rescue chose "tunnel" from that stale height, went
    -- underground and never reached its chunk: rescue_failed. Sky or tunnel is the ROLE's -- a miner flies, a delivery
    -- or support goes underground -- and a miner's height is its travel band when its remembered one is a climb.
    ["a miner remembered climbing is rescued by the sky at its band"] = function(assert_eq)
        local T, at, restore = server()
        local jid = miner(T, "node_183", { x = 143, y = 148, z = -2813 }, 300, 1920, -2624)
        T.state.jobs[jid].params.travelYOffset = 10
        support(T, "node_104", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local a = assigns(T)
        restore()
        local p = a[1] and a[1].payload.params or {}
        assert_eq(p.via, "sky", "by the sky (" .. tostring(p.via) .. ")")
        assert_eq(p.y, 210, "at its band, 200 + 10 (" .. tostring(p.y) .. ")")
    end,

    ["a delivery is rescued underground whatever height it was last saved at"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_34"] = { id = "node_34", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = false,
            fuel = 90000, lastSeen = NOW - 300000, position = { x = 250, y = 67, z = -2700 } }
        T.state.jobs["job_1"] = { id = "job_1", type = proto.JOB.DELIVER, status = "IN_PROGRESS", assignedTo = "node_34",
            params = { destination = { x = 250, y = 67, z = -2700 } }, history = {}, updatedAt = NOW }
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local a = assigns(T)
        restore()
        local p = a[1] and a[1].payload.params or {}
        assert_eq(p.via, "tunnel", "underground (" .. tostring(p.via) .. ")")
        assert_eq(p.y, 60, "at the tunnel's height (" .. tostring(p.y) .. ")")
    end,

    ["a rescue that never hears its turtle raises NEEDS HANDS naming the place"] = function(assert_eq)
        local T, at, restore = server()
        miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 130, 544, -1664)
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local jid
        for id, j in pairs(T.state.jobs) do if j.type == proto.JOB.RESCUE then jid = id end end
        T.jobQueue.fail(jid, "rescue_failed", false)
        local t = T.state.registry["node_269"]
        restore()
        assert_eq(tostring(t.needsHands), "rescue_failed: node_269 not heard at 552,210,-2425", "NEEDS HANDS (" .. tostring(t.needsHands) .. ")")
    end,

    -- A STRANDED TURTLE KEEPS ITS JOB (the Head Engineer's ruling, 2026-12-02). Two timers took a silent turtle's job:
    -- turtle_timeout at HEARTBEAT_TIMEOUT and the 5-min absent requeue. T2 replay-k re-judged: the absent requeue took
    -- job_0207/0220/0208/0212 at 23:38:06 from four miners that booted 0.5-6 min later, slow after a restart burst; each
    -- woke holding its order while the job had gone to someone else. The turtle physically holds the job's goods (a
    -- delivery's ender chest, a miner's loader and sector). While a rescue for it is in line or out, the job stays; it is
    -- released only on a conclusion: the rescue fails, the turtle says it has no job, or a player releases it.
    ["a silent turtle keeps its job while its rescue is out"] = function(assert_eq)
        local T, at, restore = server()
        local jid = miner(T, "node_245", { x = 552, y = 210, z = -2425 }, 300, 544, -1664)
        T.state.registry["node_245"].online = true
        T.state.registry["node_245"].jobId = jid
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        T.registry.checkTimeouts()
        T.jobQueue.checkGhosts()
        at(301000); T.jobQueue.checkGhosts()
        local j = T.state.jobs[jid]
        restore()
        assert_eq(j.status, "IN_PROGRESS", "the job stays (" .. tostring(j.status) .. ")")
        assert_eq(j.assignedTo, "node_245", "with its turtle (" .. tostring(j.assignedTo) .. ")")
    end,

    ["a silent turtle keeps its job while its rescue waits in line"] = function(assert_eq)
        local T, at, restore = server()
        local jid = miner(T, "node_243", { x = 552, y = 210, z = -2425 }, 300, 544, -1664)
        T.state.registry["node_243"].online = true
        T.state.registry["node_243"].jobId = jid
        support(T, "node_301", 0)
        T.state.registry["node_301"].status = proto.STATUS.TRAVELLING     -- busy: the rescue waits
        T.registry.strandCheck(os.epoch("utc"))
        T.registry.checkTimeouts()
        T.jobQueue.checkGhosts()
        at(301000); T.jobQueue.checkGhosts()
        local j, n = T.state.jobs[jid], #assigns(T)
        restore()
        assert_eq(n, 0, "no rescue sent yet (" .. n .. ")")
        assert_eq(j.status, "IN_PROGRESS", "the job stays (" .. tostring(j.status) .. ")")
        assert_eq(j.assignedTo, "node_243", "with its turtle (" .. tostring(j.assignedTo) .. ")")
    end,

    ["a failed rescue sends its turtle's job back to the queue"] = function(assert_eq)
        local T, at, restore = server()
        local jid = miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 300, 544, -1664)
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local rj
        for id, j in pairs(T.state.jobs) do if j.type == proto.JOB.RESCUE then rj = id end end
        T.jobQueue.fail(rj, "rescue_failed", false)
        local j = T.state.jobs[jid]
        restore()
        assert_eq(j.status, "PENDING", "back to the queue (" .. tostring(j.status) .. ")")
        assert_eq(j.assignedTo, nil, "nobody's (" .. tostring(j.assignedTo) .. ")")
    end,

    ["a fleet with no support raises NEEDS HANDS at once, and the job waits"] = function(assert_eq)
        local T, at, restore = server()
        local jid = miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 300, 544, -1664)
        T.state.registry["node_269"].online = true
        T.state.registry["node_269"].jobId = jid
        T.registry.strandCheck(os.epoch("utc"))
        local hands = T.state.registry["node_269"].needsHands
        T.registry.checkTimeouts()
        T.jobQueue.checkGhosts()
        at(301000); T.jobQueue.checkGhosts()
        local j = T.state.jobs[jid]
        restore()
        assert_eq(tostring(hands), "no_support: node_269 silent at 552,210,-2425 and the fleet has no support to send",
            "NEEDS HANDS (" .. tostring(hands) .. ")")
        assert_eq(j.status, "IN_PROGRESS", "the job waits (" .. tostring(j.status) .. ")")
    end,

    ["a player's release sends a stranded turtle's held job back"] = function(assert_eq)
        local T, at, restore = server()
        local jid = miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 300, 544, -1664)
        T.registry.strandCheck(os.epoch("utc"))                -- no support: in line, NEEDS HANDS
        T.registry.release("node_269")
        local j, r = T.state.jobs[jid], T.state.rescueOf["node_269"]
        restore()
        assert_eq(j.status, "PENDING", "back to the queue (" .. tostring(j.status) .. ")")
        assert_eq(r, nil, "and its rescue dropped")
    end,

    ["a turtle a player released is not rescued again until it is heard"] = function(assert_eq)
        local T, at, restore = server()
        miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 300, 544, -1664)
        T.registry.strandCheck(os.epoch("utc"))                -- no support: in line
        T.registry.release("node_269")
        support(T, "node_301", 0)
        at(130000); T.registry.strandCheck(os.epoch("utc"))
        local before = #assigns(T)
        T.registry.rescueHeard("node_269")                     -- alive after all; then silent again
        at(260000); T.registry.strandCheck(os.epoch("utc"))
        local after = #assigns(T)
        restore()
        assert_eq(before, 0, "not rescued again after the release (" .. before .. ")")
        assert_eq(after, 1, "a new silence after it is heard counts again (" .. after .. ")")
    end,

    -- THE RESCUER IS ITS NEW SUPPORT (the Head Engineer's ruling, 2026-12-02). A delivery has no chunk loader of its own:
    -- sim w3_retrace_long_walk (OTHER, 20261201-183330) woke node_34, its rescuer went home on its first word, and
    -- node_34 walked 6-13 blocks alone and froze again -- 10 rescues in 43 min. Woken alone it holds still and says so
    -- ("alone:"); the server pairs it with its rescuer, and the rescue ends when it is docked, not on its first word.
    ["a delivery woken alone is paired with its rescuer, and both are told"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_34"] = { id = "node_34", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = false,
            fuel = 90000, lastSeen = NOW - 300000, position = { x = 250, y = 60, z = -2700 } }
        T.state.jobs["job_1"] = { id = "job_1", type = proto.JOB.DELIVER, status = "IN_PROGRESS", assignedTo = "node_34",
            params = { destination = { x = 250, y = 67, z = -2700 } }, history = {}, updatedAt = NOW }
        support(T, "node_57", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local rj
        for id, j in pairs(T.state.jobs) do if j.type == proto.JOB.RESCUE then rj = id end end
        T.sent = {}
        T.handlers[proto.MSG.STATUS_UPDATE]({ type = proto.MSG.STATUS_UPDATE, from = "node_34", to = "server", seq = 1, ts = 0,
            payload = { detail = "alone: at 249,60,-2700 -- holding still for a partner" } })
        local toD, toS
        for _, m in ipairs(assigns(T, proto.MSG.RESCUE_PAIR)) do
            if m.to == "node_34" then toD = m.payload end
            if m.to == "node_57" then toS = m.payload end
        end
        restore()
        assert_eq(toD and toD.partnerId, "node_57", "the delivery is told its partner is its rescuer")
        assert_eq(toD and toD.jobId, rj, "under the rescue's job")
        assert_eq(toS and toS.partnerId, "node_34", "and the rescuer is told it is the delivery's partner")
    end,

    ["a delivery woken alone with no rescue out gets one at once"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_34"] = { id = "node_34", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = true,
            fuel = 90000, lastSeen = NOW, position = { x = 249, y = 60, z = -2700 } }
        support(T, "node_57", 0)
        T.registry.rescueAlone("node_34", { x = 249, y = 60, z = -2700 })
        local a = assigns(T)
        restore()
        assert_eq(#a, 1, "a rescue sent now, not after a silence (" .. #a .. ")")
        local p = a[1] and a[1].payload.params or {}
        assert_eq(p.targets and p.targets[1], "node_34", "for the delivery")
        assert_eq(p.via, "tunnel", "underground")
    end,

    -- ITS OWN SUPPORT FIRST (sim w3_rescue_tunnel on the pairing build, 2026-12-02). Both halves of a pair were woken by
    -- one rescue; the delivery was paired with the rescuer, and its own support, between the two in a tunnel one wide,
    -- set off home head-on into the rescuer. Neither can dig: both stood there for good.
    ["a delivery woken alone is paired with its own support once that is heard, and the rescuer is sent home"] = function(assert_eq)
        local T, at, restore = server()
        ownPair(T, false)
        support(T, "node_57", 0)
        T.registry.strandCheck(os.epoch("utc"))
        T.sent = {}
        at(60000)
        T.registry.rescueAlone("node_34", { x = 250, y = 60, z = -2728 })
        local early = #assigns(T, proto.MSG.RESCUE_PAIR)
        T.registry.rescueHeard("node_52")                           -- its own support is awake
        T.registry.rescueAlone("node_34", { x = 250, y = 60, z = -2728 })
        local toD, toS, toR, done
        for _, m in ipairs(assigns(T, proto.MSG.RESCUE_PAIR)) do
            if m.to == "node_34" then toD = m.payload end
            if m.to == "node_52" then toS = m.payload end
            if m.to == "node_57" then toR = m.payload end
        end
        for _, m in ipairs(assigns(T, proto.MSG.RESCUE_DONE)) do if m.to == "node_57" then done = true end end
        restore()
        assert_eq(early, 0, "its support not heard yet: it waits for it (" .. early .. ")")
        assert_eq(toD and toD.partnerId, "node_52", "the delivery's partner is its own support")
        assert_eq(toS and toS.partnerId, "node_34", "which is told")
        assert_eq(toR, nil, "the rescuer is nobody's partner")
        assert_eq(done, true, "and is told it is done")
    end,

    ["a delivery woken alone whose own support is docked is paired with a rescuer"] = function(assert_eq)
        local T, at, restore = server()
        ownPair(T, true)
        T.state.registry["node_52"].position = { x = 153, y = 67, z = -2793 }
        T.state.registry["node_52"].status = proto.STATUS.WORKING   -- its half sent again, waiting on its dock
        support(T, "node_57", 0)
        T.registry.rescueHeard("node_52")
        T.registry.rescueAlone("node_34", { x = 249, y = 60, z = -2700 })
        local a = assigns(T)
        restore()
        assert_eq(#a, 1, "a rescue is sent (" .. #a .. ")")
        assert_eq(a[1] and a[1].to, "node_57", "to a support that is free")
    end,

    ["a support that registers out of the base is told the delivery it was with"] = function(assert_eq)
        local T, at, restore = server()
        local function ack(pos, deliveryPos)
            ownPair(T, true)
            T.state.registry["node_34"].position = deliveryPos
            T.sent = {}
            T.handlers[proto.MSG.REGISTER]({ type = proto.MSG.REGISTER, from = "node_52", to = "server", seq = 1, ts = 0,
                payload = { role = proto.ROLE.SUPPORT, fuel = 90000, fuelMax = 100000, position = pos } })
            local a = assigns(T, proto.MSG.REGISTER_ACK)
            return a[1] and a[1].payload.escort
        end
        local out    = ack({ x = 250, y = 60, z = -2729 }, { x = 250, y = 60, z = -2728 })
        local inside = ack({ x = 153, y = 67, z = -2793 }, { x = 250, y = 60, z = -2728 })
        local docked = ack({ x = 250, y = 60, z = -2729 }, { x = 154, y = 67, z = -2810 })
        restore()
        assert_eq(out and out.partnerId, "node_34", "out, its delivery out: told which")
        assert_eq(out and out.jobId, "job_1", "under the pair's job")
        assert_eq(inside, nil, "not when it boots in the base")
        assert_eq(docked, nil, "nor when its delivery is on its dock")
    end,

    ["a support waiting for a delivery that is home is told to go home too"] = function(assert_eq)
        local T, at, restore = server()
        ownPair(T, true)
        local function says()
            T.sent = {}
            T.handlers[proto.MSG.STATUS_UPDATE]({ type = proto.MSG.STATUS_UPDATE, from = "node_52", to = "server", seq = 1, ts = 0,
                payload = { detail = "with: node_34 -- waiting for its word" } })
            return #assigns(T, proto.MSG.RESCUE_DONE)
        end
        local out = says()
        T.state.registry["node_34"].position = { x = 154, y = 67, z = -2810 }
        local docked = says()
        T.state.registry["node_34"].position = { x = 250, y = 60, z = -2728 }
        T.state.jobs["job_2"].status = "CANCELLED"
        local ended = says()
        restore()
        assert_eq(out, 0, "its delivery still out: it waits (" .. out .. ")")
        assert_eq(docked, 1, "its delivery on its dock: go home (" .. docked .. ")")
        assert_eq(ended, 1, "its half ended: go home (" .. ended .. ")")
    end,

    ["a delivery's rescue is not done on its first word, only once it is docked"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_34"] = { id = "node_34", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = false,
            fuel = 90000, lastSeen = NOW - 300000, position = { x = 250, y = 60, z = -2700 } }
        T.state.jobs["job_1"] = { id = "job_1", type = proto.JOB.DELIVER, status = "IN_PROGRESS", assignedTo = "node_34",
            params = { destination = { x = 250, y = 67, z = -2700 } }, history = {}, updatedAt = NOW }
        support(T, "node_57", 0)
        T.registry.strandCheck(os.epoch("utc"))
        T.sent = {}
        at(60000); T.registry.rescueHeard("node_34")
        local early, holdsEarly = #assigns(T, proto.MSG.RESCUE_DONE), T.registry.rescueHolds("node_34")
        at(300000)                                                   -- its real message, through the real handler
        T.handlers[proto.MSG.STATUS_UPDATE]({ type = proto.MSG.STATUS_UPDATE, from = "node_34", to = "server", seq = 1, ts = 0,
            payload = { detail = "docked", position = { x = 154, y = 67, z = -2810 } } })
        local holdsHome = T.registry.rescueHolds("node_34")
        restore()
        assert_eq(early, 0, "its rescuer is not sent home on its first word (" .. early .. ")")
        assert_eq(holdsEarly, true, "and its job is still held")
        assert_eq(holdsHome, false, "docked: the rescue is over for it")
    end,

    ["a rescue that ends with its delivery alive raises no NEEDS HANDS"] = function(assert_eq)
        local T, at, restore = server()
        T.state.registry["node_34"] = { id = "node_34", role = proto.ROLE.DELIVERY, status = proto.STATUS.IDLE, online = false,
            fuel = 90000, lastSeen = NOW - 300000, position = { x = 250, y = 60, z = -2700 } }
        T.state.jobs["job_1"] = { id = "job_1", type = proto.JOB.DELIVER, status = "IN_PROGRESS", assignedTo = "node_34",
            params = { destination = { x = 250, y = 67, z = -2700 } }, history = {}, updatedAt = NOW }
        support(T, "node_57", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local rj
        for id, j in pairs(T.state.jobs) do if j.type == proto.JOB.RESCUE then rj = id end end
        at(60000); T.registry.rescueHeard("node_34")                -- alive, not home
        T.jobQueue.fail(rj, "rescue_failed", false)
        local t, j = T.state.registry["node_34"], T.state.jobs["job_1"]
        restore()
        assert_eq(t.needsHands, nil, "no NEEDS HANDS for a turtle heard (" .. tostring(t.needsHands) .. ")")
        assert_eq(j.status, "IN_PROGRESS", "and its job is not taken (" .. tostring(j.status) .. ")")
    end,

    ["a stranded turtle that says it is recovering gives its job back"] = function(assert_eq)
        local T, at, restore = server()
        local jid = miner(T, "node_269", { x = 552, y = 210, z = -2425 }, 300, 544, -1664)
        support(T, "node_301", 0)
        T.registry.strandCheck(os.epoch("utc"))
        local t = T.state.registry["node_269"]
        t.online, t.jobId, t.lastSeen = true, jid, NOW         -- it registered; the job was re-linked
        T.registry.rescueHeard("node_269")
        T.registry.beginRecovery("node_269")
        local j = T.state.jobs[jid]
        restore()
        assert_eq(j.status, "PENDING", "back to the queue on its own word (" .. tostring(j.status) .. ")")
    end,
}
