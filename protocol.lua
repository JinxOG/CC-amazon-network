-- protocol.lua
-- Shared message protocol for the CC autonomous network.
-- Required by every computer and turtle. Load with:
--   local proto = require("protocol")

local proto = {}

proto.VERSION = "1.9.175"

-- ─── Channels ────────────────────────────────────────────────────────────────

proto.CH_SERVER    = 1    -- turtles → server
proto.CH_BROADCAST = 2    -- server → all turtles
proto.CH_PRIVATE   = 3    -- server → specific turtle (turtle filters by its own ID)
proto.CH_WAREHOUSE = 4    -- server ↔ warehouse computer
proto.CH_LOCAL     = 5    -- turtle ↔ turtle direct (short range coordination)
proto.CH_ATC       = 7    -- turtles → the base air-traffic control computer (atc.lua); it answers on each turtle's private channel

-- ─── Message Types ───────────────────────────────────────────────────────────

proto.MSG = {
    -- Turtle lifecycle
    REGISTER       = "REGISTER",        -- turtle → server: announce presence
    REGISTER_ACK   = "REGISTER_ACK",    -- server → turtle: registration confirmed
    HEARTBEAT      = "HEARTBEAT",       -- turtle → server: periodic alive ping
    RECALL         = "RECALL",          -- server → turtle: return to base

    -- Job flow
    JOB_ASSIGN     = "JOB_ASSIGN",      -- server → turtle: here is your job
    JOB_ACK        = "JOB_ACK",         -- turtle → server: job received
    STATUS_UPDATE  = "STATUS_UPDATE",   -- turtle → server: mid-job progress
    JOB_COMPLETE   = "JOB_COMPLETE",    -- turtle → server: finished successfully
    JOB_FAILED     = "JOB_FAILED",      -- turtle → server: failed, here's why

    -- Warehouse
    ITEM_REQUEST   = "ITEM_REQUEST",    -- turtle → warehouse: periodic queue-ping while waiting (not a pickup handshake)
    -- The warehouse's RS reading, in two parts (approved 2026-09-22).
    --
    -- The FULL item list does not come here at all: 469 items is 49.6 KB of
    -- JSON, 5-8x the largest thing on the wire, and a 96 KB payload made this
    -- server deaf on 2026-08-30. The warehouse posts that straight to the
    -- bridge, which is what serves the dashboard.
    --
    -- What reaches the dispatch server is a bounded digest: the counts the ore
    -- watchdog actually reads, plus two totals for the same-network check. A
    -- keepalive form says "still here" without a new reading, so the fallback
    -- poll can tell a busy warehouse from a stopped one.
    STORAGE_DIGEST           = "STORAGE_DIGEST",
    -- The names the server is watching, so the warehouse need not guess.
    STORAGE_WATCHLIST        = "STORAGE_WATCHLIST",

    -- Position queries (used by support turtles to track their partner)
    TURTLE_QUERY   = "TURTLE_QUERY",    -- turtle → server: what is turtle X's position?
    TURTLE_INFO    = "TURTLE_INFO",     -- server → turtle: here is turtle X's state

    -- Turtle ↔ turtle direct coordination (CH_LOCAL)
    HOLE_READY     = "HOLE_READY",      -- delivery → support: I'm at the hole, come now
    PARTNER_LEFT   = "PARTNER_LEFT",    -- delivery → support: I am not going out with you; stand down, go home
    HOLE_PENDING   = "HOLE_PENDING",    -- delivery → support: still on my way to the hole (the ATC is holding me); wait on
    -- A pair moves only once both halves have accepted (docs/superpowers/specs/2026-11-17-delivery-pair-and-hole-design.md, R1)
    PAIR_GO        = "PAIR_GO",         -- server → delivery: your support has accepted too; go
    PAIR_CANCEL    = "PAIR_CANCEL",     -- server → delivery: the pair is off (a half refused or dropped); stay docked
    PAIR_ASK       = "PAIR_ASK",        -- delivery → server: is my pair on? (answered PAIR_GO, PAIR_CANCEL, or not yet)
    HOME_HEARD     = "HOME_HEARD",      -- support → delivery: I heard RETURN_TO_DOCK; stop repeating it (R3)
    PAIR_ALIVE     = "PAIR_ALIVE",      -- delivery → support, every 20 s of a job: I am here (R4: the pair keeps together on its own word)

    -- Server → turtle heartbeat acknowledgement
    HEARTBEAT_ACK  = "HEARTBEAT_ACK",   -- server → turtle: I'm alive, you're still registered
    -- Server → turtle: your JOB_FAILED (its failId) is in. The turtle repeats a
    -- JOB_FAILED until this arrives (2026-11-18: a one-shot JOB_FAILED was lost in
    -- the server's RS-poll wait and the job never came back).
    JOB_FAILED_ACK = "JOB_FAILED_ACK",
    JOB_COMPLETE_ACK = "JOB_COMPLETE_ACK",
    PARK           = "PARK",            -- server → turtle: another turtle shares your id -- stay where you are (duplicate_id)
    ATC_BAN        = "ATC_BAN",         -- server → ATC: drop this id's bookings and refuse it new ones (duplicate_id)
    RESCUE_DONE    = "RESCUE_DONE",     -- server -> rescuer: every turtle it came for is heard again -- go home
    RESCUE_PAIR    = "RESCUE_PAIR",     -- server -> a delivery woken alone, and its rescuer: you are each other's partner (partnerId, jobId)
    UNPARK         = "UNPARK",          -- server → turtle: the duplicate is seen to (its hold released) -- move again
    ATC_UNBAN      = "ATC_UNBAN",       -- server → ATC: take this id again (its duplicate_id hold released)   -- server → turtle: your JOB_COMPLETE for this job is here (stop repeating it)

    -- Real-time follow signals (CH_LOCAL)
    POSITION_UPDATE = "POSITION_UPDATE", -- delivery → support: here is where I just was
    SUPPORT_WHERE   = "SUPPORT_WHERE",   -- delivery → support: before a new chunk -- come up behind me (my cells) and say where you are
    SUPPORT_HERE    = "SUPPORT_HERE",    -- support → delivery: where I stand now (x, y, z)
    ASCENDING       = "ASCENDING",       -- delivery → support: I'm going up, hold position
    DESCENDED       = "DESCENDED",       -- delivery → support: I'm back underground, resume

    -- Departure staging handshake (CH_LOCAL)
    SUPPORT_STAGED  = "SUPPORT_STAGED",  -- support → delivery: I'm 1 block behind you, descend now

    -- Return journey (CH_LOCAL)
    RETURN_TO_DOCK  = "RETURN_TO_DOCK",  -- delivery → support: I'm inside, ascend and return independently

    -- Job abort (CH_LOCAL)
    JOB_ABORT       = "JOB_ABORT",       -- delivery → support: job failed, return to dock immediately

    -- Remote dispatch (admin → server)
    JOB_REQUEST     = "JOB_REQUEST",     -- admin UI → server: submit a new delivery job

    -- Over-the-air update
    UPDATE_ALL      = "UPDATE_ALL",      -- server → all: download latest files and reboot
    -- server → ONE turtle: reboot now, without updating and without failing
    -- the job. Exists to produce a genuine mid-sector re-registration on
    -- demand, which is the only way to test the stale-sector gate (1.9.104):
    -- its precondition is a reconnect, and waiting for one to happen to a
    -- WORKING miner could take days -- working miners are the population
    -- least affected by the disconnect fault.
    REBOOT          = "REBOOT",
    -- server → ONE turtle: reintroduce yourself, but keep running.
    -- The turtle re-registers with its job coroutine intact, so it reports
    -- midJob=true -- which a REBOOT cannot, having lost the coroutine. That
    -- distinction is the whole point: the stale-sector replay the server
    -- gates at 1.9.104 only happens on the midJob branch, so a reboot never
    -- reaches the code under test and a rebooted turtle proves nothing.
    RE_REGISTER     = "RE_REGISTER",


    -- Warehouse ↔ server ↔ turtle delivery handshake
    WAREHOUSE_QUEUED  = "WAREHOUSE_QUEUED",  -- warehouse → turtle: you're in queue at position N
    DELIVERY_ARRIVED  = "DELIVERY_ARRIVED",  -- turtle → warehouse: at destination, send chests
    CHESTS_READY      = "CHESTS_READY",      -- warehouse → turtle: N chests loaded, pull them
    CHESTS_PLACED     = "CHESTS_PLACED",     -- turtle → warehouse: chests placed, send items
    ITEMS_READY       = "ITEMS_READY",       -- warehouse → turtle: batch of items loaded, pull & fill
    BATCH_DONE        = "BATCH_DONE",        -- turtle → warehouse: batch pulled & distributed, send next
    ITEMS_DONE        = "ITEMS_DONE",        -- warehouse → turtle: all items sent, you're finished
    ITEM_COLLECTED    = "ITEM_COLLECTED",    -- turtle → warehouse: entangled chest clear, job done

    -- Mining sector handshake (miner ↔ server)
    SECTOR_REQUEST = "SECTOR_REQUEST",  -- miner → server: ready for next sector
    SECTOR_ASSIGN  = "SECTOR_ASSIGN",   -- server → miner: here is your sector
    SECTOR_SCAN    = "SECTOR_SCAN",     -- miner → server: one depth-level scan complete, here are found ores
    SECTOR_DONE    = "SECTOR_DONE",     -- miner → server: sector fully mined, here are mined ores
    MINE_COMPLETE  = "MINE_COMPLETE",   -- server → miner: all sectors exhausted, return home

    -- Solo-miner phase reporting (miner → server). Drives the dashboard's
    -- per-node process view and distinguishes a deliberate comms gap during the
    -- loader-retrieval swap from an actual turtle failure.
    MINE_PHASE     = "MINE_PHASE",

    -- Mining recall (miner → support, CH_LOCAL)
    MINE_RECALL = "MINE_RECALL", -- miner → support: job recalled, ascend to sky and return home
    MINE_CLEAR  = "MINE_CLEAR",  -- support → miner: column cleared (stepped east), safe to ascend

    -- Admin commands (server → turtle)
    FORCE_REFUEL = "FORCE_REFUEL", -- server → idle turtle: refuel at dock now

    -- Remote logging (turtle → server)
    TURTLE_LOG   = "TURTLE_LOG",   -- turtle → server: batch of recent print() lines for remote monitoring

    -- Placed chunk loader liveness (loader → server + CH_LOCAL to any miner).
    -- Proves the chunk is actually held, and makes an abandoned loader
    -- self-reporting rather than something the server has to infer.
    LOADER_BEACON = "LOADER_BEACON",

    -- Base air-traffic control (atc.lua, 2026-11-03). A turtle books its route
    -- through the base as an ordered list of sections (ATC_REQUEST), asks before
    -- each step into a new section (ATC_ENTER), gives each back as it leaves
    -- (ATC_LEAVE) and drops what it no longer needs (ATC_CANCEL). Every answer is
    -- one ATC_REPLY. ATC_HELLO (broadcast, a new epoch) asks every turtle in the
    -- base where it is; ATC_REPORT is the answer.
    -- docs/superpowers/specs/2026-11-03-base-atc-design.md
    ATC_REQUEST = "ATC_REQUEST",
    ATC_ENTER   = "ATC_ENTER",
    ATC_LEAVE   = "ATC_LEAVE",
    ATC_CANCEL  = "ATC_CANCEL",
    ATC_REPLY   = "ATC_REPLY",
    ATC_HELLO   = "ATC_HELLO",
    ATC_REPORT  = "ATC_REPORT",
    ATC_PATH    = "ATC_PATH",      -- turtle → ATC: walked this many cells of its booked path (atc.lua (D))
    ATC_PATHADD = "ATC_PATHADD",   -- turtle → ATC: add these detour cells to my path (answered)
}

-- ─── Turtle Roles ────────────────────────────────────────────────────────────

proto.ROLE = {
    DELIVERY = "DELIVERY",
    BUILDER  = "BUILDER",
    SUPPORT  = "SUPPORT",
    MINER    = "MINER",
    ANDROID  = "ANDROID",
    LOADER   = "LOADER",     -- placed chunk loader, never dispatched
}

-- ─── Job Types ───────────────────────────────────────────────────────────────

proto.JOB = {
    DELIVER        = "DELIVER",         -- carry items from warehouse to destination
    BUILD          = "BUILD",           -- construct a structure from blueprint
    SUPPORT_FOLLOW = "SUPPORT_FOLLOW",  -- follow a partner turtle to keep it chunk loaded
    PATROL         = "PATROL",          -- chunk-load a static region
    MINE           = "MINE",            -- scan sectors and mine ore veins
    RESCUE         = "RESCUE",          -- a support wakes turtles stranded by an unsaved kill (chunk loading)
}

-- ─── Turtle Status ───────────────────────────────────────────────────────────

proto.STATUS = {
    IDLE        = "IDLE",
    TRAVELLING  = "TRAVELLING",
    LOADING     = "LOADING",
    WORKING     = "WORKING",
    RETURNING   = "RETURNING",
    ERROR       = "ERROR",
}

-- ─── Solo Miner Phases ───────────────────────────────────────────────────────
-- Ordered lifecycle of one sector. Reported on entry to each phase so the
-- dashboard can show exactly where a node is, and so a stall is attributable.
proto.PHASE = {
    DEPARTING       = "DEPARTING",        -- leaving the depot, modem+chunky
    TRAVELLING      = "TRAVELLING",       -- flying to sector, self-loading
    PLACING_LOADER  = "PLACING_LOADER",   -- placing the carried chunk loader
    SWAP_TO_PICKAXE = "SWAP_TO_PICKAXE",  -- chunky → pickaxe
    SCANNING        = "SCANNING",          -- geo scan at a depth level
    MINING          = "MINING",            -- working ores inside the fence
    DUMPING         = "DUMPING",           -- emptying to the ore ender chest
    SWAP_TO_CHUNKY  = "SWAP_TO_CHUNKY",   -- pickaxe → chunky, loader still down
    RETRIEVING      = "RETRIEVING",        -- comms-gap window: digging loader up
    RETURNING       = "RETURNING",         -- flying home, modem+chunky
    DOCKED          = "DOCKED",
}

-- ─── Sequence Counter ────────────────────────────────────────────────────────

local _seq = 0
local function nextSeq()
    _seq = _seq + 1
    return _seq
end

-- ─── Core Encode / Decode ────────────────────────────────────────────────────

-- `to` defaults to "server" when the caller names no recipient.
--
-- decode REQUIRES every field, so a message encoded with to = nil is rejected
-- at the far end -- and rejected silently, because an undecodable message has
-- no type to log against. The warehouse sent its logs, its keepalives and its
-- storage digests that way for nine days: running perfectly, heard by nobody,
-- with an ender modem that worked in both directions the whole time. Found
-- 2026-09-23 after the receive direction was proven live by an UPDATE_ALL.
--
-- Defaulting here rather than at each call site fixes every existing sender at
-- once, including ones nobody has looked at yet.
function proto.encode(msgType, from, to, payload)
    return {
        type    = msgType,
        from    = from,
        to      = to or "server",
        seq     = nextSeq(),
        ts      = os.epoch("utc"),
        payload = payload or {},
    }
end

-- Returns true, msg on success or false, err on failure.
function proto.decode(msg)
    if type(msg) ~= "table" then
        return false, "message is not a table"
    end
    for _, field in ipairs({"type", "from", "to", "seq", "ts", "payload"}) do
        if msg[field] == nil then
            return false, "missing field: " .. field
        end
    end
    if not proto.MSG[msg.type] then
        return false, "unknown message type: " .. tostring(msg.type)
    end
    return true, msg
end

-- ─── Payload Builders ────────────────────────────────────────────────────────

function proto.payloadRegister(role, fuelLevel, fuelMax, position)
    return {
        role     = role,
        fuel     = fuelLevel,
        fuelMax  = fuelMax,
        position = position,
    }
end

-- phase/chunk/commsGap are optional and nil for every non-miner role, so
-- delivery and support heartbeats are unchanged on the wire.
function proto.payloadHeartbeat(status, fuelLevel, position, jobId, extra)
    extra = extra or {}
    return {
        status   = status,
        fuel     = fuelLevel,
        position = position,
        jobId    = jobId,
        version  = proto.VERSION,
        phase    = extra.phase,
        chunk    = extra.chunk,      -- { cx=, cz= } the miner is working in
        commsGap = extra.commsGap,   -- true while a deliberate gap is expected
        hardware = extra.hardware,   -- the role's own fitness check, idle only
    }
end

-- params is job-specific. DELIVER/BUILD/SUPPORT_FOLLOW still include
-- partnerId for the paired turtle. MINE is solo since v1.9.0 (the miner
-- carries its own chunk loader) and has no partnerId at all.
--   DELIVER:        { items={[name]=count}, destination={x,y,z}, partnerId="id" }
--   BUILD:          { blueprint="name", origin={x,y,z}, facing=0, partnerId="id" }
--   SUPPORT_FOLLOW: { partnerId="id", masterJobId="job_id", fuelManage=false }
--   MINE:           { centerX=n, centerZ=n, radius=n, scanY=56 }
function proto.payloadJobAssign(jobId, jobType, params)
    return {
        jobId   = jobId,
        jobType = jobType,
        params  = params,
    }
end

function proto.payloadJobAck(jobId, accepted, reason)
    return {
        jobId    = jobId,
        accepted = accepted,
        reason   = reason,
    }
end

function proto.payloadStatusUpdate(jobId, status, detail, position)
    return {
        jobId    = jobId,
        status   = status,
        detail   = detail,
        position = position,
    }
end

function proto.payloadJobComplete(jobId, result)
    return { jobId = jobId, result = result or {} }
end

function proto.payloadJobFailed(jobId, reason, recoverable)
    return {
        jobId       = jobId,
        reason      = reason,
        recoverable = recoverable or false,
    }
end

function proto.payloadItemRequest(jobId, items, pickupPoint)
    return {
        jobId       = jobId,
        items       = items,
        pickupPoint = pickupPoint,
    }
end

function proto.payloadRecall(reason)
    return { reason = reason or "server_request" }
end

function proto.payloadTurtleQuery(targetId)
    return { targetId = targetId }
end

function proto.payloadTurtleInfo(targetId, online, status, position, jobId, fuel)
    return {
        targetId = targetId,
        online   = online,
        status   = status,
        position = position,
        jobId    = jobId,
        fuel     = fuel,
    }
end

-- ─── Mining Payload Builders ─────────────────────────────────────────────────

function proto.payloadSectorRequest(jobId)
    return { jobId = jobId }
end

-- ─── Sector leases ───────────────────────────────────────────────────────────
--
-- SECTOR_STEP is 32, but the geo scanner reads radius 16 -- 33 blocks wide. So
-- sector 1120 covers x 1104-1136 and sector 1152 covers x 1136-1168: they SHARE
-- the column at x=1136. That was harmless while fences were 48 wide and
-- overlapped anyway; it is not harmless once exclusivity is the point, because
-- two leaseholders could both legitimately stand on that column.
--
--   Scans may overlap. Leases must tile.
--
-- So the lease is the half-open 32, [sx-16, sx+15], while the scan still reads
-- 33 wide. These are different things and only one of them is a promise.
--
-- This lives in protocol.lua rather than geofence.lua because geofence does not
-- ship to the server (see install.lua PROFILES) and BOTH sides need the same
-- arithmetic. One definition is what stops the off-by-one coming back.
proto.SECTOR_STEP = 32

-- Highest y a leaseholder may occupy. RETIRED -- nil, so no ceiling is issued.
--
-- W3 specified 160 and W1 asked, on integrating it, whether it earned the two
-- ordering constraints it costs. Re-examined, it does not, and the reasoning is
-- recorded here so it is not reinvented:
--
--   * A fence is a SELF-restriction. It never stops another turtle entering our
--     lease. Exclusivity comes entirely from nextSector never issuing the same
--     sector twice, so a ceiling adds no exclusivity at all.
--   * The x/z bounds already confine the holder to its own sector at EVERY
--     altitude, and the lease must be released before travelling home regardless,
--     because those bounds would block the journey.
--   * The ceiling was introduced (design 3.2) as a RELAXATION -- to stop a
--     bedrock-to-sky fence deadlocking four miners on the way home. Releasing the
--     lease for transit already achieves that, so the relaxation is redundant.
--   * What remains is a miner rising inside its OWN column while a neighbour
--     transits overhead. Design 3.2 already names the dig guard as the backstop
--     there, and the dig guard now exists.
--
-- So it prevented nothing the x/z bounds do not, and cost two orderings that
-- strand a miner if either is wrong -- both of which W1 hit while integrating.
--
-- The MECHANISM is kept and still tested: geofence.setLease takes a ceilingY and
-- fenceBlocksStep honours it as a one-way barrier. Re-enabling is one value here.
-- It is safe to re-enable now in a way it was not before, because the semantics
-- were also fixed: a ceiling can only ever refuse an upward move.
proto.LEASE_CEILING_Y = nil

-- Inclusive block bounds of the lease for a sector centred on (sx, sz).
-- math.floor, not `/` alone: on Lua 5.3+ (the test harness) 32/2 is the FLOAT
-- 16.0, so the bounds would go onto the wire as 1136.0 rather than 1136. CC's
-- Lua 5.2 does not distinguish the two, so this would have looked correct in
-- every test and only differed in the serialised payload. `//` is not available
-- in 5.2, so it cannot be used here.
function proto.leaseBounds(sx, sz)
    local half = math.floor(proto.SECTOR_STEP / 2)
    return sx - half, sz - half, sx + half - 1, sz + half - 1
end

function proto.payloadSectorAssign(jobId, sectorX, sectorZ, scanY, surveyMode)
    local x1, z1, x2, z2 = proto.leaseBounds(sectorX, sectorZ)
    return {
        jobId      = jobId,
        sectorX    = sectorX,
        sectorZ    = sectorZ,
        scanY      = scanY or 56,
        surveyMode = surveyMode == true,
        -- The lease the holder must fence itself to. Additive (P6): an older
        -- miner ignores these fields and behaves exactly as before.
        lease      = {
            x1 = x1, z1 = z1, x2 = x2, z2 = z2,
            ceilingY = proto.LEASE_CEILING_Y,
        },
    }
end

function proto.payloadSectorScan(jobId, sectorX, sectorZ, scanY, foundOres, minedOres)
    return {
        jobId      = jobId,
        sectorX    = sectorX,
        sectorZ    = sectorZ,
        scanY      = scanY,
        foundOres  = foundOres or {},
        minedOres  = minedOres or {},
    }
end

-- unreachable and band are ADDITIVE (P6): a server that predates them ignores
-- them, and a miner too old to send them leaves them nil, which every reader
-- must treat as "this survey did not say" rather than as zero.
--
-- WHY THEY ARE HERE. The coordinate ore-index card sets six conditions a count
-- must meet before a build planner may source from it. Two of them are about
-- what the number does NOT include:
--   condition 2, STATE THE VERTICAL BAND -- the four scan levels at radius 16
--     cover one continuous band and nothing outside it, so "how much iron is in
--     this zone" is really "in a 100-block band". A planner must be given the
--     band, not a bare number.
--   condition 6, PUBLISH WHAT IT COULD NOT SEE -- the ore dropped for being
--     below the dig floor or outside the lease, alongside the usable count.
--     Both numbers already existed per level, were printed, and were thrown
--     away; a log line is not something a consumer can read.
-- The card itself says a survey that cannot report its own blind spots is "the
-- failure mode this project keeps hitting: a number whose pass state and
-- no-data state look identical".
--   condition 4, SAY WHEN AND WHETHER IT HAS SINCE BEEN MINED -- a census is a
--     point-in-time reading of UNMINED ground, and after mining a re-scan sees
--     only residue. Without a timestamp and a survey/mined flag per sector, a
--     planner sources from ground already emptied. `taken.at` is when, and
--     `taken.surveyOnly` says whether this pass mined anything: true means the
--     counts describe untouched ground, false means they were taken while this
--     miner was emptying it.
--   condition 5, BLOCKS ARE NOT ITEMS -- the scanner counts blocks and a build
--     needs item yields, which depend on the ore and on fortune. The card
--     allows either publishing block counts and saying so plainly, or carrying
--     the conversion. This publishes blocks and says so: `taken.countsAre`.
--   TIER 1 CENSUS -- `census` is name -> block count for EVERY block in the
--     sector's band, not just ore, which is what a build planner actually needs
--     ("mostly removing the isOre filter", per the design). Each block is
--     counted exactly once: the scan levels own disjoint slices of Y
--     (mine_flow.censusBand), so nothing is deduplicated by position and
--     nothing is double-counted. Measured size, 2026-09: 114 entries per
--     sector, 3,924 bytes raw and 1,082 with names interned.
--   TIER 2 COORDINATES -- `watch` carries the exact positions of WATCHLISTED
--     materials only, packed at 3 bytes each relative to the sector corner and
--     the band floor it names. The watchlist is load-bearing rather than a
--     refinement: the design measured every ore type at ~19 KB a sector against
--     ~2-4 KB for three or four materials, against a hard 128 KB store cap, and
--     one mine order routinely covers 12 sectors. `refused` is how many the cap
--     turned away, because a survey that drops coordinates silently is worse
--     than one that says it dropped them.
function proto.payloadSectorDone(jobId, sectorX, sectorZ, oreCount, foundOres, minedOres,
                                 unreachable, band, taken, census, watch)
    return {
        jobId      = jobId,
        sectorX    = sectorX,
        sectorZ    = sectorZ,
        oreCount   = oreCount  or 0,
        foundOres  = foundOres or {},
        minedOres  = minedOres or {},
        unreachable = unreachable,   -- { belowFloor, outsideLease, floorY } or nil
        -- { minY, maxY, levels, ofLevels } or nil. The Y the census ACTUALLY
        -- covers, which is narrower than the nominal column when the sector
        -- resumed part-way: levels < ofLevels says so outright. Nil means no
        -- level was censused, never "the band was empty".
        band        = band,
        taken       = taken,         -- { at, surveyOnly, countsAre } or nil
        census      = census,        -- name -> block count for the band, or nil
        watch       = watch,         -- { packed, kept, refused, bytesPerBlock, originX/Y/Z } or nil
    }
end

-- detail is free-form context for the dashboard: a reason, a sector, a count.
function proto.payloadMinePhase(jobId, phase, detail)
    return {
        jobId  = jobId,
        phase  = phase,
        detail = detail,
        ts     = os.epoch("utc"),
    }
end

-- ─── Loader Beacon Payload Builder ───────────────────────────────────────────

function proto.payloadLoaderBeacon(position, deployedBy)
    return { position = position, deployedBy = deployedBy, ts = os.epoch("utc") }
end

-- ─── Modem Helpers ───────────────────────────────────────────────────────────

-- ─── Per-turtle private channel ─────────────────────────────────────────────
--
-- Every private reply from the server used to ride the single shared
-- CH_PRIVATE, so every turtle received all fifteen turtles' private traffic and
-- discarded fourteen fifteenths of it. Measured 2026-09-15: a turtle whose loop
-- turns 2.7/s loses 4.85% of the acknowledgements the server definitely sent
-- it; one turning 6.7/s loses 1.07%. The mailbox is the bottleneck.
--
-- Each turtle gets its own channel, derived from its COMPUTER ID -- not from
-- its node id, which is the computer LABEL when one is set (the loaders are
-- labelled). The turtle computes it and reports it; the server uses what was
-- reported and never guesses.
--
-- Returns nil when the result would leave the valid channel range. The caller
-- must then stay on the shared channel and say so loudly -- a documented
-- degradation, never a silent one.
proto.CH_PRIVATE_BASE = 1000
proto.CH_MAX          = 65535

function proto.privateChannelFor(computerId)
    local id = tonumber(computerId)
    if not id or id < 0 or id ~= math.floor(id) then return nil end
    local ch = proto.CH_PRIVATE_BASE + id
    if ch > proto.CH_MAX then return nil end
    return ch
end

function proto.openChannels(modem, channels)
    for _, ch in ipairs(channels) do
        modem.open(ch)
    end
end

function proto.send(modem, channel, msg)
    local ok, encoded = pcall(textutils.serialise, msg)
    if not ok then return end  -- silently drop unserializable message
    modem.transmit(channel, proto.CH_SERVER, encoded)
end

-- Receive one message addressed to selfId (or "broadcast"), with optional timeout.
-- evtArg2 holds the modem side for modem_message events and the timer ID
-- for timer events; a single name avoids the misleading legacy 'side' alias.
function proto.receive(selfId, timeout)
    local timer
    if timeout then timer = os.startTimer(timeout) end

    while true do
        local event, evtArg2, ch, repCh, raw = os.pullEvent()
        -- evtArg2: modem side (modem_message) or timer ID (timer)

        if event == "modem_message" then
            local msg = type(raw) == "table" and raw or textutils.unserialise(raw)
            local ok  = msg ~= nil
            if ok and msg then
                local valid, decoded = proto.decode(msg)
                if valid and (decoded.to == selfId or decoded.to == "broadcast") then
                    return decoded
                end
            end
        elseif event == "timer" and evtArg2 == timer then
            return nil
        end
    end
end

-- ─── ID Helpers ──────────────────────────────────────────────────────────────

function proto.selfId()
    local label = os.getComputerLabel()
    if label and label ~= "" then return label end
    return "node_" .. tostring(os.getComputerID())
end

-- A DEPLOY NAMES ITS COMMIT, and every updater fetches from that commit.
--
-- updater.lua fetched .../master/<file> from raw.githubusercontent.com, which
-- answers with Cache-Control: max-age=300. On 2026-10-03 a deploy made seconds
-- after a push installed the PREVIOUS release on the server and all fifteen
-- turtles, and a second deploy six minutes later still gave the server stale
-- files. A URL naming a commit is immutable, so no cache can serve it stale.
--
-- The bridge knows the commit after its git pull and sends it with UPDATE_ALL;
-- each computer writes it here just before running the updater, which reads it
-- and deletes it. No ref (an older bridge, a manual run) means master, as before.
proto.UPDATE_REF_FILE = "update_ref.txt"

-- True when version a is OLDER than b, comparing dotted numbers ("1.9.58" <
-- "1.9.132"). Non-numeric or missing parts compare as 0; anything unreadable
-- is never "older", so a garbled report cannot trigger an update.
function proto.versionOlder(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    local pa, pb = {}, {}
    for n in a:gmatch("[^.]+") do pa[#pa + 1] = tonumber(n) or 0 end
    for n in b:gmatch("[^.]+") do pb[#pb + 1] = tonumber(n) or 0 end
    for i = 1, math.max(#pa, #pb) do
        local x, y = pa[i] or 0, pb[i] or 0
        if x ~= y then return x < y end
    end
    return false
end

-- A full 40-hex commit id, and nothing else: it becomes part of a URL.
function proto.isCommitRef(ref)
    return type(ref) == "string" and #ref == 40 and ref:match("^%x+$") ~= nil
end

-- Write the ref for the updater, or remove a stale one. Returns whether pinned.
function proto.stageUpdateRef(ref)
    if proto.isCommitRef(ref) then
        local f = fs.open(proto.UPDATE_REF_FILE, "w")
        if f then f.write(ref); f.close(); return true end
        return false
    end
    if fs.exists(proto.UPDATE_REF_FILE) then fs.delete(proto.UPDATE_REF_FILE) end
    return false
end

return proto
