-- central_server.lua
-- Core OS for the autonomous network.
-- Handles: turtle registry, job queue, pair dispatching, heartbeat monitoring.

local proto = require("protocol")
local W     = require("waypoints")
-- Storage (W6). Consumed through its documented interface only -- this file
-- knows about zones and nothing about KV mechanics, and never touches the
-- peripheral directly.
--
-- pcall'd, and the fallback is the point. A hard require makes deployment ORDER
-- load-bearing: shipping central_server before cloudstore.lua stops the server
-- booting at all, which is exactly what happened on 2026-08-27 --
-- "module 'cloudstore' not found" at startup.lua:10, dispatch down completely,
-- because the require shipped before the installer entry did.
--
-- The same principle that makes a missing kv_storage peripheral a non-error
-- applies to a missing module: capability is ADDED, never required. A stub that
-- reports unavailable means the server starts and uses the disk path, which is
-- precisely the behaviour it had before any of this landed.
local okCloudstore, cloudstore = pcall(require, "cloudstore")
if not okCloudstore or type(cloudstore) ~= "table" then
    cloudstore = {
        NS         = { ZONE = "z", INDEX = "ix", LOG = "log", JOB = "j" },
        BUDGET     = {},
        available  = function() return false end,
        put        = function() return false, "cloudstore not installed" end,
        get        = function() return nil end,
        delete     = function() end,
        listKeys   = function() return {} end,
        health     = function()
            return { available = false, lastError = "cloudstore.lua not installed" }
        end,
    }
end

-- ─── Config ──────────────────────────────────────────────────────────────────

local CFG = {
    HEARTBEAT_TIMEOUT = 240,    -- seconds before a turtle is considered offline (deep mine ascent ~120-180s)
    -- Grace window for a miner's RETRIEVING comms gap (modem unequipped to swap
    -- pickaxe<->chunky). Must exceed the real duration of that swap -- if the
    -- swap ever gets slower (bigger inventory shuffle, slower equip calls),
    -- this has to grow with it or a legitimate gap starts reading as a real
    -- failure. Currently near-dead in practice: HEARTBEAT_TIMEOUT (240s) and
    -- the absent-turtle grace (300s) both require the turtle to have gone
    -- fully offline first, which this window (60s) rarely reaches before the
    -- gap itself ends -- it's defence-in-depth for if those get tuned down.
    COMMS_GAP_GRACE_SEC = 60,
    -- A miner recovering from a reboot flies HOME with its chunk loader fitted
    -- and its modem off -- two upgrade slots, and after a crash nothing else is
    -- loading its chunks, so it trades radio for staying loaded. That silence
    -- lasts the whole flight: 15 minutes over ~1,800 blocks on 2026-09-30. The
    -- 60 s swap grace above was never meant for it, and the server declared two
    -- healthy miners dead halfway home. Generous on purpose: the job is
    -- requeued the moment boot recovery is reported, so all this window guards
    -- is whether a turtle that is simply flying gets called offline.
    BOOT_RECOVERY_GRACE_SEC = 1800,
    -- The server writes "<epoch ms> <version>" here once a minute. At boot the
    -- previous run's last entry says when it was last alive, and so whether a
    -- crash.log entry belongs to THIS restart or to some earlier one.
    ALIVE_FILE        = "alive.stamp",
    ALIVE_INTERVAL    = 60,
    -- A deploy's fleet update waits for the server's own restart: see
    -- server.stageFanOut. The marker survives the reboot; the delay lets the
    -- turtles re-register first, so the fan-out finds them online.
    FANOUT_FILE       = "update_fanout.pending",
    -- What master points to, for pinning a deploy that names no commit.
    MASTER_REF_URL    = "https://api.github.com/repos/JinxOG/CC-amazon-network/commits/master",
    FANOUT_DELAY_SEC  = 45,
    -- After an update is delivered, how long the turtle is left alone to reboot
    -- into it before it can be offered work again (registry.getIdle).
    UPDATE_REBOOT_MS  = 120000,
    -- The commit of the last deploy, kept across restarts (see catch-up below).
    DEPLOY_REF_FILE   = "deploy_ref.txt",
    -- The sectors in flight, written at most once a minute (see
    -- saveSectorProgress). Local on purpose: a cloud write is a peripheral call.
    SECTOR_PROGRESS_FILE     = "sector_progress.dat",
    SECTOR_PROGRESS_INTERVAL = 60,
    DISK_TIDY_INTERVAL       = 3600,   -- seconds between disk tidies (disk.tidy); the first runs at boot
    ACK_TIMEOUT       = 10,     -- seconds to wait for JOB_ACK before reassigning
    DISPATCH_INTERVAL = 2,      -- seconds between dispatcher ticks
    MAX_JOB_RETRIES   = 3,
    LOG_MAX_LINES     = 500,
    -- Multi-turtle: minimum seconds between dispatching consecutive pairs.
    -- Gives the previous pair time to clear the dispatch hole and taxiway
    -- before the next pair starts their departure route.
    DISPATCH_STAGGER  = 60,
    -- A MINE job's own stagger (2026-11-18, SPEC-OWNER: one a minute means 128
    -- miners take ~2 h to leave after a start or a world restart). MEASURED with
    -- sandbox/scenarios/w3_mine_turnover.lua (118 miners, 60 MINE jobs at once):
    -- the limit is not this but the base's one departure lane, ~1 miner a minute.
    -- At 60 s: 29 miners out by 30 min, median departure 31.7 min, worst ATC wait
    -- 100 s. At 10 s: 36 by 30 min, median 25.0 min -- and dozens queued on their
    -- docks up to 1992 s, each asking the ATC every 2 s. So it stays at the lane's
    -- pace; faster turnover needs a second way out for miners, not a shorter stagger.
    MINE_STAGGER      = 60,
    -- Absolute floor before a MINER is considered for dispatch at all. The real
    -- gate is mineTripFuel(), which is distance-aware; this only stops a turtle
    -- that cannot even complete its departure route from being picked.
    MIN_DISPATCH_FUEL = 500,
    -- Fuel level below which an IDLE miner is told to top up from its own coal
    -- ender chest. Must sit comfortably ABOVE any realistic mineTripFuel()
    -- result, or a miner can be too low to dispatch yet too full to refuel --
    -- the dead band that stranded two miners at their docks on 1.9.8-1.9.11.
    MINER_IDLE_FUEL_TARGET = 20000,
    -- How long a turtle is held back from dispatch after refusing a job for a
    -- reason retrying cannot fix. Long enough that the rest of the fleet gets
    -- the work, short enough that a turtle fixed by hand returns on its own.
    DISPATCH_BLOCK_SEC = 600,
    -- Web dashboard bridge
    BRIDGE_URL        = "http://127.0.0.1:3000/update",
    BRIDGE_INTERVAL   = 3,      -- seconds between state pushes
    -- RS storage poll. Measured in-world 2026-08-28: rsBridge.listItems() returns
    -- 450 items in 37ms, so a 5s poll is well under a 1% duty cycle. This was 30s
    -- on the assumption the call was expensive; the measurement says otherwise.
    -- If listItems ever gets slow (a much larger network), raise this rather than
    -- letting the poll eat the event loop the fleet dispatcher runs on.
    -- 7, NOT 5, AND IT MUST NOT GO BACK TO 5.
    --
    -- At 5 this equalled the fleet's HEARTBEAT_INTERVAL, and equal periods
    -- phase-lock. listItems() yields for 45-150ms and CC destroys every event
    -- that arrives during a yield, so once a synchronised heartbeat round
    -- drifted into that window the ENTIRE round was lost -- every turtle, every
    -- 5s, until the phase moved. Three such rounds is MAX_MISSED and the whole
    -- fleet declares the server dead.
    --
    -- Measured 2026-09-08: fourteen episodes in an hour, 8-14 turtles each,
    -- declaring the server unreachable within 6-12ms of one another while the
    -- server was awake and answering.
    --
    -- The real fix is the jitter in turtle_base -- a spread round cannot be
    -- eaten whole. This is the cheap half: with 5 and 7 the alignment cannot
    -- persist, it only recurs at the beat frequency and moves through it. Same
    -- reasoning as BRIDGE_PUSH_TIMEOUT, which had the identical bug against this
    -- identical constant.
    STORAGE_INTERVAL  = 7,
    -- listCraftableItems is the slow one and its answer rarely changes: it only
    -- moves when a recipe or machine chain is added in-world.
    CRAFTABLE_INTERVAL = 60,
}

-- ─── State ───────────────────────────────────────────────────────────────────

local state = {
    startedAt       = os.epoch("utc"),   -- silence is counted from here at the earliest (the fleet rescue)
    registry        = {},    -- [id] = turtle entry
    jobs            = {},    -- [jobId] = job entry
    log             = {},
    jobCounter      = 0,
    modem           = nil,
    lastDispatchTime = 0,   -- epoch ms of last successful pair dispatch
    miningZones     = {},   -- [jobId] = { pending={sectors}, total=n, done=n, scanY=n }
    persistentZones = {},   -- [zoneKey] = { bounds, total, doneSectors, oreFound, oreMined, … }
    turtleLogs      = {},   -- [id] = ring buffer of {ts, msg} entries from TURTLE_LOG messages
    -- Highest log entry the BRIDGE says it has durably written, per source:
    -- [source] = { bootId = <number>, seq = <number> }. Drives the delta
    -- push below. Empty until the bridge starts sending logAck, which it
    -- only does once entries carry seq -- so an old bridge and a new server
    -- degrade to the fixed window rather than to nothing.
    logAck          = {},
    -- The bridge's boot identity, so a bridge restart can be told from a
    -- quiet one. Its display buffers are in memory and die with it, but
    -- logAck lives HERE and survives -- so without this the server keeps
    -- believing it already delivered lines the bridge no longer has.
    bridgeBootId    = nil,
    recentFailures  = {},   -- bounded ring of terminal job outcomes — see recordFailure
}

-- ─── Logging ─────────────────────────────────────────────────────────────────

-- See turtle_base's note for why bootId is a wall-clock stamp rather than a
-- persisted counter. Same reasoning, same disk.
local _logBootId = os.epoch("utc")
local _logSeq    = 0

local function log(level, msg)
    _logSeq = _logSeq + 1
    local entry = { ts = os.epoch("utc"), level = level, msg = msg,
                    seq = _logSeq, bootId = _logBootId }
    table.insert(state.log, entry)
    if #state.log > CFG.LOG_MAX_LINES then table.remove(state.log, 1) end
    print(string.format("[%s] %s", level, msg))
end
local function logInfo(m)  log("INFO",  m) end
local function logWarn(m)  log("WARN",  m) end
local function logError(m) log("ERROR", m) end

-- ─── Helpers ─────────────────────────────────────────────────────────────────

local function newJobId()
    state.jobCounter = state.jobCounter + 1
    return string.format("job_%04d", state.jobCounter)
end

local function sendTo(turtleId, msgType, payload)
    if not turtleId or not state.registry[turtleId] then
        logWarn("sendTo: unknown turtle '" .. tostring(turtleId) .. "' — dropping " .. tostring(msgType))
        return
    end
    local msg = proto.encode(msgType, "server", turtleId, payload)
    -- STEP 2 of the per-turtle channel: send on the channel the turtle REPORTED.
    --
    -- On the shared CH_PRIVATE every turtle received every turtle's private
    -- traffic. Measured on 1.9.107, idle fleet: parked turtles lost 17.10% of
    -- the acknowledgements the server definitely sent them, while working
    -- miners -- whose loops turn 2.4x faster -- lost 0.92%.
    --
    -- A node that reported no channel -- an android, a loader, an admin screen,
    -- a turtle rolled back to a pre-1.9.108 build, an id outside the range -- is
    -- still served on CH_PRIVATE, which it still opens.
    --
    -- EXACTLY ONE transmission, never both. Until step 3 a turtle listens on
    -- both channels. Since 1.9.109 it drops a second copy of the SAME encoded
    -- message (take-once keys on sender, seq and ts), but a turtle older than
    -- that would act on both -- and a second JOB_ASSIGN reaches a turtle already
    -- busy with that job, which answers JOB_ACK(false, "busy"), and
    -- jobQueue.acknowledge then REASSIGNS the job away from the turtle doing it.
    -- It also doubles the air traffic this change exists to cut. Anything that
    -- wants to observe this traffic must not be served by mirroring it onto
    -- CH_PRIVATE.
    local ch = state.registry[turtleId].privateChannel or proto.CH_PRIVATE
    proto.send(state.modem, ch, msg)
end

local function sendBroadcast(msgType, payload)
    local msg = proto.encode(msgType, "server", "broadcast", payload)
    proto.send(state.modem, proto.CH_BROADCAST, msg)
end

-- Forward declaration. The public API table is populated far below, but code up
-- here calls into it at RUNTIME -- by which point it is fully built.
--
-- Without this, `server` at those call sites compiled to a lookup of the GLOBAL
-- `server`, which is nil, and the call threw. It was live: the auto-respawn in
-- jobQueue.complete crashed the JOB_FAILED handler in-world on 2026-09-04
-- ("attempt to index global 'server'"). The handler is pcall'd, so the throw was
-- caught and logged -- and everything after that line was skipped, including
-- clearing the finished zone and saving jobs to disk.
--
-- The hazard was already known: the JOB_REQUEST handler further down carries the
-- comment "Registered here so server.submitJob is in scope", i.e. it was moved
-- to dodge exactly this. Declaring the name once is the fix that does not
-- depend on remembering.
local server

-- ─── Registry ────────────────────────────────────────────────────────────────

local registry = {}

-- --- A dock move's old cell (final review, 2026-11-11) ----------------------
-- A turtle moved off a dock of the wrong type while standing on it keeps that
-- old dock RESERVED -- still recorded under its name, so W.assignDock cannot give
-- it to anyone -- until it is seen standing somewhere else. _vacating[id] is
-- { type, x, z, bay, row, sent = REBOOTs sent, lastAt = ms of the last REBOOT or
-- REGISTER }. In memory only: after a server restart the file still holds both
-- docks, and the turtle's REGISTER notes it again (registry.settleOtherDocks).
-- Fields of registry, not file locals: server.run is near CC's 200-local limit.
registry._vacating = {}
registry.VACATE_RETRY_MS    = 60000   -- a REBOOT is re-sent no sooner than this
registry.VACATE_MAX_REBOOTS = 5       -- re-sends after the first; then it is let go

-- true when position (a turtle's report) is the dock's cell; false when it is
-- known and elsewhere; nil when there is no position to judge by.
function registry.standsOn(position, d)
    if type(position) ~= "table" or position.x == nil or position.z == nil then return nil end
    return position.x == d.x and position.z == d.z
end

-- Records (or refreshes) the reserved old cell. A REGISTER restarts its clock:
-- a turtle that has just booted needs time to drive off it.
function registry.noteVacating(id, dockType, d)
    local v = registry._vacating[id]
    if not (v and v.x == d.x and v.z == d.z) then
        v = { type = dockType, x = d.x, z = d.z, bay = d.bay, row = d.row, sent = 0 }
        registry._vacating[id] = v
    end
    v.lastAt = os.epoch("utc")
    return v
end

-- Every dock id holds of a type other than keepType is let go -- except one it
-- is standing on and not mid-job, which stays reserved until it is seen off it.
function registry.settleOtherDocks(id, keepType, position, midJob)
    for _, t in ipairs({ "DELIVERY", "SUPPORT", "MINER" }) do
        if t ~= keepType then
            local d = W.getDockFor(t, id)
            while d do
                if not midJob and registry.standsOn(position, d) then
                    registry.noteVacating(id, t, d)
                    break
                end
                W.releaseDock(t, id)
                logInfo(string.format("Dock released: %s also held bay %d row %s (%s) -- one dock per turtle",
                    id, d.bay, d.row, t))
                d = W.getDockFor(t, id)
            end
        end
    end
    local v = registry._vacating[id]
    if v and not W.getDockFor(v.type, id) then registry._vacating[id] = nil end
end

-- On every heartbeat. Lets the old cell go once the turtle is seen off it; while
-- it still stands there idle, re-sends REBOOT every VACATE_RETRY_MS, at most
-- VACATE_MAX_REBOOTS times, then lets it go with a WARN (it never moved).
function registry.checkVacating(id)
    local v = registry._vacating[id]
    if not v then return end
    local t = state.registry[id]
    local held = W.getDockFor(v.type, id)
    if not t or not held or held.x ~= v.x or held.z ~= v.z then
        registry._vacating[id] = nil
        return
    end
    local on = registry.standsOn(t.position, v)
    if on == nil then return end
    if not on then
        W.releaseDock(v.type, id)
        registry._vacating[id] = nil
        logInfo(string.format("Dock released: %s is off bay %d row %s (%s), the dock it was moved from",
            id, v.bay, v.row, v.type))
        return
    end
    if (t.reportedStatus or t.status) ~= proto.STATUS.IDLE or t.jobId then return end
    local now = os.epoch("utc")
    if now - (v.lastAt or 0) < registry.VACATE_RETRY_MS then return end
    -- v.sent counts the first REBOOT (sent with the REGISTER_ACK) too.
    if v.sent > registry.VACATE_MAX_REBOOTS then
        W.releaseDock(v.type, id)
        registry._vacating[id] = nil
        logWarn(string.format("%s never left bay %d row %s (%s), the dock it was moved from, after %d REBOOTs -- "
            .. "that dock is released with it still standing on it", id, v.bay, v.row, v.type, v.sent))
        return
    end
    v.sent = v.sent + 1
    v.lastAt = now
    sendTo(id, proto.MSG.REBOOT, {})
    logInfo(string.format("Rebooting %s again (re-send %d of %d): it still stands on bay %d row %s (%s), the dock it was moved from",
        id, v.sent - 1, registry.VACATE_MAX_REBOOTS, v.bay, v.row, v.type))
end

-- registry.register returns (dock, reSendJob).
-- reSendJob is non-nil when a rebooted turtle had an active job — the caller
-- must send JOB_ASSIGN AFTER sending REGISTER_ACK so the turtle sets its dock
-- from the ACK before receiving the job assignment.
function registry.register(id, role, fuel, fuelMax, position, midJob, awaitingSector, privateChannel)
    local isNew = state.registry[id] == nil

    -- Held for the dispatch-hold carry-forward after the entry is REPLACED
    -- below. See the note at that assignment.
    local prev = state.registry[id]

    -- The turtle's own private channel, validated before it is believed.
    --
    -- A value outside the per-turtle range is not a channel this server may send
    -- to: 1-5 are the shared protocol channels (sending a private reply on
    -- CH_BROADCAST would hand it to the whole fleet), and anything above 65535 or
    -- fractional is not a channel at all. Recorded as nothing, and said out loud,
    -- so the turtle simply stays on the shared channel it still hears.
    --
    -- The 1-5 clause is redundant with the range while CH_PRIVATE_BASE is 1000.
    -- It is kept on purpose: it is the one mistake that would be catastrophic
    -- rather than merely wrong, and it must survive someone changing the base.
    local reportedChannel = nil
    if privateChannel ~= nil then
        local n = tonumber(privateChannel)
        if n and n == math.floor(n)
           and n >= proto.CH_PRIVATE_BASE and n <= proto.CH_MAX
           and not (n >= 1 and n <= 5) then
            reportedChannel = n
        else
            logWarn(string.format(
                "%s reported private channel %s -- not a valid per-turtle channel "
                .. "(%d-%d); ignored, it stays on the shared channel",
                id, tostring(privateChannel), proto.CH_PRIVATE_BASE, proto.CH_MAX))
        end
    end

    -- Assign or recover a dock OF THIS TURTLE'S TYPE (per-bay types, shakeout
    -- Task 2, 2026-11-10). This used to send every non-SUPPORT role to DELIVERY;
    -- DELIVERY is now worker bay 1 only, 16 docks, so the 17th miner had none.
    -- A LOADER has no dock type and gets no dock.
    local dockType = W.dockTypeFor(role)
    local dock = dockType and W.getDockFor(dockType, id)
    -- Set when a move leaves the turtle standing on the dock it just lost: see
    -- the REGISTER handler, which reboots it after the REGISTER_ACK.
    local rebootForDock = nil

    if dockType and not dock then
        -- Holding a dock of ANOTHER type -- a live miner on what is now a
        -- DELIVERY dock -- is a move, made once: after it, the lookup above finds
        -- the new dock and nothing here runs again. The new dock is taken BEFORE
        -- the old one is let go, so a turtle is never left dockless; with no free
        -- dock of its type it stays where it is, and the next register retries.
        local heldType, held = W.dockOf(id)
        dock = W.assignDock(dockType, id, (not midJob) and position or nil)
        if dock and held then
            logInfo(string.format("Dock moved: %s from bay %d row %s (%s) to bay %d row %s (%s) -- per-bay types",
                id, held.bay, held.row, heldType, dock.bay, dock.row, dockType))
            -- THE MOVE CHANGES THE RECORDS, NOT THE TURTLE (review, 2026-11-10).
            -- REGISTER_ACK only sets the turtle's _self.dock; it drives there
            -- only from homeAfterBoot, at boot. A turtle re-registering WITHOUT
            -- rebooting (the server restarted alone) would sit on the cell just
            -- freed -- free for the next turtle to be sent to -- and leave on its
            -- next job by the new dock's route from the wrong cell. So one that
            -- says it stands on the old cell and is not mid-job is rebooted.
            -- A mid-job turtle needs nothing: it is not on the cell, and every
            -- way home (home.dock / fromSky / internal) reads _self.dock when it
            -- runs, which the ACK has already set to the new dock.
            --
            -- THE OLD CELL STAYS RESERVED UNTIL IT IS SEEN EMPTY (final review,
            -- 2026-11-11). It used to be released here, at once. If the one
            -- REBOOT was lost the miner stayed on that cell while the server
            -- called it free, and the next delivery turtle could be given it:
            -- one cell, two turtles. Now the old record is kept (nothing else can
            -- be assigned it) by registry.settleOtherDocks below, and
            -- registry.checkVacating, on every heartbeat, lets it go once the
            -- turtle is seen off it, or re-sends the REBOOT a bounded number of
            -- times while it still stands there idle. One not on the cell, or
            -- mid-job, has it released below at once, as before.
            if not midJob and registry.standsOn(position, held) then
                rebootForDock = true
            end
        elseif held then
            dock = held
            logWarn(string.format("%s [%s] is on a %s dock (bay %d row %s) and no %s dock is free -- it keeps that one",
                id, tostring(role), heldType, held.bay, held.row, dockType))
        elseif dock then
            logInfo(string.format("Assigned dock: bay %d row %s to %s", dock.bay, dock.row, id))
        else
            logWarn("No free docks for " .. id .. " [" .. tostring(role) .. "] — depot full!")
        end
    end
    -- ONE TURTLE, ONE DOCK. A turtle on a dock of its own type that still holds
    -- one of another type (the file was saved between a move's assign and its
    -- release, or a role changed long ago) lets the other go, so it is not
    -- reserved for good under a name that is not using it.
    -- Except the cell it is standing on: that one stays reserved until it is
    -- seen off it (registry.settleOtherDocks / registry.checkVacating).
    if dock and dock.role == dockType then
        registry.settleOtherDocks(id, dockType, position, midJob)
    end

    state.registry[id] = {
        id       = id,
        role     = role,
        dock     = dock,
        status   = proto.STATUS.IDLE,
        fuel     = fuel,
        fuelMax  = fuelMax,
        position = position,
        jobId    = nil,
        lastSeen = os.epoch("utc"),
        online   = true,
        offlineSince = nil,   -- cleared on (re-)register so active turtles aren't pruned
        -- The channel this turtle says it listens on. Recorded only -- the
        -- server does not send on it until step 2, and step 2 is gated on every
        -- turtle having reported one. A number or nil, never guessed from the
        -- node id: that id is the computer LABEL when one is set.
        -- NOT carried forward from prev. A REGISTER without a channel is what a
        -- rollback to a pre-1.9.108 turtle looks like, and that turtle no longer
        -- opens the channel: keeping the old number would send it into silence.
        privateChannel = reportedChannel,
        rebootForDock  = rebootForDock,
    }

    -- Carry the dispatch hold across a re-registration, unless the server had
    -- actually LOST the turtle.
    --
    -- The table above is a REPLACEMENT, so anything not copied here is dropped.
    -- The hold was therefore cleared by every registration, on the premise that
    -- "registering means the turtle has just booted". That premise is false and
    -- it cost real work.
    --
    -- Observed 2026-09-04 over 15 minutes: every turtle re-registered roughly
    -- every 24 seconds without rebooting, because heartbeat ACKs are being lost
    -- somewhere and MAX_MISSED keeps tripping. node_119 held an outstanding
    -- chunk loader, refused every job instantly, was benched for 600s -- and
    -- cleared its own bench ~24 seconds later by re-registering. getIdle sorts
    -- by fuel descending and a turtle that never works stays full, so it was
    -- offered work FIRST every time. It destroyed two of the operator's four
    -- mine jobs, four seconds apart each; both refusals were non-recoverable, so
    -- the jobs were not requeued.
    --
    -- Offline-first is the closest available evidence of a real reboot, which is
    -- the case this clearing exists for: boot-time loader recovery may genuinely
    -- have fixed the condition. A turtle the server still sees has not been
    -- anywhere, and saying hello again proves nothing about what benched it.
    --
    -- The cost is that a turtle fixed by hand without ever going offline waits
    -- out the full 600s. That is the fallback the timeout was always for.
    if prev and prev.online ~= false then
        state.registry[id].dispatchBlockedUntil = prev.dispatchBlockedUntil
        state.registry[id].dispatchBlockReason  = prev.dispatchBlockReason
        state.registry[id].needsHands           = prev.needsHands
    end

    logInfo(string.format("%s %s [%s] fuel=%d/%d dock=%s",
        isNew and "Registered" or "Re-registered", id, role, fuel, fuelMax,
        dock and ("bay"..dock.bay..dock.row) or "none"))

    -- Handle jobs currently assigned to this turtle.
    -- midJob=true: turtle was mid-job when server went down, just re-link it.
    -- midJob=false/nil: turtle actually rebooted — keep job active and flag it
    --   for re-dispatch, but do NOT call sendTo here.  The handler must send
    --   JOB_ASSIGN AFTER REGISTER_ACK so the turtle sets its dock first.
    local reSendJob    = nil
    local reSendSector = nil
    for _, job in pairs(state.jobs) do
        if job.assignedTo == id and
           (job.status == "ASSIGNED" or job.status == "IN_PROGRESS") then
            if midJob then
                -- Server was down; turtle's job coroutine is still alive and paused.
                -- Re-link so heartbeat/status tracking works. No JOB_ASSIGN needed.
                state.registry[id].status = proto.STATUS.TRAVELLING
                state.registry[id].jobId  = job.id
                logInfo(string.format("Re-linked %s to job %s at %d,%d,%d (server was down)",
                    id, job.id, position.x or 0, position.y or 0, position.z or 0))
                -- If a MINE sector was in-flight, replay SECTOR_ASSIGN so the miner
                -- doesn't time out waiting for it and needlessly return to surface.
                if job.type == proto.JOB.MINE then
                    local mz = state.miningZones[job.id]
                    local la = mz and mz.lastAssignments and mz.lastAssignments[id]
                    -- ...but only to a miner that is WAITING for it.
                    --
                    -- A miner that is mid-sector already holds this order. The
                    -- replay was queued in its inbox, popped after its next
                    -- SECTOR_DONE, and sent it straight back into the sector it
                    -- had just finished; from then on every pop answered the
                    -- previous request. W6 traced node_139 mining a quarter of
                    -- its share partly to this: 6 replays, 4 repeated sectors in
                    -- jobs 0039-0042. The miner's own recovery covers the
                    -- waiting case anyway -- waitSectorResponse re-sends
                    -- SECTOR_REQUEST after 20 s -- so the replay only ever saved
                    -- a waiting miner that much.
                    --
                    -- nil means a turtle too old to say, and keeps the old
                    -- behaviour: a stranded miner costs more than a repeat.
                    --
                    -- Withholding is LOGGED, not silent. reSendSector is one of
                    -- the reconciliation paths the cleanup phase counts as design
                    -- flaw 1's footprint (2026-09-11-cleanup-phase-design.md
                    -- section 8), and a count that dropped the withheld cases
                    -- would read as the flaw getting smaller.
                    if la and awaitingSector ~= false then
                        reSendSector = { jobId = job.id, x = la.x, z = la.z,
                                         isSurvey = la.isSurvey }
                    elseif la then
                        logInfo(string.format(
                            "Withheld SECTOR_ASSIGN (%d,%d) from %s on re-link: "
                            .. "mid-sector, it already has its order",
                            la.x, la.z, id))
                    end
                end
            elseif job.type == proto.JOB.DELIVER and job.delivered then
                -- DELIVERED, IT LOST ITS JOB_COMPLETE (2026-11-17, sim w3_side_atc on
                -- w3-timeout): node_34 docked after delivering job_0033, the outage lost
                -- its JOB_COMPLETE, and re-registering with no job it was taken for
                -- rebooted -- job_0033 was re-sent, and it set out on a delivered job and
                -- waited 38 min for its partner. Its goods are at the destination: the
                -- job is complete.
                logInfo(string.format("%s registers with no job after delivering %s -- its JOB_COMPLETE was lost; the job is complete",
                    id, job.id))
                jobQueue.complete(job.id)
            else
                -- Turtle rebooted — keep job IN_PROGRESS so no new pair is dispatched
                -- to the same destination.  Re-send JOB_ASSIGN after REGISTER_ACK.
                logWarn(string.format("Queuing re-send of %s to rebooted turtle %s", job.id, id))
                state.registry[id].status = proto.STATUS.TRAVELLING
                state.registry[id].jobId  = job.id
                job.status = "IN_PROGRESS"
                job.ackBy  = os.epoch("utc") + (CFG.ACK_TIMEOUT * 1000)
                reSendJob  = job
            end
        end
    end

    return dock, reSendJob, reSendSector
end

function registry.update(id, status, fuel, position, jobId, version)
    local t = state.registry[id]
    if not t then logWarn("Heartbeat from unknown turtle: " .. id) return end

    -- What the turtle actually said, recorded before the guard below rewrites it.
    -- jobQueue.checkGhosts' idle-stuck arm reads THIS, never t.status.
    --
    -- The guard is a dispatch protection and must not double as the server's only
    -- memory of what the miner reported. Its own comment justifies the ASSIGNED
    -- window -- an IDLE sent before JOB_ASSIGN lands -- but it also covers
    -- IN_PROGRESS with no time bound, so a miner whose JOB_COMPLETE was dropped
    -- reports IDLE forever and the server overwrites the evidence every time.
    -- The recovery condition was being destroyed before the recovery code could
    -- read it: observed 2026-08-22, node_118 held job_0726 open for four hours
    -- at its own dock, fully fuelled, while dispatch reported idle=0 every minute.
    if status then t.reportedStatus = status end

    -- A miner flying home after a reboot is not idle, whatever it reports:
    -- see handleMinePhase's boot recovery. Only DOCKED ends it.
    if t.homeAfterReboot and status == proto.STATUS.IDLE then status = nil end

    -- Guard: if the server has an ASSIGNED/IN_PROGRESS job for this turtle, don't
    -- let a stale IDLE heartbeat (sent before JOB_ASSIGN is received) overwrite
    -- the server-side assignment and re-open the turtle for a second dispatch.
    local activeJob = t.jobId and state.jobs[t.jobId]
    local serverHasActive = activeJob and
        (activeJob.status == "ASSIGNED" or activeJob.status == "IN_PROGRESS")
    if serverHasActive then
        if status == proto.STATUS.IDLE then status = nil end  -- keep server status
        if jobId  == nil              then jobId  = t.jobId end  -- keep server jobId
    end
    -- A TURTLE MAY ONLY CLAIM A JOB THE SERVER GAVE IT.
    --
    -- 2026-09-30: after an outage the server requeued job_0106 and gave it to
    -- node_138. node_118, which had it before the outage, docked and reported
    -- job_0106 as its own, and this line adopted the claim -- two turtles
    -- owning one job. Adopt a reported job only if it is assigned to THIS
    -- turtle; anything else is a belief the server has already overruled.
    -- A rejected claim falls back to the server's OWN view, not to nothing:
    -- clearing it outright would also wipe a job the server did give this
    -- turtle, making it look free and orphaning that job.
    if jobId ~= nil then
        local claimed = state.jobs[jobId]
        if not (claimed and claimed.assignedTo == id) then
            local own = t.jobId and state.jobs[t.jobId]
            jobId = (own and own.assignedTo == id) and t.jobId or nil
        end
    end
    t.status   = status   or t.status
    t.fuel     = fuel     or t.fuel
    t.position = position or t.position
    t.jobId    = jobId
    -- DOCKED SINCE ITS LAST JOB (R1, 2026-11-17): idle, no job, and reporting from
    -- its own dock. Being given a job clears it (jobQueue.assign). A turtle whose
    -- job ended out in the world -- side-e's node_218, JOB_COMPLETE 200 blocks
    -- from home -- is IDLE but not this, so it is not offered work until it is home.
    if t.dock and t.status == proto.STATUS.IDLE and t.jobId == nil and registry.atDock(t) then
        t.dockedSinceJob = true
    end
    t.lastSeen = os.epoch("utc")
    t.online   = true
    t.offlineSince = nil   -- back online via heartbeat — don't prune
    -- A node running different code from the server is the single most
    -- expensive thing to not know. It has happened twice: an OTA where the small
    -- files landed and the 211 KB server did not, and a fleet updated while the
    -- server was not. Both times the symptom was diagnosed for hours against
    -- source that was not the source running.
    --
    -- Reported on CHANGE only, so a fleet legitimately mid-rollout produces one
    -- line per node rather than one per heartbeat.
    if version and version ~= t.version then
        t.version = version
        if version ~= proto.VERSION then
            logWarn(string.format(
                "VERSION MISMATCH: %s reports %s, server is %s — one of them is "
                .. "running code you are not reading",
                id, tostring(version), tostring(proto.VERSION)))
        end
    end
    -- AN OLDER TURTLE CATCHES UP (2026-10-06). The queue of busy turtles awaiting
    -- an update lived only in memory: three world restarts that morning wiped
    -- it, and miners queued at 01:40 were still on the old release at 06:30,
    -- without the GPS fix the deploy was for. Two more had been away during
    -- both deploys. So the queue is no longer the record -- the version is. Any
    -- turtle reporting an OLDER version than this server's is queued for the
    -- current release, pinned to the last deploy's commit, and delivered the
    -- usual way when it is next idle. Once per registration (a REGISTER starts a
    -- fresh entry), so an update that fails on the turtle is not retried on
    -- every heartbeat. Never a NEWER version: that is a canary, not a laggard.
    if version and not t.updateOffered and proto.versionOlder(version, proto.VERSION) then
        t.updateOffered = true
        t.pendingUpdate = t.pendingUpdate or state.deployRef or true
        logInfo(string.format("%s runs %s, this server %s -- queued for the current release "
            .. "when it is next idle", id, tostring(version), tostring(proto.VERSION)))
    end
end

-- How many known nodes report a proto.VERSION different from this server's.
-- Published so a mismatch is visible on the dashboard rather than only in a log
-- line that scrolled away an hour ago.
function registry.versionMismatchCount()
    local n = 0
    for _, t in pairs(state.registry) do
        if t.version and t.version ~= proto.VERSION then n = n + 1 end
    end
    return n
end

-- Its last reported position is its own dock (the floor's x and z; a dock is one cell).
function registry.atDock(t)
    local p, d = t.position, t.dock
    return p ~= nil and d ~= nil and p.x == d.x and p.z == d.z
end

function registry.getIdle(role)
    local now = os.epoch("utc")
    local result = {}
    for _, t in pairs(state.registry) do
        local fuelOk = (t.fuel or 0) > 0
        -- MINER turtles need enough fuel to actually depart; exclude low-fuel miners
        -- so they don't get dispatched and fail immediately at the departure check.
        if t.role == proto.ROLE.MINER and (t.fuel or 0) < CFG.MIN_DISPATCH_FUEL then
            fuelOk = false
        end
        -- A turtle that just refused a job for a reason retrying cannot fix --
        -- an outstanding loader, a missing ender chest, a bad slot layout -- is
        -- held back briefly so it stops swallowing dispatches.
        --
        -- getIdle sorts by fuel descending, so the fullest turtle is always
        -- offered work first. A miner with a stale loader_state record was
        -- therefore picked for every job in turn, refused each one instantly,
        -- and three healthy miners never got a look in. Observed live: jobs
        -- 0680, 0681 and 0682 all went to the same turtle and all failed with
        -- loader_outstanding, so a four-miner order put exactly one miner out.
        local blockedOk = not (t.dispatchBlockedUntil and now < t.dispatchBlockedUntil)
        -- AN UPDATE COMES BEFORE THE NEXT JOB (2026-10-08). node_179 docked at
        -- 20:08:21 with 1.9.138 queued and was dispatched in the same second:
        -- the update waits for a heartbeat, the dispatch did not, and it worked
        -- the next job for hours on old code. Not offered work while one is
        -- queued, nor for UPDATE_REBOOT_MS after delivery while it reboots into
        -- it (bounded, so a turtle that never comes back is not benched for good).
        local updatingOk = not t.pendingUpdate
            and not (t.updateSentAt and now - t.updateSentAt < CFG.UPDATE_REBOOT_MS)
        -- An operator's hold (registry.hold): until released, whatever else.
        local heldOk = not (state.operatorHolds and state.operatorHolds[t.id])
        -- A PAIR ONLY FROM TWO DOCKED TURTLES (R1, docs/superpowers/specs/2026-11-17-
        -- delivery-pair-and-hole-design.md). side-e jam 1: node_218 was paired 23 ms
        -- after its job ended, still out on the returns side; it refused, and the
        -- delivery held the dispatch hole 600 s for a support that never came. A
        -- delivery or support is idle only on its own dock, having reported from it
        -- since its last job. Miners keep their own rule (W1's).
        local dockOk = not (t.role == proto.ROLE.DELIVERY or t.role == proto.ROLE.SUPPORT)
            or (t.dockedSinceJob == true and registry.atDock(t))
        if t.online and t.status == proto.STATUS.IDLE
                    and (role == nil or t.role == role)
                    and fuelOk and blockedOk and updatingOk and heldOk and dockOk then
            table.insert(result, t)
        end
    end
    -- Prefer highest fuel
    table.sort(result, function(a, b) return a.fuel > b.fuel end)
    return result
end

-- AN OPERATOR HOLD (2026-10-15). Two computers answered as node_177, and the
-- one at the dock had the fullest tank, so getIdle would offer it the next job
-- first. The dispatch bench (dispatchBlockedUntil) clears itself when a turtle
-- re-registers after going offline and when its hardware check passes; a hold
-- set by a person must outlast both, and a server restart, so it lives in its
-- own table and file, keyed by id, until RELEASE_TURTLE.
function registry.hold(id, reason)
    if not id then return end
    state.operatorHolds = state.operatorHolds or {}
    state.operatorHolds[id] = tostring(reason or "held by operator")
    registry.saveHolds()
    logWarn(string.format("HOLD: %s is not offered work until released (%s)",
        id, state.operatorHolds[id]))
end

function registry.release(id)
    if id then registry.rescueRelease(id) end     -- a stranded turtle's held job goes back (no hold needed)
    if not (id and state.operatorHolds and state.operatorHolds[id]) then return end
    state.operatorHolds[id] = nil
    registry.saveHolds()
    logInfo("Released hold on " .. id)
    -- A DUPLICATE SEEN TO (the user's ruling, 2026-11-24: a player removes one copy and clears the hold).
    -- From here the fleet recovers by itself: the turtle left moves again, the ATC takes it again, and a
    -- later duplicate of the same id is caught again.
    local t = state.registry[id]
    if t and type(t.needsHands) == "string" and t.needsHands:find("^duplicate_id") then
        t.needsHands = nil
        if state.dupTrack then state.dupTrack[id] = nil end
        sendTo(id, proto.MSG.UNPARK, {})
        proto.send(state.modem, proto.CH_ATC, proto.encode(proto.MSG.ATC_UNBAN, "server", "atc", { id = id }))
        logInfo(string.format("%s: duplicate_id released -- told to move again, and the ATC to take it", id))
    end
end

function registry.saveHolds()
    local f = fs.open("operator_holds.dat", "w")
    if not f then logWarn("saveHolds: could not open operator_holds.dat"); return end
    f.write(textutils.serialise(state.operatorHolds or {})); f.close()
end

function registry.loadHolds()
    state.operatorHolds = state.operatorHolds or {}
    if not fs.exists("operator_holds.dat") then return end
    local f = fs.open("operator_holds.dat", "r")
    if not f then return end
    local data = textutils.unserialise(f.readAll() or ""); f.close()
    if type(data) ~= "table" then return end
    local n = 0
    for id, why in pairs(data) do state.operatorHolds[id] = why; n = n + 1 end
    if n > 0 then logWarn(string.format("%d turtle(s) held by an operator", n)) end
end

-- SILENCE IS ONLY SILENCE WHILE OTHERS ARE HEARD (2026-11-14), as in atc.lua. In
-- a total radio blackout the server hears nobody, and after HEARTBEAT_TIMEOUT it
-- timed out every turtle working in the world and gave its job to another: in the
-- side-test sim's 5-minute blackout job_0050 went to node_32 while node_36 still
-- stood at the destination, and failed three times over. So a gap over DEAF_GAP_MS
-- in which nothing at all was heard is kept (state.deafSpans, the last 32), and the
-- timeout leaves it out of each turtle's silence. A dead turtle still times out:
-- the others keep talking.
registry.DEAF_GAP_MS = 10000
function registry.heard(now)
    local last = state.lastHeardAt
    if last and now - last > registry.DEAF_GAP_MS then
        state.deafSpans = state.deafSpans or {}
        state.deafSpans[#state.deafSpans + 1] = { last, now }
        while #state.deafSpans > 32 do table.remove(state.deafSpans, 1) end
    end
    state.lastHeardAt = now
end
function registry.deafSince(from, now)
    local d = 0
    for _, sp in ipairs(state.deafSpans or {}) do
        local a, b = math.max(sp[1], from), math.min(sp[2], now)
        if b > a then d = d + (b - a) end
    end
    local last = state.lastHeardAt
    if last and now - last > registry.DEAF_GAP_MS then
        local a = math.max(last, from)
        if now > a then d = d + (now - a) end
    end
    return d
end

function registry.markOffline(id)
    local t = state.registry[id]
    if t and t.online then
        t.online = false
        t.status = proto.STATUS.IDLE
        t.jobId  = nil
        t.offlineSince = os.epoch("utc") / 1000   -- mark for stale-pruning
        logWarn("Turtle offline: " .. id)
        -- Do NOT release the dock here. Turtles temporarily offline (chunk unload,
        -- server reboot) should return to the same dock. Docks are released only
        -- when a turtle is permanently decommissioned (explicit recall + remove).
    end
end

-- Keep idle miners topped up.
--
-- This used to trigger only below CFG.MIN_DISPATCH_FUEL (500). When the mine
-- dispatch gate became distance-aware in 1.9.8 that left a dead band: a miner
-- above 500 but below what a real trip costs was never refuelled here AND never
-- dispatched, so it sat at its dock indefinitely. Two miners were stuck in it at
-- 2961 and 4079 fuel against a ~7200 requirement.
--
-- The threshold is now a flat comfortable target rather than anything derived
-- from a specific zone, which is what removes the dead band for good: a turtle
-- idling at its dock has no reason to be anything other than full, and coal is
-- effectively unlimited through the ender chest. A miner's FORCE_REFUEL handler
-- fills to capacity, so this only decides WHEN to trigger, not how much.
local FORCE_REFUEL_COOLDOWN_MS = 300000   -- 5 min per turtle

function registry.autoRefuelIdle()
    local now = os.epoch("utc")
    for id, t in pairs(state.registry) do
        if t.online and t.status == proto.STATUS.IDLE
                    and t.role == proto.ROLE.MINER
                    and (t.fuel or 0) < CFG.MINER_IDLE_FUEL_TARGET then
            -- Cooldown: a miner whose coal chest is empty cannot reach the
            -- target, and without this it would be told to deploy and dig up
            -- its chest on every health tick forever.
            local last = t.lastForceRefuel or 0
            if (now - last) >= FORCE_REFUEL_COOLDOWN_MS then
                t.lastForceRefuel = now
                logInfo(string.format(
                    "Auto-FORCE_REFUEL: %s is idle with %d fuel (target %d)",
                    id, t.fuel or 0, CFG.MINER_IDLE_FUEL_TARGET))
                sendTo(id, proto.MSG.FORCE_REFUEL, {})
            end
        end
    end
end

-- A loader beacons every 5s while it is standing and powered. Once a miner digs
-- it up it is an item again and goes silent instantly, so a few missed beacons
-- is conclusive — unlike a turtle, which may simply be in a comms gap and will
-- come back. Stale entries are dropped from /state and deleted here, so the map
-- stops drawing a loader that is back in a miner's inventory. Re-placing the
-- same turtle just re-registers it at its new position on the next beacon.
local LOADER_STALE_SEC = 30

-- How often to repeat the "heartbeat from unknown node" warning per sender.
-- The log is a 500-line ring buffer and only its last 100 lines reach /state,
-- so one un-throttled repeating warning erases the operator's entire view.
local UNKNOWN_HEARTBEAT_LOG_INTERVAL_MS = 300000   -- 5 min per sender
local _unknownHeartbeatLogged = {}

local function loaderIsStale(t, now)
    return t.role == proto.ROLE.LOADER
       and t.lastSeen
       and (now - t.lastSeen) > (LOADER_STALE_SEC * 1000)
end

function registry.checkTimeouts()
    local now = os.epoch("utc")
    for id, t in pairs(state.registry) do
        -- Retrieved loaders are deleted outright rather than marked offline:
        -- an offline row keeps its last position and the map keeps drawing a
        -- loader that no longer exists.
        if loaderIsStale(t, now) then
            state.registry[id] = nil
        end
    end
    for id, t in pairs(state.registry) do
        -- A miner in RETRIEVING has deliberately unequipped its modem; missed
        -- heartbeats there are expected, not evidence of a failure. See
        -- CFG.COMMS_GAP_GRACE_SEC's comment for what this window must satisfy.
        -- commsGap/phaseAt are nil for every non-miner role, so this never
        -- applies to them.
        local inPlannedCommsGap = t.commsGap and t.phaseAt
            and (now - t.phaseAt) < ((t.commsGapGraceSec or CFG.COMMS_GAP_GRACE_SEC) * 1000)
        if inPlannedCommsGap then
            -- skip: expected gap, don't count it as a timeout or prune it
        elseif t.online and (now - t.lastSeen - registry.deafSince(t.lastSeen, now)) > (CFG.HEARTBEAT_TIMEOUT * 1000) then
            local jobId = t.jobId
            registry.markOffline(id)
            local delivered = jobId and state.jobs[jobId] and state.jobs[jobId].delivered
            if delivered then
                -- A DELIVERY THAT HAS DELIVERED IS LATE HOME, NOT A JOB TO DO AGAIN
                -- (2026-11-17, sim w3_side_atc on w3-leave-wip). In the outage node_32,
                -- alive in the holding line with its goods delivered, timed out; its job
                -- went out again and was delivered twice, its support was recalled in
                -- the tunnel, and the next order to that destination waited behind
                -- "already has an active delivery". The job is complete; its support's
                -- half too (complete leaves the support's own entry alone: it is still
                -- coming home with its delivery).
                logInfo(string.format("Delivery %s timed out after delivering %s -- the job is complete; it is late home",
                    id, jobId))
                jobQueue.complete(jobId)
                t.jobId = nil
            elseif jobId and registry.rescueHolds(id) then
                -- A STRANDED TURTLE KEEPS ITS JOB (the Head Engineer's ruling, 2026-12-02): it holds the
                -- job's goods, and a rescue for it is in line or out. Released only on a conclusion
                -- (registry.rescueHolds). The registry's link goes as for any offline turtle; REGISTER
                -- re-links the job from state.jobs when it is heard again.
                logInfo(string.format("%s timed out -- %s stays with it while its rescue is %s",
                    id, jobId, state.rescueOf[id].jobId and "on its way" or "in line"))
            elseif jobId then
                local job = state.jobs[jobId]
                jobQueue.reassign(jobId, id, "turtle_timeout")
                t.jobId = nil

                local linkedId = job and job.linkedJob
                if linkedId then
                    local linkedJob = state.jobs[linkedId]
                    local supT = linkedJob and state.registry[linkedJob.assignedTo or ""]
                    if linkedJob and supT and not registry.atDock(supT)
                       and (linkedJob.status == "ASSIGNED" or linkedJob.status == "IN_PROGRESS") then
                        -- OUT WITH ITS DELIVERY, IT IS LEFT WITH IT (R4; sim w3_side_atc,
                        -- 2026-11-17: node_51, RECALLed "partner_timed_out" in the tunnel
                        -- while node_32 lived). It leaves on its delivery's word, or its own
                        -- silence rule; checkStaleSupports ends its half once that is home.
                        logInfo(string.format("Support %s (%s) is out with its timed-out delivery %s -- left with it",
                            tostring(linkedId), tostring(linkedJob.assignedTo), id))
                    elseif linkedJob and (linkedJob.status == "ASSIGNED" or linkedJob.status == "IN_PROGRESS") then
                        local supportTurtle = linkedJob.assignedTo
                        linkedJob.status = "CANCELLED"
                        linkedJob.assignedTo = nil
                        if supportTurtle and state.registry[supportTurtle] then
                            state.registry[supportTurtle].status = proto.STATUS.IDLE
                            state.registry[supportTurtle].jobId  = nil
                            sendTo(supportTurtle, proto.MSG.RECALL, proto.payloadRecall("partner_timed_out"))
                        end
                        logInfo("Cancelled linked support job " .. tostring(linkedId) .. " after partner timeout")
                    end
                end
            end
        elseif not t.online then
            -- Already offline — prune if it has been offline for >5 minutes so
            -- the registry doesn't accumulate ghost turtles indefinitely.
            local offlineSince = t.offlineSince or (now / 1000)
            if not t.offlineSince then t.offlineSince = offlineSince end
            local pruneAfter = (t.role == proto.ROLE.MINER or t.role == proto.ROLE.SUPPORT) and 1800 or 300
            if (now / 1000) - t.offlineSince > pruneAfter then
                state.registry[id] = nil
                logInfo("Pruned stale offline turtle: " .. id)
            end
        end
    end
end

-- ─── Persistence ─────────────────────────────────────────────────────────────

local JOB_SAVE_FILE        = "jobs.dat"
local ZONE_SAVE_FILE       = "mine_zones.dat"
local ACTIVE_ZONES_FILE    = "active_zones.dat"
-- Crash reasons, appended before the auto-reboot and replayed into the live log
-- on the next boot. The in-memory log does not survive a restart, so this is the
-- only record of WHY the server went down.
local CRASH_LOG_FILE       = "crash.log"
local CRASH_LOG_MAX_LINES  = 50
local ORE_THRESHOLDS_FILE  = "ore_thresholds.dat"
local oreThresholds = {}  -- [name] = minimum_count

local function loadOreThresholds()
    if not fs.exists(ORE_THRESHOLDS_FILE) then return end
    local f = fs.open(ORE_THRESHOLDS_FILE, "r")
    if not f then return end
    local raw = f.readAll(); f.close()
    if raw == "" then return end
    local data = textutils.unserialise(raw)
    if type(data) == "table" then
        oreThresholds = data
        local n = 0; for _ in pairs(data) do n = n + 1 end
        if n > 0 then logInfo(string.format("Loaded %d ore threshold(s)", n)) end
    end
end

local function saveOreThresholds()
    local f = fs.open(ORE_THRESHOLDS_FILE, "w")
    if not f then logWarn("saveOreThresholds: could not open file"); return end
    f.write(textutils.serialise(oreThresholds)); f.close()
end

-- Free the backup once the replacement is verifiably in place.
--
-- The backup protects the WRITE, not the file. Its whole job is to survive a
-- crash between moving the old file aside and moving the new one in -- a window
-- measured in milliseconds. Keeping it afterwards costs a second full copy for
-- as long as the file exists, and on a 1 MB disk that is the difference between
-- comfortable and full: active_zones.dat and its backup were 183,454 and 183,513
-- bytes on 2026-09-06, 37% of the disk for one file.
--
-- Deleted only after the replacement is confirmed present and non-empty, so the
-- crash window the backup exists for is exactly as covered as it was before.
local function dropBackupAfterVerify(path)
    local bak = path .. ".bak"
    if not fs.exists(bak) then return end
    -- The move did not land. Keeping the backup is the entire point.
    if not fs.exists(path) then return end
    local ok, size = pcall(fs.getSize, path)
    if not ok or type(size) ~= "number" or size <= 0 then return end
    pcall(fs.delete, bak)
end

-- P7: the system must report its own degradation. A full disk stops job state
-- being saved, and the operator's first sign of it was the disk already being
-- full. Warn while there is still room to act.
--
-- Two levels, and both sit ABOVE the floor rather than at it.
--
-- The first version fired below 120 KB. On 2026-09-10 one mining job took the
-- disk from 544 KB to 308 KB free and it said nothing -- so the next shortage
-- would still have arrived as a crisis. The cleanup phase's 48-hour run fails if
-- free space ever drops below 300 KB (2026-09-11-cleanup-phase-design.md §7.2
-- check 6), so a warning AT 300 KB would announce the failure rather than
-- prevent it. WARN at 350 KB is the room to act; ERROR below 300 KB is the run
-- already lost, and says so.
--
-- A WORSE level is news and goes out at once, even inside the five-minute
-- repeat window: a disk that crosses the floor a minute after the first warning
-- must not wait four more minutes to say it. The same level repeats only every
-- five minutes, and climbing back out of the band re-arms it.
local _lastDiskWarn  = 0
local _lastDiskLevel = 0          -- 0 fine, 1 warned, 2 below the floor
-- THE DISK, SEEN FROM OUTSIDE THE GAME (2026-11-02). The live dispatch computer
-- fell from 574 KB free to 289 KB in eleven days, and nobody could say which file
-- grew without walking to it in the game. /state carries free space, the file
-- count and total, and the five largest files. Measured at most once a minute:
-- fs.list and fs.getSize are cheap but the push runs every few seconds.
--
-- ONE TOP-LEVEL LOCAL FOR ALL OF THIS, ON PURPOSE (2026-11-03). CC's Lua counts the
-- locals alive in server.run TOGETHER with this file's top-level locals, and
-- refuses to load the file past 200 ("function at line N has more than 200 local
-- variables"); desktop Lua does not, so nothing here notices. As six locals the
-- disk code took server.run to 203 and the server no longer booted on the game.
-- tests/test_cc_local_limit.lua now measures it the game's way.
local disk = { REPORT_EVERY = 60000, CRASH_LOG_KEEP = 8192 }
function disk.report(force)
    local now = os.epoch("utc")
    if disk.last and not force and now - (disk.lastAt or 0) < disk.REPORT_EVERY then
        return disk.last
    end
    local r = { free = -1, files = 0, bytes = 0, largest = {} }
    pcall(function() r.free = fs.getFreeSpace("/") end)
    local sizes = {}
    pcall(function()
        for _, name in ipairs(fs.list("")) do
            local isDir = fs.isDir and fs.isDir(name)
            if not isDir then
                local ok, n = pcall(fs.getSize, name)
                if ok and type(n) == "number" then
                    sizes[#sizes + 1] = { name = name, size = n }
                    r.files, r.bytes = r.files + 1, r.bytes + n
                end
            end
        end
    end)
    table.sort(sizes, function(a, b) return a.size > b.size end)
    for i = 1, math.min(5, #sizes) do r.largest[i] = sizes[i] end
    disk.last, disk.lastAt = r, now
    return r
end

-- THE SERVER KEEPS ITS OWN DISK TIDY (2026-11-02, W3's disk card, part 2): no
-- in-game visits. At boot and once an hour it deletes from a NAMED LIST only,
-- logs each file with the bytes freed, and never touches a file a running job
-- needs (jobs.dat, active_zones.dat, sector_progress.dat and the rest are not on
-- the list):
--   * central_server.lua, the installer's copy, once startup.lua is the server
--     itself -- every update writes the server as startup.lua and never touches
--     this one again: 346 KB of dead code on a 1 MB disk. Kept while startup.lua
--     still requires it (a server installed and never updated runs it).
--   * *.tmp -- a save is one synchronous step, so any found between steps was
--     left by an interrupted save.
--   * X.bak while X is there and not empty -- otherwise the backup is the copy.
--   * crash.log beyond its newest 8 KB, cut at a line.
--   * mine_zones.dat (and its .bak) -- the disk fallback of the zone store --
--     once the cloud store is healthy and holds every zone in it.
-- Returns the bytes freed.
function disk.tidy()
    local freed, notes = 0, {}
    local function size(p)
        local ok, n = pcall(fs.getSize, p)
        return (ok and type(n) == "number") and n or 0
    end
    local function readAll(p)
        local f = fs.open(p, "r")
        if not f then return nil end
        local s = f.readAll()
        f.close()
        return s
    end
    local function remove(p, why)
        local n = size(p)
        pcall(fs.delete, p)
        if not fs.exists(p) then
            freed = freed + n
            notes[#notes + 1] = string.format("removed %s (%d bytes: %s)", p, n, why)
        end
    end
    local names = {}
    pcall(function()
        for _, name in ipairs(fs.list("")) do
            if not (fs.isDir and fs.isDir(name)) then names[#names + 1] = name end
        end
    end)

    if fs.exists("central_server.lua") and fs.exists("startup.lua") then
        local s = readAll("startup.lua") or ""
        if s ~= "" and not s:find("require%s*%(?%s*[\"']central_server[\"']") then
            remove("central_server.lua", "the installer's copy; startup.lua is the server")
        end
    end
    for _, name in ipairs(names) do
        if name:match("%.tmp$") then
            remove(name, "left by an interrupted save")
        elseif name:match("%.bak$") then
            local base = name:sub(1, -5)
            if fs.exists(base) and size(base) > 0 then remove(name, base .. " is there") end
        end
    end

    local crashSize = fs.exists(CRASH_LOG_FILE) and size(CRASH_LOG_FILE) or 0
    if crashSize > disk.CRASH_LOG_KEEP then
        local s = readAll(CRASH_LOG_FILE) or ""
        local tail = s:sub(-disk.CRASH_LOG_KEEP)
        local cut = tail:find("\n", 1, true)
        tail = cut and tail:sub(cut + 1) or tail
        local f = fs.open(CRASH_LOG_FILE, "w")
        if f then
            f.write(tail); f.close()
            freed = freed + (crashSize - #tail)
            notes[#notes + 1] = string.format("%s trimmed to its newest %d bytes (%d freed)",
                CRASH_LOG_FILE, #tail, crashSize - #tail)
        end
    end

    if fs.exists(ZONE_SAVE_FILE) and state.zoneStoreHealthy == true and cloudstore.available() then
        local ok, data = pcall(textutils.unserialise, readAll(ZONE_SAVE_FILE) or "")
        if ok and type(data) == "table" then
            local inCloud = {}
            for _, k in ipairs(cloudstore.listKeys(cloudstore.NS.ZONE) or {}) do inCloud[k] = true end
            local all = true
            for k in pairs(data) do if not inCloud[k] then all = false; break end end
            if all then
                remove(ZONE_SAVE_FILE, "every zone in it is in the cloud store")
                if fs.exists(ZONE_SAVE_FILE .. ".bak") then remove(ZONE_SAVE_FILE .. ".bak", "its file is gone to the cloud") end
            end
        end
    end

    for _, note in ipairs(notes) do logInfo("Disk tidy: " .. note) end
    if freed > 0 then logInfo(string.format("Disk tidy: freed %d bytes", freed)) end
    return freed
end

-- ─── Ore maps on disk ────────────────────────────────────────────────────────
--
-- T2 run shakeout-faults-a (2026-11-12): the dispatch computer's 1,000,000-byte
-- disk ran out 75 minutes in. One 36-sector zone's survey readings were 202,663
-- bytes of active_zones.dat -- 105 depth readings, each a map of ore id to count,
-- every id written out in full ("immersiveengineering:deepslate_ore_silver")
-- every time, in the readable layout -- and every save needs room for a full
-- temporary copy of its file. The shakeout keeps three such zones open.
--
-- So an ore map is written as "i:n,i:n" against one list of the ids it uses,
-- and every file is written compact. On disk only: in memory nothing changes,
-- and a file in the old layout still loads (unpackScans passes a table through).
-- No locals: server.run has 5 to spare and the main chunk's count is its count.
disk.COMPACT = { compact = true }
disk.JOB_HISTORY_ON_DISK = 3   -- of the 40 kept in memory; nothing reads it back
-- Each zone in a file of its own (ZONE_FILE_PREFIX .. jobId .. ".dat"), and
-- active_zones.dat only an index of them. Every save needs room for a full
-- temporary copy of what it writes, so one file holding three zones needed three
-- zones' room on top of the three zones.
disk.ZONE_FILE_PREFIX = "az_"

-- The save every persistent file uses: a temporary copy, the old file kept as
-- .bak until the new one is verified on disk. A rename needs no room.
function disk.writeAtomic(path, data)
    local tmp = path .. ".tmp"
    local f = fs.open(tmp, "w")
    if not f then error("could not open " .. tmp .. " for writing") end
    f.write(data); f.close()
    if fs.exists(path) then
        if fs.exists(path .. ".bak") then fs.delete(path .. ".bak") end
        fs.move(path, path .. ".bak")
    end
    fs.move(tmp, path)
    dropBackupAfterVerify(path)
end

-- A file's contents, or its backup's when the file is missing; nil for neither.
function disk.readSaved(path)
    for _, p in ipairs({ path, path .. ".bak" }) do
        if fs.exists(p) then
            local f = fs.open(p, "r")
            if f then
                local s = f.readAll(); f.close()
                if s and s ~= "" then return s end
            end
        end
    end
    return nil
end

function disk.packOre(m, names, idx)
    local parts = {}
    for name, n in pairs(m or {}) do
        local i = idx[name]
        if not i then i = #names + 1; names[i] = name; idx[name] = i end
        parts[#parts + 1] = i .. ":" .. tostring(n)
    end
    table.sort(parts)
    return table.concat(parts, ",")
end

function disk.unpackOre(v, names)
    if type(v) ~= "string" then return v end
    local m = {}
    for i, n in v:gmatch("(%d+):([^,]+)") do
        local name = names and names[tonumber(i)]
        if name then m[name] = tonumber(n) end
    end
    return m
end

-- key -> ore map, both ways.
function disk.packScans(scans, names, idx)
    local out = {}
    for k, m in pairs(scans or {}) do out[k] = disk.packOre(m, names, idx) end
    return out
end

function disk.unpackScans(p, names)
    if type(p) ~= "table" then return p end
    local out = {}
    for k, v in pairs(p) do out[k] = disk.unpackOre(v, names) end
    return out
end

-- A copy of a zone for the zones file: its four ore maps packed.
function disk.packZone(zone)
    local z, names, idx = {}, {}, {}
    for k, v in pairs(zone) do z[k] = v end
    z.sectorSeen  = disk.packScans(zone.sectorSeen, names, idx)
    z.sectorMined = disk.packScans(zone.sectorMined, names, idx)
    z.oreFound    = disk.packOre(zone.oreFound, names, idx)
    z.oreMined    = disk.packOre(zone.oreMined, names, idx)
    z.oreNames    = names
    return z
end

function disk.unpackZone(z)
    if type(z) ~= "table" or type(z.oreNames) ~= "table" then return z end
    z.sectorSeen  = disk.unpackScans(z.sectorSeen, z.oreNames)
    z.sectorMined = disk.unpackScans(z.sectorMined, z.oreNames)
    z.oreFound    = disk.unpackOre(z.oreFound, z.oreNames)
    z.oreMined    = disk.unpackOre(z.oreMined, z.oreNames)
    z.oreNames    = nil
    return z
end

local DISK_WARN_BYTES  = 350000
local DISK_FLOOR_BYTES = 300000
local DISK_WARN_EVERY  = 300000   -- 5 min; a line per save would bury the log
local function warnIfDiskTight()
    local ok, free = pcall(fs.getFreeSpace, "/")
    if not ok or type(free) ~= "number" then return end
    local level = (free < DISK_FLOOR_BYTES and 2) or (free < DISK_WARN_BYTES and 1) or 0
    if level == 0 then _lastDiskLevel = 0; return end
    local now = os.epoch("utc")
    if level <= _lastDiskLevel and now - _lastDiskWarn < DISK_WARN_EVERY then return end
    _lastDiskWarn, _lastDiskLevel = now, level
    -- The old text called the zone copy "expendable" because zones are also in
    -- the cloud store. True for FINISHED zones only: live zones are written to
    -- active_zones.dat and nowhere else. An operator who followed that advice
    -- would delete the state of every mine in progress. The backup (.bak) is
    -- the only file here that is safe to remove by hand.
    local msg = string.format(
        "Disk %s on the server computer: %d bytes free. Job state stops saving "
        .. "when it runs out. Largest files are jobs.dat and active_zones.dat -- "
        .. "both LIVE state, do not delete them; a leftover active_zones.dat.bak "
        .. "is the only one safe to remove by hand.",
        level == 2 and "below the 300 KB floor" or "low", free)
    if level == 2 then logError(msg) else logWarn(msg) end
end

local function saveJobs()
    -- Persist all active jobs (including SUPPORT_FOLLOW) so original turtles
    -- can be re-linked on server reboot. Terminal states are not worth keeping.
    local toSave = {}
    for id, job in pairs(state.jobs) do
        local active = job.status == "PENDING"
                    or job.status == "ASSIGNED"
                    or job.status == "IN_PROGRESS"
        if active then
            -- A copy whose history is only the newest few: nothing reads it back
            -- after a restart, and at the in-memory 40 a job, 150 live jobs would
            -- be about 500 KB of the 1 MB disk (shakeout-faults-a's rate).
            local h = job.history
            if type(h) == "table" and #h > disk.JOB_HISTORY_ON_DISK then
                local c = {}
                for k, v in pairs(job) do c[k] = v end
                c.history = { table.unpack(h, #h - disk.JOB_HISTORY_ON_DISK + 1, #h) }
                toSave[id] = c
            else
                toSave[id] = job
            end
        end
    end
    local ok, err = pcall(function()
        local data = textutils.serialise({
            jobs       = toSave,
            jobCounter = state.jobCounter,
        }, disk.COMPACT)
        local f = fs.open("jobs.tmp", "w")
        if not f then error("could not open jobs.tmp for writing") end
        f.write(data)
        f.close()
        -- Keep a backup of the previous good file so a crash between delete and
        -- move can't destroy both copies simultaneously.
        --
        -- MOVE, not copy. A copy needs room for a second full copy of the file,
        -- and it runs AFTER the old backup has already been deleted -- so on a
        -- nearly full disk the sequence did exactly what the backup exists to
        -- prevent: .bak gone, its replacement unwritable, jobs.dat frozen at
        -- whenever the disk filled, and the real data stranded in jobs.tmp.
        -- Observed 2026-08-22, repeating once per save on the live server.
        -- A rename needs no additional space, so it cannot fail that way.
        --
        -- The window where only .bak exists is already handled: loadJobs falls
        -- back to it when JOB_SAVE_FILE is missing -- a fallback the old sequence
        -- could never actually reach, because it destroyed .bak first.
        -- fs.delete(JOB_SAVE_FILE) is gone with it; the move consumes the file.
        if fs.exists(JOB_SAVE_FILE) then
            if fs.exists(JOB_SAVE_FILE .. ".bak") then fs.delete(JOB_SAVE_FILE .. ".bak") end
            fs.move(JOB_SAVE_FILE, JOB_SAVE_FILE .. ".bak")
        end
        fs.move("jobs.tmp", JOB_SAVE_FILE)
        dropBackupAfterVerify(JOB_SAVE_FILE)
    end)
    if ok then warnIfDiskTight() end
    if not ok then
        -- Name the condition rather than surfacing a line number out of fs. An
        -- operator reading "saveJobs failed: /startup.lua:433: Out of space" has
        -- to go and read the source to learn what to do about it.
        local free = nil
        pcall(function() free = fs.getFreeSpace(".") end)
        if free and free < 8192 then
            logWarn(string.format(
                "DISK FULL — job state is NOT being saved (%d bytes free). "
                .. "Free space on the server computer; a reboot now restores stale jobs.", free))
        else
            logWarn("saveJobs failed: " .. tostring(err))
        end
        -- Surfaced in /state so this is visible without catching the log ring at
        -- the right moment. It was found only while chasing an unrelated bug.
        state.persistenceHealthy = false
        state.persistenceError   = tostring(err)
    else
        state.persistenceHealthy = true
        state.persistenceError   = nil
    end
end

local function loadJobs()
    local raw = ""
    if fs.exists(JOB_SAVE_FILE) then
        local f = fs.open(JOB_SAVE_FILE, "r")
        if f then raw = f.readAll(); f.close() end
    elseif fs.exists(JOB_SAVE_FILE .. ".bak") then
        logWarn("loadJobs: " .. JOB_SAVE_FILE .. " missing — loading from backup")
        local f = fs.open(JOB_SAVE_FILE .. ".bak", "r")
        if f then raw = f.readAll(); f.close() end
    else
        return
    end
    if raw == "" then return end
    local data = textutils.unserialise(raw)
    if type(data) ~= "table" then return end

    state.jobCounter = data.jobCounter or 0
    local nRestored  = 0
    for id, job in pairs(data.jobs or {}) do
        if job.assignedTo then
            -- Job was mid-flight. Keep assignedTo so registry.register can
            -- re-link the turtle when it reconnects with midJob=true.
            -- Turtles are paused (serverDown mode) so no new pair is needed.
            job.status = "IN_PROGRESS"
            state.jobs[id] = job
            nRestored = nRestored + 1
            logInfo(string.format("Restored job %s [%s] assignedTo=%s — waiting for turtle to reconnect",
                id, job.type, job.assignedTo))
        elseif job.type ~= proto.JOB.SUPPORT_FOLLOW
            and job.type ~= proto.JOB.PATROL then
            -- Job was queued but not yet assigned — dispatch fresh.
            -- MINE jobs are included so SECTOR_REQUEST can re-link the zone.
            job.status = "PENDING"
            state.jobs[id] = job
            nRestored = nRestored + 1
            logInfo(string.format("Restored job %s [%s] as PENDING (was unassigned)", id, job.type))
        end
    end
    if nRestored > 0 then
        logInfo(string.format("Loaded %d job(s) from disk", nRestored))
        -- Apply dispatch stagger on restart: prevents fresh pairs from going out
        -- before turtles have had time to re-register and re-link to their jobs.
        state.lastDispatchTime = os.epoch("utc")
        state.dispatchHoldUntil = state.lastDispatchTime + CFG.DISPATCH_STAGGER * 1000
        logInfo(string.format("Startup stagger active — no new dispatch for %ds", CFG.DISPATCH_STAGGER))
    end
end

-- ─── Persistent Mine Zone Store ──────────────────────────────────────────────
-- Keyed by grid-snapped bounds string "bx1,bz1,bx2,bz2".
-- Survives server restarts; re-dispatching the same physical area resumes from
-- where it left off (skipping sectors that already completed).

local function computeZoneKey(bx1, bz1, bx2, bz2)
    return string.format("%d,%d,%d,%d", bx1, bz1, bx2, bz2)
end

-- changedKey: write only that zone. Omitted: write all of them.
--
-- Granularity is the point. The previous implementation re-serialised the ENTIRE
-- zone table on every sector completion, which both stalled the event loop and
-- required free disk equal to the whole file -- a 254 KB file needing 254 KB free
-- to save. Per-zone keys make it a ~40 KB write.
--
-- A bare call is never wrong, a wrong key is: passing a key writes only that
-- zone, so naming the wrong one silently fails to persist the zone that actually
-- changed. Call sites where no single zone is implicated stay bare.
local function savePersistentZones(changedKey)
    if cloudstore.available() then
        local wrote, failed = 0, 0
        if changedKey then
            local zone = state.persistentZones[changedKey]
            if zone then
                local ok, err = cloudstore.put(cloudstore.NS.ZONE, changedKey, zone)
                if ok then wrote = 1
                else failed = 1
                    logWarn("zone save failed for " .. changedKey .. ": " .. tostring(err)) end
            else
                -- The zone is gone from memory: remove it rather than leaving a
                -- stale copy that a later load would resurrect.
                cloudstore.delete(cloudstore.NS.ZONE, changedKey)
            end
        else
            for zoneKey, zone in pairs(state.persistentZones) do
                local ok, err = cloudstore.put(cloudstore.NS.ZONE, zoneKey, zone)
                if ok then wrote = wrote + 1
                else failed = failed + 1
                    logWarn("zone save failed for " .. zoneKey .. ": " .. tostring(err)) end
            end
        end
        if failed == 0 then
            state.zoneStoreHealthy = true
            return
        end
        state.zoneStoreHealthy = false
        logWarn(string.format(
            "savePersistentZones: %d written, %d failed — falling back to disk", wrote, failed))
    end

    -- Disk fallback: unchanged behaviour for a server with no KV attached.
    local ok, err = pcall(function()
        local data = textutils.serialise(state.persistentZones, disk.COMPACT)
        local f = fs.open("zones.tmp", "w")
        if not f then error("could not open zones.tmp for writing") end
        f.write(data); f.close()
        if fs.exists(ZONE_SAVE_FILE) then
            if fs.exists(ZONE_SAVE_FILE .. ".bak") then fs.delete(ZONE_SAVE_FILE .. ".bak") end
            -- MOVE, not copy. The plan specified fs.copy here, which is the same
            -- defect already fixed in saveJobs (3aa1f03): a copy needs room for a
            -- second full file and runs AFTER the old backup is deleted, so on a
            -- nearly full disk it destroys the backup and fails to replace it.
            -- A rename needs no additional space. The window where only .bak
            -- exists is what loadPersistentZones' backup branch is for.
            fs.move(ZONE_SAVE_FILE, ZONE_SAVE_FILE .. ".bak")
        end
        fs.move("zones.tmp", ZONE_SAVE_FILE)
        dropBackupAfterVerify(ZONE_SAVE_FILE)
    end)
    if not ok then
        state.zoneStoreHealthy = false
        logWarn("savePersistentZones failed: " .. tostring(err))
    elseif not cloudstore.available() then
        state.zoneStoreHealthy = true
    end
end

local function loadPersistentZones()
    -- Prefer KV. It is authoritative once migration has run, and it is the only
    -- store that does not compete with program text for the 1 MB disk.
    --
    -- A missing peripheral is NOT an error: mods add capability, they never
    -- replace it, so with no kv_storage attached this behaves exactly as it did.
    if cloudstore.available() then
        local keys = cloudstore.listKeys(cloudstore.NS.ZONE)
        if #keys > 0 then
            local loaded, n = {}, 0
            for _, zoneKey in ipairs(keys) do
                local zone = cloudstore.get(cloudstore.NS.ZONE, zoneKey)
                if zone then loaded[zoneKey] = zone; n = n + 1 end
            end
            state.persistentZones = loaded
            logInfo(string.format("Loaded %d persistent mine zone(s) from cloud", n))
            return
        end
        -- No cloud zones yet: fall through to disk so the first boot after
        -- deployment still sees existing data. Migration moves it later.
        logInfo("No cloud zones found — reading disk (migration pending)")
    end

    local raw = ""
    if fs.exists(ZONE_SAVE_FILE) then
        local f = fs.open(ZONE_SAVE_FILE, "r")
        if f then raw = f.readAll(); f.close() end
    elseif fs.exists(ZONE_SAVE_FILE .. ".bak") then
        logWarn("loadPersistentZones: " .. ZONE_SAVE_FILE .. " missing — loading from backup")
        local f = fs.open(ZONE_SAVE_FILE .. ".bak", "r")
        if f then raw = f.readAll(); f.close() end
    else
        return
    end
    if raw == "" then return end
    local data = textutils.unserialise(raw)
    if type(data) ~= "table" then return end
    state.persistentZones = data
    local n = 0
    for _ in pairs(data) do n = n + 1 end
    if n > 0 then logInfo(string.format("Loaded %d persistent mine zone(s) from disk", n)) end
end

-- Idempotent: copies disk-loaded zones into KV the first time a cloud-capable
-- server boots, then does nothing on later boots because KV is no longer empty.
--
-- This is the piece that makes the per-zone write safe. Without it, the FIRST
-- zone saved after deployment leaves KV holding exactly one key -- and
-- loadPersistentZones treats any non-empty KV as authoritative, so the next
-- restart would load that one zone and silently drop every zone that had not
-- happened to change. Seeding all of them up front means KV is never partially
-- authoritative.
--
-- The disk files are deliberately NOT deleted here. A human deletes them once
-- the cloud copy has been eyeballed; an automated delete on the same boot as the
-- first write would remove the only fallback at the moment it is most needed.
local function migrateZonesToCloud()
    if not cloudstore.available() then return end
    if #cloudstore.listKeys(cloudstore.NS.ZONE) > 0 then return end

    local total, wrote, failed = 0, 0, 0
    for zoneKey, zone in pairs(state.persistentZones) do
        total = total + 1
        local ok, err = cloudstore.put(cloudstore.NS.ZONE, zoneKey, zone)
        if ok then
            wrote = wrote + 1
        else
            failed = failed + 1
            logError("zone migration failed for " .. zoneKey .. ": " .. tostring(err))
        end
    end

    if total == 0 then return end
    if failed == 0 then
        logInfo(string.format("Migrated %d zone(s) to cloud storage", wrote))
    else
        -- Partial migration is the dangerous state: KV is now non-empty, so the
        -- next boot reads it as authoritative while some zones exist only on
        -- disk. Reported loudly, and the disk files stay put.
        state.zoneStoreHealthy = false
        logError(string.format(
            "Zone migration incomplete: %d of %d written, %d FAILED — disk files retained",
            wrote, total, failed))
    end
end

-- The sector ("x,z") a scan key ("x,z,y") belongs to.
local function sectorOfScanKey(k)
    return type(k) == "string" and k:match("^(%-?%d+,%-?%d+),") or nil
end

-- This run's ore, per sector, from its scan reports: at each depth, found is
-- the larger of what was seen there and what was mined there.
local function runSectorOre(zone)
    local out = {}
    local seenAll  = zone.sectorSeen  or {}
    local minedAll = zone.sectorMined or {}

    local keys = {}
    for k in pairs(seenAll)  do keys[k] = true end
    for k in pairs(minedAll) do keys[k] = true end

    for k in pairs(keys) do
        local sKey = sectorOfScanKey(k) or k
        local e = out[sKey] or { found = {}, mined = {} }
        out[sKey] = e
        local seen = seenAll[k]  or {}
        local m    = minedAll[k] or {}
        local names = {}
        for name in pairs(seen) do names[name] = true end
        for name in pairs(m)    do names[name] = true end
        for name in pairs(names) do
            local got = m[name] or 0
            e.mined[name] = (e.mined[name] or 0) + got
            e.found[name] = (e.found[name] or 0) + math.max(seen[name] or 0, got)
        end
    end
    return out
end

-- One sector's ore from what the store held when this zone was built (p) and
-- what this run has reported (r). Both only for a sector finished before and
-- scanned again (a rescan, a re-mine): mined adds up, and found is what it
-- held then, unless what was mined then plus what is left now is more.
local function combineSectorOre(p, r)
    if not p then return r end
    if not r then return p end
    local found, mined, names = {}, {}, {}
    for _, t in ipairs({ p.found or {}, p.mined or {}, r.found or {}, r.mined or {} }) do
        for name in pairs(t) do names[name] = true end
    end
    for name in pairs(names) do
        local pm = (p.mined or {})[name] or 0
        mined[name] = pm + ((r.mined or {})[name] or 0)
        found[name] = math.max((p.found or {})[name] or 0, pm + ((r.found or {})[name] or 0))
    end
    return { found = found, mined = mined }
end

-- THE ZONE'S ORE, from every sector once. The totals used to be recomputed
-- from this run's scan reports alone, so a zone built again from the store
-- inherited the store's totals and lost them at its first scan report -- and
-- the next finished sector wrote the smaller figure over the store (1,384 ore
-- found after the 2026-09-30 requeue, where it read 21,250 before). zone.prior
-- is the store's per-sector record as it stood when this zone was built.
local function recomputeZoneOre(zone)
    local found, mined = {}, {}
    local run   = runSectorOre(zone)
    local prior = zone.prior or {}
    local keys  = {}
    for k in pairs(run)   do keys[k] = true end
    for k in pairs(prior) do keys[k] = true end
    for k in pairs(keys) do
        local e = combineSectorOre(prior[k], run[k])
        for name, v in pairs(e.found or {}) do found[name] = (found[name] or 0) + v end
        for name, v in pairs(e.mined or {}) do mined[name] = (mined[name] or 0) + v end
    end
    zone.oreFound, zone.oreMined = found, mined
end

local function copyOre(t)
    local out = {}
    for k, v in pairs(t or {}) do out[k] = v end
    return out
end

-- What a zone built from `pz` starts from: each finished sector's ore, plus,
-- for a zone stored before per-sector ore existed, its totals as one block
-- ("legacy") -- never in a scan key, so never counted twice.
local function priorFrom(pz)
    local prior = {}
    if not pz then return prior end
    for k, e in pairs(pz.sectorOre or {}) do
        prior[k] = { found = copyOre(e.found), mined = copyOre(e.mined) }
    end
    local legacy = pz.legacyOre
    if not legacy and pz.sectorOre == nil and (next(pz.oreFound or {}) or next(pz.oreMined or {})) then
        legacy = { found = pz.oreFound, mined = pz.oreMined }
    end
    if legacy then prior.legacy = { found = copyOre(legacy.found), mined = copyOre(legacy.mined) } end
    return prior
end

-- THE SECTORS IN FLIGHT, kept across a restart (W3 card, found 2026-09-30).
-- A sector's scan reports lived only in memory until it finished -- up to two
-- hours -- because the working copy (active_zones.dat) is written at sector
-- boundaries. 3,575 ore of the record did not survive the 2026-09-30 outage.
-- This writes just the sectors being worked, when something new has been
-- reported, at most once a minute (the main loop's isDue). Local, not the
-- cloud store's "sp" namespace W6 built for it: a cloud write is a peripheral
-- call, and a peripheral call eats the radio messages that arrive during it.
local function saveSectorProgress()
    local dirty = false
    for _, zone in pairs(state.miningZones) do
        if zone.progressDirty then dirty = true; break end
    end
    if not dirty then return false end
    local out, seen = {}, {}
    for _, zone in pairs(state.miningZones) do
        if not seen[zone] then
            seen[zone] = true
            zone.progressDirty = nil
            local held = {}
            for _, la in pairs(zone.lastAssignments or {}) do held[la.x .. "," .. la.z] = true end
            local e = { zone = zone.persistentKey, seen = {}, mined = {}, names = {} }
            local idx, any = {}, false
            for k, v in pairs(zone.sectorSeen or {}) do
                if held[sectorOfScanKey(k) or ""] then e.seen[k] = disk.packOre(v, e.names, idx); any = true end
            end
            for k, v in pairs(zone.sectorMined or {}) do
                if held[sectorOfScanKey(k) or ""] then e.mined[k] = disk.packOre(v, e.names, idx); any = true end
            end
            if any and zone.persistentKey then out[#out + 1] = e end
        end
    end
    local tmp = CFG.SECTOR_PROGRESS_FILE .. ".tmp"
    local f = fs.open(tmp, "w")
    if not f then error("could not open " .. tmp) end
    f.write(textutils.serialise(out, disk.COMPACT)); f.close()
    if fs.exists(CFG.SECTOR_PROGRESS_FILE) then fs.delete(CFG.SECTOR_PROGRESS_FILE) end
    fs.move(tmp, CFG.SECTOR_PROGRESS_FILE)
    return true
end

-- Puts the sectors in flight back into the working copies on `zones` (all of
-- them when nil). Both copies only ever grow, so the larger of each figure is
-- the later one. A sector already finished is skipped: its ore is in the store
-- and counted from there -- the file can be up to a minute old.
local function overlaySectorProgress(zones)
    if not fs.exists(CFG.SECTOR_PROGRESS_FILE) then return 0 end
    local f = fs.open(CFG.SECTOR_PROGRESS_FILE, "r")
    local data = f and textutils.unserialise(f.readAll() or "")
    if f then f.close() end
    if type(data) ~= "table" then return 0 end
    local byKey = {}
    for _, zone in pairs(zones or state.miningZones) do
        if zone.persistentKey then byKey[zone.persistentKey] = zone end
    end
    local n = 0
    for _, e in ipairs(data) do
        local zone = type(e) == "table" and byKey[e.zone]
        if zone then
            e.seen  = disk.unpackScans(e.seen, e.names)
            e.mined = disk.unpackScans(e.mined, e.names)
            local pz = state.persistentZones[zone.persistentKey]
            local done = {}
            for k in pairs(zone.doneKeys or {}) do
                local s = k:match("^MINE:(.+)$"); if s then done[s] = true end
            end
            for _, s in ipairs((pz and pz.doneSectors) or {}) do done[s.x .. "," .. s.z] = true end
            local function merge(into, from)
                for k, map in pairs(from or {}) do
                    local sKey = sectorOfScanKey(k)
                    if sKey and not done[sKey] and type(map) == "table" then
                        local cur = into[k] or {}
                        for name, v in pairs(map) do cur[name] = math.max(cur[name] or 0, v) end
                        into[k] = cur
                        n = n + 1
                    end
                end
            end
            zone.sectorSeen  = zone.sectorSeen  or {}
            zone.sectorMined = zone.sectorMined or {}
            merge(zone.sectorSeen, e.seen)
            merge(zone.sectorMined, e.mined)
            recomputeZoneOre(zone)
        end
    end
    return n
end

-- ─── Active Mining Zone Persistence ──────────────────────────────────────────
-- Saves the runtime state.miningZones to disk so that a server restart can
-- replay SECTOR_ASSIGN to reconnecting mid-job miners.

local function saveMiningZones()
    local ok, err = pcall(function()
        -- Multi-miner jobs share the same zone table (same Lua reference).
        -- textutils.serialise rejects tables that appear at multiple keys, so
        -- deduplicate: secondary entries become {sharedWith=primaryJobId}.
        -- loadMiningZones re-links them after deserialisation.
        local seen = {}   -- tostring(zone) → first jobId that claimed it
        local toSave, kept = {}, {}
        for jobId, zone in pairs(state.miningZones) do
            local addr = tostring(zone)
            if seen[addr] then
                toSave[jobId] = { sharedWith = seen[addr] }
            else
                seen[addr] = jobId
                local file = disk.ZONE_FILE_PREFIX .. jobId .. ".dat"
                disk.writeAtomic(file, textutils.serialise(disk.packZone(zone), disk.COMPACT))
                toSave[jobId] = { file = file }
                kept[file] = true
            end
        end
        -- A zone that has ended leaves its file behind; the index no longer names it.
        for _, name in ipairs(fs.list("") or {}) do
            if name:sub(1, #disk.ZONE_FILE_PREFIX) == disk.ZONE_FILE_PREFIX and name:match("%.dat$")
               and not kept[name] then
                pcall(fs.delete, name)
            end
        end
        local data = textutils.serialise(toSave, disk.COMPACT)
        local f = fs.open("active_zones.tmp", "w")
        if not f then error("could not open active_zones.tmp for writing") end
        f.write(data); f.close()
        if fs.exists(ACTIVE_ZONES_FILE) then
            if fs.exists(ACTIVE_ZONES_FILE .. ".bak") then fs.delete(ACTIVE_ZONES_FILE .. ".bak") end
            -- MOVE, not copy. Third and last instance of the defect fixed in
            -- saveJobs (3aa1f03) and savePersistentZones: a copy needs room for a
            -- second full file and runs AFTER the only backup has been deleted,
            -- so a nearly full disk destroys the backup and then fails to replace
            -- it. active_zones.dat was one of the two files truncated to
            -- near-zero in the original disk incident -- this is the exact
            -- mechanism that produced it, still live. A rename needs no space.
            fs.move(ACTIVE_ZONES_FILE, ACTIVE_ZONES_FILE .. ".bak")
        end
        fs.move("active_zones.tmp", ACTIVE_ZONES_FILE)
        -- The third save, and the one the helper was written for. 4467dcb
        -- introduced dropBackupAfterVerify citing active_zones.dat and its
        -- backup -- 183,454 and 183,513 bytes, 37% of the disk for one file --
        -- and then wired it into saveJobs and savePersistentZones only. So this
        -- backup was a permanent second full copy for four more days. Found by
        -- W6 (2026-09-10-W6-to-W3-spec-owner-the-active-zones-backup-is-never-
        -- dropped.md); the helper still keeps the backup unless the replacement
        -- is present and non-empty, which is the only window it exists for.
        dropBackupAfterVerify(ACTIVE_ZONES_FILE)
    end)
    if not ok then
        -- Invariant K: this writes to disk, so its failure has to be reachable
        -- from /state. persistenceHealthy covers disk persistence generally, not
        -- jobs specifically -- a full disk takes every writer down together, and
        -- three separate booleans for one physical cause would be noise.
        state.persistenceHealthy = false
        logWarn("saveMiningZones failed: " .. tostring(err))
    end
end

local function loadMiningZones()
    local raw = ""
    if fs.exists(ACTIVE_ZONES_FILE) then
        local f = fs.open(ACTIVE_ZONES_FILE, "r")
        if f then raw = f.readAll(); f.close() end
    elseif fs.exists(ACTIVE_ZONES_FILE .. ".bak") then
        logWarn("loadMiningZones: " .. ACTIVE_ZONES_FILE .. " missing — loading from backup")
        local f = fs.open(ACTIVE_ZONES_FILE .. ".bak", "r")
        if f then raw = f.readAll(); f.close() end
    else
        return
    end
    if raw == "" then return end
    local data = textutils.unserialise(raw)
    if type(data) ~= "table" then return end

    local n = 0
    for jobId, zone in pairs(data) do
        if state.jobs[jobId] and type(zone) == "table" and zone.file then
            -- The index names the zone's own file (since the 2026-11-13 split).
            local s = disk.readSaved(zone.file)
            local z = s and textutils.unserialise(s)
            if type(z) == "table" then
                state.miningZones[jobId] = disk.unpackZone(z)
                n = n + 1
            else
                logWarn(string.format("loadMiningZones: %s's zone file %s is missing or unreadable", jobId, zone.file))
            end
        elseif state.jobs[jobId] then
            state.miningZones[jobId] = disk.unpackZone(zone)
            n = n + 1
        end
    end

    -- Re-link sharedWith stubs, then re-share zones with the same persistentKey.
    -- saveMiningZones writes {sharedWith=primaryJobId} for secondary entries.
    local keyToZone = {}
    for jobId, zone in pairs(state.miningZones) do
        if zone.sharedWith then
            local primary = state.miningZones[zone.sharedWith]
            if primary then state.miningZones[jobId] = primary end
        elseif keyToZone[zone.persistentKey] then
            state.miningZones[jobId] = keyToZone[zone.persistentKey]
        else
            keyToZone[zone.persistentKey] = zone
        end
    end

    if n > 0 then logInfo(string.format("Restored %d active mining zone(s)", n)) end
    local back = overlaySectorProgress()
    if back > 0 then
        logInfo(string.format("Restored the ore of the sectors in flight (%d depth record(s))", back))
    end
end

-- Called after SECTOR_DONE: snapshot the runtime zone's accumulated ore totals
-- and record which sector just finished, then save to disk.
-- The cleanup half of the refusal fix (1.9.113): a sector struck off by
-- refusals -- or by failures since repaired -- has to be reachable again, and
-- ensureMineZone reads the count straight from the zone store.
--
-- key nil means every zone; x/z nil means every counted sector in it. Returns
-- how many counts it cleared, so a caller can tell "nothing to do" from "done".
-- Read-only: write a zone's per-sector ore map to the log, where the bridge can
-- read it. It is deliberately NOT in /state -- thousands of entries across
-- historical zones block the event loop when serialised every few seconds
-- (see the serialiser's own note) -- so without this there is no way to see it
-- short of reading the store on the server machine.
--
-- Asked for by W1, 2026-09-21: the phase misread left 22 sectors with no map
-- entry at all, and a targeted mine only ever considers sectors that HAVE one.
--
-- Bounded: at most `limit` sector lines per zone (default 40), then a count of
-- the rest. A dump that floods the log loses the lines around it.
local function dumpZoneOreMap(key, limit)
    limit = tonumber(limit) or 40
    local zones = 0
    for zk, pz in pairs(state.persistentZones) do
        if not key or zk == key then
            zones = zones + 1
            local done = {}
            for _, sc in ipairs(pz.doneSectors or {}) do done[sc.x .. "," .. sc.z] = true end
            local keys = {}
            for sKey in pairs(pz.sectorOreMap or {}) do keys[#keys + 1] = sKey end
            table.sort(keys)
            logInfo(string.format("Ore map for zone %s: %d sector(s) mapped, %d marked done, total %d",
                zk, #keys, #(pz.doneSectors or {}), pz.total or 0))
            for i = 1, math.min(#keys, limit) do
                local sKey = keys[i]
                local types, total = 0, 0
                for _, n in pairs(pz.sectorOreMap[sKey]) do
                    types = types + 1
                    total = total + (tonumber(n) or 0)
                end
                logInfo(string.format("  (%s) %d type(s) %d ore%s", sKey, types, total,
                    done[sKey] and " [done]" or ""))
            end
            if #keys > limit then
                logInfo(string.format("  ... and %d more mapped sector(s)", #keys - limit))
            end
            -- The gap W1 is asking about: done, but never mapped.
            local unmapped = {}
            for sKey in pairs(done) do
                if not (pz.sectorOreMap or {})[sKey] then unmapped[#unmapped + 1] = sKey end
            end
            table.sort(unmapped)
            if #unmapped > 0 then
                logWarn(string.format("  zone %s: %d sector(s) done with NO ore map entry: %s",
                    zk, #unmapped, table.concat(unmapped, " ")))
            end
        end
    end
    if zones == 0 then
        logWarn("DUMP_ZONE_ORE_MAP: no zone matched " .. tostring(key))
    end
    return zones
end

-- A MINE job is live. Used to hold off the storage enumeration: listItems is a
-- synchronous peripheral call, the server processes nothing while it runs, and
-- CC drops whatever arrives. Measured at up to 29.2 s on 2026-09-21, which is
-- long past the ~15 s a turtle waits before declaring the server unreachable --
-- 13 of 14 fleet-wide disconnect episodes followed a stall within seconds.
local lastStorageHoldLog = 0
local function mineJobLive()
    for _, job in pairs(state.jobs) do
        if job.type == proto.JOB.MINE
           and (job.status == "ASSIGNED" or job.status == "IN_PROGRESS") then
            return true
        end
    end
    return false
end

-- Who an UPDATE_ALL actually reaches, in one place so a test can drive it.
--
-- Idle turtles get it now; busy ones are flagged and take it when they next
-- report idle. THE WAREHOUSE is sent it directly: it is not in state.registry
-- -- it never registers, being a computer with an RS bridge rather than a
-- turtle -- so every deploy since it was installed silently skipped it. Found
-- 2026-09-22: it had no logship at all, which ships from 1.9.93, so it sat on
-- pre-1.9.93 files while fifteen turtles moved on without it. It listens on
-- CH_WAREHOUSE and runs updater.lua on UPDATE_ALL exactly as a turtle does.
-- ref: the commit the deploy named (proto.stageUpdateRef), or nil for master.
-- A busy turtle keeps it in pendingUpdate and gets the same ref when it idles.
local function fanOutUpdateAll(ref)
    if not proto.isCommitRef(ref) then ref = nil end
    local nImmediate, nStaged = 0, 0
    for _, tr in pairs(state.registry) do
        if tr.online then
            if tr.status == proto.STATUS.IDLE then
                sendTo(tr.id, proto.MSG.UPDATE_ALL, { ref = ref })
                nImmediate = nImmediate + 1
            else
                tr.pendingUpdate = ref or true
                nStaged = nStaged + 1
            end
        end
    end
    proto.send(state.modem, proto.CH_WAREHOUSE,
        proto.encode(proto.MSG.UPDATE_ALL, "server", "warehouse", { ref = ref }))
    logInfo(string.format("UPDATE_ALL: sent to %d idle, queued for %d busy turtle(s), and to the warehouse -- %s",
        nImmediate, nStaged, ref and ("pinned to " .. ref) or "from master (no commit named)"))
    return nImmediate, nStaged
end

local function clearSectorFails(key, x, z)
    local cleared, scanned = 0, 0
    for zk, pz in pairs(state.persistentZones) do
        if (not key or zk == key) and pz.sectorFailCount then
            local hit = 0
            for sKey, n in pairs(pz.sectorFailCount) do
                scanned = scanned + 1
                local sx, sz = sKey:match("^(-?%d+),(-?%d+)$")
                local match = (x == nil and z == nil)
                           or (sx and tonumber(sx) == x and tonumber(sz) == z)
                if match then
                    pz.sectorFailCount[sKey] = nil
                    cleared, hit = cleared + 1, hit + 1
                    logInfo(string.format(
                        "Sector (%s) fail count cleared in zone %s (was %d)", sKey, zk, n))
                end
            end
            if hit > 0 then savePersistentZones(zk) end
        end
    end
    if cleared == 0 then
        logWarn(string.format(
            "CLEAR_SECTOR_FAILS: nothing matched (zoneKey=%s x=%s z=%s, %d counted sector(s) seen)",
            tostring(key), tostring(x), tostring(z), scanned))
    end
    return cleared
end

local function mergeToPersistentZone(jobId, sx, sz, foundOres)
    local zone = state.miningZones[jobId]
    if not zone or not zone.persistentKey then return end
    local pz = state.persistentZones[zone.persistentKey]
    if not pz then return end
    local sKey = sx .. "," .. sz
    -- The first finished sector of a zone stored before per-sector ore: what
    -- it held until now becomes its "legacy" block, kept as it is.
    if pz.sectorOre == nil then
        local legacy = zone.prior and zone.prior.legacy
        if not legacy then
            -- A working copy from before this change has no prior: its own
            -- finished sectors are what the store's totals hold.
            local done, run = {}, runSectorOre(zone)
            for _, s in ipairs(pz.doneSectors or {}) do done[s.x .. "," .. s.z] = true end
            legacy = { found = {}, mined = {} }
            for k, e in pairs(run) do
                if done[k] and k ~= sKey then
                    for name, v in pairs(e.found) do legacy.found[name] = (legacy.found[name] or 0) + v end
                    for name, v in pairs(e.mined) do legacy.mined[name] = (legacy.mined[name] or 0) + v end
                end
            end
        end
        pz.legacyOre = { found = copyOre(legacy.found), mined = copyOre(legacy.mined) }
        pz.sectorOre = {}
    end
    recomputeZoneOre(zone)
    local e = combineSectorOre((zone.prior or {})[sKey], runSectorOre(zone)[sKey]) or { found = {}, mined = {} }
    pz.sectorOre[sKey] = { found = copyOre(e.found), mined = copyOre(e.mined) }
    -- A re-mined sector is already in doneSectors, and used to return here
    -- without saving -- so what the re-mine took never reached the store.
    local alreadyDone = false
    for _, s in ipairs(pz.doneSectors) do
        if s.x == sx and s.z == sz then alreadyDone = true; break end
    end
    if not alreadyDone then
        table.insert(pz.doneSectors, { x = sx, z = sz })
        -- Per-sector ore map: lets targeted mine skip sectors without desired ore
        if foundOres and next(foundOres) then
            pz.sectorOreMap = pz.sectorOreMap or {}
            pz.sectorOreMap[sKey] = foundOres
        end
    end
    pz.oreFound = copyOre(zone.oreFound)
    pz.oreMined = copyOre(zone.oreMined)
    pz.lastActivity = os.epoch("utc")
    savePersistentZones(zone.persistentKey)
end

local function orePct(oreFound, oreMined)
    local found, mined = 0, 0
    for _, v in pairs(oreFound  or {}) do found = found + v end
    for _, v in pairs(oreMined  or {}) do mined = mined + v end
    if found == 0 then return nil end
    return math.min(100, math.floor(mined / found * 100))
end

-- ─── Job Queue ───────────────────────────────────────────────────────────────

local JOB_STATUS = {
    PENDING     = "PENDING",
    ASSIGNED    = "ASSIGNED",
    IN_PROGRESS = "IN_PROGRESS",
    COMPLETE    = "COMPLETE",
    FAILED      = "FAILED",
    CANCELLED   = "CANCELLED",
}

jobQueue = {}

-- Forward declaration: populated after jobQueue._hist is defined below.
-- Allows checkGhosts() and jobQueue.reassign() (defined before 'server') to
-- cancel jobs without accessing the 'server' local (which is defined much later).
local cancelJobInline

-- ─── Terminal job outcomes ───────────────────────────────────────────────────
--
-- /state deliberately carries only PENDING/ASSIGNED/IN_PROGRESS jobs. That
-- filter is correct and must stay: serialising every past job grows O(n) with
-- mining cycles and eventually stalls the event loop long enough to drop
-- consecutive heartbeats.
--
-- Its side effect was that a job which FAILED vanished from /state ENTIRELY,
-- taking the reason with it. The only remaining trace was one line in a ring
-- buffer that overwrites itself, so from outside the symptom was "no jobs
-- running" with no cause attached. Three separate incidents were read as
-- "dispatch is broken" when in fact one turtle was refusing work -- Invariant P7
-- exactly: degraded, and unable to say so.
--
-- A FIXED-SIZE ring keeps the reason without reintroducing the growth the filter
-- exists to prevent: O(1) per failure, and a payload contribution bounded by
-- RECENT_FAILURES_MAX however long the server runs.
local RECENT_FAILURES_MAX = 20

local function recordFailure(job, outcome, reason)
    if not job then return end
    -- Also stamped on the job itself. The ring ages out; a job still referenced
    -- anywhere else should not have to be correlated against it to say why it
    -- ended.
    job.failReason = reason or "unknown"
    job.failedAt   = os.epoch("utc")

    local r = state.recentFailures
    r[#r + 1] = {
        jobId      = job.id,
        jobType    = job.type,
        outcome    = outcome,
        reason     = job.failReason,
        assignedTo = job.assignedTo,
        ts         = job.failedAt,
    }
    while #r > RECENT_FAILURES_MAX do table.remove(r, 1) end
end

-- ─── Ore accounting ──────────────────────────────────────────────────────────
--
-- oreFound used to accumulate from EVERY scan report. surveyMode gates only the
-- digging, so each depth level is scanned and reported twice -- once in SURVEY,
-- once in MINE -- and `found` came out at roughly 2x reality. Every zone then
-- read as "mined about half of what it found" however well the mining had gone:
-- 44%, 31%, and a near-uniform 34-49% per ore type, for common and rare, shallow
-- and deep alike. Physical loss scatters by depth and vein size; a flat ratio is
-- arithmetic. The one trustworthy figure was 64%, from the only zone whose RESCAN
-- completed -- because RESCAN already replaced oreFound with collected +
-- still-in-the-ground, which is the formula generalised here.
--
-- Keyed by SECTOR AND DEPTH, not by sector. foundOres is reported once per depth
-- level, so a per-sector key would keep only the last level's find and undercount
-- badly; minedOres is flushed in batches of 25 within a level (ore_turtle's
-- SCAN_BATCH), so mined has to accumulate where seen must replace.
--
--   seenMax[key] -- the LARGEST scan of that depth ever reported
--   mined[key]   -- cumulative, because it arrives in batches
--   found        = max(seenMax, mined), per ore name
--
-- MAX, not `mined + seen`. The design proposed the latter, but the miner reports
-- foundOres BEFORE it mines that level (ore_turtle.lua:2071 sends scanFound, and
-- only then does `if #ores > 0 and not surveyMode` dig), so `seen` is never "what
-- is left" -- it is always the full contents at the moment of the scan. Adding
-- mined to it double counts exactly what we set out to stop: a survey-then-mine
-- level gives 100 + 100 = 200.
--
-- Because the first scan of a level always precedes any digging there, the
-- largest report is the true contents. That is right in all three cases:
--
--   survey then mine   seenMax 100, mined 100 -> 100
--   retry              finds 100 mines 40, re-scans 60 and mines 60:
--                      seenMax 100, mined 100 -> 100
--   rescan             level held 100, mined 40, rescan sees 60 still there:
--                      seenMax 100, mined 40  -> 100  (40 taken + 60 left)
--
-- Plain replacement gives 60 in the retry case; plain accumulation gives 160.
-- max() also self-corrects if mined ever exceeds any single scan.
--
-- RESCAN needs no special case any more: a rescan report is just another scan of
-- a level whose max is already known, so it changes nothing it should not.
local function scanKey(p)
    return string.format("%d,%d,%d", p.sectorX or 0, p.sectorZ or 0, p.scanY or 0)
end

-- ─── Phase ETA ───────────────────────────────────────────────────────────────
--
-- The old estimate was wrong twice, both in the same direction. Its numerator
-- used the doubled `found`, so remaining work read about double; and its rate
-- divided by elapsed since z.startTime, which spans the whole SURVEY phase where
-- mined is 0 -- averaging the mining rate against a period containing no mining.
--
--   eta = (sectorsRemainingInPhase / activeMiners) * meanSectorSeconds(phase)
--
-- PER PHASE, because a SURVEY sector is a scan and a MINE sector is a scan plus
-- digging every vein; one mean across both describes neither. Phase transitions
-- therefore start with no samples, which is correct rather than a gap.
--
-- DIVIDED BY ACTIVE MINERS, because four miners share a zone and throughput is
-- fleet-wide sectors-per-second; a per-miner mean overstates by 4x.
--
-- FLAT MEAN, not recency-weighted: each sector is a full depth column, so density
-- varies spatially rather than drifting over time, and the flat mean is the
-- unbiased estimator for how long the remaining sectors will take.
--
-- Duration runs from assignment to SECTOR_DONE and INCLUDES travel, deliberately
-- -- it is real elapsed work and it scales with the same sector count being
-- estimated.
local function recordSectorTime(zone, phase, assignedAt)
    -- A sector with no assignedAt was assigned before this shipped, or after a
    -- restart that lost the ledger. Skip it: counting it as zero would drag the
    -- mean toward an ETA that is confidently too short.
    if not assignedAt or not phase then return end
    local secs = (os.epoch("utc") - assignedAt) / 1000
    if secs <= 0 then return end
    zone.sectorTimes = zone.sectorTimes or {}
    local t = zone.sectorTimes[phase] or { n = 0, total = 0 }
    t.n, t.total = t.n + 1, t.total + secs
    zone.sectorTimes[phase] = t
end

-- Seconds to finish the current phase, or nil when we cannot say.
--
-- nil below two samples. The dashboard already handles a nil ETA, and a wrong
-- number is worse than no number -- that is the failure being fixed, and a
-- one-sample mean would be the same mistake in a smaller form.
-- ─── How long a job has left ─────────────────────────────────────────────────
--
-- MEASURED, not guessed. 153 sector completions across nine days (2026-09-16 to
-- 09-24), each timed from the miner's previous completion so travel, loader
-- placement and scanning are all inside the figure:
--
--   a mined sector   7.7 min + 36.6 min per 1000 ore   r = 0.993, n = 34
--   a survey pass    9.4 min median
--   a rescan pass    4.2 min median
--   a pass over ground already emptied   4.5 min median
--
-- The ore term is what the old estimate was missing. A sector's cost is almost
-- entirely its ore -- 27 ore a minute once digging -- and sectors differ by two
-- orders of magnitude: 5 minutes for barren ground, 192 for a rich column.
-- Averaging them together, which is what phaseEta does, was wrong by 13.5
-- minutes per sector; pricing each sector by its own ore is wrong by 3.1.
--
-- The survey is what makes this possible: by the time mining starts the server
-- already knows what each sector holds, from the scan reports it filed.
-- ONE TABLE, NOT FIFTEEN LOCALS -- AND THE REASON IS NOT FULLY ESTABLISHED.
--
-- 2026-09-28: 1.9.119 deployed and the server computer refused to compile it:
--
--   /startup.lua:5392: function at line 3839 has more than 200 local variables
--
-- The fleet sat headless for forty minutes. Recovery was a fresh install on the
-- server computer (see the runbook in docs/measurements).
--
-- WHAT IS ESTABLISHED: the error happened, and only 1.9.119's five new
-- top-level locals separated it from 1.9.118, which had run for hours.
--
-- WHAT IS NOT: that collapsing them fixed it. Lua 5.4 reports IDENTICAL counts
-- for 1.9.119 and 1.9.120 -- 139 locals and 51 upvalues in the largest function,
-- unchanged -- so by every measure available here this collapse changed nothing
-- the compiler counts. The server was also freshly reinstalled at the same time,
-- and that alone may be what fixed it. The two cannot be told apart without
-- deliberately redeploying the broken version to a working fleet.
--
-- So: keep this a table, because it costs nothing and the one hypothesis left
-- standing is that CC's Lua counts something our toolchain does not. But do not
-- treat it as a proven fix, and do not trust `luac -p` here -- it passed the
-- version that bricked the fleet.
local ETA = {}
ETA.OVERHEAD_S  = 462    -- 7.7 min: travel, loader, scan, retrieval
ETA.S_PER_ORE   = 2.196  -- 36.6 min / 1000 ore
ETA.SURVEY_S    = 564    -- 9.4 min
ETA.RESCAN_S    = 252    -- 4.2 min
ETA.EMPTY_S     = 270    -- 4.5 min, ground with nothing left in it
ETA.RETURN_S    = 840    -- 14 min, the trip home (see ETA.forJob)
-- What to assume a sector holds before the survey has scanned it. Measured over
-- the last two zones: 4,454 and 4,743 ore a sector. This is a prior on ORE and
-- nothing else -- the cost of a sector whose ore IS known is never averaged,
-- because averaging that was the 1.9.116 failure.
ETA.UNKNOWN_ORE = 4600

-- What the survey saw in one sector, summed over its depth levels.
-- PRICED FROM AN INDEX, ONCE A ZONE (2026-11-18, T2 shakeout-payload-b: 29 LOOP
-- STALLs in one bridge slice, up to 3846 ms -- one zone's forJob at 160 turtles).
-- For every pending sector the helpers below scanned every key of sectorSeen and
-- sectorMined, and an unscanned one also took meanOre, which scans them again for
-- every sector: cubic in the zone's size. ETA.forJob indexes the zone once by its
-- "x,z" (ETA.index) and the helpers read that while it runs; outside it they scan
-- as before. Same answers (tests/test_eta_index.lua).
ETA._idx = nil
function ETA.index(zone)
    local idx = { zone = zone, found = {}, mined = {}, scanned = {}, mean = nil }
    for k, seen in pairs(zone.sectorSeen or {}) do
        local xz = type(k) == "string" and k:match("^(%-?%d+,%-?%d+),")
        if xz then
            idx.scanned[xz] = true
            local t = idx.found[xz] or 0
            for _, n in pairs(seen) do t = t + (tonumber(n) or 0) end
            idx.found[xz] = t
        end
    end
    for k, mined in pairs(zone.sectorMined or {}) do
        local xz = type(k) == "string" and k:match("^(%-?%d+,%-?%d+),")
        if xz then
            local t = idx.mined[xz] or 0
            for _, n in pairs(mined) do t = t + (tonumber(n) or 0) end
            idx.mined[xz] = t
        end
    end
    return idx
end
function ETA._get(zone)
    local i = ETA._idx
    if i and i.zone == zone then return i end
    return nil
end

function ETA.foundOre(zone, x, z)
    local i = ETA._get(zone)
    if i then return i.found[string.format("%d,%d", x, z)] or 0 end
    local total = 0
    local prefix = string.format("%d,%d,", x, z)
    for k, seen in pairs(zone.sectorSeen or {}) do
        if k:sub(1, #prefix) == prefix then
            for _, n in pairs(seen) do total = total + (tonumber(n) or 0) end
        end
    end
    return total
end

-- What has already come OUT of one sector, summed over its depth levels. The
-- miners report mined ore in batches as they dig, so for the sector a miner is
-- holding right now this number grows while it works.
function ETA.minedOre(zone, x, z)
    local i = ETA._get(zone)
    if i then return i.mined[string.format("%d,%d", x, z)] or 0 end
    local total = 0
    local prefix = string.format("%d,%d,", x, z)
    for k, mined in pairs(zone.sectorMined or {}) do
        if k:sub(1, #prefix) == prefix then
            for _, n in pairs(mined) do total = total + (tonumber(n) or 0) end
        end
    end
    return total
end

-- The ore still in the ground in one sector: what the survey saw, less what has
-- been reported out. Never negative.
function ETA.oreLeft(zone, x, z)
    return math.max(0, ETA.foundOre(zone, x, z) - ETA.minedOre(zone, x, z))
end

-- Has the survey filed ANY reading for this sector yet? A sector it has not
-- reached looks identical to an empty one in sectorSeen -- both have no entry --
-- so the caller must also know whether the survey has finished.
function ETA.hasScan(zone, x, z)
    local i = ETA._get(zone)
    if i then return i.scanned[string.format("%d,%d", x, z)] == true end
    local prefix = string.format("%d,%d,", x, z)
    for k in pairs(zone.sectorSeen or {}) do
        if k:sub(1, #prefix) == prefix then return true end
    end
    return false
end

-- The mean ore that the scanned sectors of THIS zone turned out to hold, or the
-- fleet figure while no scan has landed. A prior, replaced by measurement within
-- minutes of the survey starting.
function ETA.meanOre(zone)
    local i = ETA._get(zone)
    if i and i.mean then return i.mean end
    local total, n = 0, 0
    for _, sec in ipairs(zone.allSectors or {}) do
        local ore = ETA.foundOre(zone, sec.x, sec.z)
        if ore > 0 then total, n = total + ore, n + 1 end
    end
    local mean = (n == 0) and ETA.UNKNOWN_ORE or (total / n)
    if i then i.mean = mean end
    return mean
end

-- Seconds a sector still in the queue will cost.
function ETA.queuedSecs(zone, x, z)
    -- The ore LEFT, not the ore originally found. A sector queued for re-mining
    -- has already given up nearly all of it, and charging the survey's original
    -- view is what made the estimate jump to 96 minutes with 22 left to run
    -- (job_0088, 00:02).
    local left = ETA.oreLeft(zone, x, z)
    if left > 0 then return ETA.OVERHEAD_S + left * ETA.S_PER_ORE end

    -- Nothing is known about it. While the survey is still out, that means it has
    -- not been scanned yet -- not that it is empty. Pricing those at nothing is
    -- why a 6h44m job read as 45 minutes for its first twenty (job_0088, 17:42).
    if not ETA.hasScan(zone, x, z) and (zone.surveyDone or 0) < (zone.surveyTotal or 0) then
        return ETA.OVERHEAD_S + ETA.meanOre(zone) * ETA.S_PER_ORE
    end
    return ETA.EMPTY_S
end

-- Seconds a sector ALREADY IN A MINER'S HANDS has left. Only the ore still in
-- the ground is charged, and the overhead only while nothing has been reported
-- out of it yet -- which is exactly when the miner is still travelling, placing
-- its loader and scanning.
function ETA.heldSecs(zone, x, z)
    local remaining = ETA.oreLeft(zone, x, z)
    local secs = remaining * ETA.S_PER_ORE
    if ETA.minedOre(zone, x, z) <= 0 then
        secs = secs + (ETA.foundOre(zone, x, z) > 0 and ETA.OVERHEAD_S or ETA.EMPTY_S)
    end
    return secs
end

-- Seconds until the whole job is done, or nil when there is nothing left to
-- price. Counts the work that is actually scheduled -- the survey list, the
-- mine list, the rescan list -- and the passes that always follow.
--
-- HONEST ABOUT WHAT IT ASSUMES, because an estimate that hides its assumptions
-- is worse than none:
--   * a sector the survey has not scanned yet is priced from what the sectors it
--     HAS scanned turned out to hold, falling back to the fleet figure before any
--     scan lands. This reverses the 1.9.117 choice of pricing them as empty: that
--     was honest but useless, reading 45 minutes for a job that ran 6h44m
--     (job_0088, measured) and climbing eightfold over its first twenty minutes;
--   * the re-mine pass is allowed for at the empty-pass rate, because what it
--     will find cannot be known until the rescan runs;
--   * work splits evenly across the miners on the zone, which is what the
--     dispatcher does but not what finishing times look like sector by sector.
function ETA.forJob(zone, activeMiners)
    if not zone then return nil end
    local prev = ETA._idx
    ETA._idx = ETA.index(zone)
    local ok, r = pcall(ETA._forJob, zone, activeMiners)
    ETA._idx = prev
    if not ok then error(r, 0) end
    return r
end
function ETA._forJob(zone, activeMiners)
    if not zone then return nil end
    local miners = math.max(1, activeMiners or 1)
    local queued = 0

    queued = queued + #(zone.surveySectors or {}) * ETA.SURVEY_S

    for _, sec in ipairs(zone.pending or {}) do
        queued = queued + ETA.queuedSecs(zone, sec.x, sec.z)
    end

    queued = queued + #(zone.rescanSectors or {}) * ETA.RESCAN_S

    -- The passes still to come. A zone that has not rescanned yet will rescan
    -- every sector once, and then re-mine whatever that finds.
    if not zone.postRescan and #(zone.rescanSectors or {}) == 0
       and (zone.phase == "SURVEY" or zone.phase == "MINE") then
        local all = #(zone.allSectors or {})
        queued = queued + all * ETA.RESCAN_S + all * ETA.EMPTY_S
    end

    -- THE SECTORS BEING MINED RIGHT NOW. Handing a sector to a miner pops it
    -- off pending, so the loop above cannot see it -- and on a four-sector zone
    -- with two miners that is half the remaining work, invisible. Measured over
    -- job_0086: the estimate sat frozen at 191 minutes for two and a half hours
    -- of digging, because the only thing it was watching never changed.
    local held, longest, holders = 0, 0, 0
    for _, la in pairs(zone.lastAssignments or {}) do
        -- A survey pass in hand is charged in full: its cost is the walking,
        -- and the scans that would price it are the thing it is producing.
        local secs = la.isSurvey and ETA.SURVEY_S or ETA.heldSecs(zone, la.x, la.z)
        held    = held + secs
        holders = holders + 1
        if secs > longest then longest = secs end
    end

    local total = queued + held
    if total <= 0 then return nil end

    -- Two floors, and a job can beat neither: all the work spread evenly over
    -- the miners, and the longest sector already in one miner's hands, which no
    -- other miner can take a share of.
    local secs = math.max(total / math.max(miners, holders), longest)

    -- And the trip home, which every job pays once. NOT divided between the
    -- miners: they fly back at the same time, so a second miner does not halve
    -- it. Measured from the last sector completion to JOB_COMPLETE over four
    -- jobs: 12.4, 13.9, 14.4 and 16.4 minutes. Leaving it out is what made the
    -- estimate read 11 to 16 minutes short at every one of 68 samples through
    -- job_0088 -- a flat offset, which is how a missing fixed cost shows up.
    return math.floor(secs + ETA.RETURN_S)
end

local function phaseEta(zone, activeMiners)
    local t = zone.sectorTimes and zone.sectorTimes[zone.phase]
    if not t or t.n < 2 then return nil end
    local remaining = (zone.total or 0) - (zone.done or 0)
    if remaining <= 0 then return nil end
    local miners = math.max(1, activeMiners or 1)
    return math.floor((remaining / miners) * (t.total / t.n))
end

local function recordScanReport(zone, p)
    zone.sectorSeen  = zone.sectorSeen  or {}
    zone.sectorMined = zone.sectorMined or {}
    local k = scanKey(p)

    -- Keep the LARGEST view of this depth. A later scan of a partly-mined level
    -- legitimately sees less, and the first scan always precedes any digging, so
    -- the maximum is the true contents.
    if type(p.foundOres) == "table" and next(p.foundOres) ~= nil then
        local seen = zone.sectorSeen[k] or {}
        for name, n in pairs(p.foundOres) do
            seen[name] = math.max(seen[name] or 0, n)
        end
        zone.sectorSeen[k] = seen
    end

    -- Accumulate: one depth level arrives as several batches.
    if type(p.minedOres) == "table" and next(p.minedOres) ~= nil then
        local m = zone.sectorMined[k] or {}
        for name, n in pairs(p.minedOres) do m[name] = (m[name] or 0) + n end
        zone.sectorMined[k] = m
    end

    zone.progressDirty = true   -- saveSectorProgress
    recomputeZoneOre(zone)
end


-- ─── Sector leases ───────────────────────────────────────────────────────────
--
-- Return a holder's in-flight sector to the pool and drop its claim.
--
-- Popping a sector from its list keeps it out of THAT list, but a zone has
-- three (survey, mine, rescan), and the same sector was issued from two of them
-- to two miners (job_0058). Since 1.9.110 popUnheld refuses any sector another
-- live miner holds, in every phase. This function covers the other gap,
-- RELEASE -- a holder that died took its sector out of the world with it.
--
-- jobQueue.reassign looks like it handles this by dropping the runtime zone
-- (state.miningZones[jobId] = nil) for a clean rebuild. That works for a solo
-- zone. It does NOT work for a shared one: with sharedZoneKey several jobs hold
-- ONE table by reference, so nilling one job's key removes a reference and
-- leaves the table -- and the popped sector -- exactly as it was. The zone can
-- then never reach done == total, because a sector nobody holds is also in
-- nobody's queue.
--
-- Honours the blacklist for the same reason the failure path does: a sector that
-- has already failed three times should not be handed straight back out.
local function releaseLease(jobId, minerId, reason)
    local zone = state.miningZones[jobId]
    if not (zone and minerId) then return false end
    local la = zone.lastAssignments and zone.lastAssignments[minerId]
    if not la then return false end

    zone.lastAssignments[minerId] = nil

    local sKey = la.x .. "," .. la.z
    local pz   = zone.persistentKey and state.persistentZones[zone.persistentKey]
    local fails = (pz and pz.sectorFailCount and pz.sectorFailCount[sKey]) or 0
    if fails >= 3 then
        logWarn(string.format("Lease on (%d,%d) released by %s (%s) — blacklisted, not requeued",
            la.x, la.z, minerId, reason or "?"))
        return true
    end

    -- A RESCAN sector goes back to the rescan list. In pending it was lost: the
    -- end of the rescan overwrites pending with the re-mine list.
    local listName = (la.isSurvey and zone.phase == "RESCAN") and "rescanSectors" or "pending"
    zone[listName] = zone[listName] or {}
    local list = zone[listName]
    for _, s in ipairs(list) do
        if s.x == la.x and s.z == la.z then return true end   -- already back
    end
    table.insert(list, 1, { x = la.x, z = la.z, isSurvey = la.isSurvey or false })
    logInfo(string.format("Lease on (%d,%d) released by %s (%s) — returned to %s",
        la.x, la.z, minerId, reason or "?", listName))
    return true
end

-- Detect jobs that are IN_PROGRESS/ASSIGNED but whose turtle has moved on to a
-- different job (or is idle).  These are orphaned by crash-recovery cycles where
-- the server dispatched a fresh job before the old one was properly closed.
-- A 30-second grace window avoids false positives during normal job transitions.
function jobQueue.checkGhosts()
    local nowSec = os.epoch("utc") / 1000
    for jobId, job in pairs(state.jobs) do
        if (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS)
           and job.assignedTo then
            local t = state.registry[job.assignedTo]

            -- A miner in RETRIEVING has deliberately unequipped its modem; missed
            -- heartbeats there are expected, not evidence of a failure. See
            -- CFG.COMMS_GAP_GRACE_SEC's comment for what this window must satisfy.
            -- commsGap/phaseAt are nil for every non-miner role, so this never
            -- applies to them.
            local inPlannedCommsGap = t and t.commsGap and t.phaseAt
                and (nowSec - (t.phaseAt / 1000)) < (t.commsGapGraceSec or CFG.COMMS_GAP_GRACE_SEC)

            if inPlannedCommsGap then
                job.ghostSince   = nil
                job.idleSince    = nil
                job.absentSince  = nil
            else

            -- Case 1: turtle moved on to a different job (classic ghost)
            local isGhost = t and t.online and t.jobId ~= jobId
            if isGhost then
                job.ghostSince = job.ghostSince or nowSec
                if nowSec - job.ghostSince > 30 then
                    logWarn(string.format(
                        "Ghost job %s: assigned to %s but turtle is on %s — auto-cancelling",
                        jobId, job.assignedTo, t.jobId or "nothing"))
                    -- The turtle has moved on to other work, so whatever sector
                    -- this job had out is not being mined by anyone.
                    releaseLease(jobId, job.assignedTo, "holder_ghosted")
                    cancelJobInline(jobId)
                end
            else
                job.ghostSince = nil
            end

            -- Case 2: miner reports IDLE while server still has this MINE job active.
            -- Means JOB_COMPLETE or JOB_FAILED was lost during a server crash.
            -- Miners never report IDLE while actively mining, so IDLE = job truly done.
            -- reportedStatus, not t.status: the stale-IDLE guard in
            -- registry.update strips the IDLE out of t.status while this job is
            -- active, which is exactly the condition this arm waits for. Reading
            -- t.status here meant the arm could never fire at all.
            local isIdleStuck = not isGhost
                and t and t.online
                and t.reportedStatus == proto.STATUS.IDLE
                and t.jobId == jobId
                and job.type == proto.JOB.MINE
            if isIdleStuck then
                job.idleSince = job.idleSince or nowSec
                if nowSec - job.idleSince > 60 then
                    logWarn(string.format(
                        "Idle-stuck MINE job %s: %s is IDLE but job is %s — re-queuing",
                        jobId, job.assignedTo, job.status))
                    jobQueue.fail(jobId, "idle_stuck_after_crash", true)
                end
            else
                job.idleSince = nil
            end

            -- Case 3: turtle absent from registry or offline (server restart + no reconnect).
            -- checkTimeouts() only marks turtles offline while they're in the registry;
            -- if a turtle never re-registers after a crash, its job sits IN_PROGRESS forever.
            -- Give 5 minutes grace for the turtle to reconnect before requeueing.
            local isAbsent = not isGhost and not isIdleStuck
                and (not t or not t.online)
            if isAbsent then
                job.absentSince = job.absentSince or nowSec
                -- Not while a rescue for it is in line or out (registry.rescueHolds): replay-k's four
                -- requeues at 23:38:06 took jobs from miners that booted 0.5-6 min later.
                if nowSec - job.absentSince > 300 and not registry.rescueHolds(job.assignedTo) then
                    logWarn(string.format(
                        "Absent-turtle job %s: %s not online for >5min — requeueing",
                        jobId, job.assignedTo))
                    -- BEFORE reassign, which drops this job's reference to the
                    -- zone: on a shared zone the table survives and the dead
                    -- holder's sector would stay popped forever, so the release
                    -- has to happen while we can still see the claim.
                    releaseLease(jobId, job.assignedTo, "holder_absent")
                    jobQueue.reassign(jobId, job.assignedTo, "turtle_absent")
                end
            else
                job.absentSince = nil
            end

            end
        end
    end
end

-- Returns true if the support job is actively held by a turtle.
-- Checks both the server-side job status AND the turtle registry directly —
-- after a server restart the job record may be PENDING or missing even though
-- a support turtle is online and working it (server–disk race on assign).
local function isSupportWorking(supportJobId)
    if not supportJobId then return false end
    local sj = state.jobs[supportJobId]
    if sj and (sj.status == JOB_STATUS.IN_PROGRESS or sj.status == JOB_STATUS.ASSIGNED) then
        return true
    end
    for _, t in pairs(state.registry) do
        if t.online and t.jobId == supportJobId then return true end
    end
    return false
end

-- Orphaned miner watchdog: if a MINE job is active but its support job is
-- gone/complete, the miner is underground without a chunk-loader. Recall it
-- after 2 minutes so it can surface safely rather than staying stranded.
local function checkOrphanedMiners()
    local nowSec = os.epoch("utc") / 1000
    for jobId, job in pairs(state.jobs) do
        if job.type == proto.JOB.MINE
                and (job.status == JOB_STATUS.IN_PROGRESS or job.status == JOB_STATUS.ASSIGNED) then
            -- Solo miners (v1.9.0+) carry their own chunk loader and are
            -- dispatched with no linkedJob support job at all — there is
            -- nothing for them to be "orphaned" from. Without this guard
            -- isSupportWorking(nil) is always false and every solo mine job
            -- would get recalled 2 minutes after dispatch.
            if not job.linkedJob then
                job.orphanSince = nil
            else
                local supportActive = isSupportWorking(job.linkedJob)
                if not supportActive then
                    job.orphanSince = job.orphanSince or nowSec
                    if nowSec - job.orphanSince > 120 then
                        local miner = job.assignedTo and state.registry[job.assignedTo]
                        if miner and miner.online then
                            logWarn(string.format(
                                "Orphaned miner %s (job %s): no support for 2min — recalling",
                                job.assignedTo, jobId))
                            sendTo(job.assignedTo, proto.MSG.RECALL,
                                proto.payloadRecall("support_abandoned"))
                            job.orphanSince = nowSec + 3600  -- suppress re-recall for 1h
                        end
                    end
                else
                    job.orphanSince = nil
                end
            end
        end
    end
end

function jobQueue.add(jobType, params, priority)
    local id  = newJobId()
    local now = os.epoch("utc")
    state.jobs[id] = {
        id         = id,
        type       = jobType,
        priority   = priority or 5,
        status     = JOB_STATUS.PENDING,
        assignedTo = nil,
        linkedJob  = nil,   -- support job ID paired with this worker job
        retries    = 0,
        createdAt  = now,
        updatedAt  = now,
        ackBy      = nil,
        params     = params,
        history    = {},
    }
    jobQueue._hist(id, "created", "priority=" .. (priority or 5))
    logInfo(string.format("Job queued: %s [%s] p=%d", id, jobType, priority or 5))
    saveJobs()
    return id
end

-- Job history is diagnostic and must be BOUNDED.
--
-- jobQueue.progress appends one entry per STATUS_UPDATE, and a miner working a
-- 20-sector zone sends hundreds of them. Nothing trimmed it, and jobs.dat holds
-- every ACTIVE job in full -- so the file grew for as long as the job ran.
--
-- Observed 2026-09-06 on the live server: jobs.dat.bak at 326,661 bytes, a third
-- of the 1 MB disk, while jobs.dat itself was 35 bytes. Two files plus their
-- backups had taken the server to 36 KB free, which is the condition that
-- already destroyed a save once (see the fs.move note in saveJobs).
--
-- The oldest entries are the least useful: what a job did most recently is what
-- explains where it is now. 40 covers a full sector cycle several times over.
local JOB_HISTORY_MAX = 40

function jobQueue._hist(jobId, event, detail)
    local job = state.jobs[jobId]
    if not job then return end
    local h = job.history
    h[#h + 1] = { ts = os.epoch("utc"), event = event, detail = detail or "" }
    while #h > JOB_HISTORY_MAX do table.remove(h, 1) end
end

-- Populate the forward-declared cancelJobInline now that jobQueue._hist exists.
-- Used by checkGhosts() and jobQueue.reassign() which are defined before 'server'.
cancelJobInline = function(jobId)
    local j = state.jobs[jobId]
    if not j then return end
    if j.status == JOB_STATUS.COMPLETE or j.status == JOB_STATUS.FAILED
       or j.status == JOB_STATUS.CANCELLED then return end
    if j.assignedTo then
        sendTo(j.assignedTo, proto.MSG.RECALL, proto.payloadRecall("job_cancelled"))
    end
    recordFailure(j, "CANCELLED", "cancelled inline")
    j.status     = JOB_STATUS.CANCELLED
    j.assignedTo = nil
    j.updatedAt  = os.epoch("utc")
    jobQueue._hist(jobId, "cancelled", "inline")
    state.miningZones[jobId] = nil
    if j.linkedJob then cancelJobInline(j.linkedJob) end
    saveJobs()
    logInfo("Job cancelled (inline): " .. jobId)
end

function jobQueue.assign(jobId, turtleId)
    local job    = state.jobs[jobId]
    local turtle = state.registry[turtleId]
    if not job or not turtle then return false end

    job.status     = JOB_STATUS.ASSIGNED
    job.assignedTo = turtleId
    job.updatedAt  = os.epoch("utc")
    job.ackBy      = os.epoch("utc") + (CFG.ACK_TIMEOUT * 1000)
    turtle.status  = proto.STATUS.TRAVELLING
    turtle.jobId   = jobId
    turtle.dockedSinceJob = false     -- R1: idle again only once it reports from its dock
    -- This JOB_ASSIGN supersedes any re-send held since a reboot. A stale one
    -- firing on the next heartbeat is a second copy of a job already running,
    -- answered "busy" and read as a rejection (T2 world-restart-gps-late-1x,
    -- 2026-10-27: job_0206 requeued under a miner still mining it, 2 h 49 m).
    turtle.reSendJobId = nil
    jobQueue._hist(jobId, "assigned", "to=" .. turtleId)
    saveJobs()   -- persist assignedTo so server reboot can re-link, not re-queue
    return true
end

-- The pair a job belongs to: the delivery's job, which holds the record (R1).
function jobQueue.pairOf(job)
    if not job then return nil end
    if job.pair then return job end
    local m = job.params and job.params.masterJobId and state.jobs[job.params.masterJobId]
    if m and m.pair and m.pair.support == job.id then return m end
    return nil
end

-- Both halves have accepted: tell the delivery to go. Once.
function jobQueue.pairGo(master)
    local p = master.pair
    if p.go or not (p.acked[master.id] and p.acked[p.support]) then return end
    p.go = true
    if master.assignedTo then sendTo(master.assignedTo, proto.MSG.PAIR_GO, { jobId = master.id }) end
    logInfo(string.format("Pair %s: both halves accepted -- go", master.id))
end

-- The pair is off before it moved: the delivery is told, the warehouse lets the
-- job go, and the job goes back to be paired again from docked turtles. reassign
-- cancels the support's half with it (the delivery's linkedJob).
function jobQueue.pairCancel(master, why)
    local who = master.assignedTo
    if who then sendTo(who, proto.MSG.PAIR_CANCEL, { jobId = master.id, reason = why }) end
    logWarn(string.format("Pair %s off before it moved (%s) -- back to be paired again", master.id, tostring(why)))
    master.pair = nil
    jobQueue.reassign(master.id, who, "pair: " .. tostring(why))
end

function jobQueue.acknowledge(jobId, turtleId, accepted, reason)
    local job = state.jobs[jobId]
    if not job then return end
    if accepted then
        -- TOO LATE TO TAKE IT (2026-11-23, sim w3_side_atc): job_0071's pair was off
        -- and the job back in the queue when node_32's accept of the first send came
        -- in; taken, it left the job IN_PROGRESS with nobody on it -- never sent again,
        -- never timed out, its destination blocked 3.5 h. Only the turtle the job is
        -- assigned to can accept it.
        if job.assignedTo ~= turtleId then
            logInfo(string.format("Job %s: accept from %s ignored -- it is %s's now (%s)", jobId, tostring(turtleId),
                tostring(job.assignedTo or "nobody"), tostring(job.status)))
            return
        end
        job.status    = JOB_STATUS.IN_PROGRESS
        job.updatedAt = os.epoch("utc")
        jobQueue._hist(jobId, "ack", turtleId)
        logInfo(string.format("Job %s accepted by %s", jobId, turtleId))
        local master = jobQueue.pairOf(job)
        if master then master.pair.acked[jobId] = true; jobQueue.pairGo(master) end
    else
        -- A "busy" from the turtle that has ALREADY ACCEPTED this very job is a
        -- second copy of the order arriving -- a re-send held since a
        -- re-registration that landed after the dispatch (T2 ts-10x-1.9.154,
        -- 2026-10-28) -- not a refusal. Requeueing it put the job back in the
        -- queue under a miner already running it. A turtle busy with something
        -- else has not accepted this job, and still refuses as before.
        if reason == "busy" and job.assignedTo == turtleId and job.status == JOB_STATUS.IN_PROGRESS then
            logInfo(string.format("Job %s: %s answered a second copy 'busy' -- it is already running it; kept",
                jobId, turtleId))
            return
        end
        logWarn(string.format("Job %s rejected by %s: %s", jobId, turtleId, reason or "?"))
        jobQueue.reassign(jobId, turtleId, "rejected")
    end
end

function jobQueue.progress(jobId, status, detail)
    local job = state.jobs[jobId]
    if not job then return end
    job.updatedAt = os.epoch("utc")
    jobQueue._hist(jobId, "progress", string.format("[%s] %s", status, detail or ""))
end

-- A ZONE NOBODY IS LEFT ON. Called as a MINE job ends, before its zone
-- reference is dropped. If sectors remain in any list and no other live MINE job
-- covers the zone, say so and queue one replacement -- otherwise the sectors
-- are simply never mined.
--
-- Two ways to get here with work left: the job failed holding a sector (the
-- failure path requeues it), or -- since 1.9.110 -- the job was sent
-- MINE_COMPLETE because every remaining sector was held by another miner, and
-- that holder then failed while this job was still on its way home, so the
-- failure saw this job as live and respawned nothing.
--
-- The WARN line is a gate finding (tools/gate_check.py): a zone that needed a
-- replacement did not finish on the miners it was given.
-- Miners dispatched per mine order: one turtle per this many sectors, rounded
-- UP, so a 5-sector zone gets 2 and nothing is left with no one assigned to it.
-- Mirrored in public/index.html as SECTORS_PER_MINER so the dashboard's preview
-- matches what actually gets dispatched -- change both together.
local SECTORS_PER_MINER = 3

local function respawnIfOrphaned(jobId, job, zone)
    if not (job and job.type == proto.JOB.MINE and zone and zone.persistentKey) then return end
    -- NOT WHEN THE OPERATOR SAID STOP.
    --
    -- 2026-09-22: the user asked for the fleet to be cleared so a fix could be
    -- deployed. Cancelling both jobs recalled both miners -- and the miner's own
    -- JOB_FAILED reaches jobQueue.fail before the CANCELLED status lands, so
    -- this function saw a zone with 7 sectors left and nobody on it and did
    -- exactly what it was built for. A third miner flew 1,700 blocks out and had
    -- to be cancelled and recalled in turn, costing another 25 minutes.
    --
    -- Respawning after a FAILURE is what keeps a zone from silently stopping and
    -- stays. A cancel is not a failure: it is an instruction.
    if job.cancelledByOperator then
        logInfo(string.format("Zone %s has %d sector(s) left, but %s was cancelled -- no replacement queued",
            zone.persistentKey,
            #(zone.pending or {}) + #(zone.surveySectors or {}) + #(zone.rescanSectors or {}),
            jobId))
        return
    end
    local remaining = #(zone.pending or {}) + #(zone.surveySectors or {})
                    + #(zone.rescanSectors or {})
    if remaining == 0 then return end
    -- HOW MANY MINERS THE ZONE SHOULD HAVE, not merely whether it has any.
    --
    -- 2026-09-29: job_0095 joined a four-sector zone, worked for two and a half
    -- minutes and reported itself complete. The zone carried on with ONE miner
    -- where it was dispatched two, which roughly doubles it. This function saw a
    -- miner still on the zone and returned -- it was built to stop a zone going
    -- SILENT, and a zone at half crew is not silent.
    --
    -- Counting covers every way a miner can leave early, which matters because
    -- the log never explained this one: the turtle reported complete and the
    -- server recorded no instruction telling it to. A fix that depends on
    -- knowing the trigger would not have caught it.
    local onZone = 0
    for jid2, j2 in pairs(state.jobs) do
        if jid2 ~= jobId and j2.type == proto.JOB.MINE then
            local st = j2.status
            if st == JOB_STATUS.PENDING or st == JOB_STATUS.ASSIGNED or st == JOB_STATUS.IN_PROGRESS then
                local j2zone = state.miningZones[jid2]
                local j2key  = (j2.params and j2.params.sharedZoneKey)
                            or (j2zone and j2zone.persistentKey)
                if j2key == zone.persistentKey then onZone = onZone + 1 end
            end
        end
    end

    local fleetMiners = 0
    for _, t in pairs(state.registry) do
        if t.role == proto.ROLE.MINER then fleetMiners = fleetMiners + 1 end
    end
    -- The same rule the order used, so a top-up never asks for a crew the
    -- dispatcher would not have sent in the first place.
    local wanted = math.max(1, math.min(
        math.ceil((zone.total or 1) / SECTORS_PER_MINER), math.max(fleetMiners, 1)))
    if onZone >= wanted then return end
    local p = job.params or {}
    local newId = server.submitJob(proto.JOB.MINE, {
        x1 = p.x1, z1 = p.z1, x2 = p.x2, z2 = p.z2,
        sharedZoneKey = zone.persistentKey,
    }, job.priority or 5)
    logWarn(string.format(
        "Zone %s left with %d unmined sector(s) after %s %s and %d of %d miner(s) on it",
        zone.persistentKey, remaining, jobId, string.lower(job.status or "?"),
        onZone, wanted))
    logInfo(string.format(
        "Auto-respawn: %s → zone %s (%d sectors remain, replaced %s)",
        newId, zone.persistentKey, remaining, jobId))
end

function jobQueue.complete(jobId)
    local job = state.jobs[jobId]
    if not job then return end
    if job.type == proto.JOB.RESCUE then pcall(registry.rescueEnded, jobId, false) end
    -- Recalled before it ever acknowledged, so it did no work: ASSIGNED means
    -- acknowledge() never ran. Recording that COMPLETE loses the job silently --
    -- and §7's "zero jobs end FAILED" would read it as a pass.
    if job.recalledForAck and job.status == JOB_STATUS.ASSIGNED then
        local who = job.assignedTo
        logWarn(string.format(
            "Job %s came back from an ack-timeout recall having done no work — "
            .. "re-queuing it rather than recording it complete", jobId))
        job.status         = JOB_STATUS.PENDING
        job.assignedTo     = nil
        job.ackBy          = nil
        job.recalledForAck = nil
        job.updatedAt      = os.epoch("utc")
        jobQueue._hist(jobId, "requeued", "ack-timeout recall, no work done")
        local t = state.registry[who or ""]
        if t then t.status = proto.STATUS.IDLE; t.jobId = nil end
        return
    end
    job.status    = JOB_STATUS.COMPLETE
    job.updatedAt = os.epoch("utc")
    jobQueue._hist(jobId, "complete", "")
    logInfo("Job complete: " .. jobId)

    local t = state.registry[job.assignedTo or ""]
    if t then t.status = proto.STATUS.IDLE; t.jobId = nil end

    -- Complete the linked support job too so it isn't left dangling as an active
    -- job (which would keep its destination marked busy and block re-dispatch).
    if job.linkedJob then
        local linked = state.jobs[job.linkedJob]
        if linked then
            linked.status = JOB_STATUS.COMPLETE
            -- Do NOT reset the support turtle's registry entry here.
            -- The support turtle may still be physically returning to dock.
            -- It will send its own JOB_COMPLETE message which will free it correctly.
        end
    end
    respawnIfOrphaned(jobId, job, state.miningZones[jobId])
    state.miningZones[jobId] = nil
    saveJobs()
end

-- ─── A turtle that needs hands ───────────────────────────────────────────────
--
-- A refusal for missing or wrong hardware -- a protected slot holding the wrong
-- thing, or a loader recorded as still standing in the world -- is not cured
-- by time. The turtle reports its OWN check (base.setHardwareCheck, sent while
-- it is idle at its dock), and that report is what lifts the bench: the moment
-- someone fixes it in the world, with no command and nobody having to remember.

function registry.isHardwareFault(reason)
    local r = tostring(reason or "")
    return r:find("^slot_%d+_must_") ~= nil or r:find("^loader_outstanding") ~= nil
end

function registry.benchForHardware(id, reason)
    local t = state.registry[id or ""]
    if not t then return end
    -- Loud, and once: a turtle reporting the same fault every heartbeat would
    -- otherwise bury the log in it.
    if t.needsHands ~= reason then
        logError(string.format(
            "NEEDS HANDS: %s — %s. Benched until it reports its own check passing; "
            .. "fixing it in the world is enough, no command needed.", id, tostring(reason)))
    end
    t.needsHands           = reason
    t.dispatchBlockReason  = reason
    -- Far enough out to mean "until fixed", finite so it serialises cleanly.
    t.dispatchBlockedUntil = os.epoch("utc") + 365 * 86400000
end

-- A TURTLE STUCK WAITING FOR A POSITION (2026-10-08). base.waitForPositionFix
-- reports once a minute while a turtle cannot measure its position or facing
-- (node_184, boxed in by rock after a restart, sat for hours while the server
-- only ever called it offline). Shown on the dashboard and logged once per
-- distinct report. No dispatch bench: the turtle is not idle, and it carries
-- on by itself the moment it can measure. Cleared like any needsHands, by the
-- turtle's own hardware check passing at its dock (registry.applyHardware).
function registry.flagStuck(id, detail)
    local t = state.registry[id or ""]
    if not t then return end
    if t.needsHands ~= detail then
        logError(string.format(
            "NEEDS HANDS: %s — %s. It carries on by itself once it can measure; "
            .. "going there and digging it a hole is faster.", id, tostring(detail)))
    end
    t.needsHands = detail
    -- And not offered work it cannot hear (2026-10-08 23:15-23:50: node_178,
    -- boxed in, was sent 19 jobs, every one an ACK timeout). It is recovering
    -- from a reboot, so it is held like one, until it reports DOCKED.
    registry.holdUntilDocked(id)
end

-- A placed item the turtle could not take back (recovery layer release 2):
-- "needs_hands: <kind> at x,y,z -- <reason>". Shown on the dashboard and logged
-- once per distinct report. NOT held and NOT benched: the record stays on the
-- turtle, a person goes for the item, and the turtle keeps working meanwhile.
--
-- Its own field (review #4): it shared needsHands with the hardware check, so a
-- miner's next passing check wiped it within seconds ("back in service (was:
-- needs_hands: fuel_chest ...)"), and on roles with no hardware check nothing
-- ever cleared it. Cleared by the turtle's own "ledger_ok" report.
-- A DUPLICATED TURTLE (T2 shakeout-payload-h, 2026-11-24; Head Engineer ruling). After the
-- restart burst -- server kills with no save -- two physical turtles carried id 397: one
-- id, two seq counters, transmitting in the same millisecond from 238 and 239,200,-2780.
-- The ATC held the whole arrivals chain for the pair, and two docked turtles beside N2
-- waited to the end of the run. A duplicate is two seq streams from one id BOTH advancing,
-- interleaved, DUP_SWAPS times with each within DUP_WINDOW_MS of the other; a reboot also
-- starts the seq again, but its old stream stops. Then: NEEDS HANDS (a player has to remove
-- one copy), held from work, both copies told to PARK where they are, the ATC told to drop
-- and refuse the id. Cleared only by a person (the operator's hold).
registry.DUP_SWAPS, registry.DUP_WINDOW_MS = 6, 20000
function registry.dupCheck(msg)
    local id, seq = msg.from, tonumber(msg.seq)
    local t = state.registry[id or ""]
    if not t or not seq then return end
    -- HEARD AGAIN, TOLD AGAIN (w3-duplicate-id-c, 2026-11-25; Head Engineer). A copy waiting in boot
    -- recovery read nothing and never took the one PARK. Like a lost cancel, PARK is repeated whenever
    -- the parked id is heard, at most every 30 s, until a person releases it.
    if type(t.needsHands) == "string" and t.needsHands:find("^duplicate_id") then
        state.parkResent = state.parkResent or {}
        local nowP = os.epoch("utc")
        if nowP - (state.parkResent[id] or 0) >= 30000 then
            state.parkResent[id] = nowP
            sendTo(id, proto.MSG.PARK, { reason = t.needsHands })
        end
        return
    end
    state.dupTrack = state.dupTrack or {}
    local d, now = state.dupTrack[id], os.epoch("utc")
    local pos = type(msg.payload) == "table" and type(msg.payload.position) == "table" and msg.payload.position or nil
    if not d or now - d.hiAt > 60000 then
        state.dupTrack[id] = { hi = seq, hiAt = now, hiPos = pos, swaps = 0, last = "hi",
                               streams = { { seq = seq, at = now, pos = pos } } }
        return
    end
    -- EVERY COPY'S PLACE (Head Engineer, 2026-11-24: a player removes all but one named copy, then
    -- releases). A message joins the stream whose last seq is nearest below it; a stream silent 60 s is
    -- forgotten. Only for naming the copies: the swaps below decide.
    local best
    for _, st in ipairs(d.streams) do
        if st.seq < seq and seq - st.seq <= 1000 and (not best or st.seq > best.seq) then best = st end
    end
    if best then best.seq, best.at, best.pos = seq, now, pos or best.pos
    elseif #d.streams < 8 then d.streams[#d.streams + 1] = { seq = seq, at = now, pos = pos } end
    for i = #d.streams, 1, -1 do if now - d.streams[i].at > 60000 then table.remove(d.streams, i) end end
    -- a swap: this message is from the other stream than the last one, and that other stream is live
    if seq > d.hi then
        if d.last == "lo" and now - d.loAt < registry.DUP_WINDOW_MS then d.swaps = d.swaps + 1 end
        d.hi, d.hiAt, d.hiPos, d.last = seq, now, pos or d.hiPos, "hi"
    elseif seq < d.hi - 2 and (not d.lo or seq > d.lo) then
        if d.last == "hi" and d.lo and now - d.hiAt < registry.DUP_WINDOW_MS then d.swaps = d.swaps + 1 end
        d.lo, d.loAt, d.loPos, d.last = seq, now, pos or d.loPos, "lo"
    end
    if d.swaps < registry.DUP_SWAPS or d.flagged then return end
    d.flagged = true
    local function at(p) return p and string.format("%s,%s,%s", tostring(p.x), tostring(p.y), tostring(p.z)) or "?" end
    local detail = string.format("duplicate_id: %s heard at %s and %s", id, at(d.hiPos), at(d.loPos))
    -- More copies after the first two, newest stream first.
    local named = { [at(d.hiPos)] = true, [at(d.loPos)] = true }
    table.sort(d.streams, function(a, b) return a.seq > b.seq end)
    for _, st in ipairs(d.streams) do
        local p = at(st.pos)
        if st.pos and not named[p] then named[p] = true; detail = detail .. " and " .. p end
    end
    logError(string.format("NEEDS HANDS: %s — %s. Two turtles share this id: a player has to remove one. "
        .. "Both are told to stay where they are, and the ATC drops the id.", id, detail))
    t.needsHands = detail
    registry.hold(id, detail)    -- saved: it outlasts a server restart, until RELEASE_TURTLE
    sendTo(id, proto.MSG.PARK, { reason = detail })
    state.parkResent = state.parkResent or {}
    state.parkResent[id] = os.epoch("utc")
    proto.send(state.modem, proto.CH_ATC, proto.encode(proto.MSG.ATC_BAN, "server", "atc", { id = id, reason = detail }))
end

function registry.flagNeedsHands(id, detail)
    local t = state.registry[id or ""]
    if not t then return end
    if t.ledgerNeedsHands ~= detail then
        logError(string.format("NEEDS HANDS: %s — %s. The turtle keeps its record "
            .. "and keeps working; fetch the item by hand.", id, tostring(detail)))
    end
    t.ledgerNeedsHands = detail
end

-- verdict is what the turtle's own check said: "ok", a fault reason, or nil
-- when it did not check (busy, or a role with no check).
function registry.applyHardware(id, verdict)
    local t = state.registry[id or ""]
    if not t or verdict == nil then return end
    if verdict == "ok" then
        if t.needsHands then
            logInfo(string.format("%s passed its own hardware check — back in service (was: %s)",
                id, tostring(t.needsHands)))
            t.needsHands, t.dispatchBlockedUntil, t.dispatchBlockReason = nil, nil, nil
        end
    elseif registry.isHardwareFault(verdict) then
        registry.benchForHardware(id, verdict)
    end
end

function jobQueue.fail(jobId, reason, recoverable)
    local job = state.jobs[jobId]
    if not job then return end
    -- A rescue is never requeued as a job: its rescue goes back in line, or ends in NEEDS HANDS.
    if job.type == proto.JOB.RESCUE then
        pcall(registry.rescueEnded, jobId, true, reason)
        job.status = JOB_STATUS.FAILED
        job.updatedAt = os.epoch("utc")
        local t0 = state.registry[job.assignedTo or ""]
        if t0 then t0.status = proto.STATUS.IDLE; t0.jobId = nil end
        saveJobs()
        return
    end
    job.updatedAt = os.epoch("utc")
    jobQueue._hist(jobId, "failed", reason or "unknown")

    local t = state.registry[job.assignedTo or ""]
    if t then
        t.status = proto.STATUS.IDLE; t.jobId = nil
        -- A non-recoverable refusal means the turtle itself is unfit -- an
        -- outstanding loader, a missing ender chest, a wrong slot layout --
        -- and handing it the next job changes nothing. Hold it back so the
        -- rest of the fleet gets the work, and record why for the dashboard.
        -- Time-boxed rather than permanent: the operator fixing the turtle is
        -- the normal resolution and must not need a server restart to land.
        -- Cleared outright when the turtle re-registers, since a reboot is the
        -- other way these get fixed.
        -- Ruled 2026-10-01: a HARDWARE refusal is not fixed by waiting. node_118
        -- lost its ore ender chest in the outage of 2026-09-30, was benched for
        -- 600 s per refusal, and was offered work three more times in one job --
        -- three wasted dispatches, three respawns. A hardware fault now benches
        -- until the turtle's own check passes (registry.applyHardware); every
        -- other refusal keeps the timed bench.
        if recoverable == false and registry.isHardwareFault(reason) then
            registry.benchForHardware(job.assignedTo, reason)
        elseif recoverable == false then
            t.dispatchBlockedUntil = os.epoch("utc") + (CFG.DISPATCH_BLOCK_SEC * 1000)
            t.dispatchBlockReason  = reason or "unrecoverable failure"
            logWarn(string.format(
                "%s held back from dispatch for %ds — %s",
                job.assignedTo, CFG.DISPATCH_BLOCK_SEC, t.dispatchBlockReason))
        end
    end

    -- A PAIR'S SUPPORT HALF THAT FAILS IS NEVER RETRIED ALONE (2026-11-17, sim
    -- w3_side_atc, job_0035). Its wait to be let out with its delivery gave up in a
    -- server outage; retried here, its half sat PENDING while the delivery, on its
    -- dock, asked the ATC "waiting for partner" for 4 h -- the oldest waiter, it
    -- held the whole return line. reassign calls the pair off and tells the
    -- delivery, or, once the pair has gone, simply ends the support's half.
    if job.type == proto.JOB.SUPPORT_FOLLOW and not job.cancelledByOperator
       and (jobQueue.pairOf(job) or (job.params and job.params.masterJobId)) then
        logWarn(string.format("Job %s (support half) failed: %s", jobId, tostring(reason)))
        jobQueue.reassign(jobId, job.assignedTo, "failed: " .. tostring(reason))
        return
    end

    -- A REFUSAL IS NOT THE SECTOR'S FAULT.
    --
    -- 2026-09-18, the GPS outage: node_138 refused three re-dispatches with
    -- "no_gps_fix: cannot confirm position, refusing to depart" -- correct
    -- behaviour, it will not move without a position -- and the three refusals
    -- blacklisted sector (1856,-3136), which nothing had touched. A fleet-wide
    -- outage can strike a zone's sectors off one job at a time.
    --
    -- Narrow on purpose: only reasons that mean the turtle NEVER LEFT. A failure
    -- at the sector (a loader that will not place, a column it cannot dig) is
    -- the sector's business and still counts.
    local neverDeparted = false
    do
        local r = tostring(reason or ""):lower()
        neverDeparted = r:find("no_gps_fix", 1, true) ~= nil
                     or r:find("refusing to depart", 1, true) ~= nil
    end

    -- Track sector fail count before clearing the zone.
    -- After 3 failures the sector is blacklisted in ensureMineZone.
    local zone = state.miningZones[jobId]
    if zone and zone.persistentKey and job.assignedTo and neverDeparted then
        local la = zone.lastAssignments and zone.lastAssignments[job.assignedTo]
        if la then
            logInfo(string.format(
                "Sector (%d,%d) not counted against %s: the turtle never departed (%s)",
                la.x, la.z, jobId, reason or "?"))
        end
    end
    -- An operator's cancel is not the sector's fault either: three recalls would
    -- otherwise blacklist ground nothing had failed on.
    if zone and zone.persistentKey and job.assignedTo and not neverDeparted
       and not job.cancelledByOperator then
        local la = zone.lastAssignments and zone.lastAssignments[job.assignedTo]
        if la then
            local pz   = state.persistentZones[zone.persistentKey]
            local sKey = la.x .. "," .. la.z
            if pz then
                pz.sectorFailCount = pz.sectorFailCount or {}
                pz.sectorFailCount[sKey] = (pz.sectorFailCount[sKey] or 0) + 1
                if pz.sectorFailCount[sKey] >= 3 then
                    logWarn(string.format(
                        "Sector (%d,%d) blacklisted after %d failures",
                        la.x, la.z, pz.sectorFailCount[sKey]))
                end
                savePersistentZones(zone.persistentKey)
            end
            -- Return the in-flight sector to pending so it isn't permanently lost.
            -- Only skip if the sector is blacklisted (>=3 failures on this sector).
            local failCount = (pz and pz.sectorFailCount and pz.sectorFailCount[sKey]) or 0
            if failCount < 3 then
                local alreadyPending = false
                for _, s in ipairs(zone.pending or {}) do
                    if s.x == la.x and s.z == la.z then alreadyPending = true; break end
                end
                if not alreadyPending then
                    table.insert(zone.pending, 1, { x = la.x, z = la.z, isSurvey = la.isSurvey or false })
                    logInfo(string.format("Sector (%d,%d) returned to pending after %s failure",
                        la.x, la.z, jobId))
                end
            end
        end
    end

    if job.cancelledByOperator then
        -- A CANCEL IS FINAL (2026-10-08). The turtle answers a cancel's recall
        -- with a failure, and if it calls that failure retryable the job went
        -- back in the queue and out to the next idle miner. The respawn below
        -- still runs, so it can log that no replacement is queued.
        job.status = JOB_STATUS.CANCELLED
    elseif recoverable and job.retries < CFG.MAX_JOB_RETRIES then
        job.retries    = job.retries + 1
        job.status     = JOB_STATUS.PENDING
        job.assignedTo = nil
        logWarn(string.format("Job %s retry %d/%d: %s", jobId, job.retries, CFG.MAX_JOB_RETRIES, reason or "?"))
    else
        job.status = JOB_STATUS.FAILED
        recordFailure(job, "FAILED", reason)
        logError("Job permanently failed: " .. jobId .. " (" .. (reason or "?") .. ")")
    end
    -- A delivery job that failed is let go at the warehouse (2026-11-16, sim
    -- w3_atc_partner_left). A delivery that would not go out without its support
    -- failed before it was served; the job went to another pair under the same id,
    -- and the warehouse, still serving the first, ignored the new request as a
    -- duplicate, timed the old one out ten minutes later and RECALLed the job's
    -- new holder. Told now, it drops the job, and the next ITEM_REQUEST is new.
    if job.type == proto.JOB.DELIVER then
        proto.send(state.modem, proto.CH_WAREHOUSE,
            proto.encode(proto.MSG.JOB_ABORT, "server", "warehouse", { jobId = jobId }))
    end
    -- Only cancel the partner job on permanent failure. On retry (status=PENDING)
    -- each turtle handles its own recovery: the miner sends MINE_RECALL before
    -- calling sendFailed, so the support is already returning. Cancelling here
    -- would mark the miner's job CANCELLED right before it re-registers and tries
    -- to reclaim its reSendJob — leaving it stranded at "Ready." with no work.
    if job.status == JOB_STATUS.FAILED and job.linkedJob then
        local linked = state.jobs[job.linkedJob]
        if linked
           and linked.status ~= JOB_STATUS.COMPLETE
           and linked.status ~= JOB_STATUS.CANCELLED
           and linked.status ~= JOB_STATUS.FAILED then
            cancelJobInline(job.linkedJob)
        end
    end
    -- Auto-respawn: a zone left with sectors and nobody on it gets a replacement.
    if job.status == JOB_STATUS.FAILED or job.cancelledByOperator then
        respawnIfOrphaned(jobId, job, zone)
    end
    state.miningZones[jobId] = nil
    saveJobs()
end

function jobQueue.reassign(jobId, fromId, reason)
    local job = state.jobs[jobId]
    if not job then return end
    -- A PAIR'S SUPPORT HALF IS NEVER REQUEUED ALONE (R1). Nothing pairs a lone
    -- SUPPORT_FOLLOW: side-e's job_0241 sat PENDING for good while its delivery
    -- held the dispatch hole 600 s. Before the pair moved, the whole pair is off
    -- and re-paired; once it has gone, the support's job simply ends.
    if job.type == proto.JOB.SUPPORT_FOLLOW then
        local master = jobQueue.pairOf(job)
        local t0 = state.registry[fromId or ""]
        if t0 then t0.status = proto.STATUS.IDLE; t0.jobId = nil end
        -- Or after go while the delivery is still on its dock, waiting to be let
        -- out with this support (R2): the pair is off and re-paired, or the
        -- delivery would wait for a partner that is never coming.
        local dHolder = master and state.registry[master.assignedTo or ""]
        if master and (not master.pair.go or (dHolder and registry.atDock(dHolder))) then
            jobQueue.pairCancel(master, "support " .. tostring(fromId) .. " " .. tostring(reason))
            return
        end
        if master or (job.params and job.params.masterJobId) then
            job.status    = JOB_STATUS.CANCELLED
            job.updatedAt = os.epoch("utc")
            jobQueue._hist(jobId, "cancelled", "support half, " .. tostring(reason))
            logWarn(string.format("Job %s (support half of %s) ended: %s -- not requeued alone",
                jobId, tostring(job.params and job.params.masterJobId), tostring(reason)))
            saveJobs()
            return
        end
    end
    -- A delivery's job let go before it was served: the warehouse drops it too.
    if job.type == proto.JOB.DELIVER then
        job.pair = nil
        proto.send(state.modem, proto.CH_WAREHOUSE,
            proto.encode(proto.MSG.JOB_ABORT, "server", "warehouse", { jobId = jobId }))
    end
    -- Reset the dead turtle's registry entry so it doesn't stay stuck at
    -- TRAVELLING/RETURNING and get excluded from future idle-turtle selection.
    local t = state.registry[fromId or ""]
    if t then t.status = proto.STATUS.IDLE; t.jobId = nil end
    -- Cancel the linked support job so it doesn't orphan indefinitely.
    -- Use cancelJobInline — server.cancelJob is defined after jobQueue.
    -- A SUPPORT OUT WITH ITS DELIVERY IS LEFT WITH IT (R4; 2026-11-17, sim
    -- w3_side_atc). In the outage the server took node_32 for timed out and sent
    -- its job back; the cancel RECALLed node_51, out in the tunnel with its live
    -- delivery: home alone, no slot, a 216-step retrace into the next pair. A
    -- support leaves only on its delivery's word; checkStaleSupports ends its half
    -- once the delivery is home (or gone).
    if job.linkedJob then
        local linked = state.jobs[job.linkedJob]
        if linked
           and linked.status ~= JOB_STATUS.COMPLETE
           and linked.status ~= JOB_STATUS.CANCELLED
           and linked.status ~= JOB_STATUS.FAILED then
            local sup = state.registry[linked.assignedTo or ""]
            if linked.type == proto.JOB.SUPPORT_FOLLOW and sup and sup.online and not registry.atDock(sup) then
                logInfo(string.format("Support %s (%s) is out with its delivery -- left with it, not recalled",
                    job.linkedJob, tostring(linked.assignedTo)))
            else
                cancelJobInline(job.linkedJob)
            end
        end
    end
    job.status     = JOB_STATUS.PENDING
    job.assignedTo = nil
    job.updatedAt  = os.epoch("utc")
    -- Drop the runtime zone so it shows HISTORICAL while job waits for a new turtle.
    -- ensureMineZone will rebuild cleanly from persistentZones on next dispatch.
    --
    -- EXCEPT AFTER THE FIRST MINE PASS. The store knows only doneSectors, so a
    -- rebuilt zone has no rescan and no re-mine list: job_0191 (rescanning) and
    -- job_0192 (re-mining what that rescan found) were requeued by the 10-14
    -- 20:00 reboot, resumed as "0/4 sectors remaining" and closed with the ore
    -- still there. Such a zone is kept, the dead holder's sector returned to
    -- the list it came from, and ensureMineZone reuses it.
    --
    -- AND THE FIRST MINE PASS (spec owner, 2026-10-22). The store does not know
    -- the survey is done: job_0210 was requeued by the 12:03 restart mid-way
    -- through its first sector, rebuilt as "3/3 sectors remaining", and
    -- surveyed all over again (26 min). The miner scans each level itself --
    -- the survey never hands it a dig list -- so a kept survey cannot send it
    -- to spots already dug. A zone still in its SURVEY phase is still dropped.
    local liveZone = state.miningZones[jobId]
    if liveZone and (liveZone.phase == "RESCAN" or liveZone.phase == "MINE" or liveZone.postRescan) then
        releaseLease(jobId, fromId, "reassign")
        logInfo(string.format("Job %s keeps its %s zone (%d rescan, %d to mine) for the next miner",
            jobId, liveZone.postRescan and "re-mine" or (liveZone.phase == "MINE" and "mine" or "rescan"),
            #(liveZone.rescanSectors or {}), #(liveZone.pending or {})))
        saveMiningZones()
    else
        state.miningZones[jobId] = nil
    end
    jobQueue._hist(jobId, "reassign", string.format("from=%s reason=%s", fromId, reason or "?"))
    logWarn(string.format("Job %s back to queue (from %s: %s)", jobId, fromId, reason or "?"))
    saveJobs()
end

function jobQueue.getPending()
    local pending = {}
    for _, job in pairs(state.jobs) do
        if job.status == JOB_STATUS.PENDING then
            table.insert(pending, job)
        end
    end
    table.sort(pending, function(a, b)
        if a.priority ~= b.priority then return a.priority < b.priority end
        return a.createdAt < b.createdAt
    end)
    return pending
end

-- A turtle that is reporting the job as its own has accepted it, whatever
-- happened to the JOB_ACK.
--
-- 2026-09-14, and the operator says it has happened before without ever being
-- diagnosable: job_0047 went to node_138, which received it and departed one
-- second later. Its JOB_ACK never reached the server, so 12 s later
-- checkAckTimeouts recalled it, and the job was closed having mined nothing.
-- The server had the evidence all along -- every heartbeat from that turtle
-- carried jobId = job_0047 -- and was not looking at it.
--
-- One lost message should not cost a whole job when the next message two
-- seconds later says the turtle is working on it.
function jobQueue.noteWorking(jobId, turtleId)
    if not jobId or not turtleId then return end
    local job = state.jobs[jobId]
    if not job then return end
    -- ASSIGNED with an ackBy is precisely "dispatched, not yet acknowledged".
    -- Anything else is already acked, already failed, or someone else's.
    if job.status ~= JOB_STATUS.ASSIGNED then return end
    if job.assignedTo ~= turtleId then return end
    if not job.ackBy then return end
    job.ackBy     = nil
    job.status    = JOB_STATUS.IN_PROGRESS
    job.updatedAt = os.epoch("utc")
    jobQueue._hist(jobId, "ack", turtleId .. " (implied by its own report)")
    logInfo(string.format(
        "Job %s: no JOB_ACK arrived, but %s reports it as its job — accepted on "
        .. "that evidence rather than recalling it", jobId, turtleId))
end

-- A LOST CANCEL HEALS AT THE NEXT HEARTBEAT (sim w3_side_atc on 4d2617c, 2026-11-24; Head Engineer
-- ruling). In a radio blackout the server timed out node_56 and cancelled its support job job_0042 with
-- a RECALL it never heard; after the blackout node_56 carried on with job_0042, held DH J1 N1 W1 for 3
-- minutes waiting for an old partner, and only its own 180 s timer ended it. Every heartbeat names the
-- turtle's job: one naming a job this server cancelled gets the cancel again, at most every 30 s.
function jobQueue.recallCancelled(jobId, turtleId)
    if not jobId or not turtleId then return end
    local job = state.jobs[jobId]
    if not job or job.status ~= JOB_STATUS.CANCELLED then return end
    state.cancelResent = state.cancelResent or {}
    local key, now = jobId .. "|" .. turtleId, os.epoch("utc")
    local last = state.cancelResent[key]
    if last and now - last < 30000 then return end
    state.cancelResent[key] = now
    sendTo(turtleId, proto.MSG.RECALL, proto.payloadRecall("job_cancelled"))
    if not last then
        logWarn(string.format("%s still reports %s, which was cancelled -- its cancel sent again", turtleId, jobId))
    end
end

-- ─── THE FLEET RESCUE ────────────────────────────────────────────────────────
-- The user's ruling (2026-12-01), the Head Engineer's design review. An unsaved kill strands a turtle
-- flying away from any loaded chunk: its chunky ticket does not come back and its computer never runs
-- again (T2 w1-flight-kill-crash-d; replay-k's node_269/449/461/487 and payload-i's four froze at the
-- kill's second, on y-210 lanes). Nothing inside the world can wake it but a chunk loaded around it.
-- So: a turtle of any role not heard for RESCUE_SILENT_MS -- counted from when this server could have
-- heard it (its last message, or this server's start) -- whose last place is outside the base, is
-- stranded. One rescue per chunk; at most RESCUE_MAX at once, the rest in line. An idle support is sent
-- along the turtle's OWN route (its height, its legs, towards its route's far end: the last known
-- place can be 14 blocks and a chunk stale), and holds where it meets it or where it is heard. Any
-- message from a target ends it (RESCUE_DONE, repeated until the rescuer's job ends). Its last line,
-- the rescuer's own hold timer, raises NEEDS HANDS "rescue_failed: ..." for each turtle not heard.
registry.RESCUE_SILENT_MS, registry.RESCUE_MAX = 120000, 3
registry.BASE_BOX = { 112, -2848, 207, -2769 }   -- x1, z1, x2, z2: the base's always-loaded ground
registry.RESCUE_STAND_OFFSET = 8                 -- ore_turtle's STAND_OFFSET: a miner flies to its sector's stand

function registry.rescueChunk(p) return math.floor(p.x / 16) .. "," .. math.floor(p.z / 16) end

-- Where the turtle was going: its route's far end, from its job (a miner's sector stand, a delivery's
-- destination); its last place when nothing says.
function registry.rescueRoute(id, t)
    local p = t.position
    local toX, toZ = p.x, p.z
    local yOff = 0
    for jid, job in pairs(state.jobs) do
        if job.assignedTo == id and (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS) then
            local z = state.miningZones[jid]
            local la = z and z.lastAssignments and z.lastAssignments[id]
            local dest = job.params and job.params.destination
            if not dest and job.params and job.params.masterJobId and state.jobs[job.params.masterJobId] then
                dest = (state.jobs[job.params.masterJobId].params or {}).destination
            end
            if la then toX, toZ = la.x + registry.RESCUE_STAND_OFFSET, la.z + registry.RESCUE_STAND_OFFSET
            elseif dest then toX, toZ = dest.x, dest.z end
            yOff = (job.params and job.params.travelYOffset) or 0
            break
        end
    end
    -- SKY OR TUNNEL IS THE ROLE'S (T2 w3-rescue-flight-kill-a, 2026-12-02): node_183 was last saved
    -- climbing the dispatch hole at 143,148,-2813 and killed on its lane at 211,200,-2813; chosen from
    -- that stale height, the rescue went underground and never reached its chunk. A miner flies -- at
    -- its remembered height when that is a lane, else at its travel band; a delivery or support goes
    -- underground, at the tunnel's height. A chunk is a whole column: passing through it at any
    -- safe height wakes what is in it.
    local sky = t.role == proto.ROLE.MINER
    local y = sky and ((p.y >= 150) and p.y or (200 + yOff)) or 60
    return { y = y, via = sky and "sky" or "tunnel", toX = toX, toZ = toZ,
             lastX = p.x, lastY = p.y, lastZ = p.z }
end

-- THE LAST PLACES, KEPT ON DISK (sim w3_rescue_flyer, 2026-12-01). An unsaved kill restarts this
-- server too, and it keeps its jobs across a restart but not its turtles: a turtle that never registers
-- again -- exactly the stranded one -- was unknown to it. Every 30 s the workers' last places go to
-- positions.dat; read back at start, a turtle known only from there is a rescue candidate.
function registry.savePositions(now)
    if state.positionsSavedAt and now - state.positionsSavedAt < 30000 then return end
    state.positionsSavedAt = now
    local out = {}
    for id, t in pairs(state.registry) do
        local p = t.position
        if p and p.x and (t.role == proto.ROLE.MINER or t.role == proto.ROLE.DELIVERY or t.role == proto.ROLE.SUPPORT) then
            out[id] = { x = p.x, y = p.y, z = p.z, role = t.role, t = math.max(t.lastSeen or 0, (state.heardFromAt or {})[id] or 0) }
        end
    end
    for id, k in pairs(state.lastKnown or {}) do if not out[id] then out[id] = k end end
    local f = fs.open("positions.dat", "w")
    if not f then return end
    f.write(textutils.serialise(out)); f.close()
end

function registry.loadPositions()
    state.lastKnown = {}
    if not fs.exists("positions.dat") then return end
    local f = fs.open("positions.dat", "r")
    if not f then return end
    local data = textutils.unserialise(f.readAll() or ""); f.close()
    if type(data) == "table" then state.lastKnown = data end
end

-- A STRANDED TURTLE KEEPS ITS JOB (the Head Engineer's ruling, 2026-12-02). While a rescue for it is in line
-- or out and it has not been heard, the two timers that took a silent turtle's job -- turtle_timeout and the
-- 5-min absent requeue -- leave the job with it: the turtle physically holds the job's goods (a delivery's
-- ender chest, a miner's loader and sector), and T2 replay-k's four absent requeues at 23:38:06 took jobs from
-- miners that booted 0.5-6 min later. The job is released only on a conclusion: the rescue fails
-- (rescueEnded), the turtle says it has no job (its own reports: "recovering:", idle, a ghost), or a player
-- releases it (rescueRelease).
function registry.rescueHolds(id)
    local r = id and state.rescueOf and state.rescueOf[id]
    return r ~= nil and not r.heard[id]
end

-- Every live job the turtle holds goes back to the queue (a delivered one is complete: its goods are there).
function registry.releaseHeldJobs(id, reason)
    local ids = {}
    for jid, job in pairs(state.jobs) do
        if job.assignedTo == id and job.type ~= proto.JOB.RESCUE
           and (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS) then ids[#ids + 1] = jid end
    end
    table.sort(ids)
    for _, jid in ipairs(ids) do
        if state.jobs[jid].delivered then jobQueue.complete(jid) else jobQueue.reassign(jid, id, reason) end
    end
end

-- A player releases a turtle whose rescue is still open: the rescue ends for it and its job goes back.
function registry.rescueRelease(id)
    local r = state.rescueOf and state.rescueOf[id]
    if not r or r.heard[id] then return false end
    state.rescueGivenUp = state.rescueGivenUp or {}
    state.rescueGivenUp[id] = "released"
    r.heard[id] = true
    local all = true
    for _, tid in ipairs(r.targets) do if not r.heard[tid] then all = false end end
    if all and not r.jobId then
        registry.rescueDrop(r)
    elseif all then
        r.done, r.doneSentAt = true, os.epoch("utc")
        sendTo(r.rescuer, proto.MSG.RESCUE_DONE, { jobId = r.jobId })
    end
    local t = state.registry[id]
    if t and type(t.needsHands) == "string" and t.needsHands:find("^no_support") then t.needsHands = nil end
    logWarn(string.format("%s released by a player -- its rescue ends and its job goes back to the queue", id))
    registry.releaseHeldJobs(id, "released_by_player")
    return true
end

function registry.rescueHasJob(id)
    for _, job in pairs(state.jobs) do
        if job.assignedTo == id and (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS) then return true end
    end
    return false
end

-- One rescue per chunk: the turtle joins its chunk's, or starts one in line.
function registry.rescueAdd(id, t, now)
    local p = t.position
    local key = registry.rescueChunk(p)
    local r
    for _, x in ipairs(state.rescueList) do if x.key == key then r = x; break end end
    if not r then
        r = { key = key, targets = {}, heard = {}, lastPos = {}, route = registry.rescueRoute(id, t), since = now }
        state.rescueList[#state.rescueList + 1] = r
    end
    r.targets[#r.targets + 1] = id
    r.lastPos[id] = { x = p.x, y = p.y, z = p.z }
    state.rescueOf[id] = r
    return r
end

-- A turtle that holds no chunk of its own: a delivery (its support is the pair's chunk loader). Its rescue ends
-- when it is docked, not on its first word -- woken, it cannot get home alone (sim w3_retrace_long_walk, OTHER).
function registry.rescueEscorts(id)
    local t = state.registry[id] or (state.lastKnown or {})[id]
    return t ~= nil and t.role == proto.ROLE.DELIVERY
end

function registry.inBaseBox(p)
    local B = registry.BASE_BOX
    return p.x >= B[1] and p.x <= B[3] and p.z >= B[2] and p.z <= B[4]
end

-- The support whose half of the delivery's live job is live too, and that job.
function registry.ownSupport(id)
    for jid, job in pairs(state.jobs) do
        if job.assignedTo == id and job.type == proto.JOB.DELIVER and job.linkedJob
           and (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS) then
            local sup = state.jobs[job.linkedJob]
            if sup and sup.assignedTo and (sup.status == JOB_STATUS.ASSIGNED or sup.status == JOB_STATUS.IN_PROGRESS) then
                return sup.assignedTo, jid
            end
        end
    end
end

-- The other way round: the delivery a support is out with, unless that is on its dock.
function registry.ownDelivery(id)
    for jid, job in pairs(state.jobs) do
        local did = job.assignedTo
        if did and job.type == proto.JOB.DELIVER and registry.ownSupport(did) == id then
            local t = state.registry[did]
            if not (t and registry.atDock(t)) then return did, jid end
        end
    end
end

-- THE RESCUER IS ITS NEW SUPPORT (the Head Engineer's ruling, 2026-12-02). A delivery woken alone holds still and
-- says so ("alone:", every 20 s, base.awaitPartnerAlone). Its rescuer, if one is out, and the delivery are named each
-- other's partner (RESCUE_PAIR, under the rescue's job), and come home as a pair. With none out, one goes now.
function registry.rescueAlone(id, pos)
    state.rescueList = state.rescueList or {}
    state.rescueOf = state.rescueOf or {}
    local now = os.epoch("utc")
    local t = state.registry[id]
    if t and pos then t.position = { x = pos.x, y = pos.y, z = pos.z } end
    if not (t and t.position and t.position.x) then return end
    local r = state.rescueOf[id]
    -- ITS OWN SUPPORT FIRST, when that is out there too (sim w3_rescue_tunnel, 2026-12-02: paired with the rescuer, its
    -- own support between the two met the rescuer head-on in a tunnel one wide, and neither can dig).
    local own, pairJob = registry.ownSupport(id)
    if own then
        local ot = state.registry[own]
        local op = ot and ot.position
        local k = ot and ot.position or (state.lastKnown or {})[own]
        local heard = math.max(ot and ot.lastSeen or 0, (state.heardFromAt or {})[own] or 0)
        if not ot or now - heard > registry.RESCUE_SILENT_MS then
            if k and k.x then return end        -- not heard yet: woken or rescued like any other, or its half ends
        elseif op and op.x and not registry.inBaseBox(op) then
            sendTo(id, proto.MSG.RESCUE_PAIR, { partnerId = own, jobId = pairJob })
            sendTo(own, proto.MSG.RESCUE_PAIR, { partnerId = id, jobId = pairJob })
            if t.escortSaid ~= own then
                t.escortSaid = own
                logInfo(string.format("%s alone at %d,%d,%d -- paired with its own support %s to come home (%s)",
                    id, t.position.x, t.position.y, t.position.z, own, pairJob))
            end
            registry.rescueHeard(id, true)      -- the rescue's part is over: its rescuer, if one is out, goes home
            return
        end
    end
    if r and r.jobId then
        sendTo(id, proto.MSG.RESCUE_PAIR, { partnerId = r.rescuer, jobId = r.jobId })
        sendTo(r.rescuer, proto.MSG.RESCUE_PAIR, { partnerId = id, jobId = r.jobId })
        if r.paired ~= id then
            r.paired = id
            logInfo(string.format("%s alone at %d,%d,%d -- paired with its rescuer %s to come home (%s)",
                id, t.position.x, t.position.y, t.position.z, r.rescuer, r.jobId))
        end
        return
    end
    if not r then
        r = registry.rescueAdd(id, t, now)
        logWarn(string.format("%s alone at %d,%d,%d with no partner -- a rescue is in line", id,
            t.position.x, t.position.y, t.position.z))
        registry.strandCheck(now)       -- sent now if a support is free
    end
end

-- What a support that registers is told (REGISTER_ACK): out of the base, the delivery it was with. It waits there for
-- that delivery's word before it goes (base.bootEscort): a delivery that rebooted too is brought home by it.
function registry.escortFor(id, p)
    if p.role ~= proto.ROLE.SUPPORT or type(p.position) ~= "table" or not p.position.x
       or registry.inBaseBox(p.position) then return nil end
    local did, jid = registry.ownDelivery(id)
    return did and { partnerId = did, jobId = jid } or nil
end

function registry.strandCheck(now)
    state.rescueList = state.rescueList or {}
    state.rescueOf = state.rescueOf or {}
    local B = registry.BASE_BOX
    -- Known now, or only from before this server's start (never registered since).
    local known = {}
    for id, t in pairs(state.registry) do known[id] = t end
    for id, k in pairs(state.lastKnown or {}) do
        if not state.registry[id] then
            known[id] = { id = id, role = k.role, lastSeen = k.t, position = { x = k.x, y = k.y, z = k.z } }
        end
    end
    for id, t in pairs(known) do
        local p = t.position
        -- Inside the base box only with no job: a remembered place is up to 30 s stale, and a turtle on a
        -- job has a route out of the base whatever it says (sim w3_rescue_tunnel: a pair killed at
        -- 250,60,-2728 was last saved on the leg along z -2813, inside the box). One really in the loaded
        -- base would have been heard.
        if (t.role == proto.ROLE.MINER or t.role == proto.ROLE.DELIVERY or t.role == proto.ROLE.SUPPORT)
           and not state.rescueOf[id] and p and p.x and p.z
           and (not (p.x >= B[1] and p.x <= B[3] and p.z >= B[2] and p.z <= B[4]) or registry.rescueHasJob(id))
           and not (type(t.needsHands) == "string" and t.needsHands:find("^rescue_failed"))
           and not (state.rescueGivenUp and state.rescueGivenUp[id]) then
            local heardFrom = math.max(t.lastSeen or 0, state.startedAt or 0, (state.heardFromAt or {})[id] or 0)
            if now - heardFrom > registry.RESCUE_SILENT_MS then
                local r = registry.rescueAdd(id, t, now)
                logWarn(string.format("STRANDED: %s silent %ds at %d,%d,%d (chunk %s) -- a rescue is %s",
                    id, math.floor((now - heardFrom) / 1000), p.x, p.y, p.z, r.key, r.jobId and "on its way" or "in line"))
            end
        end
    end
    -- Dispatch in line order, at most RESCUE_MAX at once.
    local active = 0
    for _, r in ipairs(state.rescueList) do if r.jobId then active = active + 1 end end
    for _, r in ipairs(state.rescueList) do
        if active >= registry.RESCUE_MAX then break end
        if not r.jobId then
            local s = registry.getIdle(proto.ROLE.SUPPORT)[1]
            if not s then
                -- NO SUPPORT IN THE FLEET AT ALL (the Head Engineer's ruling, 2026-12-02): nothing will ever come
                -- free to go, so a player is needed now. The rescue keeps its place and the job waits with it.
                local any = false
                for _, x in pairs(state.registry) do if x.role == proto.ROLE.SUPPORT then any = true; break end end
                if not any then
                    for _, q in ipairs(state.rescueList) do
                        if not q.jobId and not q.noSupportSaid then
                            q.noSupportSaid = true
                            for _, tid in ipairs(q.targets) do
                                local p = q.lastPos[tid]
                                local detail = string.format("no_support: %s silent at %d,%d,%d and the fleet has no support to send",
                                    tid, p.x, p.y, p.z)
                                if state.registry[tid] then state.registry[tid].needsHands = detail end
                                logError(string.format("NEEDS HANDS: %s — %s. Its job waits with it.", tid, detail))
                            end
                        end
                    end
                end
                break
            end
            for _, tid in ipairs(r.targets) do
                local tt = state.registry[tid]
                if tt and type(tt.needsHands) == "string" and tt.needsHands:find("^no_support") then tt.needsHands = nil end
            end
            local params = { targets = r.targets, y = r.route.y, via = r.route.via, toX = r.route.toX, toZ = r.route.toZ,
                             lastX = r.route.lastX, lastY = r.route.lastY, lastZ = r.route.lastZ, chunk = r.key }
            local jid = jobQueue.add(proto.JOB.RESCUE, params, 1)
            jobQueue.assign(jid, s.id)
            sendTo(s.id, proto.MSG.JOB_ASSIGN, proto.payloadJobAssign(jid, proto.JOB.RESCUE, params))
            r.jobId, r.rescuer = jid, s.id
            active = active + 1
            logInfo(string.format("Rescue %s -> %s for %s (by %s at y %d, towards %d,%d)", jid, s.id,
                table.concat(r.targets, ","), r.route.via, r.route.y, r.route.toX, r.route.toZ))
        end
    end
end

function registry.rescueDrop(r)
    for i, x in ipairs(state.rescueList or {}) do if x == r then table.remove(state.rescueList, i); break end end
    for _, id in ipairs(r.targets) do if state.rescueOf[id] == r then state.rescueOf[id] = nil end end
end

-- Any message from a turtle. A target heard: its rescue is dropped if still in line, or its rescuer told
-- (RESCUE_DONE) once every target is heard. A rescuer heard while its rescue is done: told again.
function registry.rescueHeard(id, home)
    local now = os.epoch("utc")
    -- Any message is hearing it (lastSeen moves only on some types).
    if id then state.heardFromAt = state.heardFromAt or {}; state.heardFromAt[id] = now end
    if id and state.rescueGivenUp then state.rescueGivenUp[id] = nil end   -- alive: a later silence counts again
    if not state.rescueList then return end
    local r = state.rescueOf and state.rescueOf[id]
    if r and not r.heard[id] then
        if not home and registry.rescueEscorts(id) then return end   -- a delivery: only docked
        r.heard[id] = true
        local all = true
        for _, tid in ipairs(r.targets) do if not r.heard[tid] then all = false end end
        if all then
            if not r.jobId then
                logInfo(string.format("%s heard again -- its rescue in line is dropped", id))
                registry.rescueDrop(r)
                return
            end
            r.done = true
            logInfo(string.format("%s heard again -- rescuer %s told it is done (%s)", id, r.rescuer, r.jobId))
            r.doneSentAt = now
            sendTo(r.rescuer, proto.MSG.RESCUE_DONE, { jobId = r.jobId })
        end
        return
    end
    for _, x in ipairs(state.rescueList) do
        if x.rescuer == id and x.done and now - (x.doneSentAt or 0) >= 10000 then
            x.doneSentAt = now
            sendTo(id, proto.MSG.RESCUE_DONE, { jobId = x.jobId })
        end
    end
end

-- The rescue's job ended: done, or failed. Its own last line ("rescue_failed") raises NEEDS HANDS for
-- each turtle never heard; any other failure puts the rescue back in line for another support.
function registry.rescueEnded(jobId, failed, reason)
    for _, r in ipairs(state.rescueList or {}) do
        if r.jobId == jobId then
            if failed and tostring(reason or ""):find("^rescue_failed") then
                for _, tid in ipairs(r.targets) do
                    -- Heard since the rescue began (a delivery not yet home): alive, not a turtle to find.
                    local alive = ((state.heardFromAt or {})[tid] or 0) >= (r.since or 0)
                    if not r.heard[tid] and not alive then
                        local p = r.lastPos[tid]
                        local detail = string.format("rescue_failed: %s not heard at %d,%d,%d", tid, p.x, p.y, p.z)
                        local t = state.registry[tid]
                        if t then t.needsHands = detail end
                        logError(string.format("NEEDS HANDS: %s — %s. Its rescuer held its chunk loaded and it never answered: "
                            .. "a player has to find it.", tid, detail))
                        -- The conclusion the job waited for: it goes back to the queue.
                        state.rescueGivenUp = state.rescueGivenUp or {}
                        state.rescueGivenUp[tid] = "rescue_failed"
                        registry.releaseHeldJobs(tid, "rescue_failed")
                    end
                end
                registry.rescueDrop(r)
            elseif failed then
                logWarn(string.format("Rescue %s ended (%s) -- back in line for another support", jobId, tostring(reason)))
                r.jobId, r.rescuer, r.done = nil, nil, nil
            else
                registry.rescueDrop(r)
            end
            return
        end
    end
end

function jobQueue.checkAckTimeouts()
    local now = os.epoch("utc")
    for _, job in pairs(state.jobs) do
        if job.status == JOB_STATUS.ASSIGNED and job.ackBy and now > job.ackBy then
            logWarn(string.format("ACK timeout: job %s from %s", job.id, job.assignedTo))
            -- Don't re-queue while the turtle may still be travelling —
            -- that would let a second pair target the same destination (destinationBusy
            -- only checks ASSIGNED/IN_PROGRESS jobs). Instead, RECALL the turtle and
            -- leave the job ASSIGNED. The turtle will return and send JOB_FAILED,
            -- which re-queues the job via the existing failure handler.
            if job.assignedTo then
                sendTo(job.assignedTo, proto.MSG.RECALL, proto.payloadRecall("ack_timeout"))
            end
            -- The comment above says the turtle will come back and send
            -- JOB_FAILED, which would re-queue this. A recalled MINER does not:
            -- it returns, docks, and sends JOB_COMPLETE, so the job was recorded
            -- COMPLETE having done nothing (job_0047, 2026-09-14). Remember the
            -- recall so jobQueue.complete can tell those apart.
            job.recalledForAck = true
            -- Stop firing this timeout repeatedly while we wait for the recall.
            job.ackBy = nil
        end
    end
end

-- ─── Mining Zone Manager ─────────────────────────────────────────────────────

local SECTOR_STEP = 32   -- geo scanner radius=16, step=32 → adjacent sectors don't overlap

local SCAN_RADIUS = 16  -- must match ore_turtle.lua SCAN_RADIUS


-- ─── Mine trip fuel estimate ─────────────────────────────────────────────────
-- CFG.MIN_DISPATCH_FUEL (500) and turtle_base's CFG.FUEL_RESERVE (500) are flat
-- constants sized for "a full warehouse run" -- a delivery turtle moving around
-- the depot. Mining distance is unbounded, so both gates happily released
-- miners onto trips costing thousands. On 1.9.7 that stranded a miner mid-air
-- at 0 fuel: with two jobs pending, the first took the best-fuelled turtle and
-- the second took whatever was next, which only had to clear 500.
--
-- Deliberately conservative -- it costs a short dispatch hold to be wrong high,
-- and a stranded turtle to be wrong low. Mirrors the geometry of the miner's
-- own fuelToReturn(): climb to travel altitude, fly out, drop to the deepest
-- scan level, and the same again coming home.
local MINE_TRAVEL_Y     = 200   -- SKY_Y in ore_turtle.lua
local MINE_DEEPEST_Y    = -68   -- deepest SCAN_LEVELS entry (-52) minus SCAN_RADIUS
local MINE_WORK_ALLOWANCE = 3000  -- in-sector navigation, loader place/retrieve, dumps

local function mineTripFuel(params)
    if not (params and params.x1 and params.z1 and params.x2 and params.z2) then
        return CFG.MIN_DISPATCH_FUEL
    end
    local hole    = W.DISPATCH_HOLE
    local travelY = MINE_TRAVEL_Y + (params.travelYOffset or 0)
    -- Farthest corner, not nearest: the miner works every sector in the zone.
    local dx = math.max(math.abs(params.x1 - hole.x), math.abs(params.x2 - hole.x))
    local dz = math.max(math.abs(params.z1 - hole.z), math.abs(params.z2 - hole.z))
    local oneWay = (dx + dz)
                 + (travelY - hole.y)          -- climb out of the depot
                 + (travelY - MINE_DEEPEST_Y)  -- drop to the deepest scan level
    local needed = math.ceil(2 * oneWay + MINE_WORK_ALLOWANCE)
    if needed < CFG.MIN_DISPATCH_FUEL then needed = CFG.MIN_DISPATCH_FUEL end
    return needed
end

-- Build a flat list of {x,z} sector centres covering the rectangle x1,z1 → x2,z2.
-- Also returns the true covered bounds (sector centres snapped to grid ± scan radius)
-- so the dashboard overlay exactly matches where the miner will work.
local function buildSectorGrid(x1, z1, x2, z2)
    local sectors = {}
    local minX = math.floor(math.min(x1, x2) / SECTOR_STEP) * SECTOR_STEP
    local maxX = math.ceil( math.max(x1, x2) / SECTOR_STEP) * SECTOR_STEP
    local minZ = math.floor(math.min(z1, z2) / SECTOR_STEP) * SECTOR_STEP
    local maxZ = math.ceil( math.max(z1, z2) / SECTOR_STEP) * SECTOR_STEP
    for sx = minX, maxX, SECTOR_STEP do
        for sz = minZ, maxZ, SECTOR_STEP do
            table.insert(sectors, { x = sx, z = sz })
        end
    end
    -- Extend by scan radius so the overlay covers the full geo-scanned area
    return sectors, minX - SCAN_RADIUS, minZ - SCAN_RADIUS, maxX + SCAN_RADIUS, maxZ + SCAN_RADIUS
end

-- Initialise a zone for a freshly dispatched MINE job (idempotent).
-- If a persistent zone with matching bounds exists, pre-populates ore data and
-- removes already-completed sectors so the miner resumes from where it left off.
local function ensureMineZone(jobId, params)
    if state.miningZones[jobId] then return end
    -- Multi-miner: secondary jobs share the zone object of the primary job.
    -- Lua tables are references; both miners pop from the same atomic queue.
    if params.sharedZoneKey then
        for _, z in pairs(state.miningZones) do
            if z.persistentKey == params.sharedZoneKey then
                state.miningZones[jobId] = z
                logInfo(string.format("Mine zone %s joined shared zone %s", jobId, params.sharedZoneKey))
                return
            end
        end
        -- First caller for this sharedZoneKey — fall through to create zone normally.
    end
    -- Targeted mine: ore-filtered sector queue from surveyed zone
    local oreFilter = params.oreFilter
    if oreFilter and type(oreFilter) == "table" and #oreFilter > 0 then
        local allS, bx1, bz1, bx2, bz2 = buildSectorGrid(params.x1, params.z1, params.x2, params.z2)
        local key = computeZoneKey(bx1, bz1, bx2, bz2)
        local pz  = state.persistentZones[key]
        if not pz or not pz.surveyed then
            logWarn(string.format(
                "ensureMineZone: targeted mine for unsurveyed zone %s — aborting", key))
            return
        end
        -- Build ore set for fast lookup
        local oreSet  = {}
        for _, name in ipairs(oreFilter) do oreSet[name] = true end
        -- Only include sectors that have the ore AND are not done AND not blacklisted
        local doneSet = {}
        for _, s in ipairs(pz.doneSectors or {}) do doneSet[s.x..","..s.z] = true end
        local targeted = {}
        for sKey, oreMap in pairs(pz.sectorOreMap or {}) do
            if not doneSet[sKey] then
                local hasOre = false
                for name in pairs(oreMap) do
                    if oreSet[name] then hasOre = true; break end
                end
                if hasOre then
                    local fc = (pz.sectorFailCount or {})[sKey] or 0
                    if fc < 3 then
                        local sx, sz = sKey:match("^(-?%d+),(-?%d+)$")
                        if sx then
                            table.insert(targeted, { x = tonumber(sx), z = tonumber(sz) })
                        end
                    end
                end
            end
        end
        -- Shuffle
        for i = #targeted, 2, -1 do
            local j = math.random(1, i)
            targeted[i], targeted[j] = targeted[j], targeted[i]
        end
        -- Patch rawBounds for old zones that predate it
        local rb = pz.rawBounds
        if not rb and pz.bounds then
            rb = { x1 = pz.bounds.x1 + SCAN_RADIUS, z1 = pz.bounds.z1 + SCAN_RADIUS,
                   x2 = pz.bounds.x2 - SCAN_RADIUS, z2 = pz.bounds.z2 - SCAN_RADIUS }
            pz.rawBounds = rb
            savePersistentZones(key)
        end
        state.miningZones[jobId] = {
            pending         = targeted,
            allSectors      = targeted,
            total           = #targeted,
            done            = 0,
            oreFound        = {},
            oreMined        = {},
            startTime       = os.epoch("utc"),
            bounds          = pz.bounds,
            rawBounds       = rb,
            persistentKey   = key,
            phase           = "MINE",
            surveyOnly      = false,
            targeted        = true,
            oreFilter       = oreFilter,
            surveySectors   = {},
            surveyDone      = 0,
            surveyTotal     = 0,
            lastAssignments = {},
            prior           = priorFrom(pz),
        }
        recomputeZoneOre(state.miningZones[jobId])
        overlaySectorProgress({ state.miningZones[jobId] })
        saveMiningZones()
        logInfo(string.format("Targeted mine zone %s: %d sector(s) with [%s] (key=%s)",
            jobId, #targeted, table.concat(oreFilter, ","), key))
        return
    end
    local allSectors, bx1, bz1, bx2, bz2 = buildSectorGrid(params.x1, params.z1, params.x2, params.z2)
    local key = computeZoneKey(bx1, bz1, bx2, bz2)
    local pz  = state.persistentZones[key]

    -- Filter out sectors that already completed in a previous run
    local sectors = allSectors
    if pz and pz.doneSectors and #pz.doneSectors > 0 then
        local doneSet = {}
        for _, s in ipairs(pz.doneSectors) do
            doneSet[s.x .. "," .. s.z] = true
        end
        local remaining = {}
        for _, s in ipairs(allSectors) do
            if not doneSet[s.x .. "," .. s.z] then table.insert(remaining, s) end
        end
        sectors = remaining
    end

    -- Skip sectors that failed 3+ times (corrupted chunk protection)
    if pz and pz.sectorFailCount then
        local healthy = {}
        for _, s in ipairs(sectors) do
            local fc = pz.sectorFailCount[s.x .. "," .. s.z] or 0
            if fc < 3 then
                table.insert(healthy, s)
            else
                logWarn(string.format(
                    "ensureMineZone: skipping blacklisted sector (%d,%d) [%d failures]",
                    s.x, s.z, fc))
            end
        end
        sectors = healthy
    end

    -- Shuffle remaining sectors
    for i = #sectors, 2, -1 do
        local j = math.random(1, i)
        sectors[i], sectors[j] = sectors[j], sectors[i]
    end

    local preDone = pz and pz.doneSectors and #pz.doneSectors or 0
    local total   = (pz and pz.total) or (#sectors + preDone)

    -- Inherit cumulative ore data from all previous runs on this zone
    local oreFound, oreMined = {}, {}
    if pz then
        for k, v in pairs(pz.oreFound or {}) do oreFound[k] = v end
        for k, v in pairs(pz.oreMined or {}) do oreMined[k] = v end
    end

    -- Survey pass only for fresh zones; resumed zones (preDone>0) go straight to mine.
    -- surveySectors is an independent copy so the mine pass still has its own order.
    local phase        = preDone > 0 and "MINE" or "SURVEY"
    local surveySectors = {}
    if phase == "SURVEY" then
        for _, s in ipairs(sectors) do table.insert(surveySectors, { x=s.x, z=s.z }) end
        for i = #surveySectors, 2, -1 do
            local j = math.random(1, i)
            surveySectors[i], surveySectors[j] = surveySectors[j], surveySectors[i]
        end
    end

    -- rawBounds = sector-grid bounds without SCAN_RADIUS padding.
    -- Stored so redeploy can pass them back without the bounds expanding each time.
    local rawBounds = { x1 = bx1 + SCAN_RADIUS, z1 = bz1 + SCAN_RADIUS,
                        x2 = bx2 - SCAN_RADIUS, z2 = bz2 - SCAN_RADIUS }

    -- allSectors (full grid, never depleted) used to build rescan lists
    local allSectorsCopy = {}
    for _, s in ipairs(allSectors) do table.insert(allSectorsCopy, { x=s.x, z=s.z }) end

    -- done starts at preDone, so the sectors behind it are already counted.
    -- Without their keys the re-mine pass counted each one again: job_0196 on
    -- 10-15 read "4/3" then "5/3", the board card's "7 of 4 after respawns".
    local doneKeys = {}
    for _, s in ipairs((pz and pz.doneSectors) or {}) do
        doneKeys["MINE:" .. s.x .. "," .. s.z] = true
    end

    state.miningZones[jobId] = {
        pending         = params.surveyOnly and {} or sectors,
        allSectors      = allSectorsCopy,
        total           = total,
        done            = preDone,
        doneKeys        = doneKeys,
        oreFound        = oreFound,
        oreMined        = oreMined,
        startTime       = os.epoch("utc"),
        bounds          = { x1=bx1, z1=bz1, x2=bx2, z2=bz2 },
        rawBounds       = rawBounds,
        persistentKey   = key,
        phase           = phase,
        surveySectors   = surveySectors,
        surveyDone      = 0,
        surveyTotal     = #surveySectors,
        surveyOnly      = params.surveyOnly == true,
        lastAssignments = {},   -- [minerId] = {x, z, isSurvey}
        -- What the store held when this zone was built, sector by sector:
        -- counted alongside this run's scans, never instead of them.
        prior           = priorFrom(pz),
    }
    recomputeZoneOre(state.miningZones[jobId])
    overlaySectorProgress({ state.miningZones[jobId] })

    -- Create persistent zone entry if this is the first dispatch to these bounds
    if not pz then
        state.persistentZones[key] = {
            key          = key,
            bounds       = { x1=bx1, z1=bz1, x2=bx2, z2=bz2 },
            rawBounds    = rawBounds,
            total        = total,
            doneSectors  = {},
            oreFound     = {},
            oreMined     = {},
            lastActivity = os.epoch("utc"),
        }
        savePersistentZones(key)
    elseif not pz.rawBounds then
        -- Backward compat: patch older on-disk zones that predate rawBounds
        pz.rawBounds = rawBounds
        savePersistentZones(key)
    end

    saveMiningZones()
    logInfo(string.format("Mine zone %s: %d/%d sectors remaining (%d,%d → %d,%d)%s",
        jobId, #sectors, total, params.x1, params.z1, params.x2, params.z2,
        preDone > 0 and string.format(" [resuming: %d already done]", preDone) or ""))
end

-- ─── Who holds which sector ─────────────────────────────────────────────────
--
-- zone.lastAssignments[miner] is the order that miner is working on. It was
-- only trustworthy from 1.9.109: before that every miner held a spare copy of
-- its first order and ran one order behind, so this record was one ahead of
-- the truth, and two miners were sent into one column (job_0058). With the
-- record honest, it is the one place that can say a sector is taken.
--
-- A hold counts only while the holder's job is live and on THIS zone: a failed
-- or finished job must not keep a sector out of reach for ever.
local function holderJobActive(zone, minerId, la)
    local jobId = la.jobId or (state.registry[minerId] and state.registry[minerId].jobId)
    local job   = jobId and state.jobs[jobId]
    if not job or (job.status ~= "ASSIGNED" and job.status ~= "IN_PROGRESS") then
        return false
    end
    return state.miningZones[jobId] == zone
end

local function sectorHolder(zone, x, z, exceptMiner)
    for id, la in pairs(zone.lastAssignments or {}) do
        if id ~= exceptMiner and la.x == x and la.z == z and holderJobActive(zone, id, la) then
            return id, la
        end
    end
    return nil
end

-- Take the first sector in `list` that no OTHER miner holds, in any phase.
-- Returns sector, false -- or nil, true when sectors remain but every one is
-- held, which is NOT the same as the list being empty: an empty list moves the
-- zone to its next phase, a blocked one must not.
local function popUnheld(list, zone, minerId)
    if not list then return nil, false end
    for i = 1, #list do
        if not sectorHolder(zone, list[i].x, list[i].z, minerId) then
            return table.remove(list, i), false
        end
    end
    return nil, #list > 0
end

-- The phase is recorded WITH the order, so the completion is counted as what
-- was handed out, not as whatever the shared zone has moved on to since.
--
-- Every hand-out is logged here, in one shape, so a gate can rebuild who held
-- what: the reply to a SECTOR_DONE used to go unlogged, and the miners' own
-- TRAVELLING lines are lost in comms gaps.
local function recordAssignment(zone, minerId, jobId, sector, isSurvey)
    local phase = zone.phase or "MINE"
    logInfo(string.format("Assigned sector (%d,%d)%s to %s [%s]",
        sector.x, sector.z, phase ~= "MINE" and (" [" .. phase .. "]") or "", minerId, jobId))
    zone.lastAssignments = zone.lastAssignments or {}
    zone.lastAssignments[minerId] = { x = sector.x, z = sector.z, isSurvey = isSurvey,
                                      phase = zone.phase or "MINE", jobId = jobId,
                                      assignedAt = os.epoch("utc") }
end

-- A miner told it is finished holds nothing any more.
local function mineComplete(zone, jobId, minerId)
    if zone and zone.lastAssignments then zone.lastAssignments[minerId] = nil end
    sendTo(minerId, proto.MSG.MINE_COMPLETE, { jobId = jobId })
end

-- Every remaining sector is held by another miner. Silence is not an option:
-- the miner gives up after ~50 s and goes home as a timeout. The holders will
-- finish those sectors, so this miner is done.
local function completeBlocked(zone, jobId, minerId)
    logInfo(string.format(
        "Zone %s: every remaining %s sector is held by another miner — MINE_COMPLETE to %s",
        jobId, zone.phase or "MINE", minerId))
    mineComplete(zone, jobId, minerId)
    saveMiningZones()
end

-- ─── Role Map ────────────────────────────────────────────────────────────────

local JOB_ROLE = {
    [proto.JOB.DELIVER]        = proto.ROLE.DELIVERY,
    [proto.JOB.BUILD]          = proto.ROLE.BUILDER,
    [proto.JOB.SUPPORT_FOLLOW] = proto.ROLE.SUPPORT,
    [proto.JOB.PATROL]         = proto.ROLE.SUPPORT,
    [proto.JOB.MINE]           = proto.ROLE.MINER,
}

-- ─── Dispatcher ──────────────────────────────────────────────────────────────
-- Every tick, try to pair each pending worker job with an idle support turtle.
-- Both must be available before either gets assigned.

local dispatcher = {}
-- Throttle dispatch-hold and stagger log spam: only print once per 60s.
local lastDispatchHoldLog = 0
local lastStaggerLog      = 0

-- Returns true if another job is already ASSIGNED or IN_PROGRESS to the same (x, z).
local function destinationBusy(dest)
    if not dest then return false end
    for _, j in pairs(state.jobs) do
        if (j.status == JOB_STATUS.ASSIGNED or j.status == JOB_STATUS.IN_PROGRESS)
           and j.params and j.params.destination
           and j.params.destination.x == dest.x
           and j.params.destination.z == dest.z then
            return true
        end
    end
    return false
end

-- ─── GPS 2: the server checks GPS itself (2026-10-22) ───────────────────────
--
-- Until now the first sign of a GPS outage was turtles failing: refusals to
-- depart, miners parked mid-field. The server never moves, so it can judge GPS
-- by asking the hosts itself. Every 15 s it pings -- "PING" on the GPS
-- channel -- and 3 s later judges the replies, which are asked for on its
-- own GPS_REPLY_CH. The hosts (CC's own GPS host program) answer {x, y, z} on the
-- reply channel, and each answer arrives with its measured distance.
--
--   * fewer than GPS_MIN_HOSTS answers: no turtle can get a fix ("no_fix");
--   * a host whose measured distance disagrees with its claimed position, by
--     more than GPS_TOLERANCE, is giving turtles a wrong position
--     ("wrong_fix"). Needs the server's own position: gps_home.dat, learned
--     once at boot by gps.locate before the loop starts (delete the file if
--     the server is ever moved). Unknown, the check only counts hosts.
--
-- Either raises state.gpsHealth.ok = false, published in /state for the
-- dashboard (W5), and dispatcher.tick sends nothing out until GPS is back.
--
-- NOT gps.locate in the loop. It pulls events unfiltered and throws away all
-- but its replies (reference-cc-yield-eats-events): the fleet's heartbeats,
-- and bridge http responses whose handles cannot be queued again. The first
-- version held and re-queued them; the sandbox showed the re-queued GPS
-- replies reaching this loop as table payloads and crashing it. The replies
-- now come in through the loop like any other message, and nothing waits.
dispatcher.GPS_PING_CH   = 65534
dispatcher.GPS_REPLY_CH  = 65000
dispatcher.GPS_MIN_HOSTS = 4
dispatcher.GPS_TOLERANCE = 1.5
dispatcher.GPS_HOME_FILE = "gps_home.dat"

function dispatcher.gpsHome()
    if dispatcher._gpsHome then return dispatcher._gpsHome end
    if fs.exists(dispatcher.GPS_HOME_FILE) then
        local f = fs.open(dispatcher.GPS_HOME_FILE, "r")
        local h = f and textutils.unserialise(f.readAll() or "")
        if f then f.close() end
        if type(h) == "table" and h.x then dispatcher._gpsHome = h end
    end
    return dispatcher._gpsHome
end

function dispatcher.setGpsHome(x, y, z)
    dispatcher._gpsHome = { x = x, y = y, z = z }
    local f = fs.open(dispatcher.GPS_HOME_FILE, "w")
    if f then f.write(textutils.serialise(dispatcher._gpsHome)); f.close() end
    logInfo(string.format("GPS check: the server stands at %d,%d,%d", x, y, z))
end

-- A reply to the server's ping, from the loop. Anything that is not
-- {x, y, z} with a distance is ignored.
function dispatcher.noteGpsReply(msg, distance)
    local w = state.gpsWindow
    if not w or type(msg) ~= "table" or type(distance) ~= "number" then return end
    local x, y, z = tonumber(msg[1]), tonumber(msg[2]), tonumber(msg[3])
    if not (x and y and z) then return end
    w.hosts[x .. "," .. y .. "," .. z] = { x = x, y = y, z = z, d = distance }
end

function dispatcher.evaluateGps()
    local w = state.gpsWindow
    if not w or w.judged then return end
    w.judged = true
    local home, n, wrong = dispatcher.gpsHome(), 0, nil
    for _, h in pairs(w.hosts) do
        n = n + 1
        if home and not wrong then
            local real = math.sqrt((h.x - home.x) ^ 2 + (h.y - home.y) ^ 2 + (h.z - home.z) ^ 2)
            if math.abs(real - h.d) > dispatcher.GPS_TOLERANCE then
                wrong = string.format("wrong_fix: the host claiming %d,%d,%d answered from %.0f blocks away, "
                    .. "but that position is %.0f blocks from the server", h.x, h.y, h.z, h.d, real)
            end
        end
    end
    local reason = wrong or (n < dispatcher.GPS_MIN_HOSTS
        and string.format("no_fix: %d of %d GPS hosts answered", n, dispatcher.GPS_MIN_HOSTS)) or nil
    local was = state.gpsHealth
    local now = os.epoch("utc")
    -- The first judgement after a restart: memory is empty, the disk says
    -- whether an outage was on when the server went down.
    local carried = not was and dispatcher.gpsOutageStart()
    if carried then was = { ok = false, since = carried } end
    state.gpsHealth = { ok = reason == nil, reason = reason, hosts = n, checkedAt = now,
        since = reason and ((was and was.ok == false and was.since) or now) or nil }
    if reason and not (was and was.ok == false) then
        logWarn("GPS CHECK FAILED: " .. reason .. " -- no job is sent out until GPS is back")
        dispatcher.gpsOutageStart(now)
    elseif reason and carried then
        logWarn(string.format("GPS check: still down after a server restart, %ds since it failed (%s) "
            .. "-- no job is sent out until GPS is back", math.floor((now - carried) / 1000), reason))
    elseif not reason and was and was.ok == false then
        logInfo(string.format("GPS check: back after %ds (%d hosts) -- dispatch resumes",
            math.floor((now - (was.since or now)) / 1000), n))
        dispatcher.gpsOutageStart(false)
    end
end

-- When the outage in progress began (os.epoch ms), kept on disk so a restart
-- does not forget it. Live 10-29..11-02: one ~91 h outage logged as seven
-- 'GPS CHECK FAILED' (six were restarts), and its one 'back after' counted
-- from the last restart. A number saves it, false clears it, nothing reads it.
-- Written only when an outage starts or ends: a few bytes, twice per outage.
dispatcher.GPS_OUTAGE_FILE = "gps_outage.dat"
function dispatcher.gpsOutageStart(set)
    local p = dispatcher.GPS_OUTAGE_FILE
    if set == false then
        if fs.exists(p) then fs.delete(p) end
    elseif set then
        local f = fs.open(p, "w")
        if f then f.write(tostring(set)); f.close() end
    elseif fs.exists(p) then
        local f = fs.open(p, "r")
        local v = f and tonumber(f.readAll() or "")
        if f then f.close() end
        return v
    end
end

-- Ping the hosts; their replies come in through the loop (noteGpsReply).
function dispatcher.pingGps()
    local m = state.modem
    if not m then return end
    if not m.isOpen(dispatcher.GPS_REPLY_CH) then m.open(dispatcher.GPS_REPLY_CH) end
    state.gpsWindow = { startedAt = os.epoch("utc"), hosts = {} }
    m.transmit(dispatcher.GPS_PING_CH, dispatcher.GPS_REPLY_CH, "PING")
end

-- Judge the replies to the last ping, then ping again.
function dispatcher.checkGps()
    dispatcher.evaluateGps()
    dispatcher.pingGps()
end

-- From the loop every 5 s. A ping every GPS_PING_EVERY_MS, judged
-- GPS_JUDGE_AFTER_MS later: an outage is seen within about 18 s. The first
-- version pinged once a minute and judged at the next ping, and in the
-- sandbox a job ordered 30 s into an outage went out before it was seen.
dispatcher.GPS_PING_EVERY_MS  = 15000
dispatcher.GPS_JUDGE_AFTER_MS = 3000
-- What the loop runs, from its 5 s timer AND from the wall-clock block: the time
-- of the last run noted, and a failure said once. The check is the gate on every
-- dispatch, and it ran only when its own timer event arrived: once that event was
-- lost, the last judgement stood for good. After the total radio blackout in the
-- side-test sim (w3_side_atc, 2026-11-14) it stood at "0 of 4 GPS hosts answered"
-- for the rest of the run, and no job went out again (213 "Dispatch hold" lines)
-- while the hosts answered turtles as before. Every other periodic task already
-- had this fallback; this one did not. And a tick that threw was thrown away.
function dispatcher.gpsTickSafe()
    state.lastGpsWC = os.epoch("utc")
    local ok, err = pcall(dispatcher.gpsTick)
    if not ok and tostring(err) ~= dispatcher._gpsTickErr then
        logError("GPS check tick failed: " .. tostring(err))
    end
    dispatcher._gpsTickErr = (not ok) and tostring(err) or nil
end

function dispatcher.gpsTick()
    local now = os.epoch("utc")
    local w = state.gpsWindow
    if w and not w.judged and now - w.startedAt >= dispatcher.GPS_JUDGE_AFTER_MS then
        dispatcher.evaluateGps()
    end
    if not w or (w.judged and now - w.startedAt >= dispatcher.GPS_PING_EVERY_MS) then
        dispatcher.pingGps()
    end
end

-- What the loop decodes. A modem message may carry a table, not text -- a GPS
-- reply is one -- and textutils.unserialise on a table throws, which took the
-- whole loop down in the sandbox. Text is unserialised, a table used as is,
-- anything else is nothing.
function dispatcher.parseRadio(payload)
    if type(payload) == "table" then return payload end
    if type(payload) ~= "string" then return nil end
    local ok, v = pcall(textutils.unserialise, payload)
    return ok and v or nil
end

function dispatcher.tick()
    local pending = jobQueue.getPending()
    if #pending == 0 then return end

    -- GPS 2: nothing goes out on a GPS the server itself cannot trust.
    if state.gpsHealth and state.gpsHealth.ok == false then
        local now = os.epoch("utc")
        if (now - lastDispatchHoldLog) >= 60000 then
            logWarn("Dispatch hold: GPS check failing (" .. tostring(state.gpsHealth.reason) .. ")")
            lastDispatchHoldLog = now
        end
        return
    end

    -- Filter out support jobs (they are created internally, not dispatched here)
    local workerJobs = {}
    for _, job in ipairs(pending) do
        if job.type ~= proto.JOB.SUPPORT_FOLLOW and job.type ~= proto.JOB.PATROL then
            table.insert(workerJobs, job)
        end
    end

    -- Multi-turtle stagger: only dispatch one new pair per DISPATCH_STAGGER window.
    -- This prevents two pairs from colliding at the single-block dispatch hole.
    local now = os.epoch("utc")
    -- After a restart nothing goes out for a while, whatever its type (job restore).
    if now < (state.dispatchHoldUntil or 0) then return end
    -- THE STAGGER IS PER JOB TYPE (2026-11-18, T2 shakeout-payload-b and 24h-b: no
    -- DELIVER went out until 63 min into the fault clock, before any fault). The
    -- feeder queued 51 MINE jobs just before the orders and one job went out per
    -- DISPATCH_STAGGER, oldest first, whatever its type: 51 miners one a minute, the
    -- deliveries behind them. Now a delivery waits DISPATCH_STAGGER after the last
    -- delivery, a mine job after the last mine job; the ATC orders the base.
    state.lastDispatchByType = state.lastDispatchByType or {}
    local staggered = nil

    for _, job in ipairs(workerJobs) do
        local isMine = job.type == proto.JOB.MINE
        local sinceType = now - (state.lastDispatchByType[job.type] or 0)
        local stagger = (isMine and CFG.MINE_STAGGER or CFG.DISPATCH_STAGGER) * 1000

        -- Delivery: skip if destination already has an active job
        if sinceType < stagger then
            staggered = staggered or { job = job, wait = math.ceil((stagger - sinceType) / 1000) }
        elseif not isMine and job.params and destinationBusy(job.params.destination) then
            logInfo(string.format("Skip %s — destination already has an active delivery", job.id))
            -- continue to next pending job
        else

        local role     = JOB_ROLE[job.type]
        local workers  = registry.getIdle(role)
        local supports = registry.getIdle(proto.ROLE.SUPPORT)

        -- Distance-aware fuel gate for MINE jobs. registry.getIdle sorts by
        -- fuel descending, so if the best-fuelled miner cannot afford this
        -- zone's round trip, none can: hold the job instead of dispatching a
        -- turtle that will either self-recall on fuel the moment it clears the
        -- dock or strand in the air on the way home.
        if isMine and #workers > 0 then
            local need = mineTripFuel(job.params)
            if (workers[1].fuel or 0) < need then
                if (now - lastDispatchHoldLog) >= 60000 then
                    logWarn(string.format(
                        "Dispatch hold: %s needs ~%d fuel for this zone; best idle miner has %d",
                        job.id, need, workers[1].fuel or 0))
                    lastDispatchHoldLog = now
                end
                -- Refuelling is NOT done here. 1.9.10 sent FORCE_REFUEL from this
                -- branch, which was both the wrong place and the wrong condition:
                -- it only fired when the BEST idle miner was short, so the common
                -- case -- one healthy miner plus several starved ones -- never
                -- refuelled the starved ones at all. registry.autoRefuelIdle()
                -- owns it instead, keyed on each turtle's own fuel level.
                workers = {}   -- falls through to the existing hold path below
            end
        end

        -- MINE jobs are solo since v1.9.0: the miner carries its own chunk
        -- loader, so dispatch never needs an idle SUPPORT turtle for one.
        -- DELIVER keeps the pair system unchanged — a delivery turtle moves
        -- continuously to its destination, so a stationary loader cannot
        -- cover it.
        if #workers > 0 and (isMine or #supports > 0) then
            local worker  = workers[1]
            local support = (not isMine) and supports[1] or nil

            -- For MINE jobs: initialise the sector grid before dispatch
            if isMine then
                ensureMineZone(job.id, job.params)
            end

            -- Build worker params (copy job params + inject partnerId)
            local workerParams = {}
            for k, v in pairs(job.params) do workerParams[k] = v end
            if not isMine then workerParams.partnerId = support.id end

            -- Assign a vertical altitude slot to this mine pair so concurrent
            -- pairs don't fly at the same height and physically collide.
            -- Slot 0 → SURVEY_TRAVEL_Y=175, FOLLOW_Y=180, SKY_Y=200 (defaults).
            -- Slot 1 → +10 on each; slot 2 → +20, etc.
            -- Each slot is 10 blocks apart (5-block miner/support gap + 5 clearance).
            if isMine then
                local usedSlots = {}
                for _, j2 in pairs(state.jobs) do
                    if j2.id ~= job.id and j2.type == proto.JOB.MINE
                       and (j2.status == JOB_STATUS.ASSIGNED or j2.status == JOB_STATUS.IN_PROGRESS)
                       and j2.params then
                        usedSlots[(j2.params.travelYOffset or 0) / 10] = true
                    end
                end
                local mineSlot = 0
                while usedSlots[mineSlot] do mineSlot = mineSlot + 1 end
                workerParams.travelYOffset = mineSlot * 10
            end

            -- Create the paired support job (DELIVER only — see comment above)
            local supportJobId = nil
            if not isMine then
                local supportParams = {
                    partnerId      = worker.id,
                    masterJobId    = job.id,
                    fuelManage     = false,
                    -- A COPY: sharing the worker's table put one table in two
                    -- jobs, and CC refuses to serialise that -- every delivery
                    -- made saveJobs fail (2026-10-16 02:53).
                    destination    = job.params.destination and {
                        x = job.params.destination.x, y = job.params.destination.y,
                        z = job.params.destination.z } or nil,
                    travelYOffset  = workerParams.travelYOffset or 0,
                }
                supportJobId = jobQueue.add(proto.JOB.SUPPORT_FOLLOW, supportParams, job.priority)

                -- Link the two jobs
                job.linkedJob = supportJobId
                -- R1: the pair moves only once both have accepted (PAIR_GO).
                job.pair = { support = supportJobId, acked = {} }
                -- NOTE: support job intentionally has no linkedJob — prevents cancelJob() back-cycle

                -- Assign support
                jobQueue.assign(supportJobId, support.id)
                sendTo(support.id, proto.MSG.JOB_ASSIGN,
                    proto.payloadJobAssign(supportJobId, proto.JOB.SUPPORT_FOLLOW, supportParams))
            end

            -- Assign worker
            jobQueue.assign(job.id, worker.id)
            sendTo(worker.id, proto.MSG.JOB_ASSIGN,
                proto.payloadJobAssign(job.id, job.type, workerParams))

            if isMine then
                logInfo(string.format("Dispatched %s [%s] -> %s (solo)", job.id, job.type, worker.id))
            else
                logInfo(string.format("Dispatched %s [%s] -> %s  support %s -> %s",
                    job.id, job.type, worker.id, supportJobId, support.id))
            end

            state.lastDispatchTime = os.epoch("utc")
            state.lastDispatchByType[job.type] = state.lastDispatchTime
            return
        else
            if (now - lastDispatchHoldLog) >= 60000 then
                if isMine then
                    logInfo(string.format("Dispatch hold: %s needs %s (idle=%d fuel≥%d)",
                        job.id, JOB_ROLE[job.type] or "?", #workers, CFG.MIN_DISPATCH_FUEL))
                else
                    logInfo(string.format("Dispatch hold: %s needs %s (idle=%d fuel≥%d) + SUPPORT (idle=%d)",
                        job.id, JOB_ROLE[job.type] or "?", #workers, CFG.MIN_DISPATCH_FUEL, #supports))
                end
                lastDispatchHoldLog = now
            end
        end

        end -- destination-busy / mine else
    end
    if staggered and (now - lastStaggerLog) >= 60000 then
        logInfo(string.format("Dispatch stagger: next %s in %ds", tostring(staggered.job.type), staggered.wait))
        lastStaggerLog = now
    end
end

-- ─── Message Handlers ────────────────────────────────────────────────────────

local handlers = {}

handlers[proto.MSG.REGISTER] = function(msg)
    local p    = msg.payload
    local dock, reSendJob, reSendSector = registry.register(msg.from, p.role, p.fuel, p.fuelMax, p.position, p.midJob, p.awaitingSector, p.privateChannel)
    registry.applyHardware(msg.from, p.hardware)
    -- Its last update failed and it is running old code. Said at every
    -- REGISTER until an update succeeds (the updater then deletes the file).
    if type(p.updateFailed) == "string" then
        logError(string.format("UPDATE FAILED on %s, still on its old code: %s",
            msg.from, (p.updateFailed:gsub("%s+$", ""):gsub("\n", " | "))))
        -- Not offered the catch-up again on this registration: it would reboot
        -- into the same failure and come straight back. The next deploy, or a
        -- registration whose update did not fail, offers it again.
        local ft = state.registry[msg.from]
        if ft then ft.updateOffered = true end
    end
    -- REGISTER_ACK FIRST — turtle must receive dock assignment before any job.
    sendTo(msg.from, proto.MSG.REGISTER_ACK, {
        ok       = true,
        serverTs = os.epoch("utc"),
        dock     = dock,
        escort   = registry.escortFor(msg.from, p),
    })
    -- A dock move left it on the cell it just lost (registry.register). Sent
    -- after the ACK, so it reboots knowing its new dock and homeAfterBoot drives
    -- it there now. REBOOT is a control message: a re-registering turtle routes
    -- it to the control loop, which reboots at once (turtle_base.lua). Once:
    -- the next REGISTER finds the new dock and moves nothing.
    if state.registry[msg.from] and state.registry[msg.from].rebootForDock then
        state.registry[msg.from].rebootForDock = nil
        -- The first REBOOT counts against the bound; if it is lost,
        -- registry.checkVacating sends it again from the heartbeats.
        local v = registry._vacating[msg.from]
        if v then v.sent = v.sent + 1; v.lastAt = os.epoch("utc") end
        sendTo(msg.from, proto.MSG.REBOOT, {})
        logInfo(string.format("Rebooting %s so it drives to its new dock now (it stands on the one it was moved from)", msg.from))
    end
    -- A rebooted turtle's job is re-sent on its FIRST HEARTBEAT, not here.
    -- Sent straight after REGISTER_ACK, it reached a turtle still inside
    -- base.init -- homing, a GPS fix -- where every yield is filtered and an
    -- arriving message is destroyed: node_178, node_179 and node_177 each sat
    -- "Ready." 8 minutes until the idle-stuck check requeued (10-14/15). A
    -- heartbeat comes only from base.run's control loop, which keeps what it
    -- is sent. registry.reSendOnHeartbeat sends it.
    if reSendJob then
        local rt = state.registry[msg.from]
        if rt then rt.reSendJobId = reSendJob.id end
        logInfo(string.format("Re-send of %s to %s held for its first heartbeat", reSendJob.id, msg.from))
    end
    -- Replay last SECTOR_ASSIGN to a mid-job miner so it doesn't time out waiting.
    if reSendSector then
        sendTo(msg.from, proto.MSG.SECTOR_ASSIGN,
            proto.payloadSectorAssign(reSendSector.jobId,
                reSendSector.x, reSendSector.z, nil, reSendSector.isSurvey))
        logInfo(string.format("Re-sent SECTOR_ASSIGN (%d,%d) to %s after crash re-link",
            reSendSector.x, reSendSector.z, msg.from))
    end
    pcall(dispatcher.tick)
end

handlers[proto.MSG.HEARTBEAT] = function(msg)
    local p = msg.payload
    local known = state.registry[msg.from] ~= nil
    if known then
        registry.update(msg.from, p.status, p.fuel, p.position, p.jobId, p.version)
        -- Every heartbeat carries the turtle's current jobId. That is the
        -- evidence that makes a lost JOB_ACK survivable.
        jobQueue.noteWorking(p.jobId, msg.from)
        jobQueue.recallCancelled(p.jobId, msg.from)
        -- ACK only known turtles so their missed counter resets and they never re-register spuriously
        sendTo(msg.from, proto.MSG.HEARTBEAT_ACK, { ts = os.epoch("utc") })
        registry.reSendOnHeartbeat(msg.from, p.status)
        registry.checkVacating(msg.from)
        local t = state.registry[msg.from]
        -- Solo-miner telemetry. nil for every other role, so this is a no-op for them.
        if t then
            if p.phase then
                if t.phase ~= p.phase then t.phaseAt = os.epoch("utc") end
                t.phase = p.phase
                -- Terminal phase: docked and idle again, so the last chunk it
                -- worked is stale from here on. Mirrors the same check in
                -- handleMinePhase() for the MINE_PHASE-message delivery path.
                if p.phase == proto.PHASE.DOCKED then
                    t.chunk = nil
                    t.homeAfterReboot = nil   -- home: its IDLE means idle again
                end
            end
            if p.chunk    then t.chunk    = p.chunk    end
            if p.commsGap ~= nil then t.commsGap = p.commsGap end
            registry.applyHardware(msg.from, p.hardware)
            -- Receiving a heartbeat at all is proof the planned comms gap is
            -- over: during a real one the miner's modem is physically off, so
            -- nothing can arrive. Without this, commsGap stays set from the
            -- RETRIEVING report until the NEXT MINE_PHASE — and on the homeward
            -- path that is the whole flight, with no phase report in between,
            -- so the dashboard showed a healthy heartbeating miner as "Stuck
            -- in loader swap" until it docked.
            t.commsGap = false
        end
        -- Deliver any staged update now that the turtle is idle
        if t and t.pendingUpdate and t.status == proto.STATUS.IDLE then
            local ref = type(t.pendingUpdate) == "string" and t.pendingUpdate or nil
            t.pendingUpdate = nil
            t.updateSentAt  = os.epoch("utc")
            sendTo(msg.from, proto.MSG.UPDATE_ALL, { ref = ref })
            logInfo("UPDATE_ALL: delivered to " .. msg.from .. " (now idle)")
        end
    else
        -- Unknown sender (server restarted) — no ACK means its missed counter
        -- runs up and turtle_base re-registers on its own.
        --
        -- Throttled per sender. A node that never re-registers -- android_01 in
        -- practice, which heartbeats but does not run turtle_base's
        -- re-registration path -- logged one WARN per heartbeat and filled the
        -- 500-line ring buffer. Observed live: ~80 of the last 100 lines were
        -- this one message, which pushed every dispatch, fuel and failure line
        -- out of the /state log window and left both the dashboard and any
        -- diagnosis blind exactly when miners were misbehaving.
        local nowMs = os.epoch("utc")
        local last  = _unknownHeartbeatLogged[msg.from] or 0
        if (nowMs - last) >= UNKNOWN_HEARTBEAT_LOG_INTERVAL_MS then
            _unknownHeartbeatLogged[msg.from] = nowMs
            logWarn(string.format(
                "Heartbeat from unknown node: %s (not registered; further warnings suppressed for %ds)",
                msg.from, UNKNOWN_HEARTBEAT_LOG_INTERVAL_MS / 1000))
        end
    end
end

handlers[proto.MSG.JOB_ACK] = function(msg)
    local p = msg.payload
    jobQueue.acknowledge(p.jobId, msg.from, p.accepted, p.reason)
end

handlers[proto.MSG.STATUS_UPDATE] = function(msg)
    local p = msg.payload
    registry.update(msg.from, p.status, nil, p.position, p.jobId)
    if type(p.detail) == "string" and p.detail:find("^stuck_no_fix") then
        registry.flagStuck(msg.from, p.detail)
    end
    -- A recall answered mid-flight (1.9.129). Details otherwise live only in
    -- the job's history; this one is the evidence the fix works, so it goes
    -- to the log where the watcher can read it.
    if type(p.detail) == "string" and p.detail:find("^recalled in flight") then
        logInfo(string.format("%s %s [%s]", msg.from, p.detail, tostring(p.jobId)))
    end
    -- ONE RECOVERY MESSAGE, EVERY ROLE (recovery layer release 3; ruled
    -- 2026-10-08). base.homeAfterBoot sends it from the one place every role
    -- passes after a field reboot; it replaces the two miner-only triggers (a
    -- RETRIEVING "boot recovery" phase report, and "rebooted_outside_base").
    -- "docked" from any return home ends it, as a miner's DOCKED phase does.
    -- "^recovering:" with the colon: ore_turtle's own "recovering abandoned
    -- loader at ..." is sent by a DOCKED miner that stays put, and once read as
    -- this message it held node_181 for good (1.9.142, 21:40).
    if type(p.detail) == "string" and p.detail:find("^recovering:") then
        registry.beginRecovery(msg.from)
    elseif type(p.detail) == "string" and p.detail:find("^alone: at") then
        -- A delivery woken alone, holding still for a partner (base.awaitPartnerAlone): its rescuer is named.
        local ax, ay, az = p.detail:match("^alone: at (%-?%d+),(%-?%d+),(%-?%d+)")
        pcall(registry.rescueAlone, msg.from, ax and { x = tonumber(ax), y = tonumber(ay), z = tonumber(az) } or nil)
    elseif type(p.detail) == "string" and p.detail:find("^with: ") then
        -- A support booted out of the base, waiting for its delivery's word: that home, or its half over, it goes home.
        if not registry.ownDelivery(msg.from) then sendTo(msg.from, proto.MSG.RESCUE_DONE, {}) end
    elseif type(p.detail) == "string" and p.detail:find("^docked") then
        if state.registry[msg.from] then state.registry[msg.from].escortSaid = nil end
        pcall(registry.rescueHeard, msg.from, true)    -- a delivery's rescue ends docked, not on its first word
        registry.endRecovery(msg.from)
        -- Home and docked: it measured, so a "facing unknown" stuck flag is over.
        -- Only a passing HARDWARE check cleared it before, and only miners run one:
        -- delivery and support turtles kept NEEDS HANDS for good (146 of 150 in
        -- passing 150-turtle ATC sims, 2026-11-12). A hardware fault stays.
        if state.registry[msg.from] and type(state.registry[msg.from].needsHands) == "string"
           and state.registry[msg.from].needsHands:find("^stuck_no_fix") then
            logInfo(string.format("%s docked -- %s cleared", msg.from, state.registry[msg.from].needsHands))
            state.registry[msg.from].needsHands = nil
        end
    elseif type(p.detail) == "string" and p.detail:find("^measured:") then
        -- It measured where it said it could not: the stuck flag is over whether or
        -- not it docks next. node_227 measured after a world restart and went
        -- straight to work; /state kept NEEDS HANDS 75 minutes (T2 shakeout-side-a,
        -- 2026-11-14). A hardware fault stays, as on docking.
        local t = state.registry[msg.from]
        if t and type(t.needsHands) == "string" and t.needsHands:find("^stuck_no_fix") then
            logInfo(string.format("%s %s -- %s cleared", msg.from, p.detail, t.needsHands))
            t.needsHands = nil
        end
    end
    -- A ledger recovery that could not finish (recovery layer release 2).
    if type(p.detail) == "string" and p.detail:find("^needs_hands") then
        registry.flagNeedsHands(msg.from, p.detail)
    end
    if type(p.detail) == "string" and p.detail:find("^ledger_ok") then
        local t = state.registry[msg.from]
        if t and t.ledgerNeedsHands then
            logInfo(string.format("%s recovered what it had left out -- %s cleared",
                msg.from, t.ledgerNeedsHands))
            t.ledgerNeedsHands = nil
        end
    end
    jobQueue.noteWorking(p.jobId, msg.from)
    jobQueue.progress(p.jobId, p.status, p.detail)
end

-- Entries retained per node. The whole buffer stays here for live diagnosis;
-- only TURTLE_LOG_PUSH_WINDOW of it is shipped to the bridge. See the comment
-- in buildBridgePayload for why the shipped size is load-bearing.
local TURTLE_LOG_BUFFER = 60

-- Entries per node actually shipped in the bridge payload. Ten is what a
-- dashboard pane shows; the other fifty were paying full serialisation cost on
-- every push to display nothing.
local TURTLE_LOG_PUSH_WINDOW = 10

-- How many unacknowledged entries one source may put in a single push.
--
-- The cap is the whole safety property. buildBridgePayload is synchronous, so
-- its duration is exactly how long the server is deaf to the radio -- that is
-- what dropped heartbeats on 2026-08-30, when shipping 60 entries per node made
-- the payload 96 KB of 190 KB. A delta is normally a handful of lines, but a
-- backlog after a bridge outage is not, and without a bound the recovery push
-- would be far worse than the outage.
local LOG_PUSH_MAX = 40

-- The entries a source has produced that the bridge has not confirmed writing.
--
-- Falls back to the old fixed window for any source whose entries carry no seq.
-- That is not a nicety: the fleet runs mixed versions during every rollout, and
-- an entry with no seq can never be acknowledged -- so treating "no seq" as
-- "unacknowledged" would re-send that node's whole window on every push, for
-- ever. The bridge's own (source, ts, msg) dedupe already covers those.
-- A bridge that has restarted has lost every display buffer it held, but this
-- server's logAck survived in memory -- so it would keep sending only what is
-- new and the dashboard's log panel would stay empty until something happened.
-- The file on disk is unaffected either way; this is about the live view.
--
-- Clearing the acks re-sends the rings, drained at LOG_PUSH_MAX per push, and
-- the bridge dedupes on (source, bootId, seq) so nothing is written twice.
--
-- Only a CHANGE counts, and only after we have seen one: a first sighting is a
-- server that just booted alongside a bridge that did not, and clearing acks we
-- never set would be a no-op with a misleading log line attached.
local function noteBridgeBoot(id)
    if type(id) ~= "number" then return false end
    local prev = state.bridgeBootId
    state.bridgeBootId = id
    if prev == nil or prev == id then return false end
    state.logAck = {}
    state.zoneSentSig = nil      -- its zones are gone too: the next push sends them all
    logWarn(string.format(
        "Bridge restarted (boot %d -> %d) — replaying log rings so its panel "
        .. "is not blank until the next thing happens", prev, id))
    return true
end

-- ─── Push witness ────────────────────────────────────────────────────────────
--
-- What the loop did between a bridge push leaving and its timeout firing.
--
-- Cleanup phase, Wave 2 card 7: ~83-123 pushes a day time out after 4 s while
-- the bridge answers every one in 1-3 ms. So the reply ARRIVES and this server
-- does not hear it. The suspected mechanism: the push goes out at the bottom of
-- the loop, the reply is queued a millisecond later, and if another event is
-- already queued ahead of it, the next turn of the loop handles that one first.
-- If handling it means a peripheral call -- the storage scan above all -- CC
-- resumes the call's filtered wait with every queued event in turn and throws
-- away the ones that do not match, the reply included. The 1.9.77 ordering fix
-- guarded the SAME turn of the loop, not the next one.
--
-- That is a hypothesis, and the cleanup phase repairs only what a measurement
-- shows. So this records the evidence and the timeout line prints it. The
-- verdict names only what this server can see: "no events" means nothing here
-- could have eaten the reply, which is a different finding from "a storage call
-- ran", and a witness that could not say so would read every timeout as proof.
--
-- The cost matters beyond the dashboard: commands clicked on the dashboard ride
-- back to this server inside those replies, so a lost reply can be a lost
-- command, not just a stale screen.
local PUSH_WITNESS_TRAIL = 8
local PERIPHERAL_STEPS = { refreshStorage = true, refreshCraftable = true }
local pushWitness = { w = nil }

function pushWitness.start()
    -- skip: the turn that STARTED the push closes after this call; it is not
    -- part of the window, and counting it would make every timeout read as
    -- "one event handled".
    pushWitness.w = { turns = 0, trail = {}, cur = {}, skip = true, peripheral = false }
end

function pushWitness.step(name, ms)
    local w = pushWitness.w
    if not w or name == "bridgePush" then return end
    w.cur[#w.cur + 1] = string.format("%s %dms", name, ms)
    if PERIPHERAL_STEPS[name] then w.peripheral = true end
end

function pushWitness.turn(event)
    local w = pushWitness.w
    if not w then return end
    if w.skip then w.skip = false; w.cur = {}; return end
    w.turns = w.turns + 1
    if #w.trail < PUSH_WITNESS_TRAIL then
        local steps = (#w.cur > 0) and ("[" .. table.concat(w.cur, ", ") .. "]") or ""
        w.trail[#w.trail + 1] = tostring(event) .. steps
    end
    w.cur = {}
end

function pushWitness.summary()
    local w = pushWitness.w
    if not w then return nil end
    if w.turns == 0 then
        return "the loop handled no events between the push and now — nothing "
            .. "on this server ran that could have discarded the reply"
    end
    local more = w.turns - #w.trail
    return string.format("the loop handled %d event(s) in that window: %s%s [%s]",
        w.turns, table.concat(w.trail, ", "),
        more > 0 and string.format(" (+%d more)", more) or "",
        w.peripheral
            and "a storage peripheral call ran in the window, and it discards any reply queued behind it"
            or  "no storage peripheral call ran in the window — not the storage scan")
end

function pushWitness.stop() pushWitness.w = nil end

local function logSelect(ring, source, windowN)
    local newest = ring[#ring]
    if not newest then return {} end

    if newest.seq == nil then
        local out = {}
        for i = math.max(1, #ring - (windowN - 1)), #ring do out[#out + 1] = ring[i] end
        return out
    end

    local ack = state.logAck[source]
    local out = {}
    for i = 1, #ring do
        local e = ring[i]
        local newer
        if not ack or e.seq == nil then
            newer = true
        elseif (e.bootId or 0) ~= (ack.bootId or 0) then
            -- Higher bootId is a later boot. Comparable by construction; see the
            -- note on _logBootId.
            newer = (e.bootId or 0) > (ack.bootId or 0)
        else
            newer = e.seq > (ack.seq or 0)
        end
        if newer then
            out[#out + 1] = e
            if #out >= LOG_PUSH_MAX then break end
        end
    end
    return out
end

handlers[proto.MSG.TURTLE_LOG] = function(msg)
    local lines = msg.payload.lines
    if type(lines) ~= "table" then return end
    if not state.turtleLogs[msg.from] then state.turtleLogs[msg.from] = {} end
    local buf = state.turtleLogs[msg.from]
    -- bootId arrives once per batch and is stamped onto each entry here, so a
    -- ring that straddles a turtle reboot -- which it does, because this ring
    -- lives on the server and outlives the turtle -- carries the identity of the
    -- boot each line came from.
    local bootId = msg.payload.bootId
    for _, entry in ipairs(lines) do
        if type(entry) == "table" and entry.msg then
            entry.bootId = entry.bootId or bootId
            table.insert(buf, entry)
        end
    end
    while #buf > TURTLE_LOG_BUFFER do table.remove(buf, 1) end
end

-- ONLY THE JOB'S OWNER SPEAKS FOR IT (2026-10-15). job_0195 was requeued and
-- given to node_180 while node_177, which had held it, still flew to the zone
-- believing it was its own. Nothing checked who was asking: it would have been
-- served sectors in node_180's zone, and its JOB_COMPLETE or JOB_FAILED would
-- have ended node_180's job. Narrow on purpose: only a job assigned to a
-- DIFFERENT turtle is refused. An unassigned job keeps today's behaviour.
function jobQueue.ownedByAnother(jobId, from, what)
    local job = jobId and state.jobs[jobId]
    if job and job.assignedTo and job.assignedTo ~= from then
        logWarn(string.format("%s from %s for %s refused: the job is %s's",
            what, tostring(from), tostring(jobId), job.assignedTo))
        return true
    end
    return false
end

handlers[proto.MSG.JOB_COMPLETE] = function(msg)
    -- ACKNOWLEDGED, AND TAKEN ONCE (sim w3_side_atc): the turtle repeats its JOB_COMPLETE until
    -- JOB_COMPLETE_ACK; a repeat of one already recorded completes nothing twice.
    sendTo(msg.from, proto.MSG.JOB_COMPLETE_ACK, { jobId = msg.payload.jobId })
    -- A repeat from the same turtle is nothing new; its first is handled as it always was
    -- (a support's own JOB_COMPLETE still completes its linked job's record: w3_atc_leave_lost).
    state.completeSeen = state.completeSeen or { set = {}, order = {} }
    if state.completeSeen.set[tostring(msg.payload.jobId) .. "|" .. tostring(msg.from)] then return end
    state.completeSeen.set[tostring(msg.payload.jobId) .. "|" .. tostring(msg.from)] = true
    state.completeSeen.order[#state.completeSeen.order + 1] = tostring(msg.payload.jobId) .. "|" .. tostring(msg.from)
    if #state.completeSeen.order > 500 then state.completeSeen.set[table.remove(state.completeSeen.order, 1)] = nil end
    if jobQueue.ownedByAnother(msg.payload.jobId, msg.from, "JOB_COMPLETE") then return end
    jobQueue.complete(msg.payload.jobId)
    pcall(dispatcher.tick)
end

handlers[proto.MSG.JOB_FAILED] = function(msg)
    local p = msg.payload
    -- ACKNOWLEDGED, AND TAKEN ONCE (2026-11-18, SPEC-OWNER's ruling): the turtle
    -- repeats a JOB_FAILED until JOB_FAILED_ACK; each failId is acted on once (the
    -- last 500 are remembered), so a repeat is never a second failure.
    if p.failId then
        sendTo(msg.from, proto.MSG.JOB_FAILED_ACK, { jobId = p.jobId, failId = p.failId })
        local seen = state.failSeen or { set = {}, order = {} }
        state.failSeen = seen
        if seen.set[p.failId] then return end
        seen.set[p.failId] = true
        seen.order[#seen.order + 1] = p.failId
        if #seen.order > 500 then seen.set[table.remove(seen.order, 1)] = nil end
    end
    if jobQueue.ownedByAnother(p.jobId, msg.from, "JOB_FAILED") then return end
    -- THE ECHO OF THE SERVER'S OWN CALL-OFF IS NOT A FAILURE (2026-11-17, sim
    -- w3_side_atc, job_0043). pairCancel already sent the job back; the delivery's
    -- "departure_failed: pair_cancelled" that follows counted retry 1/3, 2/3, 3/3 --
    -- one after the job had gone out again to the same delivery -- and the order
    -- failed for good.
    if tostring(p.reason or ""):find("pair_cancelled", 1, true) then
        -- Nothing else: the job may already be out again under the same id to the
        -- same delivery (sim w3_side_atc, job_0043: clearing its registry job made
        -- the live one a "ghost" and it was cancelled).
        logInfo(string.format("Job %s: %s confirms the pair is off (%s) -- already sent back, not counted",
            tostring(p.jobId), msg.from, tostring(p.reason)))
        return
    end
    jobQueue.fail(p.jobId, p.reason, p.recoverable)
    -- Job may have re-queued for retry — try to dispatch right away
    pcall(dispatcher.tick)
end

-- ── Placed chunk loader beacon ────────────────────────────────────────────────
-- Loaders are inventory, not workers. They register here so the fleet view
-- can show them and (later) flag orphans, but registry.getIdle only ever
-- returns turtles whose role matches one the dispatcher explicitly asks for
-- (MINER / DELIVERY / SUPPORT / BUILDER) -- a LOADER entry can never satisfy
-- that match, so the dispatcher can never assign it a job.
handlers[proto.MSG.LOADER_BEACON] = function(msg)
    local p = msg.payload
    local t = state.registry[msg.from] or {}
    t.role       = proto.ROLE.LOADER
    t.online     = true
    t.lastSeen   = os.epoch("utc")
    t.position   = p.position or t.position
    t.deployedBy = p.deployedBy or t.deployedBy
    state.registry[msg.from] = t
end

-- ── Mining sector handshake ───────────────────────────────────────────────────

handlers[proto.MSG.SECTOR_REQUEST] = function(msg)
    local jobId = msg.payload.jobId
    -- Not its job any more: no sector, and home. Its recall report then meets
    -- the same refusal in the JOB_FAILED handler, so the owner's job is safe.
    if jobQueue.ownedByAnother(jobId, msg.from, "SECTOR_REQUEST") then
        sendTo(msg.from, proto.MSG.RECALL, { reason = "not_your_job" })
        return
    end
    local zone  = state.miningZones[jobId]
    if not zone then
        -- miningZone is only in-memory; it is lost on server restart.
        -- Recreate from the job's params + persistent zone so the miner can
        -- resume from where it left off instead of returning with incomplete data.
        local job = state.jobs[jobId]
        if job and job.params and job.type == proto.JOB.MINE then
            logWarn(string.format("Recreating lost miningZone for %s (SECTOR_REQUEST after restart)", jobId))
            ensureMineZone(jobId, job.params)
            zone = state.miningZones[jobId]
        end
        if not zone then
            logWarn(string.format("SECTOR_REQUEST from %s — zone %s unknown, sending MINE_COMPLETE",
                msg.from, tostring(jobId)))
            sendTo(msg.from, proto.MSG.MINE_COMPLETE, { jobId = jobId })
            return
        end
    end

    -- Dispatch first sector (or after reconnect): check survey vs mine phase
    local sector, isSurvey, blocked
    if zone.phase == "SURVEY" and zone.surveySectors and #zone.surveySectors > 0 then
        sector, blocked = popUnheld(zone.surveySectors, zone, msg.from)
        isSurvey = true
    elseif zone.phase == "RESCAN" and zone.rescanSectors and #zone.rescanSectors > 0 then
        -- A request during RESCAN used to pop the (empty) mine list and send
        -- MINE_COMPLETE while rescans were still waiting to be done.
        sector, blocked = popUnheld(zone.rescanSectors, zone, msg.from)
        isSurvey = true
        logInfo(string.format("SECTOR_REQUEST from %s during RESCAN of %s — served from the rescan list",
            msg.from, jobId))
    else
        if zone.phase == "SURVEY" then zone.phase = "MINE" end
        sector, blocked = popUnheld(zone.pending, zone, msg.from)
        isSurvey = false
    end

    if blocked then
        completeBlocked(zone, jobId, msg.from)
    elseif not sector then
        logInfo(string.format("Zone %s exhausted (%d/%d sectors) — sending MINE_COMPLETE to %s",
            jobId, zone.done, zone.total, msg.from))
        mineComplete(zone, jobId, msg.from)
    else
        sendTo(msg.from, proto.MSG.SECTOR_ASSIGN,
            proto.payloadSectorAssign(jobId, sector.x, sector.z, nil, isSurvey))
        recordAssignment(zone, msg.from, jobId, sector, isSurvey)
        saveMiningZones()
    end
end

-- SECTOR_SCAN: miner finished one depth-level scan OR mine pass — accumulate
-- foundOres and/or minedOres immediately so the dashboard updates in real time.
-- Sent twice per depth level: once after scan (foundOres), once after mine (minedOres).
handlers[proto.MSG.SECTOR_SCAN] = function(msg)
    local p    = msg.payload
    local zone = state.miningZones[p.jobId]
    if zone then
        recordScanReport(zone, p)
        logInfo(string.format("Sector (%d,%d) Y=%d scan by %s [%s]",
            p.sectorX, p.sectorZ, p.scanY or 0, msg.from, p.jobId))
    end
end

-- SECTOR_DONE: miner finished one sector (survey or mine).
-- CRITICAL: also dispatches the next sector immediately — the turtle is waiting
-- underground for SECTOR_ASSIGN or MINE_COMPLETE (it does NOT send a separate
-- SECTOR_REQUEST after the first one; SECTOR_DONE IS the implicit request).
handlers[proto.MSG.SECTOR_DONE] = function(msg)
    local p    = msg.payload
    -- The fourth door (found by the sandbox, 2026-10-21): this handler also
    -- hands out the next sector, and a stray back on the air after its job was
    -- given away finished its sector and was served the next one. Not counted
    -- against the owner's zone, no next sector, and home.
    if jobQueue.ownedByAnother(p.jobId, msg.from, "SECTOR_DONE") then
        sendTo(msg.from, proto.MSG.RECALL, { reason = "not_your_job" })
        return
    end
    local zone = state.miningZones[p.jobId]
    if not zone then
        -- miningZone lost on restart — recreate so this sector is recorded and
        -- the next sector can be dispatched without forcing a full recallReturn.
        local job = state.jobs[p.jobId]
        if job and job.params and job.type == proto.JOB.MINE then
            logWarn(string.format("Recreating lost miningZone for %s (SECTOR_DONE after restart)", p.jobId))
            ensureMineZone(p.jobId, job.params)
            zone = state.miningZones[p.jobId]
        end
        if not zone then
            -- Ghost job: both zone and job record are gone (server lost state during crash).
            -- Send MINE_COMPLETE so the miner surfaces immediately rather than timing out.
            logWarn(string.format("SECTOR_DONE from %s — ghost job %s (no zone/record) — sending MINE_COMPLETE",
                msg.from, tostring(p.jobId)))
            sendTo(msg.from, proto.MSG.MINE_COMPLETE, { jobId = p.jobId })
            return
        end
    end

    -- WHICH PHASE THIS COMPLETION BELONGS TO: the one the order was handed out
    -- in. Jobs on one zone share the zone table, so one miner emptying a list
    -- moves the phase for all of them, and the other miner's order still in
    -- progress then finishes under the new phase. Read by zone.phase, a survey
    -- finished after the switch counted as a mined sector with 0 ore, and a
    -- mined sector finished after the switch counted as a rescan -- queued for
    -- re-mining and never merged to the zone store (job_0058/0059, job_0061).
    -- An order recorded before phases were stamped falls back to zone.phase.
    local zonePhase = zone.phase or "MINE"
    local doneLa    = zone.lastAssignments and zone.lastAssignments[msg.from]
    local donePhase = zonePhase
    if doneLa and doneLa.phase and doneLa.x == p.sectorX and doneLa.z == p.sectorZ then
        donePhase = doneLa.phase
    end

    -- Fold this sector's duration into its phase's mean BEFORE anything
    -- below reassigns lastAssignments, which is where assignedAt lives.
    recordSectorTime(zone, donePhase, doneLa and doneLa.assignedAt)

    -- Count DISTINCT sectors, not SECTOR_DONE messages. A sector that fails and
    -- is re-dispatched (loader_no_beacon, a timeout, a crash mid-sector) reports
    -- done again, and counting messages made the dashboard show more sectors
    -- finished than the zone contains — 8/4 after two rounds of retries.
    -- Keyed by phase as well as position: the same sector is legitimately
    -- reported done once during SURVEY and again during MINE, and those are
    -- two different counters.
    zone.doneKeys = zone.doneKeys or {}
    local sectorKey = donePhase .. ":" .. p.sectorX .. "," .. p.sectorZ
    local alreadyCounted = zone.doneKeys[sectorKey]
    zone.doneKeys[sectorKey] = true
    zone.progressDirty = true   -- the progress file drops it at the next write

    if donePhase == "SURVEY" then
        if not alreadyCounted then zone.surveyDone = zone.surveyDone + 1 end
        logInfo(string.format("Survey (%d,%d) done by %s [%s: %d/%d surveyed]",
            p.sectorX, p.sectorZ, msg.from, p.jobId, zone.surveyDone, zone.surveyTotal))

    elseif donePhase == "RESCAN" then
        -- Accumulate per-sector rescan results (foundOres is deduplicated in ore_turtle)
        zone.rescanFound = zone.rescanFound or {}
        if type(p.foundOres) == "table" then
            for name, n in pairs(p.foundOres) do
                zone.rescanFound[name] = (zone.rescanFound[name] or 0) + n
            end
        end
        local hasOre = type(p.foundOres) == "table" and next(p.foundOres) ~= nil
        if hasOre and zonePhase == "MINE" and zone.postRescan then
            -- The re-mine list was already built from rescanPending; a late
            -- rescan result goes straight onto it or it is never mined.
            local queued = false
            for _, s in ipairs(zone.pending or {}) do
                if s.x == p.sectorX and s.z == p.sectorZ then queued = true; break end
            end
            if not queued then
                zone.pending = zone.pending or {}
                table.insert(zone.pending, { x = p.sectorX, z = p.sectorZ })
                logInfo(string.format(
                    "Late rescan (%d,%d) by %s found ore after the re-mine list was built — added to it [%s]",
                    p.sectorX, p.sectorZ, msg.from, p.jobId))
            end
        elseif hasOre then
            zone.rescanPending = zone.rescanPending or {}
            table.insert(zone.rescanPending, { x = p.sectorX, z = p.sectorZ })
        end
        zone.rescanDone = (zone.rescanDone or 0) + 1
        logInfo(string.format("Rescan (%d,%d) done by %s — %s [%s: %d/%d]",
            p.sectorX, p.sectorZ, msg.from, hasOre and "ore remains" or "clean",
            p.jobId, zone.rescanDone, zone.rescanTotal or 0))

    else  -- MINE phase
        if not alreadyCounted then zone.done = zone.done + 1 end
        local job = state.jobs[p.jobId]
        if not job or job.status ~= JOB_STATUS.CANCELLED then
            mergeToPersistentZone(p.jobId, p.sectorX, p.sectorZ, p.foundOres)
        end
        logInfo(string.format("Sector (%d,%d) done by %s — %d ore mined  [%s: %d/%d sectors]",
            p.sectorX, p.sectorZ, msg.from, p.oreCount or 0,
            p.jobId, zone.done, zone.total))
    end
    if donePhase ~= zonePhase then
        -- Rare by construction and the evidence the fix is exercised at all:
        -- a validating job counts only if this line appears.
        logInfo(string.format(
            "Late completion: %s finished (%d,%d) assigned in %s; zone is now %s — counted as %s [%s]",
            msg.from, p.sectorX, p.sectorZ, donePhase, zonePhase, donePhase, p.jobId))
    end
    jobQueue.progress(p.jobId, proto.STATUS.WORKING,
        string.format("sector (%d,%d) done — %d ore", p.sectorX, p.sectorZ, p.oreCount or 0))

    -- ── Dispatch next sector ──────────────────────────────────────────────────
    local nextSect, isNextSurvey, blocked

    if zone.phase == "SURVEY" then
        if #zone.surveySectors > 0 then
            nextSect, blocked = popUnheld(zone.surveySectors, zone, msg.from)
            isNextSurvey = true
        elseif zone.surveyOnly then
            -- Survey-only mode: persist surveyed status and complete
            local pz = zone.persistentKey and state.persistentZones[zone.persistentKey]
            if pz then
                pz.surveyed = true
                savePersistentZones(zone.persistentKey)
            end
            logInfo(string.format("Zone %s survey complete (survey-only) — MINE_COMPLETE", p.jobId))
            mineComplete(zone, p.jobId, msg.from)
            return
        else
            -- Normal: switch to mine phase
            zone.phase     = "MINE"
            zone.startTime = os.epoch("utc")
            logInfo(string.format("Zone %s survey complete (%d sectors) — starting mine phase",
                p.jobId, zone.surveyTotal))
            nextSect, blocked = popUnheld(zone.pending, zone, msg.from)
            isNextSurvey = false
        end

    elseif zone.phase == "RESCAN" then
        if #(zone.rescanSectors or {}) > 0 then
            nextSect, blocked = popUnheld(zone.rescanSectors, zone, msg.from)
            isNextSurvey = true
        else
            -- Rescan pass complete. The wholesale `zone.oreFound = mined +
            -- rescanFound` rewrite that used to live here is gone: recordScanReport
            -- now applies exactly that formula per depth level as reports arrive,
            -- so recomputing is enough and rewriting would be clobbered by the
            -- next scan anyway. rescanFound stays -- it drives rescanPending
            -- below, which decides which sectors are worth re-mining.
            recomputeZoneOre(zone)
            local pz = zone.persistentKey and state.persistentZones[zone.persistentKey]
            if pz then
                pz.oreFound = {}
                for k, v in pairs(zone.oreFound) do pz.oreFound[k] = v end
                savePersistentZones(zone.persistentKey)
            end

            local remaining = zone.rescanPending or {}
            if #remaining > 0 then
                -- Re-mine sectors where ore was found
                zone.pending    = remaining
                zone.rescanPending = {}
                zone.rescanFound   = {}
                zone.phase         = "MINE"
                zone.postRescan    = true   -- one rescan pass max; mine exhaustion → complete
                logInfo(string.format("Zone %s rescan found ore in %d sector(s) — re-mining",
                    p.jobId, #remaining))
                nextSect, blocked = popUnheld(zone.pending, zone, msg.from)
                isNextSurvey = false
            else
                logInfo(string.format("Zone %s rescan clean — MINE_COMPLETE", p.jobId))
                mineComplete(zone, p.jobId, msg.from)
                return
            end
        end

    else  -- MINE phase
        nextSect, blocked = popUnheld(zone.pending, zone, msg.from)
        isNextSurvey = false
    end

    if blocked then
        completeBlocked(zone, p.jobId, msg.from)
        return
    end

    if not nextSect then
        -- Targeted mine: no rescan needed — we only mined known-ore sectors
        if zone.targeted then
            logInfo(string.format(
                "Zone %s targeted mine exhausted (%d/%d) — MINE_COMPLETE to %s",
                p.jobId, zone.done, zone.total, msg.from))
            mineComplete(zone, p.jobId, msg.from)
            return
        end
        -- Already did one rescan pass — don't loop
        if zone.postRescan then
            logInfo(string.format("Zone %s re-mine exhausted — MINE_COMPLETE to %s", p.jobId, msg.from))
            mineComplete(zone, p.jobId, msg.from)
            return
        end
        -- Mine phase exhausted — build rescan list from the full sector grid,
        -- LESS every sector another miner is still working. Rescanning a column
        -- while it is being mined put two turtles two blocks apart (job_0058,
        -- 00:41); the holder's own completion arrives later and is counted as
        -- the MINE it was.
        local rescanSectors, heldOut = {}, 0
        for _, s in ipairs(zone.allSectors or {}) do
            if sectorHolder(zone, s.x, s.z, msg.from) then
                heldOut = heldOut + 1
            else
                table.insert(rescanSectors, { x = s.x, z = s.z })
            end
        end
        if heldOut > 0 then
            logInfo(string.format("Zone %s rescan leaves out %d sector(s) still held by another miner",
                p.jobId, heldOut))
        end
        -- Shuffle
        for i = #rescanSectors, 2, -1 do
            local j = math.random(1, i)
            rescanSectors[i], rescanSectors[j] = rescanSectors[j], rescanSectors[i]
        end
        if #rescanSectors == 0 then
            logInfo(string.format("Zone %s exhausted — sending MINE_COMPLETE to %s", p.jobId, msg.from))
            mineComplete(zone, p.jobId, msg.from)
        else
            zone.phase         = "RESCAN"
            zone.rescanSectors = rescanSectors
            zone.rescanDone    = 0
            zone.rescanTotal   = #rescanSectors
            zone.rescanPending = {}
            zone.rescanFound   = {}
            logInfo(string.format("Zone %s mine complete — starting rescan of %d sectors",
                p.jobId, #rescanSectors))
            local first = table.remove(zone.rescanSectors, 1)
            sendTo(msg.from, proto.MSG.SECTOR_ASSIGN,
                proto.payloadSectorAssign(p.jobId, first.x, first.z, nil, true))
            recordAssignment(zone, msg.from, p.jobId, first, true)
            saveMiningZones()
        end
        return
    end

    sendTo(msg.from, proto.MSG.SECTOR_ASSIGN,
        proto.payloadSectorAssign(p.jobId, nextSect.x, nextSect.z, nil, isNextSurvey))
    recordAssignment(zone, msg.from, p.jobId, nextSect, isNextSurvey)
    saveMiningZones()
end

-- Phase transitions arrive as their own message as well as on heartbeats, so a
-- short-lived phase between two heartbeats is not missed by the dashboard.
local function handleMinePhase(msg)
    local p   = msg.payload
    local t   = state.registry[msg.from]
    if not t then return end
    local now = os.epoch("utc")
    -- Clamp to "now" so a turtle with a skewed clock can't extend its own
    -- comms-gap suppression window (checkTimeouts/checkGhosts) by reporting a
    -- timestamp in the future. The heartbeat path is already server-
    -- authoritative (always os.epoch("utc")); this keeps phaseAt uniform
    -- with that rather than trusting the turtle's clock.
    if t.phase ~= p.phase then t.phaseAt = math.min(p.ts or now, now) end
    t.phase = p.phase
    -- RETRIEVING is the deliberate comms-gap window: the miner sacrifices its
    -- modem so pickaxe and chunky can be equipped together. Mark it so a
    -- missed heartbeat during it is not misread as a failure.
    t.commsGap = (p.phase == proto.PHASE.RETRIEVING)
    -- Terminal phase: the miner is docked and idle again, so the last chunk
    -- it worked (and the phase itself) is stale from here on. Same lifecycle
    -- point as jobQueue.complete()'s reset of status/jobId, just reached via
    -- the phase-report path instead of JOB_COMPLETE.
    if p.phase == proto.PHASE.DOCKED then
        t.chunk = nil
        -- Home after a reboot: from here its IDLE means idle. Set to IDLE now
        -- rather than waiting for the next heartbeat, so its zone's requeued
        -- job can go out on this dispatch tick.
        registry.endRecovery(msg.from)
    end
    jobQueue.progress(p.jobId, proto.STATUS.WORKING,
        string.format("phase %s%s", p.phase, p.detail and (" — " .. p.detail) or ""))
    logInfo(string.format("%s phase: %s%s", msg.from, p.phase,
        p.detail and (" (" .. p.detail .. ")") or ""))

    -- BOOT RECOVERY MEANS THE JOB IS OVER, AND THE SILENCE IS BY DESIGN.
    --
    -- A miner rebooted mid-job collects its loader and flies home; it never
    -- resumes. It flies with the chunk loader fitted and the modem off, so it
    -- is unreachable for the whole trip. On 2026-09-30 the server re-sent each
    -- miner its job anyway, waited eight minutes, declared both dead
    -- halfway home, THEN requeued their jobs -- and never cleared their claims,
    -- so both docked still owning jobs other turtles were working.
    --
    -- So act on the report itself: requeue now, through the same call the
    -- timeout path uses, and mark the turtle RETURNING -- requeueing sets it
    -- IDLE, and an IDLE turtle gets dispatched, which would hand the job back
    -- to the one turtle that cannot hear it. It reports IDLE itself on docking.
    -- The long comms grace belongs to the whole recovery, not to one report:
    -- the phase reports a recovering miner sends on its way home must not cut
    -- it back to the 60 s swap grace (recovery layer release 3).
    if not t.homeAfterReboot then t.commsGapGraceSec = nil end
end
handlers[proto.MSG.MINE_PHASE] = handleMinePhase

-- A turtle of any role recovering from a field reboot ("recovering", sent by
-- base.homeAfterBoot). A miner's job is over -- it never resumes, it flies
-- home with its radio off -- so it is requeued now, the silence is
-- given the length of a flight home, and the turtle is held RETURNING until it
-- docks, job or no job. On 2026-09-30 the server re-sent each miner its job,
-- waited eight minutes and declared both dead halfway home; on 2026-10-08 a
-- second reboot caught seven miners with no job left and each was sent one it
-- could not hear. This is the one place both lessons now live.
function registry.beginRecovery(id)
    local t = state.registry[id or ""]
    if not t then return end
    local jid = t.jobId
    local job = jid and state.jobs[jid]
    -- ONLY A MINER'S. A rebooted delivery or support turtle is re-sent its job
    -- (reSendJob, on its first heartbeat), and it resumes that job once home;
    -- requeueing it as well hands the same delivery to a second turtle. Until
    -- release 4 brings their cargo home instead, they keep it -- and are still
    -- held below, like a miner.
    if t.role == proto.ROLE.MINER and job and job.assignedTo == id
       and (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS) then
        logInfo(string.format(
            "%s is recovering from a reboot and flying home -- %s requeued now "
            .. "rather than after a timeout", id, jid))
        jobQueue.reassign(jid, id, "boot_recovery")
    end
    registry.holdUntilDocked(id)
    t.commsGapGraceSec = CFG.BOOT_RECOVERY_GRACE_SEC
end

-- The job held at REGISTER for a rebooted turtle, sent on its first heartbeat
-- (see the REGISTER handler). Once only. Not on an ERROR beat: fuel.ensureFuel
-- sends those from outside the main loop. Not if the job has since left this
-- turtle -- a "recovering" requeue, a cancel -- because then it is someone
-- else's.
function registry.reSendOnHeartbeat(id, status)
    local t = state.registry[id or ""]
    if not t or not t.reSendJobId or status == proto.STATUS.ERROR then return end
    local jid = t.reSendJobId
    t.reSendJobId = nil
    local job = state.jobs[jid]
    if job and job.assignedTo == id
       and (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS) then
        -- A DELIVERY'S RE-SENT JOB NAMES ITS SUPPORT (2026-11-17, sim w3_side_atc).
        -- The partner is added to the dispatch's own copy of the params, never to
        -- job.params, so a delivery rebooted mid-job was sent its job with no
        -- partner: it went down the hole alone, its support waited 180 s for a
        -- HOLE_READY that never came, and the order failed for good.
        local params = job.params
        local sup = job.type == proto.JOB.DELIVER and job.linkedJob and state.jobs[job.linkedJob]
        if sup and sup.assignedTo
           and (sup.status == JOB_STATUS.ASSIGNED or sup.status == JOB_STATUS.IN_PROGRESS) then
            params = {}
            for k, v in pairs(job.params or {}) do params[k] = v end
            params.partnerId = sup.assignedTo
        elseif job.type == proto.JOB.DELIVER then
            -- NEVER ALONE (2026-12-02, sim w3_retrace_long_walk on the rescue's held job): its support's half has
            -- ended, so sent again it would go down the hole alone -- and with no chunk loader of its own it froze
            -- further out, was rescued, came home and went again, every 4 min. The pair goes again instead.
            logInfo(string.format("Re-send of %s to %s held back: its support's half has ended -- %s", jid, id,
                job.delivered and "delivered, the job is complete" or "the job goes back to be re-paired"))
            if job.delivered then jobQueue.complete(jid) else jobQueue.reassign(jid, id, "support_half_ended") end
            return
        end
        sendTo(id, proto.MSG.JOB_ASSIGN, proto.payloadJobAssign(job.id, job.type, params))
        logInfo(string.format("Re-sent job %s to %s (first heartbeat)", jid, id))
    else
        logInfo(string.format("Held re-send of %s to %s dropped: no longer its job", jid, id))
    end
end

-- Home: from here its IDLE means idle. Set now rather than on the next
-- heartbeat, so the requeued work can go out on this dispatch tick.
function registry.endRecovery(id)
    local t = state.registry[id or ""]
    if not t or not t.homeAfterReboot then return end
    t.homeAfterReboot  = nil
    t.commsGapGraceSec = nil
    if t.status == proto.STATUS.RETURNING then t.status = proto.STATUS.IDLE end
end

-- A miner flying home after a reboot is not idle until it reports DOCKED. Its
-- own heartbeats say IDLE (it runs no job), so registry.update ignores those
-- while homeAfterReboot is set. A REGISTER starts a fresh entry without it.
function registry.holdUntilDocked(id)
    local t = state.registry[id or ""]
    if not t then return end
    -- RETURNING until it reports DOCKED, whatever its heartbeats say.
    -- A rebooted miner's own status is IDLE -- it is not running a job,
    -- it is flying home -- and its modem stays on for the climb to its
    -- loader. In the planned outage of 2026-10-03 those IDLE heartbeats
    -- overwrote RETURNING within two minutes and every miner was sent a
    -- job it could not hear (ACK timeouts at 02:13). registry.update
    -- reads this flag; DOCKED clears it, and a REGISTER starts a fresh
    -- entry without it.
    t.status          = proto.STATUS.RETURNING
    t.homeAfterReboot = true
end

-- JOB_REQUEST handler registered after 'server' is declared (see below)

-- The warehouse's storage digest (1.9.115, approved 2026-09-22).
--
-- WHY A DIGEST AND NOT THE LIST. rsBridge.listItems() is synchronous: whoever
-- calls it processes no events until it returns, and this computer measured up
-- to 39 s of that while mining. Moving the call to the warehouse fixes that --
-- but shipping its 469-item result here every 30 s would just trade a
-- peripheral stall for deserialising 49.6 KB on the same loop, and a 96 KB
-- payload already made this server deaf on 2026-08-30. So the full list goes
-- from the warehouse to the BRIDGE over HTTP, which is what serves the
-- dashboard, and only these few hundred bytes come here.
--
-- W5's two rules (2026-09-10) hold on this path too: the newest reading wins
-- whichever route delivered it, and the timestamp means WHEN RS WAS READ, never
-- when the message was sent -- otherwise a warehouse still posting after RS
-- died would look fresh.
local DIGEST_MAX_NAMES = 64

handlers[proto.MSG.STORAGE_DIGEST] = function(msg)
    if msg.from ~= "warehouse" then
        logWarn("STORAGE_DIGEST from " .. tostring(msg.from) .. " -- only the warehouse may send one; ignored")
        return
    end
    local p = msg.payload or {}
    local now = os.epoch("utc")

    -- Liveness first, and it counts for the keepalive form too: that is the
    -- whole point of the keepalive, so a warehouse busy with a delivery
    -- handshake does not read as stopped and restart enumeration here.
    state.storageSenderSeenAt = now

    -- Tell it what to watch, once per sender boot and whenever the operator
    -- changes a threshold. Without this the warehouse would have to guess, and
    -- guessing means sending everything, which is what this design exists to
    -- avoid. Sent on ANY contact including a keepalive: first contact is
    -- exactly when it has no list.
    --
    -- Addressed straight to CH_WAREHOUSE, as ITEM_REQUEST forwarding is: the
    -- warehouse is not a registered turtle, so sendTo would refuse it.
    if state.watchlistSentAt == nil or state.watchlistDirty == true then
        local names = {}
        for name in pairs(oreThresholds) do names[#names + 1] = name end
        table.sort(names)
        proto.send(state.modem, proto.CH_WAREHOUSE,
            proto.encode(proto.MSG.STORAGE_WATCHLIST, "server", "warehouse", { names = names }))
        state.watchlistSentAt = now
        state.watchlistDirty  = false
        logInfo(string.format("Sent the warehouse a watchlist of %d ore name(s)", #names))
    end

    if p.keepalive == true and p.ores == nil then
        return
    end

    if type(p.ores) ~= "table" then
        logWarn("STORAGE_DIGEST with no ores array and no keepalive; ignored")
        return
    end

    -- BOUNDED, and it says so when it trims. A contract without a limit becomes
    -- 65 KB again by accident, and the log is what makes that visible.
    local stock, n, seen = {}, 0, 0
    for _, entry in ipairs(p.ores) do
        seen = seen + 1
        if n < DIGEST_MAX_NAMES and type(entry) == "table" and entry.name then
            stock[entry.name] = tonumber(entry.amount) or tonumber(entry.count) or 0
            n = n + 1
        end
    end
    if seen > DIGEST_MAX_NAMES then
        logWarn(string.format(
            "STORAGE_DIGEST carried %d names; kept the first %d (the cap exists so this payload cannot grow into the one that made the server deaf)",
            seen, DIGEST_MAX_NAMES))
    end

    -- Newest reading wins, and the reading time is the warehouse's, not ours.
    local readAt = tonumber(p.storageTs)
    if readAt and readAt < (state.oreStockTs or 0) then
        logWarn(string.format("STORAGE_DIGEST is older than the one held (%d < %d); ignored",
            readAt, state.oreStockTs or 0))
        return
    end
    state.oreStock     = stock
    state.oreStockTs   = readAt or now
    state.storageItemCount  = tonumber(p.itemCount)
    state.storageGrandTotal = tonumber(p.grandTotal)

    if state.storageItemCount ~= state.lastLoggedDigestN then
        logInfo(string.format("Storage digest from the warehouse: %d watched name(s), %s items, total %s",
            n, tostring(state.storageItemCount or "?"), tostring(state.storageGrandTotal or "?")))
        state.lastLoggedDigestN = state.storageItemCount
    end

end

-- R1: a delivery waiting at its dock asks whether its pair is on. Go once both
-- halves have accepted; off if the job is no longer its; nothing while one half
-- has yet to answer. A job with no pair record (dispatched before a restart that
-- predates it) is on.
handlers[proto.MSG.PAIR_ASK] = function(msg)
    local id = msg.payload and msg.payload.jobId
    local job = id and state.jobs[id]
    if not job or job.assignedTo ~= msg.from
       or not (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS) then
        sendTo(msg.from, proto.MSG.PAIR_CANCEL, { jobId = id, reason = "not your job any more" })
        return
    end
    if not job.pair or job.pair.go then
        sendTo(msg.from, proto.MSG.PAIR_GO, { jobId = id })
    end
end

handlers[proto.MSG.ITEM_REQUEST] = function(msg)
    logInfo(string.format("Item request from %s (job %s)", msg.from, msg.payload.jobId))
    -- Forward with the real turtle ID so the warehouse knows who to talk to
    local fwd = proto.encode(proto.MSG.ITEM_REQUEST, msg.from, "warehouse", msg.payload)
    proto.send(state.modem, proto.CH_WAREHOUSE, fwd)
end

-- ── Warehouse delivery handshake forwarding ───────────────────────────────────
-- Turtle → warehouse (forward to CH_WAREHOUSE)
local function fwdToWarehouse(msg)
    local fwd = proto.encode(msg.type, msg.from, "warehouse", msg.payload)
    proto.send(state.modem, proto.CH_WAREHOUSE, fwd)
end
handlers[proto.MSG.DELIVERY_ARRIVED] = fwdToWarehouse
handlers[proto.MSG.CHESTS_PLACED]    = fwdToWarehouse
handlers[proto.MSG.BATCH_DONE]       = fwdToWarehouse
-- THE GOODS ARE AT THE DESTINATION (2026-11-17): noted on the job, so a timeout
-- after it is a turtle late home, not a job to do again (registry.checkTimeouts).
handlers[proto.MSG.ITEM_COLLECTED]   = function(msg)
    local job = msg.payload and state.jobs[msg.payload.jobId]
    if job and job.assignedTo == msg.from then job.delivered = true end
    fwdToWarehouse(msg)
end

-- Warehouse → turtle (forward to turtle by jobId → assignedTo)
local function fwdToTurtle(msg)
    local p   = msg.payload
    local job = state.jobs[p.jobId]
    if job and job.assignedTo then
        logInfo(string.format("[ROUTE] %s job=%s → %s", msg.type, tostring(p.jobId), job.assignedTo))
        sendTo(job.assignedTo, msg.type, p)
    else
        logWarn(string.format("[ROUTE] %s job=%s — NOT FOUND, sending JOB_ABORT to warehouse",
            msg.type, tostring(p.jobId)))
        -- Warehouse has a stale job the server no longer knows about (e.g. after reboot).
        -- Tell it to abort immediately so it can move on to the next queue entry.
        local abort = proto.encode(proto.MSG.JOB_ABORT, "server", "warehouse", { jobId = p.jobId })
        proto.send(state.modem, proto.CH_WAREHOUSE, abort)
    end
end
handlers[proto.MSG.WAREHOUSE_QUEUED] = fwdToTurtle
handlers[proto.MSG.CHESTS_READY]     = fwdToTurtle
handlers[proto.MSG.ITEMS_READY]      = fwdToTurtle
handlers[proto.MSG.ITEMS_DONE]       = fwdToTurtle
-- Warehouse can proactively recall a turtle on a timeout-abort (carries jobId so
-- it routes by jobId → assignedTo, same as the other warehouse→turtle messages).
handlers[proto.MSG.RECALL]           = fwdToTurtle

handlers[proto.MSG.TURTLE_QUERY] = function(msg)
    local targetId = msg.payload.targetId
    local t        = state.registry[targetId]
    if t then
        sendTo(msg.from, proto.MSG.TURTLE_INFO, proto.payloadTurtleInfo(
            targetId, t.online, t.status, t.position, t.jobId, t.fuel))
    else
        sendTo(msg.from, proto.MSG.TURTLE_INFO, proto.payloadTurtleInfo(
            targetId, false, nil, nil, nil, nil))
    end
end

-- ─── Public API ──────────────────────────────────────────────────────────────

-- Assigned, not declared: `local server` is forward-declared at the top so call
-- sites above this point resolve to it rather than to a nil global. Re-adding
-- `local` here creates a second variable and silently restores the crash.
server = {}

-- ─── The bridge update's size ceiling ────────────────────────────────────────
--
-- LOG_PUSH_MAX caps ONE source. Nothing capped the update as a whole, and T2 run
-- shakeout-faults-a (2026-11-12) found the cost: the bridge restarted, the
-- server cleared every ack (noteBridgeBoot) and replayed every ring at 40 lines
-- each -- with 160 turtles, an update over the bridge's 1 MB express.json limit.
-- The bridge refused it (413, 1,032 times). A refused update is never
-- acknowledged, so the next was the same size: the server's updates, and its own
-- log, which rides in them, never reached the bridge again.
--
-- So the log lines are fitted into what is left of PUSH_CAP once everything else
-- is built: the server's own lines first, then the turtles, starting each update
-- where the last one ran out so every source drains. Lines left out go on a later
-- update, in order: a source is cut at a line, never skipped past it, and the ack
-- only ever covers what was sent. PUSH_CAP is half the bridge's limit, so a fleet
-- that grows does not walk back to the edge (SPEC-OWNER, 2026-11-12). A refused
-- update halves the share (noteBridgeRefused); each accepted one doubles it back.
-- No locals here: server.run has 5 to spare (tests/test_cc_local_limit.lua).
server.PUSH_CAP   = 512 * 1024

-- WORK IN SLICES, SO THE SERVER NEVER STOPS LISTENING (2026-11-18, SPEC-OWNER's
-- ruling after T2 shakeout-24h-b). At 150 turtles buildBridgePayload ran 2307 ms in
-- one go, and while it ran the server heard nothing: 1362 LOOP STALLs in ~3 h, deaf
-- 22-58% of every 10 minutes, the fleet pausing on "Server unreachable" ~30 times
-- each. A long job runs instead as a sliced task: server.slice() hands control back
-- to the main loop, which handles every event waiting and then steps the task again
-- (a self-queued "bridge_slice"). Deaf for one slice at most, whatever the fleet.
--   * server.slice() yields only inside the task's own coroutine: called anywhere
--     else (tests, the first push at boot) it does nothing.
--   * The task must not call anything that waits on an event (a peripheral call,
--     sleep, pullEvent): that would yield its filter to the stepper, and the event
--     it waits for would go to the main loop instead. A task that yields anything
--     but a slice is abandoned with an error rather than mis-stepped.
-- (Fields of server, not locals: the main chunk's locals count toward CC's 200 in
-- every function below it, and server.run has almost none to spare.)
server._SLICE = {}
server._slicing = nil
function server.slice()
    local co = server._slicing
    if co ~= nil and coroutine.running() == co then coroutine.yield(server._SLICE) end
end
function server.slicedStart(fn)
    return { co = coroutine.create(fn) }
end
-- A CALL THAT WAITS, WITHOUT THROWING EVENTS AWAY (2026-11-18, SPEC-OWNER's ruling;
-- sim w3_depart_off_dock on the sliced build). An RS peripheral call waits for its
-- task_complete, and CC discards every other event that arrives meanwhile: 270
-- modem_messages in one sim run, a one-shot JOB_FAILED among them. keepEvents runs
-- such a call in its own coroutine and pumps the events itself: what the call is
-- waiting for goes to it (and terminate), every other event is kept, and queued again
-- in order once the call returns. server._kept counts them (published in /state).
server._kept = 0
function server.keepEvents(fn)
    local co = coroutine.create(fn)
    local kept = {}
    local res = table.pack(coroutine.resume(co))
    while res[1] and coroutine.status(co) ~= "dead" do
        local filter = res[2]
        local ev = table.pack(os.pullEventRaw())
        if filter == nil or ev[1] == filter or ev[1] == "terminate" then
            res = table.pack(coroutine.resume(co, table.unpack(ev, 1, ev.n)))
        else
            kept[#kept + 1] = ev
        end
    end
    for _, ev in ipairs(kept) do os.queueEvent(table.unpack(ev, 1, ev.n)) end
    server._kept = server._kept + #kept
    if not res[1] then error(res[2], 0) end
    return table.unpack(res, 2, res.n)
end

-- One step. Returns false (more to do), true and the result (done), or nil and an
-- error (it failed, or yielded something other than a slice: abandoned).
function server.slicedStep(task)
    if not task or not task.co or coroutine.status(task.co) == "dead" then return nil, "no task" end
    local prev = server._slicing
    server._slicing = task.co
    local ok, a = coroutine.resume(task.co)
    server._slicing = prev
    if not ok then task.co = nil; return nil, tostring(a) end
    if coroutine.status(task.co) == "dead" then task.co = nil; return true, a end
    if a ~= server._SLICE then
        task.co = nil
        return nil, "the sliced task yielded " .. tostring(a) .. " -- it must not wait on an event"
    end
    return false
end
server._pushScale = 1

-- The duplicate key of a bridge command: its time, type and parameters. Keyed
-- on time and type alone, two DIFFERENT commands of one type queued in the same
-- millisecond shared a key and the second was dropped: T2 shakeout-fleet-d
-- posted 126 HOLD_TURTLE back to back and 29 were lost (2026-11-12). Only a true
-- copy -- same time, same type, same parameters -- is a duplicate now. Keys in
-- sorted order: a copy decoded from JSON is a new table with its own pairs order.
function server.cmdKey(cmd)
    local function enc(v, depth)
        if type(v) ~= "table" then return type(v):sub(1, 1) .. tostring(v) end
        if depth > 4 then return "{...}" end
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(x, y) return tostring(x) < tostring(y) end)
        local parts = {}
        for _, k in ipairs(keys) do parts[#parts + 1] = tostring(k) .. "=" .. enc(v[k], depth + 1) end
        return "{" .. table.concat(parts, ";") .. "}"
    end
    return tostring(cmd.ts or 0) .. ":" .. tostring(cmd.type or "") .. ":" .. enc(cmd.params or {}, 0)
end

function server.noteBridgeRefused()
    server._pushScale = math.max(1 / 64, server._pushScale / 2)
end

function server.noteBridgeAccepted()
    server._pushScale = math.min(1, server._pushScale * 2)
end

-- Returns the serverLog and turtleLogs JSON for one update whose other fields
-- already take `restBytes`.
function server.bridgeLogs(restBytes)
    local budget = math.floor(server.PUSH_CAP * server._pushScale) - (restBytes or 0) - 64
    local used = 0
    local function enc(e)
        local ok, r = pcall(textutils.serialiseJSON, e)
        if ok then return r end
        ok, r = pcall(textutils.serialiseJSON, { ts = e.ts, level = e.level, msg = tostring(e.msg),
                                                 seq = e.seq, bootId = e.bootId })
        return ok and r or nil
    end

    local sParts, held = {}, false
    for _, e in ipairs(logSelect(state.log, "server", 100)) do
        local j = enc(e)
        if j then
            if used + #j + 1 > budget then held = true; break end
            sParts[#sParts + 1] = j
            used = used + #j + 1
        end
    end

    local ids = {}
    for id in pairs(state.turtleLogs) do ids[#ids + 1] = id end
    table.sort(ids)
    local n, tParts = #ids, {}
    local start = (state.logFitCursor or 0) % math.max(1, n)
    for i = 0, n - 1 do
        server.slice()
        local id = ids[(start + i) % n + 1]
        local out = logSelect(state.turtleLogs[id] or {}, id, TURTLE_LOG_PUSH_WINDOW)
        local full = false
        if #out > 0 then
            local key = textutils.serialiseJSON(tostring(id))
            local parts, cost = {}, #key + 4
            for _, e in ipairs(out) do
                local j = enc(e)
                if j then
                    if used + cost + #j + 1 > budget then full = true; break end
                    parts[#parts + 1] = j
                    cost = cost + #j + 1
                end
            end
            if #parts > 0 then
                tParts[#tParts + 1] = key .. ":[" .. table.concat(parts, ",") .. "]"
                used = used + cost
            end
        end
        if full then
            -- The next update starts with the source that ran out.
            state.logFitCursor = (start + i) % n
            held = true
            break
        end
    end
    -- Said once a backlog, so a replay that drains over several updates is
    -- visible in the log (and a test of it has something to judge).
    if held and not state.logCapNoted then
        state.logCapNoted = true
        logInfo(string.format("Bridge update at its %d KB cap: the rest of the log backlog goes in the "
            .. "next updates (share %d%%)", math.floor(server.PUSH_CAP / 1024), math.floor(server._pushScale * 100)))
    elseif not held then
        state.logCapNoted = nil
    end
    return "[" .. table.concat(sParts, ",") .. "]", "{" .. table.concat(tParts, ",") .. "}"
end


-- Registered here so server.submitJob is in scope
handlers[proto.MSG.JOB_REQUEST] = function(msg)
    local p    = msg.payload
    local dest = p.destination
    if not dest or not dest.x or not dest.y or not dest.z then
        logWarn("JOB_REQUEST from " .. msg.from .. " missing destination — ignored")
        return
    end
    local id = server.submitJob("DELIVER", {
        items       = p.items or { ["minecraft:cobblestone"] = 1 },
        destination = { x = dest.x, y = dest.y, z = dest.z },
    }, p.priority or 1)
    logInfo(string.format("Remote job from %s → %s (%d,%d,%d)",
        msg.from, id, dest.x, dest.y, dest.z))
end

function server.submitJob(jobType, params, priority)
    local id = jobQueue.add(jobType, params, priority)
    -- Dispatch immediately rather than waiting for the next 2s timer tick
    pcall(dispatcher.tick)
    return id
end

function server.cancelJob(jobId)
    local job = state.jobs[jobId]
    if not job then return false, "not found" end
    if job.status == JOB_STATUS.COMPLETE or job.status == JOB_STATUS.FAILED then
        return false, "already finished"
    end
    -- Marked BEFORE the recall goes out: the miner answers with JOB_FAILED, and
    -- that reaches jobQueue.fail -- and respawnIfOrphaned -- before this
    -- function sets CANCELLED below. The flag is what tells a deliberate stop
    -- from a failure by the time it matters.
    job.cancelledByOperator = true
    if job.assignedTo then
        sendTo(job.assignedTo, proto.MSG.RECALL, proto.payloadRecall("job_cancelled"))
        local t = state.registry[job.assignedTo]
        if t then t.status = proto.STATUS.IDLE; t.jobId = nil end
    end
    job.status = JOB_STATUS.CANCELLED
    jobQueue._hist(jobId, "cancelled", "")
    -- Cancel linked support job too
    if job.linkedJob then server.cancelJob(job.linkedJob) end
    state.miningZones[jobId] = nil
    saveJobs()
    logInfo("Job cancelled: " .. jobId)
    return true
end

-- Every caller is an operator saying "everyone home": the dashboard, the server
-- console, startup_server's manual recall. Until 2026-10-08 it only turned the
-- turtles round and left their jobs open, so a miner that docked with a
-- retryable failure was re-queued and sent straight back out (node_184, 08:39).
-- It now cancels every unfinished job first, through server.cancelJob, so each
-- is final and nothing is left for the dispatcher to hand out.
function server.recallAll(reason)
    local open = {}
    for id, job in pairs(state.jobs) do
        if job.status ~= JOB_STATUS.COMPLETE and job.status ~= JOB_STATUS.FAILED
           and job.status ~= JOB_STATUS.CANCELLED then
            open[#open + 1] = id
        end
    end
    for _, id in ipairs(open) do
        if state.jobs[id].status ~= JOB_STATUS.CANCELLED then server.cancelJob(id) end
    end
    if #open > 0 then
        logWarn(string.format("Recall-all cancelled %d unfinished job(s)", #open))
    end
    sendBroadcast(proto.MSG.RECALL, proto.payloadRecall(reason or "server_recall"))
    logWarn("Recalled all turtles: " .. (reason or "server_recall"))
end

function server.getState() return state end
function server.getLogs()  return state.log end

-- ─── Console Command Handler ─────────────────────────────────────────────────
-- Type commands directly into the server terminal while it runs.
--
--   job <x> <y> <z>   — queue a single delivery job
--   stress             — queue 8 test jobs in a ring ~90 blocks out
--   recall             — recall all turtles
--   jobs               — print pending/active job count
--   help               — list commands

local STRESS_DESTINATIONS = {
    { x = 143, y = 64, z = -2903, label = "N"  },
    { x = 143, y = 64, z = -2723, label = "S"  },
    { x = 233, y = 64, z = -2813, label = "E"  },
    { x =  53, y = 64, z = -2813, label = "W"  },
    { x = 207, y = 64, z = -2877, label = "NE" },
    { x =  79, y = 64, z = -2877, label = "NW" },
    { x = 207, y = 64, z = -2749, label = "SE" },
    { x =  79, y = 64, z = -2749, label = "SW" },
}

local consoleBuffer = ""

local function handleConsoleChar(ch)
    if ch == "\n" or ch == "\r" then return end
    consoleBuffer = consoleBuffer .. ch
end

local function handleConsoleEnter()
    local line = consoleBuffer:match("^%s*(.-)%s*$")  -- trim
    consoleBuffer = ""
    if line == "" then return end

    local parts = {}
    for w in line:gmatch("%S+") do parts[#parts+1] = w end
    local cmd = parts[1] and parts[1]:lower() or ""

    if cmd == "help" then
        print("Commands:")
        print("  job <x> <y> <z>           queue one delivery job")
        print("  mine <x> <z> <r> [scanY]  queue a mining operation")
        print("  stress                    queue 8 test jobs (~90 blocks out)")
        print("  fueltest                  queue job ~80 blocks out to test refueling")
        print("  recall                    recall all turtles")
        print("  jobs                      show job counts")

    elseif cmd == "mine" then
        local cx, cz, r = tonumber(parts[2]), tonumber(parts[3]), tonumber(parts[4])
        local scanY     = tonumber(parts[5]) or 56
        if not (cx and cz and r) then
            print("Usage: mine <centerX> <centerZ> <radius> [scanY]")
        else
            local id = server.submitJob(proto.JOB.MINE, {
                centerX = cx, centerZ = cz, radius = r, scanY = scanY,
            }, 5)
            print(string.format("Mine job %s queued: centre (%d,%d) radius=%d scanY=%d",
                id, cx, cz, r, scanY))
        end

    elseif cmd == "job" then
        local x, y, z = tonumber(parts[2]), tonumber(parts[3]), tonumber(parts[4])
        if not (x and y and z) then
            print("Usage: job <x> <y> <z>")
        else
            local id = server.submitJob("DELIVER", {
                items       = { ["minecraft:cobblestone"] = 64 },
                destination = { x = x, y = y, z = z },
            }, 5)
            print("Queued " .. id .. " -> " .. x .. "," .. y .. "," .. z)
        end

    elseif cmd == "stress" then
        print("Queuing " .. #STRESS_DESTINATIONS .. " stress-test jobs...")
        for i, dest in ipairs(STRESS_DESTINATIONS) do
            local id = server.submitJob("DELIVER", {
                items       = { ["minecraft:cobblestone"] = 64 },
                destination = { x = dest.x, y = dest.y, z = dest.z },
            }, 5)
            print(string.format("  [%d] %s queued -> %s (%d,%d,%d)",
                i, id, dest.label, dest.x, dest.y, dest.z))
        end
        print("Done. Watch the admin monitor.")

    elseif cmd == "fueltest" then
        -- Queue one delivery job ~80 blocks out to test in-field refueling.
        local dest = { x = 143, y = 64, z = -2893 }  -- ~80 blocks north
        local id = server.submitJob("DELIVER", {
            items       = { ["minecraft:cobblestone"] = 1 },
            destination = dest,
        }, 5)
        print(string.format("Fuel test job queued: %s -> (%d,%d,%d)", id, dest.x, dest.y, dest.z))

    elseif cmd == "recall" then
        server.recallAll("console_recall")
        print("Recalled all turtles.")

    elseif cmd == "update" then
        local base = "https://raw.githubusercontent.com/JinxOG/CC-amazon-network/master/"
        local files = {
            "protocol.lua", "waypoints.lua",
            "turtle_base.lua", "delivery_turtle.lua",
            "support_turtle.lua", "warehouse.lua",
            "central_server.lua", "admin_ui.lua",
        }
        print("Run this on each computer to update:")
        print("")
        for _, f in ipairs(files) do
            print("rm " .. f .. " && wget " .. base .. f .. " " .. f)
        end
        print("")
        print("Then reboot each computer.")
        print("(On turtles, delivery_turtle.lua / support_turtle.lua")
        print(" should be saved as startup.lua)")
        print("")
        print("Updating server now...")
        for _, f in ipairs({"protocol.lua","waypoints.lua","central_server.lua"}) do
            if fs.exists(f) then fs.delete(f) end
            shell.run("wget", base .. f, f)
        end
        print("Server files updated — reboot to apply.")

    elseif cmd == "jobs" then
        local pending, active, done = 0, 0, 0
        for _, job in pairs(state.jobs) do
            if     job.status == JOB_STATUS.PENDING     then pending = pending + 1
            elseif job.status == JOB_STATUS.ASSIGNED
                or job.status == JOB_STATUS.IN_PROGRESS then active  = active  + 1
            else                                              done    = done    + 1
            end
        end
        print(string.format("Jobs — pending:%d  active:%d  done:%d", pending, active, done))

    else
        print("Unknown command: " .. line .. "  (type 'help')")
    end
end

-- ─── Main Loop ───────────────────────────────────────────────────────────────

local function checkStaleSupports()
    local cancelled = false
    for _, job in pairs(state.jobs) do
        if (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS)
           and job.params and job.params.masterJobId then
            local master = state.jobs[job.params.masterJobId]
            local masterActive = master
                and (master.status == JOB_STATUS.ASSIGNED
                  or master.status == JOB_STATUS.IN_PROGRESS)
            -- ITS DELIVERY BRINGS IT HOME (R4, 2026-11-17). A delivery recalled on its
            -- way home -- a warehouse timeout -- has its job sent back; recalled as
            -- stale, its support went home alone and, unable to dig, stayed in the
            -- tunnel (sim w3_side_atc, node_56). While its delivery is out and online
            -- the support stays with it (RETURN_TO_DOCK is repeated until heard); it
            -- is recalled once its delivery is home, or gone.
            local partner = job.params.partnerId and state.registry[job.params.partnerId]
            local partnerOut = partner and partner.online and not registry.atDock(partner)
            if not masterActive and partnerOut then
                if not job.staleWaitNoted then
                    job.staleWaitNoted = true
                    logInfo(string.format("Support %s: master %s inactive, but its delivery %s is still out -- left with it",
                        job.id, job.params.masterJobId, tostring(job.params.partnerId)))
                end
            elseif not masterActive then
                logWarn(string.format(
                    "Stale support %s — master %s inactive, recalling",
                    job.id, job.params.masterJobId))
                server.cancelJob(job.id)
                cancelled = true
            end
        end
    end
    if cancelled then saveJobs() end
end

-- Is a wall-clock-scheduled periodic task due?
--
-- `now` and `lastRun` are os.epoch("utc") milliseconds; `intervalSec` is
-- seconds, matching how every interval in CFG is expressed. The unit mismatch
-- is the whole reason this is a named function rather than another inline
-- comparison: there are seven of these in the run loop and a missing *1000
-- silently turns a 30-second poll into a 30-millisecond one.
--
-- Kept at file scope so the test seam can reach it; the callers live inside
-- server.run's closure and cannot be exported.
local function isDue(now, lastRun, intervalSec)
    return (now - lastRun) >= (intervalSec * 1000)
end

-- The main loop's disk tidy: the first loop turn after boot, then once an hour.
-- Here and not inline so its pcall's two locals are not server.run's (see disk).
function disk.tidyIfDue(wc)
    if not isDue(wc, state.lastTidyWC or 0, CFG.DISK_TIDY_INTERVAL) then return end
    local ok, err = pcall(disk.tidy)
    if not ok then logWarn("Disk tidy failed: " .. tostring(err)) end
    state.lastTidyWC = wc
end

-- WHY DID THE LAST RUN END? Said once at boot, into the live log.
--
-- This used to replay the newest crash.log line as "Restarted after a crash"
-- on EVERY boot. After the whole-host outage of 2026-09-30 it announced a crash
-- from 2026-09-06 -- 24 days stale -- and it said the same after the 1.9.121
-- deploy, which was no crash at all. A report that reads identically for a
-- crash, an update and a power cut tells the operator nothing.
--
-- The alive stamp (CFG.ALIVE_FILE, rewritten once a minute) is what separates
-- them: a crash entry newer than the last sign of life is this restart's crash;
-- a new version is an update; anything else is a stop from outside, which our
-- code cannot record because it is not running when it happens.
function server.bootReport(nowMs)
    local now = nowMs or os.epoch("utc")
    local function hhmm(ms)
        local ok, str = pcall(os.date, "!%Y-%m-%d %H:%M", math.floor(ms / 1000))
        return ok and str or tostring(ms)
    end

    local alive, prevVer
    if fs.exists(CFG.ALIVE_FILE) then
        local f = fs.open(CFG.ALIVE_FILE, "r")
        if f then
            local a, v = (f.readAll() or ""):match("^(%d+)%s*(%S*)")
            f.close()
            alive, prevVer = tonumber(a), (v ~= "" and v or nil)
        end
    end

    -- readAll, not readLine: identical on real CC, and the only one the test
    -- stub has -- which is why the old version of this was never exercised.
    local lines = {}
    if fs.exists(CRASH_LOG_FILE) then
        local f = fs.open(CRASH_LOG_FILE, "r")
        if f then
            for line in ((f.readAll() or "") .. "\n"):gmatch("([^\n]*)\n") do
                if line ~= "" then lines[#lines + 1] = line end
            end
            f.close()
        end
    end
    local last    = lines[#lines]
    local crashAt = last and tonumber(last:match("^%[(%d+)"))

    -- NO ALIVE STAMP MEANS NOTHING ON RECORD CAN BE DATED, so check it first.
    -- 1.9.122's first boot (2026-09-30 22:09:57) had no stamp yet and still
    -- announced the 2026-09-06 crash: it read "never stamped" as "any crash may
    -- be ours", which is the very report this function was written to retire.
    local verdict
    if not alive then
        verdict = "unknown"
        logInfo("Restarted — no record of the previous run's last moment "
            .. "(first start with the alive stamp), so its end cannot be named"
            .. (last and ("; newest crash on record, undated against this restart: " .. last) or ""))
    elseif crashAt and crashAt >= alive - 1000 then
        verdict = "crash"
        logWarn("Restarted after a crash — " .. last)
        if #lines > 1 then
            logWarn(string.format("%d crashes recorded in %s so far", #lines, CRASH_LOG_FILE))
        end
    elseif prevVer and prevVer ~= proto.VERSION then
        verdict = "update"
        logInfo(string.format("Restarted into v%s (was v%s) — an update, down %.1f min",
            proto.VERSION, prevVer, (now - alive) / 60000))
    else
        verdict = "external"
        logWarn(string.format(
            "The previous run stopped without recording why — last alive %s UTC, "
            .. "down %.1f min. Nothing in the server crashed: the host, the world "
            .. "or this computer was stopped from outside.",
            hhmm(alive), (now - alive) / 60000))
    end

    -- Keep the file bounded; the disk is shared with zones.dat and jobs.dat.
    if #lines > CRASH_LOG_MAX_LINES then
        local w = fs.open(CRASH_LOG_FILE, "w")
        if w then
            for i = #lines - CRASH_LOG_MAX_LINES + 1, #lines do w.writeLine(lines[i]) end
            w.close()
        end
    end
    return verdict
end

-- The alive stamp itself. Its own function for the same reason as bootReport:
-- a field on `server`, so the main loop gains no locals.
function server.writeAliveStamp(nowMs)
    local f = fs.open(CFG.ALIVE_FILE, "w")
    if f then
        f.write(string.format("%d %s", nowMs or os.epoch("utc"), proto.VERSION))
        f.close()
    end
end

-- THE FLEET UPDATES AFTER THE SERVER HAS RESTARTED, NOT BEFORE.
--
-- An UPDATE_ALL used to fan out to the turtles first and restart the server
-- three seconds later. Each turtle's updater downloads for ~20 s; the server
-- vanished mid-download, the turtle's reconnect abandoned the half-run updater
-- without a word, and the turtle carried on on its old code. 1.9.122 and
-- 1.9.123 each reached ONE turtle of fifteen (2026-09-30, 10-01: all fifteen
-- logged "UPDATE_ALL received" at 00:50:34; only node_145, the fastest, ever
-- rebooted). A second UPDATE_ALL always worked -- because by then the server
-- had nothing left to restart for.
--
-- So the command only stages the fan-out, in a file that survives the reboot.
-- The new server arms it at boot and sends it once the turtles are back.
-- ref: the commit the deploy named. It is kept in the marker so the fan-out
-- after the reboot sends the same commit, and staged for this server's own
-- updater, which runs moments later.
-- A TURTLE THAT NEVER CAME BACK still holds its dock. The registry is rebuilt
-- from REGISTER after every server restart, but dock assignments are saved to
-- disk -- so a turtle lost in the field (four miners after the double world
-- restart of 2026-10-05) is absent from the registry and REMOVE_TURTLE refused
-- it, while its bay stayed reserved for a name that will never return. Miners
-- share the DELIVERY bays, so four lost miners left too few for replacements.
-- Releases whatever dock the name holds in any pool. Returns true if it held one.
-- MINER is a pool of its own since per-bay types (2026-11-10); leaving it out
-- here meant a lost miner's dock was never released.
function server.releaseLostTurtle(tid)
    if type(tid) ~= "string" or tid == "" then return false end
    local released = false
    for _, pool in ipairs({ "DELIVERY", "SUPPORT", "MINER" }) do
        if W.getDockFor(pool, tid) then
            W.releaseDock(pool, tid)
            released = true
        end
    end
    if released then
        logInfo("REMOVE_TURTLE: " .. tid .. " was not registered (lost?) -- its dock is released")
    end
    return released
end

-- The surveyed zone with the most of this ore STILL IN THE GROUND, for the
-- restock watchdog. Counts only the sectors a targeted mine would actually
-- visit (ensureMineZone's targeted branch): not done, and not failed three
-- times. Until 2026-10-06 this summed every sector, so a mined-out zone ranked
-- by what it USED to hold -- and the targeted mine sent there found no sector
-- to mine, finished at once, and the watchdog chose the same zone again.
-- Returns key, count; nil, 0 when no zone has any left.
function server.bestRestockZone(oreName)
    local bestKey, bestCount = nil, 0
    for key, pz in pairs(state.persistentZones) do
        if pz.surveyed then
            local doneSet = {}
            for _, s in ipairs(pz.doneSectors or {}) do doneSet[s.x .. "," .. s.z] = true end
            local fails = pz.sectorFailCount or {}
            local count = 0
            for sKey, oreMap in pairs(pz.sectorOreMap or {}) do
                if not doneSet[sKey] and (fails[sKey] or 0) < 3 then
                    count = count + (oreMap[oreName] or 0)
                end
            end
            if count > bestCount then
                bestCount = count; bestKey = key
            end
        end
    end
    return bestKey, bestCount
end

function server.stageFanOut(ref)
    if not proto.isCommitRef(ref) then ref = nil end
    local f = fs.open(CFG.FANOUT_FILE, "w")
    if f then f.write(ref or "master"); f.close() end
    proto.stageUpdateRef(ref)
    -- NOT written to DEPLOY_REF_FILE here: this runs BEFORE the server's own
    -- update, and a failed update keeps the old code (dropFanOut). Written here,
    -- the next restart named the commit the server had failed to install as the
    -- last deploy, and queued lagging turtles for code ahead of their server
    -- (found 2026-10-28). armFanOut records it once the server has booted on it.
end

function server.armFanOut(nowMs)
    -- The last deploy's commit, for turtles catching up (see registry.update).
    if fs.exists(CFG.DEPLOY_REF_FILE) then
        local g = fs.open(CFG.DEPLOY_REF_FILE, "r")
        local body = g and g.readAll() or ""
        if g then g.close() end
        state.deployRef = proto.isCommitRef(body) and body or nil
    end
    if not fs.exists(CFG.FANOUT_FILE) then return end
    local f = fs.open(CFG.FANOUT_FILE, "r")
    local body = f and f.readAll() or ""
    if f then f.close() end
    state.fanOutRef = proto.isCommitRef(body) and body or nil
    -- Booted on the deploy, so it IS the last deploy now. Kept, unlike the
    -- fan-out marker: a turtle catching up later (registry.update) must be
    -- sent the same commit, however many restarts later that is.
    state.deployRef = state.fanOutRef
    local g = fs.open(CFG.DEPLOY_REF_FILE, "w")
    if g then g.write(state.fanOutRef or "master"); g.close() end
    state.fanOutDueAt = (nowMs or os.epoch("utc")) + CFG.FANOUT_DELAY_SEC * 1000
    logInfo(string.format(
        "Restarted for a deploy -- the fleet is sent UPDATE_ALL in %ds, once its turtles "
        .. "have re-registered", CFG.FANOUT_DELAY_SEC))
end

function server.fanOutIfDue(nowMs)
    if not state.fanOutDueAt or (nowMs or os.epoch("utc")) < state.fanOutDueAt then return end
    state.fanOutDueAt = nil
    pcall(fs.delete, CFG.FANOUT_FILE)
    fanOutUpdateAll(state.fanOutRef)
end

-- AN UNPINNED DEPLOY IS PINNED HERE (2026-10-28). An UPDATE_ALL naming no
-- commit -- the bridge's /self-update sends none -- installed "master" from
-- raw.githubusercontent.com, whose 5-minute cache can hand back the previous
-- release, or a mixture file by file (1.9.127, 2026-10-03); and a turtle busy
-- at the deploy took whatever master was when it next went idle (node_178 got
-- the next, unreleased push 15 hours after 1.9.154). GitHub's API names the
-- commit master points to NOW; pinning the deploy to it makes the server and
-- every turtle, then and later, install exactly that. Called just before the
-- server's own update, which reboots it -- so the yield in http.get costs
-- nothing. If GitHub cannot be asked, the deploy goes ahead as before, unpinned,
-- and says so. Returns the commit the deploy is pinned to, or nil.
function server.pinUnpinnedDeploy()
    local staged = nil
    if fs.exists(CFG.FANOUT_FILE) then
        local f = fs.open(CFG.FANOUT_FILE, "r")
        staged = f and f.readAll() or nil
        if f then f.close() end
    end
    if proto.isCommitRef(staged) then return staged end
    local sha, why = nil, "no http"
    if http and http.get then
        local ok, h, err = pcall(http.get, CFG.MASTER_REF_URL,
            { ["Accept"] = "application/vnd.github.sha", ["User-Agent"] = "turtle-os" })
        if ok and h then
            local body = h.readAll() or ""
            h.close()
            sha = body:match("^%s*(%x+)%s*$")
            if not proto.isCommitRef(sha) then sha, why = nil, "unexpected answer" end
        else
            why = tostring(ok and err or h)
        end
    end
    if not sha then
        logWarn("UPDATE_ALL names no commit, and it could not be pinned (" .. tostring(why)
            .. ") -- installing master as it stands, unpinned")
        return nil
    end
    server.stageFanOut(sha)
    logInfo("UPDATE_ALL named no commit -- pinned to master's commit " .. sha)
    return sha
end

-- The server's own update failed and it is staying on its old code. Sending
-- the fleet new code now would leave it ahead of the server, so it is not sent.
function server.dropFanOut()
    if not fs.exists(CFG.FANOUT_FILE) then return end
    pcall(fs.delete, CFG.FANOUT_FILE)
    logError("The fleet was NOT sent UPDATE_ALL: the server's own update failed, and "
        .. "turtles ahead of their server is worse than both behind.")
end

-- One /state section as JSON, or `fallback` if it cannot be serialised, so a
-- bad shape degrades one field rather than blanking the dashboard. A value not
-- yet known (nil) is the fallback WITHOUT a warning: CC's serialiseJSON raises
-- on a top-level nil, and state.gpsHealth is nil until the first GPS judgement
-- -- 1.9.151 logged "Bridge serialise[gps] failed ... got nil" twice per boot.
local function bridgeJson(val, fallback, label)
    if val == nil then return fallback end
    local ok, r = pcall(textutils.serialiseJSON, val)
    if not ok then
        logWarn("Bridge serialise[" .. label .. "] failed: " .. tostring(r))
        return fallback
    end
    return r
end

-- A section as a JSON object built one entry at a time, slicing every `every`
-- entries (server.slice: the payload build may hand the loop back between them).
-- One entry that will not serialise is dropped with a warning; before, one bad
-- entry made the whole section its fallback.
function server.slicedObjectJSON(map, label, every)
    local keys = {}
    for k in pairs(map or {}) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for i, k in ipairs(keys) do
        local v = map[k]
        if v ~= nil then
            local ok, r = pcall(textutils.serialiseJSON, v)
            if ok then
                parts[#parts + 1] = textutils.serialiseJSON(tostring(k)) .. ":" .. r
            else
                logWarn("Bridge serialise[" .. label .. "." .. tostring(k) .. "] failed: " .. tostring(r))
            end
        end
        if i % (every or 1) == 0 then server.slice() end
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

function server.run()
    state.modem = peripheral.find("modem")
    if not state.modem then
        error("No modem found. Attach a wireless or ender modem.")
    end
    local SERVER_CHANNELS = {
        proto.CH_SERVER, proto.CH_BROADCAST, proto.CH_PRIVATE, proto.CH_WAREHOUSE,
    }
    proto.openChannels(state.modem, SERVER_CHANNELS)

    -- Invariant B, applied to the server. It was written for turtles -- "a
    -- worker must be able to recover a missing modem" -- and the server, which
    -- every worker depends on, never got it. The modem was acquired once at
    -- boot and its channels opened once, with no path back if either was lost.
    --
    -- A deaf server is invisible from every angle that matters. Observed
    -- 2026-09-01: dashboard refreshing normally at 3.6 s, storage polling at
    -- 57 ms, payload assembly at 11 ms, player online, chunks loaded -- and 100
    -- consecutive log lines containing nothing but "RS storage refreshed".
    -- Zero heartbeats, and not even the "heartbeat from unknown node" warning
    -- that an unregistered turtle would produce, because nothing arrived at
    -- all. The fleet had been talking to a server that could not hear it.
    --
    -- This is why only a reboot ever fixed it, and why every fix that shipped
    -- with a restart appeared to work.
    local function ensureModemLive()
        local ok, open = pcall(function()
            return state.modem and state.modem.isOpen(proto.CH_SERVER)
        end)
        if ok and open then return end
        local m = peripheral.find("modem")
        if not m then
            logError("Modem missing — the server cannot hear the fleet")
            return
        end
        state.modem = m
        local ok2, err = pcall(proto.openChannels, m, SERVER_CHANNELS)
        if ok2 then
            logWarn("Modem recovered — channels reopened (was deaf)")
        else
            logError("Modem reopen failed: " .. tostring(err))
        end
    end

    local rsBridge = peripheral.find("rsBridge")
    if rsBridge then
        logInfo("RS Bridge found — storage features enabled")
    else
        logWarn("No RS Bridge found — attach one for storage features")
    end

    -- ── Bridge command dedup ──────────────────────────────────────────────────
    -- If the CC server's HTTP response is lost in transit, the bridge has already
    -- cleared its queue, but a re-send could double-dispatch a command. Guard with
    -- a small cache keyed on the server-assigned timestamp + command type.
    -- Declared before handleBridgeCommand so the UPDATE_ALL branch can capture
    -- it as an upvalue. Acted on in the http_success handler in the main loop.
    local pendingUpdate = false

    -- RS storage snapshot — refreshed every 5s, included in every bridge push.
    -- Craftable index is refreshed separately every 60s (listCraftableItems is slow).
    -- storageJSON is pre-serialised so buildBridgePayload never serialises 300+ items inline.
    local storageItems  = {}
    local craftableMap  = {}
    local storageJSON   = "[]"
    -- Duration of the last rsBridge.listItems call, and the worst seen since
    -- boot. Published as rsPollMs / rsPollWorstMs. The worst matters more than
    -- the last: this fault is intermittent, and a single slow poll is enough to
    -- drop the events that strand the fleet.
    -- THESE TWO NAMES MEASURE THE MOD CALL ONLY, and the name now says so.
    --
    -- W6 caught this on 2026-09-10: rsPollMs wraps the rsBridge.listItems()
    -- pcall, while the loop's timed("refreshStorage", ...) wraps the WHOLE
    -- function -- the call, the walk over ~450 items, and serialiseJSON
    -- producing ~44 KB. Two different spans, one name in conversation, and I
    -- compared an idle figure from the inner span against a loaded figure from
    -- the outer one and published "2.4x worse under load". That comparison was
    -- meaningless.
    --
    -- Split now, because the two halves behave differently and the difference
    -- decides the design: the mod call YIELDS and so inflates when the server is
    -- busy, while the rebuild and serialise are pure Lua and cost the same busy
    -- or idle. Only the flat half can be reasoned about from an idle sample.
    local lastRsPollMs  = -1   -- rsBridge.listItems() alone
    local rsPollWorstMs = -1
    local lastRsBuildMs  = -1  -- rebuild + serialiseJSON, no yield
    local rsBuildWorstMs = -1
    -- Terminate signals received and ignored since boot. Published so the
    -- source can be correlated against Minecraft restarts, /self-update runs
    -- and player activity without reading crash.log after the fact.
    -- Window in which a second Ctrl+T confirms a deliberate stop.
    local TERMINATE_CONFIRM_MS = 3000
    local terminateCount  = 0
    local lastTerminateMs = -1
    -- Item count at the last storage poll that was worth logging. -1 until the
    -- first poll, so the first one always reports.
    local lastLoggedStorageCount = -1
    -- Duration of the last health pass and the worst since boot. The health
    -- pass runs on the same 240s period as the observed failure bursts.
    local lastHealthMs  = -1
    local healthWorstMs = -1
    local storageTs     = 0   -- os.epoch("utc") ms of last successful rsBridge.listItems()

    -- Ore demand watchdog: auto-dispatch targeted mines when storage is low
    local activeAutoMines = {}   -- [oreName] = jobId of the running auto-mine
    -- Re-attach surviving auto-mine jobs after restart so the watchdog doesn't re-dispatch
    for jobId, job in pairs(state.jobs) do
        if job.type == proto.JOB.MINE and job.params and job.params.oreFilter then
            local filter = job.params.oreFilter
            if type(filter) == "table" and #filter == 1 then
                local oreName = filter[1]
                if oreThresholds[oreName] then
                    local s = job.status or ""
                    if s == "PENDING" or s == "ASSIGNED" or s == "IN_PROGRESS" then
                        activeAutoMines[oreName] = jobId
                        logInfo(string.format(
                            "Restored active auto-mine %s → %s (post-restart)", oreName, jobId))
                    end
                end
            end
        end
    end

    local function checkOreThresholds()
        if not next(oreThresholds) then return end
        -- Build fast stock lookup from latest RS snapshot
        -- The warehouse's digest is the better source while it is fresh: this
        -- computer's own snapshot is held off during a job (1.9.114) and, in
        -- the end state, is not taken at all.
        local stockMap = {}
        if state.oreStock and (os.epoch("utc") - (state.oreStockTs or 0) < 180000) then
            for name, amount in pairs(state.oreStock) do stockMap[name] = amount end
        else
            for _, item in ipairs(storageItems) do
                stockMap[item.name] = (stockMap[item.name] or 0) + item.amount
            end
        end
        for oreName, minimum in pairs(oreThresholds) do
            -- Clear completed/failed auto-mines so we can re-dispatch
            local prevId = activeAutoMines[oreName]
            if prevId then
                local pj = state.jobs[prevId]
                if not pj
                   or pj.status == "COMPLETE" or pj.status == "FAILED"
                   or pj.status == "CANCELLED" then
                    activeAutoMines[oreName] = nil
                    prevId = nil
                end
            end
            if not prevId then
                local current = stockMap[oreName] or 0
                if current < minimum then
                    local bestKey, bestCount = server.bestRestockZone(oreName)
                    if bestKey then
                        local pz = state.persistentZones[bestKey]
                        local rb = pz.rawBounds
                        if not rb and pz.bounds then
                            rb = { x1=pz.bounds.x1+SCAN_RADIUS, z1=pz.bounds.z1+SCAN_RADIUS,
                                   x2=pz.bounds.x2-SCAN_RADIUS, z2=pz.bounds.z2-SCAN_RADIUS }
                        end
                        if rb then
                            local id = server.submitJob(proto.JOB.MINE, {
                                x1            = rb.x1, z1 = rb.z1,
                                x2            = rb.x2, z2 = rb.z2,
                                sharedZoneKey = bestKey,
                                oreFilter     = { oreName },
                            }, 3)   -- priority 3 = higher than manual (5) = dispatched first
                            activeAutoMines[oreName] = id
                            logInfo(string.format(
                                "Auto-mine %s: %s=%d/%d — zone %s (~%d ore)",
                                id, oreName, current, minimum, bestKey, bestCount))
                        end
                    else
                        logWarn(string.format(
                            "Ore threshold: %s at %d/%d but no surveyed zone has it — survey first",
                            oreName, current, minimum))
                    end
                end
            end
        end
    end

    local function refreshCraftable()
        if not rsBridge then return end
        if mineJobLive() then return end   -- see refreshStorage below
        -- And not while the warehouse is alive (W6, 2026-10-12): it already
        -- sends the craftable flag, so this enumeration is only the fallback.
        -- Between rounds it still ran every 60 s -- one of the original four
        -- stalls, 588 ms. Same guard and window as refreshStorage's.
        if os.epoch("utc") - (state.storageSenderSeenAt or 0) < 180000 then return end
        local ok, craft = pcall(server.keepEvents, function() return rsBridge.listCraftableItems() end)
        if ok and type(craft) == "table" then
            craftableMap = {}
            for _, item in ipairs(craft) do
                if item.name then craftableMap[item.name] = true end
            end
        end
    end

    local function refreshStorage()
        if not rsBridge then
            rsBridge = peripheral.find("rsBridge")
            if not rsBridge then return end
            logInfo("RS Bridge re-acquired")
        end

        -- NOT WHILE THE FLEET IS MINING (1.9.114, W6's proposal).
        --
        -- The enumeration below is what goes deaf, and a mining fleet is what
        -- it goes deaf ON: every long stall in the record is this call, and the
        -- worst of them land in the middle of a job. Skipping it during a job
        -- costs freshness, not correctness -- /state publishes storageTs, so the
        -- dashboard shows the snapshot's age rather than a wrong number, and
        -- craftItem is a command, not a read.
        --
        -- THE COST, ACCEPTED KNOWINGLY: checkOreThresholds stops seeing stock
        -- move during a job, so a threshold crossed mid-job is acted on when
        -- the job ends. Its decision is "dispatch more mining", which is the one
        -- moment it is least needed (W6, 2026-09-22; W3 agreed).
        --
        -- IT IS A STOPGAP AND DOES NOT CLOSE THE CARD. 15 of 144 stalls had no
        -- miner within a minute of them and still ran up to 11.9 s, including
        -- one with the fleet parked. A stall count that falls during mining
        -- measures this guard, not the storage network.
        -- The warehouse is sending snapshots (1.9.115), so this computer has no
        -- reason to enumerate at all. Fresh means within two minutes: longer
        -- than that and the warehouse has stopped, in which case the local poll
        -- is the fallback -- still held off during a job, which is 1.9.114.
        -- STOOD DOWN WHILE THE WAREHOUSE IS ALIVE (1.9.115).
        --
        -- Keyed on liveness, not on the digest's age: W6's sender skips a poll
        -- while a delivery handshake is in flight, and its step timeout is
        -- 120 s. Keyed on age, a slow delivery would age the digest past the
        -- threshold and restart enumeration HERE at exactly the moment the
        -- warehouse is busy -- both halves correct, the pair worse than either.
        -- 180 s clears that worst case with margin; the keepalive is what keeps
        -- it refreshed.
        if os.epoch("utc") - (state.storageSenderSeenAt or 0) < 180000 then return end

        if mineJobLive() then
            local now = os.epoch("utc")
            if now - (lastStorageHoldLog or 0) > 300000 then
                lastStorageHoldLog = now
                logInfo("Storage poll held off while a MINE job runs — snapshot ages, storageTs shows it")
            end
            return
        end
        -- listItems is a peripheral call and therefore synchronous: the server
        -- processes no events while it runs, and CC drops what arrives. Timed
        -- separately from the rest of this function because the suspicion is
        -- specifically the mod call, not the table walk after it.
        --
        -- Measured once at 37 ms by the server operator. That was a single
        -- sample on an idle system. The live log alternates "RS storage
        -- refreshed" with "Bridge push timed out" one-for-one, which is what it
        -- would look like if this call were eating the window the push
        -- completion arrives in.
        local rsStart = os.epoch("utc")
        local ok, raw = pcall(server.keepEvents, function() return rsBridge.listItems() end)
        lastRsPollMs = os.epoch("utc") - rsStart
        if lastRsPollMs > rsPollWorstMs then rsPollWorstMs = lastRsPollMs end
        if not ok then
            logWarn("RS listItems failed: " .. tostring(raw))
            rsBridge = nil   -- force re-acquire next cycle
            return
        end
        if type(raw) ~= "table" then
            logWarn("RS listItems returned non-table: " .. type(raw))
            return
        end
        local buildStart = os.epoch("utc")
        local result = {}
        for _, item in ipairs(raw) do
            if item.name then
                table.insert(result, {
                    name        = item.name,
                    displayName = item.displayName or item.name,
                    amount      = item.amount or item.count or 0,
                    craftable   = craftableMap[item.name] or false,
                })
            end
        end
        storageItems = result
        storageJSON  = textutils.serialiseJSON(result)
        storageTs    = os.epoch("utc")
        lastRsBuildMs = storageTs - buildStart
        if lastRsBuildMs > rsBuildWorstMs then rsBuildWorstMs = lastRsBuildMs end

        -- Log only when the item count actually moves.
        --
        -- This ran every 5s unconditionally, which is 12 lines a minute into a
        -- 100-line window. Measured 2026-09-01: 51 of the last 100 server log
        -- lines were this one message, and the entire visible history was
        -- 2.2 minutes long. A fault that builds over days is invisible through
        -- a two-minute window, and this is the direct reason a week of
        -- diagnosis kept starting from scratch — every attempt to read what had
        -- happened found only storage polls.
        --
        -- P7 says the system must be able to report its own degradation. A log
        -- that overwrites itself faster than anyone can look at it reports
        -- nothing. Silence on an unchanged poll is not lost information: the
        -- count is already published continuously as storageTs and the storage
        -- payload, where a stalled poll shows up as a stale timestamp.
        local n = #storageItems
        if n ~= lastLoggedStorageCount then
            logInfo(string.format("RS storage: %d items (was %s)",
                n, lastLoggedStorageCount < 0 and "first poll" or tostring(lastLoggedStorageCount)))
            lastLoggedStorageCount = n
        end
    end

    local recentCmds = {}
    local function isDuplicate(cmd)
        local key = server.cmdKey(cmd)
        if recentCmds[key] then return true end
        recentCmds[key] = true
        -- Prune entries older than 60s (cmd.ts is a Unix ms timestamp from server.js).
        local now = os.epoch("utc") / 1000
        for k, _ in pairs(recentCmds) do
            local ts = (tonumber(k:match("^(%d+)")) or 0) / 1000
            if now - ts > 60 then recentCmds[k] = nil end
        end
        return false
    end

    -- ── Bridge command handler ────────────────────────────────────────────────
    -- Called for each command the dashboard queued since the last push.
    -- Commands arrive in the response body of the /update POST.
    local function handleBridgeCommand(cmd)
        if isDuplicate(cmd) then
            logInfo("Bridge cmd: duplicate ignored (" .. tostring(cmd.type) .. ")")
            return
        end
        local t = cmd.type or ""
        local p = cmd.params or {}
        logInfo("Bridge cmd: " .. t)

        if t == "DISPATCH_DELIVERY" then
            local x = tonumber(p.x)
            local y = tonumber(p.y) or 67
            local z = tonumber(p.z)
            if not (x and z) then
                logWarn("DISPATCH_DELIVERY: missing x/z coords — ignored")
                return
            end
            local id = server.submitJob(proto.JOB.DELIVER, {
                items       = { ["minecraft:cobblestone"] = 1 },
                destination = { x = x, y = y, z = z },
            }, 5)
            logInfo(string.format("Dashboard dispatch: %s → %d,%d,%d", id, x, y, z))

        elseif t == "RECALL" or t == "RECALL_TURTLE" then
            local tid = p.turtleId
            if tid and state.registry[tid] then
                sendTo(tid, proto.MSG.RECALL, proto.payloadRecall(p.reason or "admin_recall"))
                logInfo("Dashboard recall: " .. tid)
            else
                logWarn("RECALL: turtle not found: " .. tostring(tid))
            end

        elseif t == "HOLD_TURTLE" then
            if p.turtleId then registry.hold(p.turtleId, p.reason)
            else logWarn("HOLD_TURTLE: no turtleId") end

        elseif t == "RELEASE_TURTLE" then
            if p.turtleId then registry.release(p.turtleId)
            else logWarn("RELEASE_TURTLE: no turtleId") end

        elseif t == "RE_REGISTER_TURTLE" then
            local tid = p.turtleId
            if tid and state.registry[tid] then
                sendTo(tid, proto.MSG.RE_REGISTER, {})
                logInfo("Re-registration requested: " .. tid ..
                    " (status " .. tostring(state.registry[tid].status) .. ")")
            else
                logWarn("RE_REGISTER_TURTLE: turtle not found: " .. tostring(tid))
            end

        elseif t == "REBOOT_TURTLE" then
            local tid = p.turtleId
            if tid and state.registry[tid] then
                sendTo(tid, proto.MSG.REBOOT, {})
                logInfo("Reboot requested: " .. tid ..
                    " (status " .. tostring(state.registry[tid].status) .. ")")
            else
                logWarn("REBOOT_TURTLE: turtle not found: " .. tostring(tid))
            end

        elseif t == "RECALL_ALL" then
            server.recallAll(p.reason or "admin_recall")

        elseif t == "UPDATE_ALL" then
            -- The fleet is told AFTER the server restarts onto the new code --
            -- see server.stageFanOut. fanOutUpdateAll still does the sending,
            -- idle turtles at once and busy ones when they next report idle.
            server.stageFanOut(p.ref)

            -- Flag for self-update; acted on in the http_success handler
            -- after the bridge response is fully processed.
            logWarn("UPDATE_ALL — self-update queued...")
            pendingUpdate = true

        elseif t == "DUMP_ZONE_ORE_MAP" then
            dumpZoneOreMap(p.zoneKey, p.limit)

        elseif t == "CLEAR_SECTOR_FAILS" then
            clearSectorFails(p.zoneKey, tonumber(p.x), tonumber(p.z))

        elseif t == "CANCEL_JOB" then
            local jobId = p.jobId
            if jobId then
                local ok, reason = server.cancelJob(jobId)
                if ok then
                    logInfo("Dashboard cancelled job: " .. tostring(jobId))
                else
                    logWarn("Dashboard cancel " .. tostring(jobId) .. ": " .. tostring(reason))
                end
            end

        elseif t == "SET_IDLE" then
            local tid = p.turtleId
            if tid and state.registry[tid] then
                state.registry[tid].status = proto.STATUS.IDLE
                state.registry[tid].jobId  = nil
                logInfo("Dashboard set idle: " .. tid)
            else
                logWarn("SET_IDLE: turtle not found: " .. tostring(tid))
            end

        elseif t == "FORCE_REFUEL" then
            local tid = p.turtleId
            local tr  = tid and state.registry[tid]
            if tr then
                if tr.status == proto.STATUS.IDLE then
                    sendTo(tid, proto.MSG.FORCE_REFUEL, {})
                    logInfo("FORCE_REFUEL sent to idle turtle: " .. tid)
                else
                    -- Busy turtle: recall it so it returns to dock and auto-refuels
                    sendTo(tid, proto.MSG.RECALL, proto.payloadRecall("force_refuel"))
                    logInfo("FORCE_REFUEL → RECALL sent to busy turtle: " .. tid)
                end
            else
                logWarn("FORCE_REFUEL: turtle not found: " .. tostring(tid))
            end

        elseif t == "MOVE_ANDROID" then
            local aid = p.androidId
            local tr  = aid and state.registry[aid]
            if tr and tr.role == proto.ROLE.ANDROID then
                local tx = tonumber(p.x) or (tr.position and tr.position.x + tonumber(p.dx or 0))
                local ty = tonumber(p.y) or (tr.position and tr.position.y) or 67
                local tz = tonumber(p.z) or (tr.position and tr.position.z + tonumber(p.dz or 0))
                local jobId = "move_" .. tostring(os.epoch("utc"))
                sendTo(aid, proto.MSG.JOB_ASSIGN,
                    proto.payloadJobAssign(jobId, "MOVE", { x = tx, y = ty, z = tz }))
                logInfo(string.format("MOVE_ANDROID: %s → %.0f,%.0f,%.0f", aid, tx, ty, tz))
            else
                logWarn("MOVE_ANDROID: android not found: " .. tostring(aid))
            end

        elseif t == "RESET_STATUS" then
            local count = 0
            for _, tr in pairs(state.registry) do
                tr.status = proto.STATUS.IDLE
                tr.jobId  = nil
                count = count + 1
            end
            logInfo(string.format("Dashboard: reset %d turtle(s) to IDLE", count))

        elseif t == "CLEAR_JOBS" then
            local count = 0
            for _, job in pairs(state.jobs) do
                -- Recall any turtle currently assigned to this job
                if job.assignedTo and
                   (job.status == "ASSIGNED" or job.status == "IN_PROGRESS") then
                    sendTo(job.assignedTo, proto.MSG.RECALL, proto.payloadRecall("jobs_cleared"))
                    local tr = state.registry[job.assignedTo]
                    if tr then tr.status = proto.STATUS.IDLE; tr.jobId = nil end
                    -- also recall the paired support turtle, otherwise it
                    -- keeps flying with no delivery partner.
                    if job.linkedJob then
                        local linked = state.jobs[job.linkedJob]
                        if linked and linked.assignedTo then
                            sendTo(linked.assignedTo, proto.MSG.RECALL, proto.payloadRecall("jobs_cleared"))
                            local st = state.registry[linked.assignedTo]
                            if st then st.status = proto.STATUS.IDLE; st.jobId = nil end
                        end
                    end
                end
                count = count + 1
            end
            state.jobs = {}
            saveJobs()
            -- Mining zones are a separate table keyed by jobId. Wiping
            -- state.jobs without them stranded the zone: observed live as
            -- job_0666 reporting status=ACTIVE phase=MINE done=1/8 with no job
            -- record and its miner idle at the dock. Nothing could clear it --
            -- DELETE_MINE_ZONE refuses while a miningZones entry references the
            -- key, and loadMiningZones only drops it on the next restart.
            state.miningZones = {}
            saveMiningZones()
            -- Release every turtle still pointing at a cleared job. The loop
            -- above only resets turtles whose job was ASSIGNED or IN_PROGRESS,
            -- so a miner whose job had already FAILED kept a stale jobId
            -- indefinitely and showed a job on the dashboard while idle
            -- (observed live on two miners).
            for _, tr in pairs(state.registry) do
                if tr.jobId then tr.jobId = nil end
            end
            logInfo(string.format("Dashboard: cleared %d job(s), zones and turtle job refs", count))

        elseif t == "DELETE_MINE_ZONE" then
            local key = p.key
            if not key then
                logWarn("DELETE_MINE_ZONE: missing key")
                return
            end
            -- Block deletion if a live job is currently using this zone
            for jid, z in pairs(state.miningZones) do
                if z.persistentKey == key then
                    logWarn(string.format("DELETE_MINE_ZONE: zone %s has active job %s — blocked", key, jid))
                    return
                end
            end
            if state.persistentZones[key] then
                state.persistentZones[key] = nil
                savePersistentZones(key)
                logInfo("Dashboard: deleted mine zone " .. key)
            else
                logWarn("DELETE_MINE_ZONE: zone not found: " .. key)
            end

        elseif t == "REMOVE_TURTLE" then
            local tid = p.turtleId
            local tr  = state.registry[tid]
            if not tr then
                -- Not registered is not the same as not holding a dock: see
                -- server.releaseLostTurtle.
                if not server.releaseLostTurtle(tid) then
                    logWarn("REMOVE_TURTLE: turtle not found: " .. tostring(tid))
                end
                return
            end
            -- Cancel active job and recall the linked partner
            for _, job in pairs(state.jobs) do
                if job.assignedTo == tid and
                   (job.status == "ASSIGNED" or job.status == "IN_PROGRESS") then
                    job.status = "CANCELLED"
                    if job.linkedJob then
                        local linked = state.jobs[job.linkedJob]
                        if linked and linked.assignedTo then
                            sendTo(linked.assignedTo, proto.MSG.RECALL,
                                proto.payloadRecall("turtle_removed"))
                            local st = state.registry[linked.assignedTo]
                            if st then st.status = proto.STATUS.IDLE; st.jobId = nil end
                            linked.status = "CANCELLED"
                        end
                    end
                end
            end
            -- Every pool, not tr.role's: a role is not a dock type (a LOADER has
            -- none) and a misplaced turtle holds a dock of another type.
            W.releaseAllDocks(tid)
            state.registry[tid] = nil
            logInfo("Dashboard removed turtle from fleet: " .. tid)

        elseif t == "REASSIGN_BAY" then
            local tid = p.turtleId
            local bay = tonumber(p.bay)
            local tr  = state.registry[tid]
            if not tr then
                logWarn("REASSIGN_BAY: turtle not found: " .. tostring(tid))
                return
            end
            if not bay then
                logWarn("REASSIGN_BAY: invalid bay number for " .. tostring(tid))
                return
            end
            -- Cancel any active job so it is not re-dispatched when the turtle
            -- reboots. Also recall the partner if one exists.
            for _, job in pairs(state.jobs) do
                if job.assignedTo == tid and
                   (job.status == "ASSIGNED" or job.status == "IN_PROGRESS") then
                    job.status = "CANCELLED"
                    if job.linkedJob then
                        local linked = state.jobs[job.linkedJob]
                        if linked and linked.assignedTo then
                            sendTo(linked.assignedTo, proto.MSG.RECALL,
                                proto.payloadRecall("partner_bay_reassigned"))
                            local st = state.registry[linked.assignedTo]
                            if st then st.status = proto.STATUS.IDLE; st.jobId = nil end
                            linked.status = "CANCELLED"
                        end
                    end
                end
            end
            -- Recall the turtle so it stops whatever it is doing and idles.
            sendTo(tid, proto.MSG.RECALL, proto.payloadRecall("bay_reassigned"))
            tr.jobId = nil
            -- Reassign the dock slot.
            -- By dock type, not role: nil for a LOADER, which has no dock.
            local newDock = W.assignDockAt(W.dockTypeFor(tr.role), tid, bay)
            if newDock then
                tr.dock = newDock
                logInfo(string.format("Dashboard reassigned %s → bay %d%s (recalled)",
                    tid, newDock.bay, newDock.row))
            else
                logWarn(string.format("REASSIGN_BAY: no free slot at bay %d for %s [%s]",
                    bay, tid, tr.role))
            end

        elseif t == "ORDER_DELIVERY" then
            local dest  = p.destination
            local items = p.items
            if not dest or not dest.x or not dest.z or not items or #items == 0 then
                logWarn("ORDER_DELIVERY: missing destination or items"); return
            end
            -- Trigger RS autocraft for items that need it
            if rsBridge then
                for _, item in ipairs(items) do
                    if item.craft then
                        local ok, res = pcall(server.keepEvents, function()
                            return rsBridge.craftItem({ name = item.name, count = item.count })
                        end)
                        if ok then
                            logInfo(string.format("Craft queued: %d × %s (%s)", item.count, item.name, tostring(res)))
                        else
                            logWarn(string.format("Craft failed: %s — %s", item.name, tostring(res)))
                        end
                    end
                end
            end
            local itemsDict = {}
            for _, item in ipairs(items) do
                if (item.count or 0) > 0 then
                    itemsDict[item.name] = (itemsDict[item.name] or 0) + item.count
                end
            end
            if next(itemsDict) == nil then
                logWarn("ORDER_DELIVERY: all items have count 0"); return
            end
            local id = server.submitJob(proto.JOB.DELIVER, {
                items       = itemsDict,
                destination = { x = dest.x, y = dest.y or 67, z = dest.z },
            }, p.priority or 5)
            logInfo(string.format("Dashboard order %s → %d,%d,%d (%d types)",
                id, dest.x, dest.y or 67, dest.z, #items))

        elseif t == "ORDER_MINE" then
            local x1 = tonumber(p.x1)
            local z1 = tonumber(p.z1)
            local x2 = tonumber(p.x2)
            local z2 = tonumber(p.z2)
            if not (x1 and z1 and x2 and z2) then
                logWarn("ORDER_MINE: missing corner coordinates (need x1,z1,x2,z2)"); return
            end
            local allSectors, bx1, bz1, bx2, bz2 = buildSectorGrid(
                math.floor(x1), math.floor(z1), math.floor(x2), math.floor(z2))
            local sectorCount = #allSectors
            -- One job per miner; they share the zone's sector queue by reference.
            --
            -- This used to be floor(sectorCount / 4), which silently capped the
            -- fleet at one miner per four sectors: a 5-sector order got exactly
            -- ONE turtle however many were idle, and 8 sectors were needed before
            -- a second was ever created. p.minerCount was only a ceiling on that
            -- result, so asking for more had no effect -- and the dashboard never
            -- sent it, so every order hit the default.
            --
            -- Now: one miner per SECTORS_PER_MINER sectors rounded up, capped by
            -- the size of the miner fleet. Dispatching more jobs than there are
            -- miners would just leave them PENDING and clutter the job board,
            -- since a shared zone's sector queue drains just as fast either way.
            local fleetMiners = 0
            for _, t in pairs(state.registry) do
                if t.role == proto.ROLE.MINER then fleetMiners = fleetMiners + 1 end
            end
            local byRatio    = math.ceil(sectorCount / SECTORS_PER_MINER)
            local ceiling    = tonumber(p.minerCount) or fleetMiners
            local minerCount = math.max(1, math.min(byRatio, ceiling, math.max(fleetMiners, 1)))
            local zoneKey     = computeZoneKey(bx1, bz1, bx2, bz2)
            for i = 1, minerCount do
                local id = server.submitJob(proto.JOB.MINE, {
                    x1 = math.floor(x1), z1 = math.floor(z1),
                    x2 = math.floor(x2), z2 = math.floor(z2),
                    -- All jobs carry the key; first caller creates zone, rest join it
                    sharedZoneKey = zoneKey,
                }, 5)
                logInfo(string.format(
                    "Dashboard mine %s [%d/%d] → (%d,%d)→(%d,%d) sectorCount=%d (1 miner per %d sectors, fleet=%d)",
                    id, i, minerCount, x1, z1, x2, z2, sectorCount,
                    SECTORS_PER_MINER, fleetMiners))
            end

        elseif t == "ORDER_SURVEY" then
            local x1 = tonumber(p.x1)
            local z1 = tonumber(p.z1)
            local x2 = tonumber(p.x2)
            local z2 = tonumber(p.z2)
            if not (x1 and z1 and x2 and z2) then
                logWarn("ORDER_SURVEY: missing corner coordinates (need x1,z1,x2,z2)"); return
            end
            local id = server.submitJob(proto.JOB.MINE, {
                x1 = math.floor(x1), z1 = math.floor(z1),
                x2 = math.floor(x2), z2 = math.floor(z2),
                surveyOnly = true,
            }, 5)
            logInfo(string.format("Dashboard survey %s → (%d,%d) to (%d,%d)",
                id, x1, z1, x2, z2))

        elseif t == "ORDER_TARGETED_MINE" then
            local zoneKey   = p.zoneKey
            local oreFilter = p.oreFilter
            if not zoneKey or type(oreFilter) ~= "table" or #oreFilter == 0 then
                logWarn("ORDER_TARGETED_MINE: missing zoneKey or oreFilter"); return
            end
            local pz = state.persistentZones[zoneKey]
            if not pz or not pz.surveyed then
                logWarn("ORDER_TARGETED_MINE: zone not found or not surveyed: "
                    .. tostring(zoneKey)); return
            end
            local rb = pz.rawBounds
            if not rb and pz.bounds then
                rb = { x1=pz.bounds.x1+SCAN_RADIUS, z1=pz.bounds.z1+SCAN_RADIUS,
                       x2=pz.bounds.x2-SCAN_RADIUS, z2=pz.bounds.z2-SCAN_RADIUS }
            end
            if not rb then
                logWarn("ORDER_TARGETED_MINE: zone has no bounds: " .. tostring(zoneKey)); return
            end
            local id = server.submitJob(proto.JOB.MINE, {
                x1            = rb.x1, z1 = rb.z1,
                x2            = rb.x2, z2 = rb.z2,
                sharedZoneKey = zoneKey,
                oreFilter     = oreFilter,
            }, 5)
            logInfo(string.format("Dashboard targeted mine %s → zone %s [%s]",
                id, zoneKey, table.concat(oreFilter, ",")))

        elseif t == "SET_ORE_THRESHOLD" then
            local name    = p.name
            local minimum = tonumber(p.minimum)
            if not name or not minimum or minimum <= 0 then
                logWarn("SET_ORE_THRESHOLD: invalid name or minimum"); return
            end
            oreThresholds[name] = minimum
            state.watchlistDirty = true
            saveOreThresholds()
            logInfo(string.format("Ore threshold set: %s → %d", name, minimum))

        elseif t == "REMOVE_ORE_THRESHOLD" then
            local name = p.name
            if not name then logWarn("REMOVE_ORE_THRESHOLD: missing name"); return end
            oreThresholds[name] = nil
            state.watchlistDirty = true
            saveOreThresholds()
            logInfo("Ore threshold removed: " .. tostring(name))

        else
            logWarn("Unknown bridge command: " .. tostring(t))
        end
    end

    -- ── Bridge state builder ───────────────────────────────────────────────────
    -- Serialises current server state to a JSON string.
    -- HTTP is handled by startBridgePush (async) and the http_success /
    -- http_failure event handlers in the main loop — no parallel.waitForAny.

    -- Duration of the last assembly, published as pushBuildMs. -1 until the
    -- first build completes.
    local lastBuildMs = -1
    -- THE SLICED BUILD, in one table: server.run is close to CC's 200-local limit
    -- (tests/test_cc_local_limit.lua). build = the task in progress; worst and
    -- slices = this build's longest slice (the deaf window) and slice count;
    -- lastWorst / lastSlices = the last finished build's, published in /state.
    local bb = { build = nil, since = 0, worst = 0, slices = 0, lastWorst = -1, lastSlices = -1, at = 0, queued = false }

    local function buildBridgePayload()
        local buildStartMs = os.epoch("utc")
        local turtles = {}
        local nowMs = os.epoch("utc")
        -- Ids first: the build hands the loop back between slices (server.slice),
        -- and a turtle registering meanwhile must not be added under a live pairs().
        local regIds = {}
        for id in pairs(state.registry) do regIds[#regIds + 1] = id end
        for regN, id in ipairs(regIds) do
            if regN % 20 == 0 then server.slice() end
            local t = state.registry[id]
            if not t then goto next_turtle end
            -- Skip retrieved loaders. checkTimeouts deletes them too, but it
            -- runs on the health timer; filtering here clears them from the map
            -- within one bridge push instead of up to a health cycle later.
            if loaderIsStale(t, nowMs) then goto next_turtle end
            turtles[id] = {
                role    = t.role,
                status  = t.status,
                fuel    = t.fuel,
                jobId   = t.jobId,
                online  = t.online,
                version = t.version,
                -- Solo-miner telemetry (Task 7). nil/false for every other
                -- role, so the dashboard falls back to today's plain
                -- "offline" for delivery/support turtles.
                -- chunk is flattened to scalars (chunkX/chunkZ), same as
                -- dock -> dockX/dockZ/dockJX and position -> x/y/z above:
                -- every other value here is a scalar, and js(turtles, ...)
                -- serialises the whole turtles table under one pcall, so one
                -- unvalidated nested table from a single turtle would blank
                -- out every turtle (delivery included) rather than just that
                -- turtle's chunk field.
                phase    = t.phase,
                phaseAt  = t.phaseAt or 0,
                -- Why an idle turtle is not being given work. Without this a
                -- miner held back after refusing a job looks identical to one
                -- that simply has not been picked yet, which is what made
                -- "only one turtle went out" so hard to explain.
                blockReason = t.dispatchBlockReason or nil,
                blockedUntil = t.dispatchBlockedUntil or nil,
                -- An operator's hold (HOLD_TURTLE), with its reason.
                held = state.operatorHolds and state.operatorHolds[id] or nil,
                -- Docked since its last job: a delivery or support is only offered work so (getIdle's
                -- dockOk). Only when set (payload size).
                dockedSinceJob = t.dockedSinceJob and true or nil,
                -- Set only for a hardware fault: something only a person in the
                -- world can fix. Distinct from a timed bench, which clears itself.
                needsHands = t.needsHands or t.ledgerNeedsHands or nil,
                commsGap = t.commsGap and true or false,
                -- Scalar, like everything else here. Step 2 of the channel
                -- rollout is gated on every turtle showing one.
                privateChannel = t.privateChannel,
                chunkX   = t.chunk and t.chunk.cx or nil,
                chunkZ   = t.chunk and t.chunk.cz or nil,
                dock    = t.dock and string.format("bay%d%s", t.dock.bay, t.dock.row) or nil,
                dockX   = t.dock and t.dock.x or nil,
                dockZ   = t.dock and t.dock.z or nil,
                dockJX  = t.dock and t.dock.junction and t.dock.junction.x or nil,
                x       = t.position and t.position.x or nil,
                y       = t.position and t.position.y or nil,
                z       = t.position and t.position.z or nil,
            }
            ::next_turtle::
        end
        -- Serialize jobs per-entry. If an individual entry fails, sanitize it
        -- field-by-field, dropping any value that is a non-serialisable table.
        local function buildJobsJSON(jobMap)
            local parts = {}
            local jobN = 0
            for id, j in pairs(jobMap) do
                jobN = jobN + 1
                if jobN % 25 == 0 then server.slice() end
                local supportId = nil
                if j.linkedJob and jobMap[j.linkedJob] then
                    supportId = jobMap[j.linkedJob].assignedTo
                end
                local dest = j.params and j.params.destination or nil
                local e = {
                    id          = id,
                    status      = j.status,
                    assignedTo  = j.assignedTo,
                    type        = j.type,
                    linkedJob   = j.linkedJob,
                    supportId   = supportId,
                    destination = dest,
                    zoneKey     = j.params and j.params.sharedZoneKey or nil,
                }
                local ok_e, r_e = pcall(textutils.serialiseJSON, e)
                if ok_e then
                    table.insert(parts, r_e)
                else
                    -- Per-field sanitization: drop any field whose value is a
                    -- non-serialisable table and record exactly which one it is
                    local safe = {}
                    for k, v in pairs(e) do
                        if type(v) ~= "table" then
                            safe[k] = v
                        else
                            local ok_v, _ = pcall(textutils.serialiseJSON, v)
                            if ok_v then
                                safe[k] = v
                            else
                                logWarn("Bridge: job[" .. tostring(id) .. "]." .. tostring(k) ..
                                        " has mixed keys — dropped")
                            end
                        end
                    end
                    local ok_s, r_s = pcall(textutils.serialiseJSON, safe)
                    if ok_s then table.insert(parts, r_s) end
                end
            end
            return "[" .. table.concat(parts, ",") .. "]"
        end

        -- Only send active jobs to the bridge. Completed/failed jobs accumulate
        -- unboundedly in memory; serialising all of them every few seconds grows
        -- O(n) with the number of past mining cycles and eventually blocks the
        -- event loop long enough to drop consecutive heartbeats.
        local activeJobs = {}
        for id, j in pairs(state.jobs) do
            if j.status == JOB_STATUS.PENDING
            or j.status == JOB_STATUS.ASSIGNED
            or j.status == JOB_STATUS.IN_PROGRESS then
                activeJobs[id] = j
            end
        end
        local jobs = buildJobsJSON(activeJobs)
        -- Build mineZones summary for the dashboard overlay (active + historical)
        -- ONLY WHAT CHANGED (2026-11-18, SPEC-OWNER's ruling (a) after 24h-b: zones
        -- were 341 KB of the payload, every zone rebuilt and re-serialised every
        -- push). Active zones are sent every push; a historical zone only when its
        -- numbers moved; every key is listed so the bridge drops a zone that went.
        -- All of them every 20th push and after a bridge restart (noteBridgeBoot).
        local mineZones = {}
        local zoneKeyList = {}
        server._pushN = (server._pushN or 0) + 1
        local fullZones = state.zoneSentSig == nil or server._pushN % 20 == 1
        state.zoneSentSig = state.zoneSentSig or {}
        -- Active zones — keyed by jobId
        -- Shallow-copy a table so serialiseJSON sees distinct objects even when
        -- multiple jobs share the same zone (Lua table reference semantics).
        local function cp(t)
            if type(t) ~= "table" then return t end
            local c = {}; for k,v in pairs(t) do c[k] = v end; return c
        end
        local activeKeys = {}
        local zoneIds = {}
        for jid in pairs(state.miningZones) do zoneIds[#zoneIds + 1] = jid end
        for _, jid in ipairs(zoneIds) do
          server.slice()
          local z = state.miningZones[jid]
          if z then
            -- Use ore-based pct during mine/rescan once oreFound is populated;
            -- fall back to sector-based during survey (no ore data yet).
            local pct
            if z.phase == "SURVEY" or not next(z.oreFound or {}) then
                pct = z.total > 0 and math.floor(z.done / z.total * 100) or 0
            else
                pct = orePct(z.oreFound, z.oreMined) or 0
            end
            -- ETA: time to finish the CURRENT PHASE, from measured sector times.
            -- Scoped to the phase rather than the whole job because estimating
            -- MINE from SURVEY samples needs a seeded ratio that is guesswork
            -- until the phase turns over -- and a confident wrong number is what
            -- the previous version already delivered.
            local activeMiners = 0
            for _, j2 in pairs(state.jobs) do
                if j2.assignedTo and state.miningZones[j2.id] == z
                   and (j2.status == JOB_STATUS.ASSIGNED
                        or j2.status == JOB_STATUS.IN_PROGRESS) then
                    activeMiners = activeMiners + 1
                end
            end
            -- ETA.forJob prices each sector by its own ore and covers the whole
            -- job; phaseEta is the fallback for a zone it cannot price.
            local eta = ETA.forJob(z, activeMiners) or phaseEta(z, activeMiners)
            local minerId  = state.jobs[jid] and state.jobs[jid].assignedTo or nil
            local minerSt  = minerId and state.registry[minerId] and state.registry[minerId].status or nil
            mineZones[jid] = {
                bounds        = cp(z.bounds),
                rawBounds     = cp(z.rawBounds),
                total         = z.total,
                done          = z.done,
                pct           = pct,
                eta           = eta,
                oreFound      = cp(z.oreFound),
                oreMined      = cp(z.oreMined),
                minerId       = minerId,
                minerStatus   = minerSt,
                status        = "ACTIVE",
                phase         = z.phase or "MINE",
                surveyDone    = z.surveyDone or 0,
                surveyTotal   = z.surveyTotal or 0,
                rescanDone    = z.rescanDone  or 0,
                rescanTotal   = z.rescanTotal or 0,
                persistentKey = z.persistentKey or nil,
            }
            zoneKeyList[#zoneKeyList + 1] = jid
            if z.persistentKey then activeKeys[z.persistentKey] = true end
          end
        end
        -- Historical zones — persistent zones with no current active job.
        -- Include zones with 0 completed mine sectors (crashed during survey) so
        -- the user can see them and they are not silently re-dispatched from scratch.
        local pzKeys = {}
        for key in pairs(state.persistentZones) do pzKeys[#pzKeys + 1] = key end
        for pzN, key in ipairs(pzKeys) do
            if pzN % 5 == 0 then server.slice() end
            local pz = state.persistentZones[key]
            local hk = "zone:" .. tostring(key)
            local done = pz and pz.doneSectors and #pz.doneSectors or 0
            local sig = pz and pz.doneSectors and table.concat({ tostring(pz.total), tostring(done),
                tostring(pz.surveyed or false), tostring(pz.oreMinedTotal or ""), tostring(pz.oreFoundTotal or "") }, "|")
            if pz and not activeKeys[key] and pz.doneSectors then zoneKeyList[#zoneKeyList + 1] = hk end
            if pz and not activeKeys[key] and pz.doneSectors and (fullZones or state.zoneSentSig[hk] ~= sig) then
                state.zoneSentSig[hk] = sig
                -- Ore-based pct if data available; sector-based fallback for old zones
                local pct = orePct(pz.oreFound, pz.oreMined)
                           or (pz.total > 0 and math.floor(done / pz.total * 100) or 0)
                -- rawBounds may be absent on old on-disk zones; compute from visual bounds as fallback
                local rb = pz.rawBounds
                if not rb and pz.bounds then
                    rb = { x1 = pz.bounds.x1 + SCAN_RADIUS, z1 = pz.bounds.z1 + SCAN_RADIUS,
                           x2 = pz.bounds.x2 - SCAN_RADIUS, z2 = pz.bounds.z2 - SCAN_RADIUS }
                end
                mineZones["zone:" .. key] = {
                    bounds      = cp(pz.bounds),
                    rawBounds   = cp(rb),
                    total       = pz.total,
                    done        = done,
                    pct         = pct,
                    eta         = nil,
                    oreFound    = cp(pz.oreFound),
                    oreMined    = cp(pz.oreMined),
                    minerId     = nil,
                    minerStatus = nil,
                    status      = "HISTORICAL",
                    surveyed    = pz.surveyed or false,
                    -- sectorOreMap excluded: per-sector maps grow to thousands of
                    -- entries across historical zones and block the event loop when
                    -- serialised every few seconds. Totals above are sufficient.
                }
            end
        end
        -- Serialise each section independently.  If one field has a bad table
        -- (mixed integer+string keys from corrupted on-disk data or peripheral quirk)
        -- the push still succeeds with a safe fallback for that section.
        -- A health flag that has never been written is UNKNOWN, not healthy.
        -- Omitting the key leaves the bridge's seeded null in place; emitting
        -- `tostring(x ~= false)` would send `true` from a server that has not
        -- attempted a single write yet.
        --
        -- W5 seeds these null on a cold bridge precisely so "we have not heard"
        -- cannot render as "fine" (Invariant K). Sending an unfounded true from
        -- here would have defeated that guard one layer in -- the same mistake,
        -- one hop earlier.
        local function healthField(name, value)
            if value == nil then return "" end
            return ',"' .. name .. '":' .. tostring(value and true or false)
        end

        local js = bridgeJson
        -- The log lines (the server's own, then each turtle's unacknowledged
        -- ones) are fitted in at the end by server.bridgeLogs, into what is left
        -- of PUSH_CAP. Each source still sends only what the bridge has not
        -- confirmed (logSelect): the old fixed windows re-serialised the same
        -- lines every 3 s, and that time is time the server is deaf to the radio.
        -- The full buffer stays server-side for live diagnosis.

        -- Can we still hear the fleet? P7: a deaf server otherwise reports
        -- itself perfectly healthy — dashboard fresh, storage polling, disk
        -- fine — while receiving nothing at all.
        local modemOpen = false
        pcall(function()
            modemOpen = (state.modem and state.modem.isOpen(proto.CH_SERVER)) or false
        end)

        -- pcall'd: fs.getFreeSpace is cheap but this runs on every bridge push,
        -- and a failure here must never cost the whole payload.
        local diskFree = nil
        pcall(function() diskFree = fs.getFreeSpace(".") end)

        local payload = '{"turtles":'      .. server.slicedObjectJSON(turtles, "turtles", 20) ..
                        ',"jobs":'         .. jobs ..
                        ',"version":'      .. js(proto.VERSION,        '"?"', "version") ..
                        -- Nodes reporting a different proto.VERSION from this
                        -- server. Non-zero means someone is reading the wrong
                        -- source for at least one machine.
                        ',"versionMismatch":' .. tostring(registry.versionMismatchCount()) ..
                        -- GPS 2: the server's own GPS check. {ok, reason,
                        -- checkedAt, since}; ok=false means dispatch is held.
                        -- W5 draws the dashboard alert from it.
                        ',"gps":'          .. js(state.gpsHealth,      'null', "gps") ..
                        -- How long the PREVIOUS assembly took, in ms. This
                        -- function is synchronous, so that number is exactly how
                        -- long the server was deaf to the radio -- the window in
                        -- which CC drops heartbeats, http_success and its own
                        -- timers. It is reported rather than reasoned about
                        -- because two fixes have now been shipped against an
                        -- assumed duration nobody has measured (spec §8, N2).
                        -- Previous, not current, because the current build cannot
                        -- include its own elapsed time.
                        ',"pushBuildMs":'  .. tostring(lastBuildMs) ..
                        -- Built in slices since 2026-11-18: pushBuildMs is now the
                        -- whole build across them, the loop handling events between;
                        -- pushSliceWorstMs is the longest slice -- the deaf window.
                        ',"pushSliceWorstMs":' .. tostring(bb.lastWorst) ..
                        ',"pushSlices":'  .. tostring(bb.lastSlices) ..
                        -- Events an RS call's wait would have thrown away, kept and
                        -- queued again instead (server.keepEvents), since boot.
                        ',"rsKeptEvents":' .. tostring(server._kept) ..
                        ',"rsPollMs":'     .. tostring(lastRsPollMs) ..
                        ',"rsPollWorstMs":' .. tostring(rsPollWorstMs) ..
                        -- The other half of the storage step. Published
                        -- separately because it does not yield, so unlike
                        -- rsPollMs it costs the same whether the server is busy
                        -- or idle -- and a flat cost is the only one that can be
                        -- judged from an idle sample.
                        ',"rsBuildMs":'      .. tostring(lastRsBuildMs) ..
                        ',"rsBuildWorstMs":' .. tostring(rsBuildWorstMs) ..
                        ',"terminateCount":' .. tostring(terminateCount) ..
                        ',"lastTerminateMs":' .. tostring(lastTerminateMs) ..
                        ',"healthMs":'     .. tostring(lastHealthMs) ..
                        ',"healthWorstMs":' .. tostring(healthWorstMs) ..
                        ',"storage":'      .. storageJSON ..
                        ',"storageTs":'    .. tostring(storageTs) ..
                        (fullZones
                            and (',"mineZones":' .. server.slicedObjectJSON(mineZones, "mineZones", 1))
                            or  (',"mineZonesChanged":' .. server.slicedObjectJSON(mineZones, "mineZones", 1) ..
                                 ',"mineZoneKeys":' .. (#zoneKeyList == 0 and "[]" or js(zoneKeyList, "[]", "mineZoneKeys")))) ..
                        ',"oreThresholds":' .. js(oreThresholds,       "{}",  "oreThresholds") ..
                        -- Persistence health. A dead disk is otherwise invisible
                        -- unless someone reads the log ring at the right moment:
                        -- the server ran for hours with no durability at all and
                        -- it was found only while chasing an unrelated deadlock.
                        ',"recentFailures":' .. js(state.recentFailures, "[]", "recentFailures") ..
                        ',"storageHealth":' .. js(cloudstore.health(), "{}", "storageHealth") ..
                        healthField("zoneStoreHealthy",   state.zoneStoreHealthy) ..
                        healthField("persistenceHealthy", state.persistenceHealthy) ..
                        ',"diskFree":'     .. tostring(diskFree or -1) ..
                        -- free space, file count and total, and the five largest files (disk.report)
                        ',"disk":'         .. js(disk.report(), "null", "disk") ..
                        ',"modemOpen":'    .. tostring(modemOpen)
        local serverLog, turtleLogs = server.bridgeLogs(#payload + 30)
        payload = payload .. ',"serverLog":' .. serverLog .. ',"turtleLogs":' .. turtleLogs .. '}'
        lastBuildMs = os.epoch("utc") - buildStartMs
        return payload
    end

    logInfo(string.format("Central server online v%s  ID: %s", proto.VERSION, proto.selfId()))

    -- Report a failed update, for the same reason and one step earlier: this
    -- server reboots unconditionally after running the updater, so a partial
    -- update's error text is wiped by the reboot that follows it. That is how a
    -- machine came up running an old server while reporting a new proto.VERSION
    -- -- the version lives in a small file that downloaded fine, the server did
    -- not. The marker is cleared by the next successful update.
    pcall(function()
        if not fs.exists("update_failed.txt") then return end
        local f = fs.open("update_failed.txt", "r")
        if not f then return end
        local detail = f.readAll()
        f.close()
        logError("LAST UPDATE FAILED — this server may be running old code: "
            .. tostring(detail):gsub("%s+$", ""))
        logError("Free disk now: " .. tostring(fs.getFreeSpace(".")) .. "B. Re-run 'updater' after freeing space.")
    end)

    -- Say why the previous run ended. See server.bootReport.
    pcall(server.bootReport)
    -- A deploy's fleet update, staged before the restart. See server.stageFanOut.
    pcall(server.armFanOut)
    W.loadDockAssignments(logInfo, logWarn)
    loadJobs()
    loadPersistentZones()
    -- Idempotent, and must follow the load: it seeds KV from whatever the load
    -- produced, so KV is never partially authoritative.
    migrateZonesToCloud()
    loadMiningZones()
    loadOreThresholds()
    registry.loadHolds()
    registry.loadPositions()
    print("Console ready. Type 'help' for commands.")

    local dispatchTimer    = os.startTimer(CFG.DISPATCH_INTERVAL)
    local healthTimer      = os.startTimer(CFG.HEARTBEAT_TIMEOUT)
    local bridgeTimer      = os.startTimer(CFG.BRIDGE_INTERVAL)
    local staleTimer       = os.startTimer(30)
    local oreWatchdogTimer = os.startTimer(60)
    -- RS peripheral calls block the event loop for several seconds — keep them
    -- on their own timers so they never run inside the bridge push path.
    local storageTimer     = os.startTimer(CFG.STORAGE_INTERVAL)
    local craftableTimer   = os.startTimer(CFG.CRAFTABLE_INTERVAL)
    local gpsTimer         = os.startTimer(5)    -- GPS 2: the server checks GPS itself
    pcall(refreshStorage)
    pcall(refreshCraftable)
    -- GPS 2: learn where the server stands, once, BEFORE the loop -- the only
    -- place a blocking gps.locate eats nothing that matters. Unknown, the
    -- check counts hosts only until a later boot learns it.
    if not dispatcher.gpsHome() and gps and gps.locate then
        local okL, gx, gy, gz = pcall(gps.locate, 2)
        if okL and gx then dispatcher.setGpsHome(gx, gy, gz) end
    end

    -- Async bridge push state.  A push is fire-and-forget: http.request returns
    -- immediately, the response arrives as http_success / http_failure in the main
    -- event loop.  No parallel.waitForAny means no event consumption side-effects.
    local bridgePending     = false
    local bridgeTimeoutId   = nil
    local bridgePendingSince = 0  -- wall-clock ms when current push started
    local lastBridgePushWC   = 0  -- wall-clock ms of last push attempt (fallback if bridgeTimer drops)
    local lastDispatchWC     = 0  -- wall-clock ms of last dispatch tick (fallback if dispatchTimer drops)
    local lastHealthWC       = os.epoch("utc")  -- init to now so first WC health check fires after full interval
    -- Same fallback, for the four periodic tasks that never got one. Init to now
    -- so each first WC run happens after a full interval rather than instantly:
    -- refreshStorage/refreshCraftable are already called once during startup.
    local lastStorageWC      = os.epoch("utc")
    local lastCraftableWC    = os.epoch("utc")
    local lastStaleWC        = os.epoch("utc")
    local lastOreWatchdogWC  = os.epoch("utc")

    -- How long to wait for a push's http_success before assuming the event was
    -- dropped and allowing the next push.
    --
    -- THIS MUST STAY WELL BELOW THE FLEET'S PATIENCE. A turtle re-registers
    -- after MAX_MISSED (3) missed heartbeats at HEARTBEAT_INTERVAL (5s) --
    -- 15 seconds. This timer was also 15 seconds, so recovery could never win
    -- the race: one dropped http_success made the server unresponsive for
    -- exactly as long as it took the entire fleet to give up on it.
    --
    -- That is a feedback loop, not a slow push. Observed 2026-08-30 with the
    -- fleet completely idle -- 15 turtles, zero jobs -- and every node
    -- re-registering six times in a 100-line log window. Each re-registration
    -- is more traffic into the queue that is already dropping events, which
    -- drops more http_success, which re-registers more turtles.
    --
    -- At 5s the server recovers three times over before a turtle gives up, so a
    -- dropped event costs staleness and nothing else. Raising this back toward
    -- 15 re-arms the loop.
    --
    -- 4, NOT 5, AND IT MUST NOT GO BACK. At 5 it was equal to STORAGE_INTERVAL,
    -- and that is why every stall ran the full force-clear window instead of
    -- ending after five seconds.
    --
    -- This timer is started in the same iteration as the push. When that
    -- iteration is also an RS poll -- which is the iteration that loses the
    -- http_success in the first place, see startBridgePush -- lastStorageWC is
    -- stamped at the same instant, so the next poll is scheduled for exactly
    -- push + STORAGE_INTERVAL. With this value at 5 that is exactly when this
    -- timer fires, so the timeout event was born inside the next poll's yield
    -- window every single time. The two "dropped events" were never independent:
    -- they were the same peripheral call eating the same push twice, five
    -- seconds apart.
    --
    -- Any value that is not STORAGE_INTERVAL or a multiple of it breaks the
    -- lock. 4 also keeps the 15s fleet-patience margin the paragraph above is
    -- about.
    local BRIDGE_PUSH_TIMEOUT = 4

    -- Last-resort recovery when both the completion event and the timeout timer
    -- above are lost. See startBridgePush for why this value is the duration of
    -- every doubly-dropped stall.
    local BRIDGE_FORCE_CLEAR_MS = 10000

    function bb.post(payload)
        local now = os.epoch("utc")
        local started = http.request(CFG.BRIDGE_URL, payload, { ["Content-Type"] = "application/json" })
        if started then
            bridgePending     = true
            bridgePendingSince = now
            bridgeTimeoutId   = os.startTimer(BRIDGE_PUSH_TIMEOUT)
            pushWitness.start()
        else
            logWarn("Bridge: http.request could not start")
        end
    end
    function bb.step()
        if not bb.build then return end
        local t0 = os.epoch("utc")
        bb.at = t0
        local done, result = server.slicedStep(bb.build)
        local dt = os.epoch("utc") - t0
        bb.slices = bb.slices + 1
        if dt > bb.worst then bb.worst = dt end
        if done == false then
            -- ONE "bridge_slice" WAITING AT MOST (sim w3_depart_off_dock on the first
            -- cut): the watchdog's extra steps each queued another, they never drained,
            -- and a queue full of them dropped a JOB_FAILED. The event clears the flag.
            if not bb.queued then
                bb.queued = true
                os.queueEvent("bridge_slice")
            end
            return
        end
        bb.build = nil
        bb.lastWorst, bb.lastSlices = bb.worst, bb.slices
        if done == nil then
            logWarn("Bridge payload build error: " .. tostring(result))
            return
        end
        bb.post(result)
    end

    local function startBridgePush()
        local now = os.epoch("utc")
        -- Wall-clock failsafe: if bridgePending has been stuck this long, both
        -- the http_success and the bridgeTimeoutId events were dropped, so
        -- neither normal recovery path can run. Force-clear so the next push
        -- can start instead of staying stale forever.
        --
        -- This is the only thing that recovers a doubly-dropped push, which
        -- means its value IS the length of every such stall. Measured over 8
        -- minutes on 2026-09-03: six stalls, peaking at 33.2, 31.6, 31.3, 29.4,
        -- 29.6 and 25.9 seconds. Every one of them was this timer running its
        -- full course, not a slow push.
        --
        -- 30s was enormously over-provisioned. The bridge answers POST /update
        -- in about 1 ms (operator-measured, with a full fleet in the payload)
        -- and buildBridgePayload takes 11-21 ms. 10s is still a thousandfold
        -- margin over the real round trip, and it cuts the cost of each stall by
        -- two thirds without touching their frequency.
        --
        -- Lower with care rather than enthusiasm: force-clearing while a push is
        -- genuinely in flight starts a second concurrent request. The bridge
        -- takes the last write so that is survivable, but it is waste, and
        -- below a second or so it would be routine rather than exceptional.
        if bridgePending and (now - bridgePendingSince) > BRIDGE_FORCE_CLEAR_MS then
            -- Report the RS poll alongside it. The claim is that the poll's
            -- yield is what destroyed both events, and the operator should be
            -- able to check that from the log rather than take it on trust: if
            -- force-clears keep happening while the last poll is milliseconds
            -- away from the push, the diagnosis is wrong and this line says so.
            logWarn(string.format(
                "Bridge push stuck >%ds — force-clearing (dropped events); "
                .. "last RS poll %dms, %dms before this push; %s",
                BRIDGE_FORCE_CLEAR_MS / 1000, lastRsPollMs,
                bridgePendingSince - lastStorageWC,
                pushWitness.summary() or "no window recorded"))
            pushWitness.stop()
            bridgePending   = false
            bridgeTimeoutId = nil
        end
        if bridgePending or bb.build then return end
        -- BUILT IN SLICES (server.slicedStart): the first slice runs here, the rest
        -- on "bridge_slice" events the main loop handles between everything else.
        bb.build = server.slicedStart(buildBridgePayload)
        bb.since, bb.worst, bb.slices = now, 0, 0
        bb.step()
    end

    -- Push immediately on startup so bridge sees the freshly-reset registry
    -- before any turtles re-register, flushing ghost entries from before reboot.
    startBridgePush()

    -- Guaranteed wakeup.
    --
    -- The wall-clock fallbacks below exist because CC drops timer events under
    -- buffer pressure, and a dropped timer is never rescheduled — the code only
    -- re-arms a timer while handling its own event. But those fallbacks live
    -- INSIDE this loop, after os.pullEventRaw, which blocks until an event
    -- arrives. So if every periodic timer dies, no event ever arrives, the loop
    -- blocks forever, and the safety net never runs because it is behind the
    -- thing that is stuck.
    --
    -- The server is then alive and completely idle: modem open, no crash, no
    -- terminate, health and build times reading normal from the last pass it
    -- managed. Observed 2026-09-02 with zero turtles and zero players, the
    -- dashboard frozen 11.8 hours, and 100 consecutive log lines of nothing but
    -- push timeouts.
    --
    -- It is also, finally, why rebooting a single turtle revived the whole
    -- fleet three separate times: that turtle's registration is a modem_message,
    -- the first event in minutes, and receiving it lets this loop turn once —
    -- which runs the fallbacks, which restart everything.
    --
    -- Re-armed unconditionally at the bottom of every iteration, so a pending
    -- timer always exists no matter which event woke us or which timers have
    -- died.
    -- ── The server's own stall reporting ────────────────────────────────
    --
    -- Until now the fleet reported an outage fifteen times and this server
    -- reported it ZERO times. W1 spent an afternoon reconstructing a stall from
    -- two log sources on 2026-09-09 because of that asymmetry; the server was
    -- the only party that knew and the only one not talking.
    --
    -- What is measured is the BUSY window: the time between os.pullEventRaw
    -- returning and the next call to it. That is not a proxy for the thing that
    -- matters, it IS the thing that matters -- every event arriving inside it is
    -- destroyed, because CC hands an event to a coroutine that is not waiting
    -- and drops it. Blocking in pullEventRaw is free; working is not.
    --
    -- Scale to expect, so a reader can judge a number rather than just see one:
    -- a turtle needs ~15s of silence to give up (MAX_MISSED 3 x a 3-7s jittered
    -- heartbeat). The RS poll's worst measured pause is 267ms. Anything capable
    -- of causing a fleet-wide disconnect has to be seconds long, so a busy
    -- window over half a second is already interesting and one over five is the
    -- thing we are hunting.
    local LOOP_BUSY_WARN_MS = 500
    local LOOP_ROLLUP_MS    = 60000

    local loopIters, loopBusySum, loopBusyMax, loopSlowCount = 0, 0, 0, 0
    local loopBusyMaxOp   = "-"
    local loopLastRollup  = os.epoch("utc")
    local stepName, stepMs = "-", 0

    -- Wraps one step so a stall can name the thing that caused it instead of
    -- reporting a duration and leaving the reader to guess. Returns exactly what
    -- pcall returns, so every existing `local ok, err =` call site is unchanged.
    local function timed(name, fn)
        local t0 = os.epoch("utc")
        local ok, err = pcall(fn)
        local ms = os.epoch("utc") - t0
        if ms > stepMs then stepMs, stepName = ms, name end
        -- Every step, not just the slowest: a storage call hidden behind a
        -- slower step in the same turn would otherwise vanish from the window.
        pushWitness.step(name, ms)
        return ok, err
    end

    local WAKEUP_INTERVAL = 1
    local wakeupTimer = os.startTimer(WAKEUP_INTERVAL)

    while true do
        -- pullEventRaw, not pullEvent. pullEvent turns a terminate event into a
        -- thrown "Terminated" error, which killed this server 12 times between
        -- 28 Aug and 1 Sep -- every entry in crash.log, with no other cause
        -- recorded. Each kill emptied the registry, and the fleet cannot rejoin
        -- a server that has forgotten it without a turtle being rebooted by
        -- hand. Every symptom chased that week -- stale dashboard, vanishing
        -- turtles, unregistered workers -- was downstream of this.
        --
        -- A fleet controller should not be stoppable by a stray signal at
        -- 02:29 in the morning. The cost is that Ctrl+T no longer stops it;
        -- reboot the computer to do that.
        local event, p1, p2, p3, p4, p5 = os.pullEventRaw()

        -- The busy window opens HERE, not at the top of the loop body: the time
        -- spent blocked in pullEventRaw above is time this server is listening,
        -- which is the opposite of the problem.
        local busyStart = os.epoch("utc")
        stepName, stepMs = "-", 0

        if event == "terminate" then
            -- Double-press to stop. The first Ctrl+T is ignored and says so on
            -- screen; a second within TERMINATE_CONFIRM_MS actually stops the
            -- server.
            --
            -- The single-press guard shipped in 2219d40 on the theory that
            -- something unknown was killing the server 12 times. The operator
            -- then identified those as their own deliberate stops to deploy
            -- updates, so the guard was solving a problem that did not exist
            -- while removing a workflow that did. terminateCount has since read
            -- zero, confirming it.
            --
            -- Kept as a double-press rather than reverted outright because it
            -- costs one extra keypress and still refuses a single stray signal.
            -- Deliberate stops go through; accidents do not.
            local nowT = os.epoch("utc")
            terminateCount = terminateCount + 1
            if lastTerminateMs > 0 and (nowT - lastTerminateMs) <= TERMINATE_CONFIRM_MS then
                logWarn("Terminate confirmed — stopping server")
                error("Terminated", 0)
            end
            lastTerminateMs = nowT
            logWarn(string.format(
                "Terminate ignored (#%d) — press Ctrl+T again within %ds to stop",
                terminateCount, TERMINATE_CONFIRM_MS / 1000))

        elseif event == "modem_message" and p2 == dispatcher.GPS_REPLY_CH then
            -- GPS 2: a host answering the server's own ping (p5 = distance).
            dispatcher.noteGpsReply(p4, p5)

        elseif event == "modem_message" then
            registry.heard(os.epoch("utc"))
            local parsed = dispatcher.parseRadio(p4)
            if parsed then
                local valid, msg = proto.decode(parsed)
                -- SAY WHEN A MESSAGE IS THROWN AWAY.
                --
                -- An undecodable message has no type to log against, so this
                -- branch used to drop it in silence. The warehouse encoded with
                -- to = nil, decode rejected every one, and nine days of logs,
                -- keepalives and digests vanished at the door while both ends
                -- looked healthy. Rate-limited: a broken sender repeats.
                if not valid then
                    local nowD = os.epoch("utc")
                    if nowD - (state.lastDecodeWarnAt or 0) > 30000 then
                        state.lastDecodeWarnAt = nowD
                        state.decodeDropped = (state.decodeDropped or 0) + 1
                        logWarn(string.format(
                            "Dropped an undecodable message from %s: %s (%d since boot)",
                            tostring(type(parsed) == "table" and parsed.from or "?"),
                            tostring(msg), state.decodeDropped))
                    else
                        state.decodeDropped = (state.decodeDropped or 0) + 1
                    end
                end
                if valid then
                    pcall(registry.dupCheck, msg)
                    pcall(registry.rescueHeard, msg.from)
                    local handler = handlers[msg.type]
                    if handler then
                        local ok, err = timed("handler:" .. tostring(msg.type), function() handler(msg) end)
                        if not ok then logError("Handler [" .. msg.type .. "]: " .. tostring(err)) end
                    end
                end
            end

        elseif event == "bridge_slice" then
            -- The next slice of the bridge payload (startBridgePush).
            bb.queued = false
            local ok, err = timed("bridgeSlice", bb.step)
            if not ok then logError("Bridge slice error: " .. tostring(err)) end

        elseif event == "http_success" then
            -- Async bridge response — process only if it's our push and we're waiting.
            if p1 == CFG.BRIDGE_URL and bridgePending then
                bridgePending = false
                pushWitness.stop()
                if bridgeTimeoutId then os.cancelTimer(bridgeTimeoutId); bridgeTimeoutId = nil end
                local ok_r, code, body = pcall(function()
                    local c = p2.getResponseCode()
                    local b = p2.readAll()
                    p2.close()
                    return c, b
                end)
                if ok_r then
                    if code ~= 200 then
                        server.noteBridgeRefused()
                        logWarn("Bridge HTTP " .. tostring(code) .. ": " .. (body or ""):sub(1, 60))
                    else
                        server.noteBridgeAccepted()
                        local ok2, data = pcall(textutils.unserialiseJSON, body)
                        if ok2 and type(data) == "table" then
                            if type(data.commands) == "table" then
                                for _, cmd in ipairs(data.commands) do
                                    pcall(handleBridgeCommand, cmd)
                                end
                            end
                            -- logAck rides as a SIBLING of commands, not inside
                            -- it: commands is a list this server iterates and
                            -- dispatches, so a non-command entry there would
                            -- have to be recognised and filtered by every
                            -- consumer for ever. W5's call, and the right one.
                            --
                            -- Absent entirely until the bridge has seen a seq,
                            -- so an old bridge simply never advances the ack and
                            -- every source stays on the fixed window.
                            -- Before logAck, so a restart clears the map and
                            -- this push's ack does not immediately re-fill it
                            -- with the acks of a bridge that no longer exists.
                            pcall(noteBridgeBoot, tonumber(data.bridgeBootId))
                            if type(data.logAck) == "table" then
                                for source, a in pairs(data.logAck) do
                                    if type(a) == "table" and type(a.seq) == "number" then
                                        state.logAck[source] = {
                                            bootId = tonumber(a.bootId) or 0,
                                            seq    = a.seq,
                                        }
                                    end
                                end
                            end
                        end
                        if pendingUpdate then
                            pendingUpdate = false
                            pcall(server.pinUnpinnedDeploy)
                            logWarn("UPDATE_ALL — updating server in 3s...")
                            sleep(3)
                            if fs.exists("updater.lua") then shell.run("updater") end
                            -- DO NOT REBOOT INTO A FAILED UPDATE.
                            --
                            -- The updater already decides this correctly: on any
                            -- failure it prints "NOT rebooting", writes
                            -- update_failed.txt, and returns without rebooting.
                            -- This caller then rebooted anyway and overrode that
                            -- decision -- which is exactly how a dispatch
                            -- computer came up running an old server while
                            -- advertising a new proto.VERSION. protocol.lua is
                            -- small and lands; central_server.lua is 211 KB and
                            -- does not. Two rounds of diagnosis went into code
                            -- that was not running.
                            --
                            -- The old justification was that sleep() and
                            -- shell.run() eat timer events, leaving
                            -- dispatchTimer/bridgeTimer/healthTimer stale, so a
                            -- reboot was the only safe recovery. That was true
                            -- when written and is not any more: since 6f7d1c6
                            -- the wakeup timer is re-armed unconditionally at
                            -- the bottom of every iteration, and every periodic
                            -- task has a wall-clock fallback that does not
                            -- depend on its timer surviving. Losing them costs
                            -- one late tick, not the loop.
                            --
                            -- So: reboot on success, stay up on known-good code
                            -- on failure. Running the old version knowingly is
                            -- strictly better than running an unknown mixture.
                            if fs.exists("update_failed.txt") then
                                logError("UPDATE FAILED — NOT rebooting. This server is still "
                                    .. "running its previous code; see update_failed.txt. "
                                    .. "Free disk space and re-run 'updater'.")
                                server.dropFanOut()
                            else
                                os.reboot()
                            end
                        end
                    end
                else
                    logWarn("Bridge response read error: " .. tostring(code))
                    pcall(function() p2.close() end)
                end
            end

        elseif event == "http_failure" then
            if p1 == CFG.BRIDGE_URL and bridgePending then
                bridgePending = false
                pushWitness.stop()
                if bridgeTimeoutId then os.cancelTimer(bridgeTimeoutId); bridgeTimeoutId = nil end
                -- A 413 lands here too (CC fires http_failure for any non-2xx), so
                -- the next update is smaller, never the same refused one again.
                server.noteBridgeRefused()
                logWarn(string.format("Bridge push failed: %s (next update's log share %d%%)",
                    tostring(p2), math.floor(server._pushScale * 100)))
            end

        elseif event == "timer" then
            if p1 == dispatchTimer then
                local ok, err = timed("dispatch", function()
                    jobQueue.checkAckTimeouts()
                    dispatcher.tick()
                end)
                if not ok then logError("Dispatcher: " .. tostring(err)) end
                dispatchTimer = os.startTimer(CFG.DISPATCH_INTERVAL)

            elseif p1 == healthTimer then
                -- This block runs every HEARTBEAT_TIMEOUT (240 s), and 240 s is
                -- exactly the period of the push-failure bursts observed
                -- 2026-09-01: six consecutive timeouts, five seconds apart, at
                -- 11:13, 11:17, 11:21, 11:25, 11:29 and 11:33. Roughly 30
                -- seconds of failure, then 3.5 minutes of health, repeating.
                --
                -- Everything in here is synchronous, so whichever of these is
                -- slow is the deaf window. Each is timed separately rather than
                -- as a block, because "the health check is slow" would not say
                -- which of four to fix — and three theories have already been
                -- lost this week to measuring the aggregate and guessing at the
                -- part.
                local hStart = os.epoch("utc")
                ensureModemLive()
                local tModem = os.epoch("utc")
                -- One ok, err pair reused: this block is where server.run holds
                -- the most locals, and CC refuses the file past 200 counted with
                -- the top level's (tests/test_cc_local_limit.lua).
                -- The strand check FIRST, as in the wall-clock copy below: a turtle can pass the rescue's 120 s
                -- and the timeout's 240 s between two ticks (sim w3_slow_boot_keeps_job, 2026-12-02).
                local ok, err = pcall(registry.strandCheck, hStart)
                if not ok then logError("Strand check: " .. tostring(err)) end
                ok, err = pcall(registry.checkTimeouts)
                if not ok then logError("Health check: " .. tostring(err)) end
                local tTimeouts = os.epoch("utc")
                ok, err = pcall(jobQueue.checkGhosts)
                if not ok then logError("Ghost check: " .. tostring(err)) end
                local tGhosts = os.epoch("utc")
                ok, err = pcall(checkOrphanedMiners)
                if not ok then logError("Orphan check: " .. tostring(err)) end
                local tOrphans = os.epoch("utc")
                ok, err = pcall(registry.autoRefuelIdle)
                if not ok then logError("Auto-refuel: " .. tostring(err)) end
                local tRefuel = os.epoch("utc")

                lastHealthMs = tRefuel - hStart
                if lastHealthMs > healthWorstMs then healthWorstMs = lastHealthMs end
                -- Logged only when it is slow enough to matter. A health pass
                -- that costs more than one bridge interval has starved a push.
                if lastHealthMs >= (CFG.BRIDGE_INTERVAL * 1000) then
                    logWarn(string.format(
                        "Health pass %dms — modem %d, timeouts %d, ghosts %d, orphans %d, refuel %d",
                        lastHealthMs,
                        tModem    - hStart,
                        tTimeouts - tModem,
                        tGhosts   - tTimeouts,
                        tOrphans  - tGhosts,
                        tRefuel   - tOrphans))
                end
                healthTimer = os.startTimer(CFG.HEARTBEAT_TIMEOUT)

            elseif p1 == bridgeTimer then
                -- Deliberately does NOT push. The push is issued once per
                -- iteration at the very bottom of the loop, after everything
                -- that can yield; see there for why. This timer survives as the
                -- thing that guarantees an iteration happens at all on a quiet
                -- server, which is what the bottom-of-loop check needs.
                bridgeTimer = os.startTimer(CFG.BRIDGE_INTERVAL)

            elseif p1 == staleTimer then
                local ok, err = timed("staleSupports", checkStaleSupports)
                if not ok then logError("Stale support check: " .. tostring(err)) end
                staleTimer = os.startTimer(30)

            elseif p1 == oreWatchdogTimer then
                local ok, err = timed("oreWatchdog", checkOreThresholds)
                if not ok then logError("Ore watchdog: " .. tostring(err)) end
                oreWatchdogTimer = os.startTimer(60)

            elseif p1 == bridgeTimeoutId then
                bridgePending   = false
                bridgeTimeoutId = nil
                logWarn(string.format("Bridge push timed out (>%ds) — %s", BRIDGE_PUSH_TIMEOUT,
                    pushWitness.summary() or "no window recorded"))
                pushWitness.stop()

            elseif p1 == storageTimer then
                -- Runs on its own timer so the peripheral scan never happens
                -- inside startBridgePush() where it would stall the event loop.
                --
                -- lastStorageWC is stamped here too. The wall-clock fallback below
                -- is an independent trigger, so without this both fire and the poll
                -- runs twice per interval -- observed live as two refreshes two
                -- seconds apart. The fallback is a safety net, not a second poll.
                timed("refreshStorage", refreshStorage)
                lastStorageWC = os.epoch("utc")
                storageTimer = os.startTimer(CFG.STORAGE_INTERVAL)

            elseif p1 == craftableTimer then
                timed("refreshCraftable", refreshCraftable)
                lastCraftableWC = os.epoch("utc")
                craftableTimer = os.startTimer(CFG.CRAFTABLE_INTERVAL)

            elseif p1 == gpsTimer then
                timed("gpsTick", dispatcher.gpsTickSafe)
                gpsTimer = os.startTimer(5)

            end

        elseif event == "char" then
            -- pcall so a throw from handleConsoleChar can't kill server.run
            pcall(handleConsoleChar, p1)

        elseif event == "key" then
            -- p1 = key code; 28 = Enter, 14 = Backspace
            -- pcall so a throw from handleConsoleEnter can't kill server.run
            if p1 == keys.enter then
                pcall(handleConsoleEnter)
            elseif p1 == keys.backspace then
                if #consoleBuffer > 0 then
                    consoleBuffer = consoleBuffer:sub(1, -2)
                end
            end
        end

        -- Wall-clock fallbacks — run critical operations even if their timer events
        -- were dropped by an OS event buffer overflow (e.g. during refreshStorage).
        -- Each dedicated timer remains as a supplemental trigger for normal operation.
        do
            local wc = os.epoch("utc")
            -- The bridge push USED TO BE HERE, and being here is what broke it.
            -- It now runs at the bottom of the loop, below everything that can
            -- yield. See that call site.
            -- Dispatch tick — essential: if dispatchTimer drops, miners sit idle indefinitely
            if (wc - lastDispatchWC) >= (CFG.DISPATCH_INTERVAL * 1000) then
                local ok_d, err_d = timed("dispatch", function()
                    jobQueue.checkAckTimeouts()
                    dispatcher.tick()
                end)
                if not ok_d then logError("Dispatcher WC: " .. tostring(err_d)) end
                lastDispatchWC = wc
            end
            -- Health checks — essential: if healthTimer drops, ghost/absent jobs never clear
            if (wc - lastHealthWC) >= (CFG.HEARTBEAT_TIMEOUT * 1000) then
                local ok_h, err_h = timed("health", function()
                    -- The strand check FIRST: this tick runs every HEARTBEAT_TIMEOUT, so a turtle can pass the
                    -- rescue's 120 s and the timeout's 240 s between two ticks, and its rescue must be in line
                    -- before the timeout looks for one (sim w3_slow_boot_keeps_job, 2026-12-02).
                    pcall(registry.strandCheck, os.epoch("utc"))
                    registry.checkTimeouts()
                    pcall(registry.savePositions, os.epoch("utc"))
                    jobQueue.checkGhosts()
                    checkOrphanedMiners()
                    registry.autoRefuelIdle()
                end)
                if not ok_h then logError("Health WC: " .. tostring(err_h)) end
                lastHealthWC = wc
            end
            -- The alive stamp. state, not a local: see server.bootReport.
            if isDue(wc, state.lastAliveWC or 0, CFG.ALIVE_INTERVAL) then
                pcall(server.writeAliveStamp, wc)
                state.lastAliveWC = wc
            end
            pcall(server.fanOutIfDue)

            -- RS storage — this is the one that actually bit us. storageTimer
            -- re-arms only inside its own handler, so a single dropped timer
            -- event killed RS sync until the next reboot: the dashboard showed
            -- a snapshot frozen minutes after every server start, measured live
            -- at 3.8 hours stale while the server was otherwise healthy.
            --
            -- Worse, refreshStorage is a prime suspect for causing the very
            -- overflow that drops it -- listItems() on 450 items is a
            -- multi-second blocking call, and the flood arriving during that
            -- yield is what fills the 256-slot event queue. Moving this poll
            -- off the dispatch computer entirely is the real fix (W6 owns RS);
            -- this makes it survivable in the meantime.
            if isDue(wc, lastStorageWC, CFG.STORAGE_INTERVAL) then
                local ok_s, err_s = timed("refreshStorage", refreshStorage)
                if not ok_s then logError("Storage refresh WC: " .. tostring(err_s)) end
                lastStorageWC = wc
            end
            if isDue(wc, lastCraftableWC, CFG.CRAFTABLE_INTERVAL) then
                local ok_c, err_c = timed("refreshCraftable", refreshCraftable)
                if not ok_c then logError("Craftable refresh WC: " .. tostring(err_c)) end
                lastCraftableWC = wc
            end
            -- Same single-point-of-failure shape, same fix. Neither is as
            -- visible as storage going stale, which is why both went unnoticed.
            -- The GPS check gates every dispatch: it must not depend on its timer
            -- surviving either (dispatcher.gpsTickSafe).
            if isDue(wc, state.lastGpsWC or 0, 15) then timed("gpsTick", dispatcher.gpsTickSafe) end
            if isDue(wc, lastStaleWC, 30) then
                local ok_ss, err_ss = timed("staleSupports", checkStaleSupports)
                if not ok_ss then logError("Stale support WC: " .. tostring(err_ss)) end
                lastStaleWC = wc
            end
            disk.tidyIfDue(wc)
            if isDue(wc, state.lastProgressWC or 0, CFG.SECTOR_PROGRESS_INTERVAL) then
                local ok_p, err_p = pcall(saveSectorProgress)
                if not ok_p then logWarn("Sector progress not saved: " .. tostring(err_p)) end
                state.lastProgressWC = wc
            end
            if isDue(wc, lastOreWatchdogWC, 60) then
                local ok_o, err_o = timed("oreWatchdog", checkOreThresholds)
                if not ok_o then logError("Ore watchdog WC: " .. tostring(err_o)) end
                lastOreWatchdogWC = wc
            end
        end

        -- THE BRIDGE PUSH GOES LAST. This position is the fix, not a tidy-up.
        --
        -- The bridge answers POST /update in about 1 ms, so the http_success
        -- lands almost immediately after http.request returns. Anything between
        -- the request and the next os.pullEventRaw that YIELDS therefore eats
        -- it: a peripheral call parks the coroutine on a filtered wait, and CC
        -- hands it every event that arrives meanwhile and discards the ones that
        -- do not match. Nothing overflows -- which is why counting the 256-slot
        -- queue against 5 messages/sec never explained anything.
        --
        -- The push used to sit in the wall-clock block ~40 lines above
        -- refreshStorage, so on every iteration where both were due -- every
        -- 15 s, being the lowest common multiple of BRIDGE_INTERVAL 3 and
        -- STORAGE_INTERVAL 5 -- the request went out and rsBridge.listItems()
        -- started yielding a few statements later, with the response in flight.
        -- The window does not have to be wide to catch it, only adjacent, and it
        -- was adjacent by construction. See BRIDGE_PUSH_TIMEOUT for why the 5 s
        -- timeout then died to the *next* poll, which is what turned a 5 s
        -- recovery into a full force-clear window every time.
        --
        -- Down here there is no yielding call left between the request and the
        -- block on pullEventRaw. Two os.*Timer calls do not yield.
        --
        -- This is also now the ONLY place a push starts. The bridgeTimer branch
        -- used to push without stamping lastBridgePushWC, so the timer and the
        -- wall-clock check ran as two independent triggers -- exactly the
        -- double-run that the storageTimer handler carries a comment about
        -- having already fixed for the RS poll.
        do
            -- Recomputed, not reusing the wall-clock block's `wc`: that was read
            -- before the RS poll, so it is stale by the length of the yield this
            -- whole rearrangement exists to get clear of.
            local pushWc = os.epoch("utc")
            if (pushWc - lastBridgePushWC) >= (CFG.BRIDGE_INTERVAL * 1000) then
                -- Called unconditionally rather than under "not bridgePending":
                -- startBridgePush holds the force-clear that recovers a stuck
                -- push, and guarding here would stop that path ever running.
                local ok_bp, err_bp = timed("bridgePush", startBridgePush)
                if not ok_bp then logError("Bridge push error: " .. tostring(err_bp)) end
                lastBridgePushWC = pushWc
            end
        end

        -- THE SLICED BUILD MUST NOT HANG ON ONE EVENT (sim w3_bay_types150 on cef05ff:
        -- the pushes stopped 50 min in). Each slice queues "bridge_slice", and any
        -- filtered wait elsewhere in the loop (the RS poll's peripheral call) throws
        -- away the events it is not waiting for -- that one too -- and a build that
        -- never steps again keeps startBridgePush returning for good. So whatever
        -- woke the loop, a build not stepped for half a second is stepped now, and
        -- one older than 60 s is abandoned and the next push starts afresh.
        if bb.build then
            local nowB = os.epoch("utc")
            if nowB - bb.since > 60000 then     -- each slice waits behind the events queued before it: slow, not hung
                logWarn(string.format("Bridge build abandoned after %d ms (%d slices) -- starting afresh",
                    nowB - bb.since, bb.slices))
                bb.build, bb.queued = nil, false
            elseif event ~= "bridge_slice" and nowB - bb.at > 500 then
                -- Not stepped for 500 ms: its "bridge_slice" was thrown away, so the
                -- flag that stops a second one being queued is stale (sim
                -- w3_bay_types150 on aa8fd27: left set, every later build crawled at
                -- one slice a second and was abandoned at 60 s, 65 slices of 175).
                bb.queued = false
                pcall(bb.step)
            end
        end

        -- Re-arm the wakeup unconditionally, whatever woke us. This is the only
        -- timer in the server that cannot be lost: it is recreated after every
        -- single event, so the loop can never end up with no pending timer and
        -- block forever. Everything else above is a wall-clock check, and those
        -- only run because this guarantees the loop keeps turning.
        os.cancelTimer(wakeupTimer)
        wakeupTimer = os.startTimer(WAKEUP_INTERVAL)

        -- ── Close the busy window and report ────────────────────────────────
        do
            pushWitness.turn(event)
            local busy = os.epoch("utc") - busyStart
            loopIters   = loopIters + 1
            loopBusySum = loopBusySum + busy
            if busy > loopBusyMax then loopBusyMax, loopBusyMaxOp = busy, stepName end

            if busy >= LOOP_BUSY_WARN_MS then
                loopSlowCount = loopSlowCount + 1
                -- The RS steps get their split appended, because "slowest
                -- step refreshStorage (647ms)" names a function, not a cause:
                -- that span covers a yielding mod call AND a flat rebuild, and
                -- only one of them can be fixed by moving work off this machine.
                local detail = ""
                if stepName == "refreshStorage" then
                    detail = string.format(" [listItems %dms + rebuild %dms]",
                        lastRsPollMs, lastRsBuildMs)
                end
                logWarn(string.format(
                    "LOOP STALL: deaf for %dms — slowest step %s (%dms)%s. "
                    .. "Every message that arrived in that window is gone.",
                    busy, stepName, stepMs, detail))
            end

            -- EMITTED UNCONDITIONALLY, every minute, and that is deliberate.
            --
            -- If the stall lines above were the only output, their absence would
            -- mean either "nothing stalled" or "the instrument is broken", and
            -- those must not look alike. That shape has now cost this project
            -- four wrong conclusions in a week. A rollup of zeros is a
            -- measurement; a MISSING rollup means the instrument stopped.
            --
            -- It carries the denominator for the same reason: "slow=0" alone is
            -- a shrug, "slow=0 iters=4200" is a result.
            local now2 = os.epoch("utc")
            if now2 - loopLastRollup >= LOOP_ROLLUP_MS then
                logInfo(string.format(
                    "loop rollup: iters=%d busy_ms_avg=%.1f busy_ms_max=%d "
                    .. "slowest=%s slow=%d",
                    loopIters,
                    loopIters > 0 and (loopBusySum / loopIters) or 0,
                    loopBusyMax, loopBusyMaxOp, loopSlowCount))
                loopIters, loopBusySum, loopBusyMax, loopSlowCount = 0, 0, 0, 0
                loopBusyMaxOp  = "-"
                loopLastRollup = now2
                -- Once a minute as well as after every job save. A check that
                -- only runs when a job saves cannot see anything else filling
                -- the disk -- a crash log, an update's temporary copies -- and
                -- an idle server saves nothing at all.
                warnIfDiskTight()
            end
        end
    end
end

-- ─── Test seam ───────────────────────────────────────────────────────────────
--
-- This file holds the registry, the dispatcher and every job-recovery path, and
-- has had NO test coverage at all -- because requiring it enters the run loop
-- below and never returns, so a suite could only ever mirror its logic in a
-- comment and hope. That is how the stale-IDLE guard silently disabled the
-- idle-stuck reconciler the day after it was written and went unnoticed for two
-- months while a healthy miner sat unusable at its dock.
--
-- Setting _G.__CC_SERVER_TEST before the require hands back the internals
-- instead of starting the server. Production never sets it, so the run loop is
-- entered exactly as before and the trailing return is unreachable there --
-- this changes nothing about how the server behaves.
--
-- state and registry are locals; jobQueue is already a global (line 655).
if _G.__CC_SERVER_TEST then
    server._test = {
        ETA      = ETA,
        checkStaleSupports = checkStaleSupports,
        state    = state,
        bridgeJson = bridgeJson,
        registry = registry,
        jobQueue = jobQueue,
        dispatcher = dispatcher,
        CFG      = CFG,
        -- The message handlers, so a test can drive the real dispatch path
        -- rather than an internal that only the test calls.
        handlers = handlers,
        -- The one function every private reply goes through. Exposed so the
        -- per-turtle channel's "exactly one transmission" rule can be asserted
        -- directly: a doubled JOB_ASSIGN makes the server reassign a live job.
        sendTo   = sendTo,
        phaseEta = phaseEta,
        -- Zone persistence, so the KV/disk paths are actually covered. The plan
        -- assumed this file could not be required and treated the harness as a
        -- collateral-damage check only; the seam above makes it testable.
        loadPersistentZones = loadPersistentZones,
        savePersistentZones = savePersistentZones,
        migrateZonesToCloud = migrateZonesToCloud,
        -- Wall-clock scheduling for periodic work. The callers live inside
        -- server.run's closure and cannot be reached, but the due-check itself
        -- carries the seconds/milliseconds boundary worth pinning down.
        isDue = isDue,
        -- Persistence, so the disk-exhaustion fixes are covered rather than
        -- inferred. saveJobs is the writer; dropBackupAfterVerify is the half
        -- that decides whether a second full copy of every file survives.
        saveJobs = saveJobs,
        saveMiningZones = saveMiningZones,
        pushWitness = pushWitness,
        warnIfDiskTight = warnIfDiskTight,
        diskReport = disk.report,
        tidyDisk   = disk.tidy,
        dropBackupAfterVerify = dropBackupAfterVerify,
        -- The continuous-log delta selector. Every interesting property lives
        -- here: the cap that keeps the payload bounded, and the fixed-window
        -- fallback that keeps a mixed-version fleet from re-sending for ever.
        logSelect = logSelect,
        noteBridgeBoot = noteBridgeBoot,
        sectorHolder   = sectorHolder,
        clearSectorFails = clearSectorFails,
        jobEta           = ETA.forJob,
        sectorFoundOre   = ETA.foundOre,
        sectorMinedOre   = ETA.minedOre,
        heldSectorSecs   = ETA.heldSecs,
        queuedSectorSecs = ETA.queuedSecs,
        meanScannedOre   = ETA.meanOre,
        fanOutUpdateAll  = fanOutUpdateAll,
        mineJobLive      = mineJobLive,
        dumpZoneOreMap   = dumpZoneOreMap,
        ensureMineZone   = ensureMineZone,
        loadMiningZones  = loadMiningZones,
        saveSectorProgress = saveSectorProgress,
        overlaySectorProgress = overlaySectorProgress,
        recomputeZoneOre = recomputeZoneOre,
        -- The dock load exactly as server.run does it, loggers included.
        loadDocks = function() W.loadDockAssignments(logInfo, logWarn) end,
        registry = registry,
    }
    return server
end

-- Auto-reboot on crash: server.run() crashing silently leaves the bridge stale
-- forever with no log. Wrap it so any unhandled error is printed and the
-- computer reboots itself (turtles re-register when server comes back up).
while true do
    local ok, err = pcall(server.run)
    if not ok then
        -- Persist BEFORE rebooting. state.log lives in memory and dies with the
        -- reboot, so print() alone means the reason survives only as a line on
        -- a screen nobody was watching -- and a crash LOOP is then completely
        -- invisible. Every turtle re-registering afterwards also reads as
        -- "the turtles rebooted", which sends diagnosis the wrong way.
        -- Wrapped so a failure to write the log can never stop the reboot.
        pcall(function()
            local stamp = os.epoch("utc")
            local human = ""
            local okd, d = pcall(os.date, "%Y-%m-%d %H:%M:%S")
            if okd and d then human = " " .. tostring(d) end
            local f = fs.open(CRASH_LOG_FILE, "a")
            if f then
                f.writeLine(string.format("[%d%s] server.run crashed: %s",
                    stamp, human, tostring(err)))
                f.close()
            end
        end)
        print("[FATAL] server.run crashed: " .. tostring(err))
        print("Rebooting in 5 seconds...")
        sleep(5)
        os.reboot()
    end
end
