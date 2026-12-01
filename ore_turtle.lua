-- ore_turtle.lua
-- Rename to startup.lua on any miner turtle.
--
-- SOLO miner. It carries its own chunk-loader turtle as cargo, places it at
-- each sector, swaps chunky -> pickaxe so it can mine inside that loader's
-- footprint, then swaps back and takes the loader with it. Mining has no
-- support partner any more. Delivery still does: signalPartner and the
-- MINE_RECALL/MINE_CLEAR/RETURN_TO_DOCK message types stay in turtle_base.lua
-- and protocol.lua untouched -- what was removed here is mining's *calls* into
-- them, not the mechanism.
--
-- Inventory layout (equipment.SLOTS is the authority):
--   Slot  1     advancedperipherals:geo_scanner (placed, used, picked back up)
--   Slot  2     the carried chunk-loader turtle
--   Slot  3     whichever of pickaxe/chunky is currently stowed
--   Slot  4     the modem, only during the retrieval window
--   Slots 5-13  mining output  -> dumped to the ore E-chest after each sector
--   Slot 14     coal reserve   (slot-14 top-up before EC refuel)
--   Slot 15     fuel ender chest (self-refuel coal source)
--   Slot 16     ore ender chest  (-> RS storage)

local base         = require("turtle_base")
local proto        = require("protocol")
local W            = require("waypoints")
local equipment    = require("equipment")
local geofence     = require("geofence")
local loader_state = require("loader_state")
local mine_flow    = require("mine_flow")

-- ── Slots ────────────────────────────────────────────────────────────────────
local S_SCANNER = equipment.SLOTS.SCANNER   -- 1
local S_LOADER  = equipment.SLOTS.LOADER    -- 2
local S_TOOL    = equipment.SLOTS.TOOL      -- 3
local S_MODEM   = equipment.SLOTS.MODEM     -- 4
local S_COAL    = equipment.SLOTS.COAL      -- 14
local S_FUEL_EC = equipment.SLOTS.FUEL_EC   -- 15
local S_ORE_EC  = equipment.SLOTS.ORE_EC    -- 16

-- Mining output lives ONLY in these slots now. Slots 2-4 hold the carried
-- loader turtle and whichever upgrades are not currently equipped; the old
-- 2-13 output range would have shipped the miner's own hardware to storage on
-- the first dump.
local MINE_FIRST, MINE_LAST = 5, 13

local PROTECTED = {
    [S_SCANNER] = true, [S_LOADER] = true, [S_TOOL] = true, [S_MODEM] = true,
    [S_COAL]    = true, [S_FUEL_EC] = true, [S_ORE_EC] = true,
}

-- Populated at startup: item name → home slot number.
-- Used as a name-based safety net so protected items can't be dumped
-- even if they're displaced out of their home slot.
local protectedItemNames = {}
-- Slot-indexed companion: home slot → expected item name.
-- Authoritative for rescue because both ECs share the same item name.
local protectedSlotNames = {}

-- ── Config ───────────────────────────────────────────────────────────────────
local SKY_Y        = 200   -- altitude for inter-sector sky travel
local SURVEY_TRAVEL_Y = 175  -- survey/first-sector travel altitude
local FUEL_WARN    = 3000  -- self-refuel threshold
local SCAN_RADIUS  = 16    -- geo scanner radius (blocks)
-- A turtle standing on the scan square is almost always one passing through a
-- shared shaft, so the level is retried before the sector is given up. Three
-- tries five seconds apart: long enough for a transit, short enough that a
-- parked turtle is not waited on for minutes.
-- TIER 2 WATCHLIST: the materials whose exact coordinates are indexed.
--
-- A PLACEHOLDER FOR THE USER TO SET, and deliberately narrow. The design
-- measured why: at ~4,800 indexed blocks per sector, every ore type costs
-- ~19 KB against ~2-4 KB for three or four materials, so the watchlist "buys
-- back most of an order of magnitude in sectors retained" against a hard
-- 128 KB cap. Indexing everything would thrash eviction before one mine order
-- finished, since a single order routinely covers 12 sectors.
--
-- These three are a reasonable default for build inputs, not a considered
-- choice of the user's priorities -- that is theirs to make, and changing this
-- list is the whole of it.
local WATCHLIST = {
    ["minecraft:iron_ore"]            = true,
    ["minecraft:deepslate_iron_ore"]  = true,
    ["minecraft:copper_ore"]          = true,
    ["minecraft:deepslate_copper_ore"] = true,
}
local WATCH_CAP = 4096   -- blocks per sector; refused rather than exceeded

local SCAN_RETRIES    = 3
local SCAN_RETRY_WAIT = 5
local SCANNER_NAME = equipment.ITEMS.SCANNER
local MIN_ORE_Y    = -58   -- 1.18+ world: bedrock ends at Y=-60; safe floor is -58

-- Footprint from docs/superpowers/specs/chunkloader-footprint.md. Measured in
-- CHUNKS: 1 => the 3x3 chunks around the loader's own chunk, which covers the
-- whole 33x33 sector. The pack loads 5x5 (chunkyTurtleRadius=2), so this leaves
-- one chunk of slack on every side.
--
-- This is the only thing keeping the miner inside loaded chunks while its own
-- chunky upgrade is stowed. Do NOT raise it without raising chunkyTurtleRadius
-- in the Advanced Peripherals config first -- nothing checks that they agree,
-- and a mismatch does not error, it freezes the turtle in an unloaded chunk.
local FENCE_CHUNK_RADIUS = 1

-- Where the miner stands to place its loader, as an offset from the sector
-- centre. Sector centres are multiples of SECTOR_STEP=32 and therefore sit
-- exactly ON a chunk boundary: placing from there would drop the loader into
-- whichever neighbouring chunk we happened to be facing, and the fence would
-- cover the wrong 3x3. From 8 blocks in, every facing keeps both the miner and
-- the loader inside the sector's own anchor chunk.
local STAND_OFFSET = 8

-- Retrieval retries. A mismatch is usually a block or two of dead-reckoning
-- drift, which a fresh GPS fix plus the loader's own broadcast position
-- corrects. Three is enough for that and small enough that a genuinely missing
-- loader still fails quickly rather than burning a job's worth of time.
local RETRIEVE_ATTEMPTS    = 3
-- Loaders beacon every 5s, so one interval plus margin. Kept under Invariant J's
-- 10-second silent-wait limit, and the wait logs what it is waiting for anyway.
local RETRIEVE_BEACON_WAIT = 7
-- Face south before placing so the loader lands on the +Z side of the stand,
-- i.e. away from the sector centre the miner works and returns from. Facing is
-- read back from base.getFacing() rather than assumed -- this only decides
-- WHERE the loader goes, never where the code thinks it went.
local PLACE_FACING = 2

-- Loader liveness while mining. The loader beacons every 5s (loader_turtle.lua
-- BEACON_INTERVAL), but the job coroutine only sees modem traffic while it is
-- actually blocked in base.receive: anything arriving while it is inside a
-- turtle move is delivered to turtle_base's control loop instead.
--
-- For a BEACON that still means gone, which is why the windows below are sized
-- the way they are. Beacons are TRANSIENT_TYPES: the control loop does not queue
-- them, deliberately, because noteBeacon verifies one by exact block position
-- and a stale beacon is worse than none. Other message types ARE queued as of
-- 1.9.72 and are waiting in the job inbox rather than lost -- do not read this
-- paragraph as saying dropping is safe in general.
--
-- So "no beacon" only means anything after we have deliberately
-- listened, which costs mining time -- hence a long interval, a listen window
-- comfortably wider than one beacon period, and a grace window spanning more
-- than two checks so a single missed window never abandons a good sector.
local BEACON_CHECK_EVERY = 90    -- seconds of mining between liveness polls
local BEACON_LISTEN_SECS = 7     -- listen this long each poll (> one beacon period)
local BEACON_GRACE_SECS  = 240   -- no matching beacon in this long => treat as dead

-- A server outage must not leave the miner parked in the field with a loader
-- force-loading a chunk. After this long, take ourselves home unaided.
local SERVER_DOWN_LIMIT_MS = 300000   -- 5 minutes

-- Y levels scanned per sector — each covers ±16 blocks vertically.
-- 1.18+ ore peaks: iron/coal y=16, copper/gold y=0, redstone y=-32, diamond y=-52.
local SCAN_LEVELS = { 16, 0, -32, -52 }

-- REGISTERED BEFORE base.init, NOT where it is used. turtle_base recovers
-- the ledger during init, and a kind registered after that first pass is
-- refused as unknown_kind: node_11 raised a NEEDS HANDS it did not need,
-- then recovered the chest a second later from base.run. Measured in
-- sandbox run 20261026-225655.
-- THE ORE CHEST IS A LEDGER KIND (recovery layer, W1's card).
--
-- node_181, 2026-10-08: DUMPING at 22:48:33, a reboot at 22:52 left its chest
-- standing near 2048,16,-3392, slot 16 empty at boot, and it was benched for
-- missing hardware until the user handed it a new one. Nothing on disk said a
-- chest was out there, so nothing could go back for it.
--
-- Registering is nearly all of the work: base.ledger.recover already carries
-- every guard this needed -- it checks the turtle is where it placed it, turns
-- to the recorded facing for a forward placement, verifies the block IS the
-- chest before digging, makes room and refuses with no_room rather than
-- losing the drop, digs through digGuarded, and raises NEEDS HANDS with the
-- coordinates instead of guessing. base.run calls recoverLedger at boot for
-- every role, so a miner picks this up without a line of its own.
--
-- bankPayload chooses between three faces at runtime, so it reports the face
-- and the block it used; base.ledger.placeDown only covers "down".
local ORE_CHEST_ITEM = "enderstorage:ender_chest"
base.ledger.registerKind("ore_chest",
    { blockName = ORE_CHEST_ITEM, homeSlot = S_ORE_EC })

-- THE GEO SCANNER IS A LEDGER KIND TOO (spec owner's ruling, 2026-11-24), so a
-- scanner left in the world is caught by the ledger's own boot recovery and not
-- only by a NEEDS HANDS that can never clear -- which is how node_453 and
-- node_411 were benched for a whole shakeout run each.
--
-- What this buys, all of it already written and tested in base.ledger.recover:
-- it refuses when there is no room and KEEPS the record, raising NEEDS HANDS
-- with the coordinates rather than digging into a full pack; it checks the
-- block below really is the scanner before touching it; and it clears only once
-- the scanner is confirmed in its home slot.
--
-- REGISTERED BEFORE base.init, like the ore chest: a kind registered after
-- init's first recovery pass is refused as unknown_kind. There is a test over
-- every role that pins the ordering.
base.ledger.registerKind("geo_scanner",
    { blockName = SCANNER_NAME, homeSlot = S_SCANNER })

local oreChestLedger = {
    record = function(face, x, y, z)
        local p = base.getPos()
        return base.ledger.record("ore_chest", {
            x = x, y = y, z = z, face = face,
            facing    = p.facing,
            blockName = ORE_CHEST_ITEM,
            turtleAt  = { x = p.x, y = p.y, z = p.z },
        })
    end,
    rollback    = function() base.ledger.rollback("ore_chest") end,
    clearIfHome = function() base.ledger.clearIfHome("ore_chest", S_ORE_EC) end,
}

-- base.init is allowed to fail without killing the whole program.
--
-- comms.init() calls error("No modem found") when it cannot equip a modem, and
-- equipment.reconcile() cannot recover one that is not in the inventory. That is
-- reachable in the field: turtle_base's refuelFromChest drops slots 1-14 on the
-- ground when the inventory is nearly full, and slot 4 is the modem (reported to
-- W3, 2026-08-18).
--
-- Unprotected, that error propagated out of module load and everything below
-- this line never ran -- including recoverPlacedLoader(), so a turtle that lost
-- its modem also permanently abandoned its placed chunk loader, and the
-- os.reboot() at the bottom never fired either. The turtle simply stopped, deaf
-- and motionless, with an error on screen. One was found only because it
-- happened to be near the warehouse.
--
-- Booting on is strictly better: loader recovery does not need comms (Invariant
-- E -- a worker must reach its dock with no server contact at all), so a miner
-- that cannot talk can still retrieve its loader and stop being a lost turtle
-- plus a permanently force-loaded chunk.
-- TELL BASE WE MIGHT NOT BE GOING HOME, before base.init decides for us.
--
-- homeAfterBoot runs inside base.init and, for a field reboot, announces
-- "recovering:" -- which the server reads as "flying home", requeues this
-- miner's job on, and drops the re-send it was holding. That all happens before
-- recoverPlacedLoader gets a say, so without this a miner that fully intended
-- to resume found its job already given away (measured in the simulator:
-- "Held re-send of job_0001 to node_11 dropped: no longer its job").
--
-- The predicate is deliberately the narrowest fact that means "I have somewhere
-- to go back to": an order written beside the loader record. No order, no
-- resume, and the old flight home stands.
base.setResumeIntent(function() return loader_state.order() ~= nil end)

local _commsOk, _commsErr = pcall(base.init, proto.ROLE.MINER)
if not _commsOk then
    print("[MINER] BOOT DEGRADED: " .. tostring(_commsErr))
    print("[MINER] Continuing without comms so the loader can still be recovered.")
    print("[MINER] Check slots: 1 scanner, 2 loader, 3 tool, 15 fuel EC, 16 ore EC.")
    -- AND TRY TO SHIP THOSE LINES, the same reason the fatal-crash handler
    -- does (1.9.159): print is logship's, so all three sit in the on-disk
    -- queue, and the control loop that would normally send them has not
    -- started -- base.init is where this failed. Found by the crash-message
    -- scenario, which caught an injected fault landing HERE rather than in
    -- base.run and saw nothing reach the server: the same fault that card
    -- fixed, on the path it did not cover.
    --
    -- It will often fail, and that is fine: this branch exists precisely
    -- because comms could not be brought up. A flush that cannot send
    -- leaves the lines queued for the next boot, which is strictly better
    -- than not trying. pcall'd so it cannot turn a degraded boot into no
    -- boot at all.
    pcall(base.flushLogs)
end

-- Forward declaration: checkFuel (defined below) calls rescueProtectedItems,
-- which is a `local function` further down the file. Without this declaration
-- that call compiled to a GLOBAL lookup and was nil at runtime — a latent
-- "attempt to call a nil value" crash on the fuel-EC-displaced path.
local rescueProtectedItems

-- Forward declaration: checkFuel and the FORCE_REFUEL handler both run before
-- dumpOres is defined, and both must empty the ore first. See its definition
-- below for why.
local dumpIfInventoryTight

-- ── Phase reporting ──────────────────────────────────────────────────────────
-- base has no job-id accessor, so the miner keeps its own copy for the phase
-- payloads. Set on entry to a job, cleared when it ends.
local _jobId = nil

local function currentChunk()
    local p = base.getPos()
    local cx, cz = geofence.chunkOf(p.x, p.z)
    return { cx = cx, cz = cz }
end

-- The block turtle.place() is about to fill, from the miner's own facing —
-- same convention as mine_flow.aheadBlock and turtle_base.applyMove.
local function aheadBlock()
    local p  = base.getPos()
    local f  = base.getFacing()
    local dx, dz = 0, 0
    if     f == 0 then dz = -1
    elseif f == 1 then dx =  1
    elseif f == 2 then dz =  1
    else               dx = -1 end
    return p.x + dx, p.y, p.z + dz
end

-- mine_flow reports PLACING_LOADER with no detail (it has no comms dependency
-- at all). A LOADER_BEACON carries a position but no deployer — the placed
-- loader has no way to learn which miner put it there — so the miner id plus
-- the block the loader is about to occupy is the join key the server needs to
-- attribute a beacon (or an orphan) to a placement.
local function placingDetail()
    local lx, ly, lz = aheadBlock()
    return string.format("miner=%s loader=%d,%d,%d",
        tostring(base.getSelfId()), lx, ly, lz)
end

local function reportPhase(phase, detail)
    if phase == proto.PHASE.PLACING_LOADER and not detail then
        detail = placingDetail()
    end
    -- RETRIEVING is the deliberate comms-gap window: the server suppresses
    -- ghost/timeout detection while commsGap is set, so it must be set BEFORE
    -- the modem comes off — which it is, because mine_flow reports RETRIEVING
    -- before calling equipment.retrievalSwapIn().
    --
    -- DOCKED reports no chunk: the server clears the last worked chunk on that
    -- phase, and a heartbeat that kept re-sending the dock's own chunk would
    -- immediately undo it.
    local chunk = (phase ~= proto.PHASE.DOCKED) and currentChunk() or nil
    base.setPhase(phase, chunk, phase == proto.PHASE.RETRIEVING)
    base.sendToServer(proto.MSG.MINE_PHASE,
        proto.payloadMinePhase(_jobId, phase, detail))
    print(string.format("[MINER] phase %s%s", phase, detail and (" — " .. detail) or ""))
end

-- ── Autonomous return on a prolonged outage ──────────────────────────────────
-- The 5-minute rule is only useful if it can fire while the miner is actually
-- stuck, which is mid-sector: with the server unreachable the job coroutine is
-- either blocked in tryMove's serverDown hold or looping in waitMsg with a
-- deadline that resets every iteration. A check that only runs between sectors
-- (which is what the 5b brief's placement amounts to) can never fire in the
-- situation it exists for, because by then the loader is already retrieved.
--
-- So the condition is evaluated in three places: tryMove's hold (via the escape
-- hook), waitMsg's freeze, and the two mining loops. The first two only release
-- the wait; the mining loops are what actually turn it into a trip home.

local _serverDownSince = nil

-- Deliberately not latched: if the server comes back this goes false again by
-- itself, so a recovered outage cannot abort a later sector.
local function serverDownTooLong()
    if not base.isServerDown() then
        _serverDownSince = nil
        return false
    end
    _serverDownSince = _serverDownSince or os.epoch("utc")
    return (os.epoch("utc") - _serverDownSince) > SERVER_DOWN_LIMIT_MS
end

-- The state that makes waiting out an outage unacceptable rather than merely
-- inconvenient: a chunk loader of ours standing in the world, force-loading a
-- chunk, with the miner stranded beside it.
local function autonomousReturnDue()
    return serverDownTooLong() and loader_state.hasPlaced()
end

-- Only a miner with a placed loader may break turtle_base's serverDown movement
-- hold. Delivery/support/warehouse never install an escape, so their hold is
-- unchanged.
base.setServerDownEscape(autonomousReturnDue)

-- ── Messaging ────────────────────────────────────────────────────────────────

-- mine_flow's beacon gate calls this. Contract: block for roughly pollSeconds
-- when nothing is arriving (base.receive does, via os.pullEvent), hand every
-- beacon straight to mine_flow.noteBeacon with msg.payload INTACT (noteBeacon
-- verifies a beacon by exact block position out of msg.payload.position — a
-- stripped payload silently disables that check), and never raise: mine_flow
-- does not pcall this hook.
--
-- Asks for LOADER_BEACON specifically rather than draining whatever is next.
--
-- The old shape took ANY message and dropped it after noteBeacon -- the same
-- discard that cost 11.8 hours in the registration storm, where a waiter wanting
-- one type threw away another and the real reply landed with nobody waiting.
--
-- Naming the type matters more than it looks. base.receive drains the inbox
-- BEFORE waiting on the wire, so an unfiltered call here would pop a queued
-- SECTOR_ASSIGN and destroy it. Asking for beacons means inboxPop finds nothing
-- (beacons are TRANSIENT_TYPES and never queued), so nothing is taken from the
-- queue, and anything live that is not a beacon gets routed into the job inbox
-- instead of dropped.
--
-- Beacons still arrive live, which is what mine_flow's gate needs: noteBeacon
-- verifies one by exact block position, so a queued stale beacon would be worse
-- than none.
local function pump(pollSeconds)
    local ok, err = pcall(function()
        local msg = base.receive(pollSeconds or 1, proto.MSG.LOADER_BEACON)
        if msg then mine_flow.noteBeacon(msg) end
    end)
    if not ok then print("[MINER] pump error: " .. tostring(err)) end
end

mine_flow.setHooks({
    reportPhase = reportPhase,
    log         = function(m) print("[MINER] " .. m) end,
    -- facing is REQUIRED: placeLoader computes where the loader will land from
    -- it, and a wrong facing puts the loader in the wrong chunk.
    pos         = function()
        local p = base.getPos()
        p.facing = base.getFacing()
        return p
    end,
    pump        = pump,
    -- Turning goes through the journal, never turtle.turnRight: a raw turn
    -- leaves the recorded facing silently disagreeing with the world, and
    -- mine_flow needs to turn for one thing only -- sucking a dropped piece of
    -- equipment back off the ground behind the turtle.
    face        = function(dir) base.move.face(dir) end,
})

-- No longer feeds mine_flow.noteBeacon, and that is safe for two independent
-- reasons -- either alone would do:
--
--   1. Beacons are TRANSIENT_TYPES: never queued, so a filtered receive cannot
--      return one here however long the wait.
--   2. Nothing is standing to beacon. The only caller is waitSectorResponse,
--      which runs AFTER SECTOR_DONE, and the loader is retrieved before that is
--      sent ("Take the loader back BEFORE reporting the sector done"). Loader
--      liveness is not a live question at this point in the cycle.
--
-- Written down because the removed line carried a comment claiming a beacon seen
-- here was as good as one seen in pump. That was true when this drained every
-- message; it is not the reason it can go.
local function waitMsg(types, secs)
    local set = {}
    for _, t in ipairs(types) do set[t] = true end
    local deadline = os.epoch("utc") / 1000 + secs
    while os.epoch("utc") / 1000 < deadline do
        if base.isRecalled() then return nil end
        if base.isServerDown() then
            -- Freeze deadline while server is unreachable so a crash doesn't
            -- trigger sector_request_timeout and dispatch a duplicate miner.
            -- Not forever, though: past the autonomous-return limit the caller
            -- has to be allowed to take the miner home.
            if serverDownTooLong() then return nil end
            deadline = os.epoch("utc") / 1000 + secs
            sleep(2)
        end
        local remain = deadline - os.epoch("utc") / 1000
        if remain <= 0 then break end
        -- Pass the set down instead of filtering after the fact. The old shape
        -- popped a message, checked its type, and dropped it if it did not
        -- match -- so a SECTOR_ASSIGN arriving while this waited for something
        -- else was destroyed exactly the way the registration ACK was.
        -- base.receive routes non-matching messages into the inbox instead.
        local msg = base.receive(math.max(0.5, remain), set)
        if msg then return msg end
    end
    return nil
end

-- ── Loader liveness ──────────────────────────────────────────────────────────

local _lastBeaconPoll = 0
local _beaconLost     = false

local function listenForBeacon(seconds)
    local deadline = os.epoch("utc") / 1000 + seconds
    while os.epoch("utc") / 1000 < deadline do
        if mine_flow.beaconSeenWithin(BEACON_GRACE_SECS) then return true end
        local remain = deadline - os.epoch("utc") / 1000
        if remain <= 0 then break end
        pump(math.max(0.5, remain))
    end
    return mine_flow.beaconSeenWithin(BEACON_GRACE_SECS)
end

-- False once the placed loader has stopped proving it is alive. Only meaningful
-- while the fence is armed: the fence is active exactly when the miner has
-- surrendered its own chunky upgrade and is depending on that loader.
local function loaderStillAlive()
    if not geofence.isActive() then return true end
    if _beaconLost then return false end
    local now = os.epoch("utc") / 1000
    if now - _lastBeaconPoll < BEACON_CHECK_EVERY then return true end
    _lastBeaconPoll = now
    if listenForBeacon(BEACON_LISTEN_SECS) then return true end
    _beaconLost = true
    return false
end

-- The loader has gone quiet. Restoring our own chunk loading is the only thing
-- that matters here — mining can wait, being unloaded cannot be undone — so
-- take the modem's side for chunky rather than the pickaxe's: we may be deep
-- underground and still need to dig our way back out to the loader. Comms stay
-- down until the retrieval swap-out puts the modem back.
local function handleBeaconLoss()
    reportPhase(proto.PHASE.RETRIEVING, "loader beacon lost — restoring own chunk loading")
    base.sendProgress("loader_beacon_lost — restoring own chunk loading")
    -- Comms go down on the next line and stay down until the retrieval swap-out,
    -- with a possibly long climb back to the loader in between. Without this the
    -- missed heartbeats set serverDown ~15s in and tryMove's hold blocks the
    -- trip home forever — a permanent field hang in the very path that exists to
    -- recover from a loader failure.
    base.setAutonomousReturn(true)
    local ok, why = equipment.retrievalSwapIn()   -- modem -> chunky, pickaxe stays
    if ok then
        -- Self-loading again: the fence has nothing left to protect and would
        -- only stop us reaching the loader or getting home.
        geofence.clear()
        print("[MINER] Own chunk loading restored after beacon loss.")
    else
        -- Keep the fence armed: staying inside the (possibly still loaded)
        -- footprint beats wandering out of it with no loading of our own.
        print("[MINER] WARNING: could not restore chunky after beacon loss: " .. tostring(why))
    end
end

-- ── Equipment helpers ────────────────────────────────────────────────────────

-- Get back to travel mode (modem + chunky) from whatever state a failure left
-- us in. Two sides, three upgrades, so exactly one of these applies.
local function restoreTravelMode()
    if not equipment.sideOf("chunky") then
        reportPhase(proto.PHASE.SWAP_TO_CHUNKY)
        local ok, why = equipment.toTravelMode()      -- pickaxe -> chunky
        if not ok then return false, why end
    end
    if not equipment.sideOf("modem") then
        local ok, why = equipment.retrievalSwapOut()  -- pickaxe -> modem, chunky stays
        -- The modem comes back on the side the PICKAXE was on, not the side it
        -- left from, so the wrapper turtle_base holds is stale and its channels
        -- belong to the old instance. Re-acquire before reporting anything.
        base.recoverModem()
        if not ok then return false, why end
    end
    return true
end

-- Never fly anywhere without our own chunk loading. If chunky is off, take the
-- MODEM's side for it rather than the pickaxe's: the trip home may still have
-- to dig up out of a half-mined shaft, and comms are the one thing that can be
-- afforded (they come back with restoreTravelMode once we are home). Falls back
-- to giving up the pickaxe instead if the modem swap is the one that fails —
-- loaded and unable to dig still beats unloaded.
local function prepareToFly()
    if equipment.sideOf("chunky") then return true end
    local ok = equipment.retrievalSwapIn()      -- modem -> chunky, pickaxe stays
    if ok then return true end
    return equipment.toTravelMode()             -- pickaxe -> chunky
end

-- Recovering an ender chest means digging it back up, and digging needs a
-- pickaxe. In travel mode the tool side holds chunky, so borrow the MODEM's
-- side for the duration — never chunky's: a comms gap is recoverable, being
-- unloaded is not. A no-op (and zero behaviour change) whenever the pickaxe is
-- already on, which is the whole of normal mining.
local function withDigTool(what, fn)
    if equipment.sideOf("pickaxe") then return fn() end
    local swapped, why = equipment.toRetrieveMode()   -- modem -> pickaxe
    if not swapped then
        print(string.format("[MINER] %s skipped — cannot equip pickaxe: %s",
            what, tostring(why)))
        return nil
    end
    local ok, err = pcall(fn)
    local back, why2 = equipment.retrievalSwapOut()   -- pickaxe -> modem
    base.recoverModem()   -- the modem came back on the other side; rebind it
    if not back then
        print(string.format("[MINER] WARNING: modem not restored after %s: %s",
            what, tostring(why2)))
    end
    if not ok then error(err, 0) end
    return true
end

-- ── Ore detection ────────────────────────────────────────────────────────────

local function isOre(name, tags)
    if name:find("ore") then return true end
    if type(tags) == "table" then
        for k in pairs(tags) do
            if type(k) == "string" and (k:find("ores") or k:find("ore")) then return true end
        end
    end
    return false
end

-- ── Fuel management ──────────────────────────────────────────────────────────

-- Burn the slot-14 reserve, and unblock the slot if what is in it will not burn.
--
-- The old version selected slot 14 and called refuel() unconditionally. On a
-- slot full of coal ORE that fails silently and leaves it full, which is the
-- state that made the buffer unusable for the rest of the job. tendFuelSlot
-- evicts a non-combustible occupant so the next refuelFromEC has room to suck
-- into.
local function tryRefuelSlot14()
    mine_flow.tendFuelSlot({ slot = S_COAL, first = MINE_FIRST, last = MINE_LAST })
end

-- Full refuel using the existing base.fuel.refuelFromChest() — already handles
-- CHEST_SLOT=15, slot selection, direction finding, and chest recovery.
-- refuelFromChest deploys the entangled chest and breaks it again to recover
-- it, so it needs a pickaxe just like the dump does. FORCE_REFUEL arrives while
-- the miner is docked and idle — i.e. in travel mode, with the pickaxe stowed.
-- The other refuel path: fuel.ensureFuel() in turtle_base's control loop calls
-- refuelFromChest directly, and that PLACES the fuel ender chest and digs it
-- back up. Unwrapped, a miner in travel mode (chunky on the tool side) places
-- the chest, fails to dig it, and is left unable to ever refuel again. Handing
-- base the same withDigTool used everywhere else here closes that path; roles
-- that never install a wrapper keep calling refuelFromChest directly.
base.setDigToolWrapper(withDigTool)

-- Bank ore to the ore ender chest when turtle_base's refuel debris sweep is
-- about to run, so it has nothing left to throw on the ground (W3, 1.9.26).
--
-- This is the only thing that covers fuel.ensureFuel() firing from the control
-- loop: that path reaches refuelFromChest with no W1 code in front of it, so
-- guarding the entrances with dumpIfInventoryTight never could have caught it.
--
-- dumpIfInventoryTight rather than dumpOres, because the two thresholds are
-- provably compatible and this avoids pointless work. The sweep counts free
-- slots across 1-14 and fires below 4; the dump counts free MINING slots 5-13
-- and fires below 4. free(1..14) >= free(5..13) always, so free(5..13) >= 4
-- implies free(1..14) >= 4 and the sweep would not have fired at all. Whenever
-- the sweep fires, the dump fires too -- while dumpOres unconditionally would
-- deploy and recover a chest on refuels that do not need one.
--
-- Safe to call from inside the dig-tool wrapper, which is where refuelFromChest
-- normally runs: withDigTool short-circuits to fn() when a pickaxe is already
-- equipped, so no nested upgrade swap happens. Verified, not assumed.
base.setMakeRoomFn(function() dumpIfInventoryTight("refuel sweep") end)

base.setRefuelFn(function()
    -- FORCE_REFUEL arrives while docked and idle, and goes straight into
    -- refuelFromChest — the call that drops slots 1-14 when the inventory is
    -- tight. Empty the ore first for the same reason checkFuel does.
    dumpIfInventoryTight("force refuel")
    withDigTool("force refuel", function()
        while turtle.getFuelLevel() < turtle.getFuelLimit() do
            if not base.fuel.refuelFromChest() then break end  -- EC empty or missing
        end
        print(string.format("[FUEL] Full refuel complete: %d/%d",
            turtle.getFuelLevel(), turtle.getFuelLimit()))
    end)
end)

-- ── Pre-departure preflight ──────────────────────────────────────────────────
-- The server gained a distance-aware dispatch gate in 1.9.8, but it reasons from
-- zone bounds and cannot see this turtle's real position or what is actually in
-- its inventory. These are the authoritative checks, and the dock is the last
-- point at which refusing a job costs nothing.
--
-- On 1.9.7 a miner departed on 2965 fuel, self-recalled seconds later, and a
-- second stranded mid-air at 0. Both were already doomed when they left.

local MINE_DEEPEST_Y      = SCAN_LEVELS[#SCAN_LEVELS] - SCAN_RADIUS  -- -52 - 16
local MINE_WORK_ALLOWANCE = 3000  -- in-sector navigation, loader place/retrieve, dumps

-- Round-trip fuel for the whole zone: climb to travel altitude, fly to the
-- farthest corner, drop to the deepest scan level, and the same again home.
-- Mirrors mineTripFuel() in central_server.lua; both are deliberately
-- conservative, since being wrong high costs a dispatch hold and being wrong
-- low costs a turtle.
local function fuelForZone(params, skyY)
    if not (params and params.x1 and params.z1 and params.x2 and params.z2) then
        return 0   -- no bounds to reason about; in-field checkFuel still applies
    end
    local p  = base.getPos()
    local dx = math.max(math.abs(params.x1 - p.x), math.abs(params.x2 - p.x))
    local dz = math.max(math.abs(params.z1 - p.z), math.abs(params.z2 - p.z))
    local oneWay = (dx + dz) + math.max(0, skyY - p.y) + (skyY - MINE_DEEPEST_Y)
    return math.ceil(2 * oneWay + MINE_WORK_ALLOWANCE)
end

-- Both ender chests share one item name (EnderStorage separates them by colour
-- frequency, not registry id), so this cannot tell the fuel chest from the ore
-- chest -- only that a chest is present where one is required. That is still
-- enough to catch the layout mistakes that actually happen: a chest sitting in
-- the coal buffer slot, or a missing chest. initProtectedSlots only printed a
-- warning for these and let the miner fly out regardless.
local function looksLikeEnderChest(item)
    if not item then return false end
    return item.name:find("ender") ~= nil or item.name:find("entangled") ~= nil
end

local function preflightSlots()
    -- Without a scanner the miner is not broken, which is the problem: scanSector
    -- prints an error, returns an empty ore list, and the sector completes having
    -- found nothing. It would work its way through a whole zone reporting zero
    -- ore. Refusing at the dock is far cheaper than a silently useless survey.
    local scanner = turtle.getItemDetail(S_SCANNER)
    if not scanner or scanner.name ~= SCANNER_NAME then
        return false, "slot_" .. S_SCANNER .. "_must_hold_the_geo_scanner"
    end
    if not looksLikeEnderChest(turtle.getItemDetail(S_FUEL_EC)) then
        return false, "slot_" .. S_FUEL_EC .. "_must_hold_the_fuel_ender_chest"
    end
    if not looksLikeEnderChest(turtle.getItemDetail(S_ORE_EC)) then
        return false, "slot_" .. S_ORE_EC .. "_must_hold_the_ore_ender_chest"
    end
    -- Slot 14 is the buffer coal is sucked INTO. A chest parked there means the
    -- whole layout is shifted down one, and every fuel path would then read the
    -- ore chest instead of the coal chest.
    if looksLikeEnderChest(turtle.getItemDetail(S_COAL)) then
        return false, "slot_" .. S_COAL .. "_must_be_free_for_coal_not_a_chest"
    end
    return true
end

-- Estimate fuel required to fly home from the current position.
local function fuelToReturn()
    local p  = base.getPos()
    local ah = W.ARRIVALS_HOLE
    local ascent  = math.max(0, SKY_Y - p.y)
    local lateral = math.abs(p.x - ah.x) + math.abs(p.z - ah.z)
    return math.ceil(ascent + lateral + 300)  -- 300 = descent + dock nav + margin
end

-- Deploys the fuel ender chest, so it must be able to dig it back up: always
-- called through withDigTool by checkFuel below.
local function refuelFromEC(jobId)
    -- Restore fuel EC to slot 15 if displaced or crowded out by overflow coal.
    -- suckDown overflow and dumpOres can push the EC out of slot 15.
    do
        local slot15 = turtle.getItemDetail(S_FUEL_EC)
        local ecName = protectedSlotNames[S_FUEL_EC]
        if ecName and (not slot15 or slot15.name ~= ecName) then
            if slot15 then
                -- Wrong item in slot 15 (e.g. overflow coal) — clear it to slot 14.
                turtle.select(S_FUEL_EC)
                turtle.transferTo(S_COAL)
            end
            rescueProtectedItems()  -- find EC in the mining slots and restore it
        end
    end

    local ecItem = turtle.getItemDetail(S_FUEL_EC)
    local ecName = protectedSlotNames[S_FUEL_EC]
    if ecItem and ecName and ecItem.name == ecName then
        turtle.select(S_FUEL_EC)
        -- Never clear this square by destroying a fleet member. A field refuel
        -- happens wherever the miner happens to be, including squares another
        -- turtle is standing on. Going without the refuel is survivable and
        -- reported; mining a neighbour is neither.
        if turtle.detectDown() then
            local dug, why = mine_flow.digGuarded("down")
            -- EITHER REASON. A computer below is the same decision as a turtle
            -- below -- do not dig it -- and since 1.9.172 the guard names them
            -- apart, so a branch testing only one would dig the other.
            if not dug and (why == "would_dig_turtle" or why == "would_dig_computer") then
                print("[FUEL] A fleet " .. (why == "would_dig_computer" and "computer" or "turtle")
                    .. " is directly below — refusing to dig it, "
                    .. "so the fuel chest cannot go here")
                base.sendProgress("refuel_blocked_by_" .. (why == "would_dig_computer"
                    and "computer" or "turtle") .. ", fuel=" .. turtle.getFuelLevel())
                return
            end
        end
        if turtle.placeDown() then
            -- Suck only as much as slot 14 can hold to prevent overflow into slot 15.
            turtle.select(S_COAL)
            local space = 64 - turtle.getItemCount(S_COAL)
            if space == 0 then turtle.refuel(); space = 64 - turtle.getItemCount(S_COAL) end
            if space > 0 then turtle.suckDown(space) end
            if turtle.getItemCount(S_COAL) > 0 then
                turtle.refuel()
            else
                print("[FUEL] EC chest is empty — no coal available")
                base.sendProgress("FUEL WARNING: EC chest empty, fuel=" .. turtle.getFuelLevel())
            end
            -- Recover EC; clear slot 15 first in case overflow landed there
            local s15 = turtle.getItemDetail(S_FUEL_EC)
            if s15 and s15.name ~= protectedSlotNames[S_FUEL_EC] then
                turtle.select(S_FUEL_EC)
                for free = MINE_FIRST, MINE_LAST do
                    if turtle.getItemCount(free) == 0 then turtle.transferTo(free); break end
                end
            end
            turtle.select(S_FUEL_EC)
            -- Guarded for the same reason as the clearing dig above. Nothing
            -- but our own chest should be here, so a refusal means something is
            -- badly wrong -- and the check below already handles the chest not
            -- coming back.
            mine_flow.digGuarded("down")
            -- Safety: if EC landed in a mining slot despite precautions, rescue it now.
            local recovered = turtle.getItemDetail(S_FUEL_EC)
            if not recovered or recovered.name ~= ecName then
                if recovered then turtle.select(S_FUEL_EC); turtle.transferTo(S_COAL) end
                rescueProtectedItems()
            end
        else
            print("[FUEL] Failed to place fuel EC")
        end
    else
        print(string.format("[FUEL] EC missing from slot %d — cannot refuel from chest", S_FUEL_EC))
        base.sendProgress("FUEL WARNING: EC missing from slot " .. S_FUEL_EC
                .. ", fuel=" .. turtle.getFuelLevel())
    end
end

local function checkFuel(jobId)
    if turtle.getFuelLevel() >= FUEL_WARN then return end

    -- Step 0: make room BEFORE any refuel touches the inventory. See
    -- dumpIfInventoryTight — a refuel with full mining slots makes refuelFromChest
    -- drop the scanner, loader, tool and modem on the ground.
    dumpIfInventoryTight("refuel")

    -- Step 1: burn slot-14 coal reserve (needs no tool)
    tryRefuelSlot14()
    if turtle.getFuelLevel() >= FUEL_WARN then return end

    -- Step 2+3: deploy the fuel EC. Needs a pickaxe to pick the chest back up.
    withDigTool("fuel EC refuel", function() refuelFromEC(jobId) end)

    -- Step 4: assess post-refuel fuel level
    local fuel   = turtle.getFuelLevel()
    if fuel >= FUEL_WARN then return end  -- successfully topped up

    local needed = fuelToReturn()
    if fuel < needed then
        print(string.format("[FUEL] CRITICAL: %d fuel, need ~%d to return — aborting job", fuel, needed))
        base.sendProgress("FUEL CRITICAL: " .. fuel .. " fuel (need ~" .. needed
                .. " to return) — returning to base")
        base.setRecalled(true)
    else
        -- Enough to get home, but too low to keep mining comfortably — warn and continue.
        print(string.format("[FUEL] LOW: %d fuel (min %d to return) — continuing cautiously", fuel, needed))
        base.sendProgress("FUEL LOW: " .. fuel .. " fuel (min ~" .. needed .. " to return)")
    end
end

-- ── Inventory ────────────────────────────────────────────────────────────────

-- Record item names in the protected slots so they can never be dumped even if
-- physically displaced into a mining slot (e.g. dug up during movement, or a
-- retrieved loader turtle landing in the first free slot).
local function initProtectedSlots()
    for _, s in ipairs({ S_SCANNER, S_LOADER, S_TOOL, S_MODEM, S_FUEL_EC, S_ORE_EC }) do
        local item = turtle.getItemDetail(s)
        if item and not equipment.isHardwareItem(item.name) then
            -- Mined material sitting in a hardware slot -- a reboot mid-job,
            -- with the loader out and the swap slot open. NOT recorded: a name
            -- recorded here is never banked again, and on 2026-10-03 that filled
            -- all four miners with deepslate until they spilled and one lost its
            -- loader. Left unrecorded, the next dump banks it like any ore.
            print(string.format("[INIT] Slot %d holds %s -- not hardware, so it will be banked, "
                .. "not protected", s, item.name))
        elseif item then
            protectedItemNames[item.name] = s   -- last-write-wins; used only for boolean "is protected?" checks
            protectedSlotNames[s] = item.name   -- slot → name; authoritative for rescue
            print(string.format("[INIT] Protected slot %d: %s", s, item.name))
        elseif s == S_MODEM or s == S_TOOL then
            -- Expected to be empty outside their swap windows: the modem is
            -- only stowed during retrieval, and the tool slot is empty
            -- whenever both upgrades happen to be equipped.
            print(string.format("[INIT] Slot %d empty (swap slot) — ok", s))
        else
            print(string.format("[INIT] WARNING: slot %d is empty — expected protected item", s))
        end
    end
    -- Name-based protection for the miner's own hardware, independent of which
    -- slot it happens to be sitting in. dumpOres consults this table, so a
    -- pickaxe/chunky/modem/loader displaced into a mining slot is never dropped
    -- into the ore ender chest.
    protectedItemNames[equipment.ITEMS.SCANNER]       = protectedItemNames[equipment.ITEMS.SCANNER]       or S_SCANNER
    protectedItemNames[equipment.ITEMS.LOADER_TURTLE] = protectedItemNames[equipment.ITEMS.LOADER_TURTLE] or S_LOADER
    protectedItemNames[equipment.ITEMS.PICKAXE]       = protectedItemNames[equipment.ITEMS.PICKAXE]       or S_TOOL
    protectedItemNames[equipment.ITEMS.CHUNKY]        = protectedItemNames[equipment.ITEMS.CHUNKY]        or S_TOOL
    protectedItemNames[equipment.ITEMS.MODEM]         = protectedItemNames[equipment.ITEMS.MODEM]         or S_MODEM
end

-- If a protected item was dug up and landed in a mining slot, move it home.
-- (Declared local at the top of the file: checkFuel is defined before this.)
-- Say so, loudly, when we are carrying an advanced turtle that cannot be ours.
--
-- A miner that acquires one has almost certainly just destroyed a fleet member,
-- and the wreckage is recoverable if somebody knows to look: node_119 booted
-- with its ID, filesystem and role intact once it was placed back down. Nothing
-- in the system told anyone it was in a slot -- W1 diagnosed it as a missing
-- turtle for most of a session. Rate-limited to one report per slot per find so
-- a dump loop cannot flood the log.
local _foreignTurtleReported = {}
local function reportForeignTurtle(slot, item)
    if _foreignTurtleReported[slot] then return end
    _foreignTurtleReported[slot] = true
    -- Ask for the DETAILED form: displayName is absent from the plain query in
    -- real CC (and now in the stub too, W3 2026-08-22). It is the single most
    -- useful field here, because the name is upgrade-derived -- "Advanced Ender
    -- Mining Turtle" versus "Advanced Chunky Ender Turtle" tells an operator
    -- which phase the victim was in when it died, and so roughly where to look.
    local d = turtle.getItemDetail(slot, true) or item
    local detail = string.format(
        "foreign_turtle_carried in slot %d (%s) — our loader is on record as "
        .. "standing; this is most likely a destroyed fleet turtle", slot,
        tostring(d and (d.displayName or d.name) or "?"))
    print("[MINER] " .. detail)
    base.sendProgress(detail)
end

rescueProtectedItems = function()
    -- Scans slots 1..14, not just the mining slots.
    --
    -- turtle.dig() puts drops in the first FREE slot, and slots 2, 3 and 4 are
    -- all empty during their swap windows -- the loader while it stands in the
    -- world, the tool and modem while equipped. So displaced hardware can land
    -- anywhere in that range, not only in 5-13, and a loader sitting in slot 4
    -- was invisible to this.
    --
    -- An item already in its own home is skipped for free: the home is then
    -- occupied by the item itself, so the getItemCount(home) == 0 guard below
    -- fails and nothing moves.
    --
    -- 15 and 16 are deliberately NOT scanned. Both hold ender chests with the
    -- same registry name, so a scan that reached them could "rescue" the ore
    -- chest out of 16 into an empty 15 -- the cannibalisation this codebase has
    -- already been bitten by once.
    for s = 1, S_COAL do
        local item = turtle.getItemDetail(s)
        if item then
            -- Check protected slots in priority order (15 before 16) so that when
            -- both ECs share the same item name, the fuel EC home wins.
            for _, home in ipairs({ S_SCANNER, S_LOADER, S_FUEL_EC, S_ORE_EC }) do
                if protectedSlotNames[home] == item.name then
                    -- A turtle we cannot account for is NOT our loader.
                    --
                    -- foreignTurtleSlot() fires only when our own loader is on
                    -- record as standing in the world, which makes any advanced
                    -- turtle in the inventory something we picked up -- almost
                    -- certainly a fleet member we just dug up. Promoting it into
                    -- slot 2 is how node_119 rode home in node_139's loader slot
                    -- and then passed every possession check in the system.
                    --
                    -- Safe against the retrieval window: mine_flow clears the
                    -- record (line 588) BEFORE normalizeLoaderSlot (595), so a
                    -- legitimately retrieved loader always arrives here with
                    -- hasPlaced() already false and rescues normally.
                    if home == S_LOADER and equipment.foreignTurtleSlot() then
                        reportForeignTurtle(s, item)
                        break
                    end
                    if turtle.getItemCount(home) == 0 then
                        turtle.select(s)
                        turtle.transferTo(home)
                        print(string.format("[WARN] Rescued %s from slot %d → slot %d", item.name, s, home))
                        break
                    end
                    -- Home occupied; try next protected slot with the same item name.
                end
            end
        end
    end
end

-- Keep slot 14 holding fuel, and burn any fuel found in the payload slots.
--
-- Replaces a substring match on "coal", which also matched minecraft:coal_ore
-- and minecraft:deepslate_coal_ore -- 1,691 and 65 of them in the live zone
-- history. Neither burns. Swept into slot 14 they bricked the fuel buffer
-- permanently, because refuelFromEC sizes its suck as 64 - getItemCount(14) and
-- that is then always 0. node_119 was found at 1,845 fuel against 1,696 needed
-- to get home, looping on LOW, carrying six stacks of coal it could not burn.
--
-- Burning here rather than hoarding is deliberate: only slot 14 is exempt from
-- dumpToEC, so coal anywhere else was being shipped to the ore chest as cargo.
local function sweepCoalToSlot14()
    local burned, evicted = mine_flow.tendFuelSlot({
        slot = S_COAL, first = MINE_FIRST, last = MINE_LAST,
    })
    if evicted > 0 then
        base.sendProgress("fuel_slot_cleared: non-combustible item evicted from slot "
            .. S_COAL .. " (mined coal ore, most likely)")
    end
    return burned
end

-- Deploys the ore ender chest, so it must be able to dig it back up: always
-- called through withDigTool by dumpOres below.
-- noDig: bank only into a face that is already free, never clearing one. For
-- the dock, where every face that is occupied is somebody's property.
local function dumpToEC(noDig)
    sweepCoalToSlot14()

    -- Banking moved to mine_flow.bankPayload so it can be tested.
    --
    -- What was here: turtle.placeDown() with its result ignored, then a drop
    -- loop that ran regardless. turtle.dropDown() with no container underneath
    -- throws the items into the world, so any failure to place the chest
    -- scattered the whole payload -- observed in-world 2026-08-22 as piles of
    -- ore across the mining zone. Two ways it failed routinely: the deepest
    -- scan level bottoms out in bedrock where digDown() refuses, and a
    -- displaced ore chest is rescued into slot 15 (both ender chests share one
    -- registry name), leaving slot 16 empty at dump time.
    --
    -- ore_turtle self-executes and cannot be loaded headlessly, so nothing in
    -- the suite could ever reach this code. bankPayload lives in a requirable
    -- module and is covered by tests that model a drop into thin air as
    -- distinct from a drop into the chest -- a distinction stub_cc's own
    -- drop() does not make, which is why this survived so long.
    local banked, why = mine_flow.bankPayload({
        chestSlot = S_ORE_EC,
        afterDig  = rescueProtectedItems,
        ledger    = oreChestLedger,
        noDig     = noDig,
        shouldDump = function(s, item)
            local isHardware = item and protectedItemNames[item.name] ~= nil
            local reserved   = PROTECTED[s] == true

            -- Foreign items squatting in a reserved slot must be dumped too.
            --
            -- While the loader is standing in the world its home slot is EMPTY,
            -- and turtle.dig() puts drops in the first free slot -- so ore lands
            -- in slot 2. Skipping every reserved slot meant that ore was never
            -- dumped: it sat there permanently, costing capacity, and on
            -- retrieval normalizeLoaderSlot() could not return the loader home,
            -- so it ended up in a mining slot instead. Observed in-world.
            --
            -- The same reasoning covers slots 3 and 4, which are also empty
            -- during their swap windows. Hardware is excluded wherever it sits
            -- -- that is what protectedItemNames is for, and
            -- rescueProtectedItems puts it back afterwards.
            --
            -- S_COAL IS EXEMPT ONLY WHILE IT HOLDS FUEL. Coal in the buffer is
            -- that slot working as intended and must stay. Anything else in it
            -- is mined material, and exempting the slot outright meant such
            -- material was never banked at all: node_119 was found with a full
            -- stack of redstone in slot 14 (user screenshot, 2026-10-03),
            -- costing a slot for the rest of its life.
            --
            -- tendFuelSlot already evicts a non-combustible occupant into a
            -- payload slot, and did so from 2026-08-24 -- before that sighting.
            -- It could not help here: it moves the item only when a payload
            -- slot is FREE, and the moment the miner banks is precisely the
            -- moment none are. So the eviction misses exactly the case that
            -- strands the item, and the bank has to be able to take it.
            local coalSlotHoldingFuel =
                s == S_COAL and mine_flow.isFuelItem(item and item.name)
            local foreignInReserved =
                reserved and not coalSlotHoldingFuel and not isHardware

            return (not reserved and not isHardware) or foreignInReserved
        end,
    })

    if not banked then
        -- Keep the payload. A full inventory home is a bad trip; a sector's ore
        -- on the floor is gone. The old code chose the floor, silently.
        print("[MINER] Ore chest could not be deployed (" .. tostring(why)
            .. ") — payload kept aboard, nothing dropped")
        base.sendProgress("bank_failed: " .. tostring(why)
            .. " — payload retained, nothing dropped")
    end

    -- Clear slot 16 if something (from a full EC) landed there during the dump
    local inSlot = turtle.getItemDetail(S_ORE_EC)
    if inSlot and inSlot.name ~= protectedSlotNames[S_ORE_EC] then
        turtle.select(S_ORE_EC)
        for free = MINE_FIRST, MINE_LAST do
            if turtle.getItemCount(free) == 0 then turtle.transferTo(free); break end
        end
    end
    -- No digDown() here any more: bankPayload takes the chest back on whichever
    -- face it used. A blind digDown() at this point would dig whatever happens
    -- to be below instead -- terrain, ore, or another turtle.
    turtle.select(S_ORE_EC)

    -- Put displaced hardware back in its home slot, on EVERY dump.
    --
    -- This used to run only inside the `if turtle.detectDown()` branch at the
    -- top -- i.e. only when a block happened to need digging before the chest
    -- could be placed. On the ordinary path it never ran at all, even though
    -- the comment in the drop loop above promises it does.
    --
    -- The consequence reached the dock: node_138 finished a job carrying its
    -- chunk loader in a mining slot instead of slot 2. turtle.dig() puts drops
    -- in the first free slot, so a retrieved loader lands wherever there was
    -- room; mine_flow's normalizeLoaderSlot is explicitly tidy-up-only and gives
    -- up if the home slot is occupied at that instant -- which it often was,
    -- because ore squatted there while the loader was standing in the world.
    --
    -- Running it here, after the drop loop has cleared foreign items out of the
    -- reserved slots and after the ore chest is back in hand, means the home
    -- slot is free by the time we try. Dumps happen whenever the mining slots
    -- fill, at sector end, and on the way home, so this is the periodic
    -- inventory tidy rather than a one-off.
    rescueProtectedItems()
    turtle.select(S_ORE_EC)   -- rescueProtectedItems leaves its own slot selected
end

-- quiet: bank without reporting the DUMPING phase. Used for a dump made in the
-- middle of a move (base.setDigRoomFn), which can happen during the silent
-- flight home -- reporting a phase there would clear the comms-gap flag the
-- server relies on to not declare the turtle lost.
local function dumpOres(quiet, noDig)
    if not quiet then reportPhase(proto.PHASE.DUMPING) end
    withDigTool("ore dump", function() return dumpToEC(noDig) end)
end

-- Tidy up on arrival at the dock.
--
-- soloReturn already dumps before leaving the sector, so in principle a miner
-- arrives empty. In practice it does not: the flight home runs through
-- base.move.to, which digs any static obstruction in its path, and CC collects
-- what it breaks. So a turtle reaches its bay carrying travel debris -- the same
-- mechanism that refilled the inventory between the pre-approach dump and the
-- loader dig.
--
-- Ordered deliberately. rescueProtectedItems needs no chest and cannot fail
-- destructively, so it runs unconditionally: hardware ends up in its home slot
-- even when the ore cannot be banked. Banking is attempted second, and only
-- when there is somewhere safe to put the chest.
local function tidyAtDock()
    -- Always reorient, chest or no chest.
    rescueProtectedItems()

    local carrying = false
    for s = MINE_FIRST, MINE_LAST do
        if turtle.getItemCount(s) > 0 then carrying = true; break end
    end
    -- AND THE FUEL BUFFER, when what is in it will not burn. This scan covered
    -- slots 5-13 only, so a miner whose one stranded item sat in slot 14 --
    -- which is exactly the fault this is here for -- returned to its bay, found
    -- "nothing carried", and left again with the stack still aboard, however
    -- willing the dump filter downstream had become. Fixing the filter without
    -- this fixes nothing at the dock. Coal is not "carried": it is the buffer
    -- doing its job.
    if not carrying and turtle.getItemCount(S_COAL) > 0 then
        local it = turtle.getItemDetail(S_COAL)
        if not mine_flow.isFuelItem(it and it.name) then carrying = true end
    end
    if not carrying then return end

    -- Never dig here -- but that is a reason not to DIG, not a reason not to
    -- bank, and for a long time it was both.
    --
    -- What was here: a refusal whenever turtle.detectDown() was true. At a dock
    -- the block below is the station chest dockRefuel draws from, so it is
    -- ALWAYS true, so the branch that banks could never run. W3 measured it on
    -- 2026-10-08 -- twelve "travel debris kept aboard" lines across miners
    -- 177-183 and not a single "banking travel debris". Miners docked carrying
    -- debris that never drained, which is what the user reported.
    --
    -- bankPayload already tried all three faces, so "also try up and forward"
    -- was never the missing piece. The trap is one step earlier: for an
    -- occupied face it clears with digGuarded, and digGuarded refuses fleet
    -- TURTLES, not containers -- so without the refusal above, the face loop
    -- would have dug the operator's chest to bank a stack of cobblestone. The
    -- guard was right and far too broad at the same time.
    --
    -- noDig is the narrow version: take a face that is already free, never
    -- clear one. Forward and up usually are free at a bay. If none is, the
    -- payload stays aboard exactly as before -- the old behaviour becomes the
    -- fallback instead of the rule.
    print("[MINER] Dock tidy: banking travel debris")
    dumpOres(nil, true)
end

-- Mining slots that must be free before a refuel is allowed to start.
--
-- turtle_base's refuelFromChest triggers its debris clear at fewer than 4 free
-- slots counted across 1-14. On a miner, slots 1-3 are permanently occupied and
-- 14 usually holds coal, so essentially the whole margin is the mining slots.
local REFUEL_FREE_SLOTS = 4

-- Empty the ore before any refuel.
--
-- refuelFromChest clears "debris" by DROPPING slots 1-14 on the ground when
-- fewer than 4 are free (turtle_base.lua, W3-owned; reported 2026-08-18). On a
-- miner that range holds the geo scanner, the carried chunk loader, the stowed
-- tool and the modem, so a refuel with a full inventory throws the turtle's own
-- hardware away -- and once the modem is gone, equipment.reconcile() cannot
-- recover it and the turtle goes permanently silent.
--
-- Dumping first means the count is never low enough for that branch to run.
-- It is also correct on its own terms: refuelling with a full inventory is
-- pointless, because the coal has nowhere to land.
--
-- This narrows the window. It does not close it -- the drop can still happen
-- before the miner reaches a dump point, and it does nothing for other roles.
-- The whitelist in refuelFromChest is the real fix and belongs to W3.
dumpIfInventoryTight = function(why, minFree, quiet)
    local free = 0
    for s = MINE_FIRST, MINE_LAST do
        if turtle.getItemCount(s) == 0 then free = free + 1 end
    end
    if free >= (minFree or REFUEL_FREE_SLOTS) then return end

    -- dumpToEC digs whatever is below to place the ore chest. That is fine in
    -- the field -- it is one block of stone -- but when the miner is docked the
    -- block below is the dock station chest, and destroying it to bank ore is
    -- not a trade worth making.
    --
    -- So the guard is scoped to the depot rather than to "anything below".
    -- Previously it skipped on ANY obstruction, which meant a miner refuelling
    -- in a tunnel skipped the dump and then let turtle_base's debris sweep
    -- throw that ore on the ground, where it is lost rather than banked to RS.
    if base.isInsideBuilding(base.getPos()) and turtle.detectDown() then
        print(string.format(
            "[MINER] Pre-op dump skipped — docked with the station chest below (%d free slots)",
            free))
        return
    end

    print(string.format("[MINER] Dumping ore before %s — only %d free mining slot(s)",
        why, free))
    dumpOres(quiet)
end

-- BEFORE EVERY DIG ON THE WAY SOMEWHERE (1.9.125). The pack used to be checked
-- only before setting off for each ore, so a long dig through stone could fill
-- it mid-trip and every block after that went on the ground -- the item piles
-- and the lag at the mining zones. Two free slots: one dig yields at most one
-- new kind of item, so two is room with a margin, and it is the same line
-- inventoryFull() draws, so the miner banks no more often than it did.
-- Never in the depot: dumpToEC digs below to place the chest.
--
-- A DUMP THAT FREES NOTHING IS NOT RETRIED BEFORE EVERY BLOCK. The dump keeps
-- anything recorded as hardware, and node_139 recorded raw thorium as hardware:
-- on 2026-10-01 it dumped four times in three minutes and had 0 free slots
-- after every one. Without this the hook would place and lift the ore chest
-- before every single block for the rest of the job. So after a dump that
-- leaves under two slots free, it stands down for a minute and says why --
-- loudly, because that turtle is spilling and only a person can fix it.
base.setDigRoomFn((function()
    local standDownUntil = -math.huge
    return function()
        if base.isInsideBuilding(base.getPos()) then return end
        if os.clock() < standDownUntil then return end
        dumpIfInventoryTight("digging a path", 2, true)
        local free = 0
        for s = MINE_FIRST, MINE_LAST do
            if turtle.getItemCount(s) == 0 then free = free + 1 end
        end
        if free < 2 then
            standDownUntil = os.clock() + 60
            print(string.format(
                "[MINER] WARNING: banking left %d free mining slot(s) -- the pack holds "
                .. "items it will not bank; digs will spill until someone empties it", free))
        end
    end
end)())

local function inventoryFull()
    local free = 0
    for s = MINE_FIRST, MINE_LAST do
        if turtle.getItemCount(s) == 0 then free = free + 1 end
    end
    return free < 2
end

-- ── Geo Scanner ──────────────────────────────────────────────────────────────

-- ── Placed geo scanner: persistence and recovery ─────────────────────────────
--
-- Invariant D exists for the chunk loader: "placement is persisted to disk
-- before placing and cleared only after confirmed retrieval, so a crash at any
-- instant errs toward 'we may have one out there'." The geo scanner is placed as
-- a world block by exactly the same pattern and had no record at all, so any
-- interruption between placeDown() and digDown() abandoned it silently. A
-- scanner went missing in the field on 2026-08-18.
--
-- Losing it is not cosmetic: scanSector refuses to run without a scanner in
-- slot 1 and returns an empty ore list, so the miner keeps working sectors and
-- silently finds nothing.

local SCANNER_STATE_FILE = "scanner_state.dat"

-- Written to BOTH the ledger and scanner_state.dat, deliberately and only for
-- now. The bespoke file is the older mechanism and the one recoverPlacedScanner
-- reads; the ledger entry is the safety net added on 2026-11-24. Keeping both
-- means a turtle already in flight with the old file is still recovered, and
-- neither path has to be trusted alone. They are written and cleared at the same
-- two moments, so they can only disagree if a crash lands between them, and
-- either record alone leads to the same place: dig the block below. The file
-- should retire once a release has passed with the ledger entry in place.
local function scannerRecord(x, y, z)
    pcall(function()
        base.ledger.record("geo_scanner", {
            x = x, y = y, z = z, face = "down",
            facing    = base.getFacing(),
            blockName = SCANNER_NAME,
            turtleAt  = { x = x, y = y + 1, z = z },
        })
    end)
    local ok = pcall(function()
        local f = fs.open(SCANNER_STATE_FILE, "w")
        if not f then error("open failed", 0) end
        f.write(textutils.serialise({ x = x, y = y, z = z }))
        f.close()
    end)
    return ok
end

local function scannerClear()
    pcall(base.ledger.clear, "geo_scanner")
    pcall(function()
        if fs.exists(SCANNER_STATE_FILE) then fs.delete(SCANNER_STATE_FILE) end
    end)
end

local function scannerRecorded()
    local ok, rec = pcall(function()
        if not fs.exists(SCANNER_STATE_FILE) then return nil end
        local f = fs.open(SCANNER_STATE_FILE, "r")
        if not f then return nil end
        local raw = f.readAll(); f.close()
        local t = textutils.unserialise(raw)
        if type(t) ~= "table" then return nil end
        return t
    end)
    if ok then return rec end
    return nil
end

-- Forward-declared: recoverPlacedScanner runs at boot, before reclaimScanner is
-- defined further down, and both must pick the scanner up the same guarded way.
local reclaimScanner

-- Called at boot, before any job is accepted. The scanner is placed directly
-- below the turtle and picked straight back up, so the turtle has not moved
-- between the two: recovery is verify-and-dig, with no navigation at all.
local function recoverPlacedScanner()
    local rec = scannerRecorded()
    if not rec then return end
    print(string.format("[SCAN] Boot: scanner recorded at %d,%d,%d — recovering",
        rec.x, rec.y, rec.z))

    -- Identity check before digging, never turtle.detectDown() alone: digging
    -- whatever happens to be underneath is how the loader retrieval used to
    -- destroy the wrong block.
    local seen, block = turtle.inspectDown()
    if seen and block and block.name == SCANNER_NAME then
        turtle.select(S_SCANNER)
        -- THE SAME GUARD AS MID-LEVEL. A miner reboots with whatever it was
        -- carrying, so the pack is often full here too -- node_453 booted with
        -- one free slot. Digging the scanner up with nowhere to put it drops it
        -- on the ground and clears the record, which is the fault this whole
        -- recovery exists to undo.
        if reclaimScanner() then
            print("[SCAN] Scanner recovered to slot 1.")
            scannerClear()
        else
            print("[SCAN] WARNING: scanner is below but could not be taken up — "
                .. "record kept.")
        end
        return
    end

    -- Nothing of ours below. If we are standing where we placed it, it is
    -- genuinely gone and the record has done its job -- keeping it would warn
    -- forever with no action available. If we are somewhere else, the scanner is
    -- still out there at the recorded position, so the record must survive.
    local p = base.getPos()
    if p.x == rec.x and p.y == rec.y + 1 and p.z == rec.z then
        print("[SCAN] No scanner below and we are at the placement square — "
            .. "it is gone. Put one in slot 1.")
        scannerClear()
    else
        print(string.format("[SCAN] Scanner still recorded at %d,%d,%d and we are "
            .. "elsewhere — collect it by hand or clear %s",
            rec.x, rec.y, rec.z, SCANNER_STATE_FILE))
    end
end

--- Pick the placed scanner back up, safely. Returns true ONLY when it is aboard.
--
-- THE FAULT (shakeout, 2026-11-24, 2 of 2 runs). Every scanner pickup here used
-- to be a bare `if mine_flow.digGuarded("down") then scannerClear() end`, with
-- no check that there was anywhere for the scanner to land. A dig with no room
-- still returns TRUE, so the record was cleared and the scanner was gone --
-- node_453 and node_411 each raised "slot_1_must_hold_the_geo_scanner" and were
-- benched for the rest of the run. retrieveLoader had counted free slots since
-- 1.9.126; this path never did.
--
-- THREE LAYERS, in the order they fire:
--   1. make room first, dropping a junk payload block if need be (never
--      hardware), and REFUSE the dig if no room can be had -- a placed scanner
--      is recoverable, a dropped one despawns;
--   2. after the dig, check the scanner is actually ABOARD, because a dig
--      returning true proves the block went, never that the item arrived;
--   3. if it is not, suck it back off the ground behind -- the drop lands 0.7
--      blocks toward the reversed facing (measured from the CC jar) -- and only
--      then clear the record.
-- The record is KEPT on every failure, so boot recovery still has somewhere to
-- look.
function reclaimScanner()
    local roomed, detail = mine_flow.makeRoomForEquipment()
    if not roomed then
        print("[SCAN] REFUSING to dig the scanner up: no free slot and nothing "
            .. "droppable in the mining slots — leaving it placed and recorded")
        return false
    end
    local dropped = detail and detail:match("^dropped:(.+)$")
    if dropped then
        print(string.format("[SCAN] No slot free for the scanner — dropped %s "
            .. "to make room", dropped))
    end

    if not mine_flow.digGuarded("down") then return false end

    -- Layers 2 and 3 live in mine_flow.ensureEquipmentAboard, where they can be
    -- tested: a mutant that stubbed the arrival check out here survived with
    -- nothing red, because ore_turtle self-executes and only source-reading
    -- tests can reach it.
    local aboard, how = mine_flow.ensureEquipmentAboard(SCANNER_NAME, S_SCANNER)
    if how == "sucked_back" then
        print("[SCAN] The scanner did not reach the inventory after the dig — "
            .. "recovered it off the ground behind us")
    elseif not aboard then
        print("[SCAN] WARNING: the scanner is neither aboard nor behind us — "
            .. "keeping the placement record so boot recovery can look for it")
    end
    return aboard
end

-- Returns ores, failReason. failReason is nil ONLY when the scanner was placed,
-- the scan ran and the result was read -- an empty list with no reason is a
-- level that genuinely holds no ore.
--
-- It used to return a bare {} from seven different refusals, every one of them
-- rendering exactly like empty ground, and the caller counted the level as
-- scanned. The sector then completed as done with 0 ore and the server never
-- re-queued it: job_0058, node_138 reported (1888,-2912) done with 0 ore while
-- node_139 had found 81 there (W3, 2026-09-16). Refusing to dig a turtle is
-- correct and stays; what was wrong was the accounting afterwards.
local function scanSector(levelIndex)
    local item = turtle.getItemDetail(S_SCANNER)
    if not item or item.name ~= SCANNER_NAME then
        print("[SCAN] ERROR: geo scanner not in slot 1 (found: " .. tostring(item and item.name) .. ")")
        return {}, "no_scanner_in_slot"
    end

    turtle.select(S_SCANNER)
    -- The rule stated 36 lines up -- "identity check before digging, never
    -- turtle.detectDown() alone" -- was written for the recovery path and not
    -- applied here, to the dig that actually runs on every scan of every level
    -- of every job. This is the site with the most chances to destroy a fleet
    -- member, so it gets the strictest response: give up the level entirely and
    -- say so. Losing a scan level costs some ore. Mining a miner costs a miner.
    if turtle.detectDown() then
        local dug, why = mine_flow.digGuarded("down")
        if not dug and (why == "would_dig_turtle" or why == "would_dig_computer") then
            local pb = base.getPos()
            local what = (why == "would_dig_computer") and "computer" or "turtle"
            print("[SCAN] A fleet " .. what .. " is directly below — refusing to "
                .. "dig it, skipping this scan level")
            base.sendProgress(string.format(
                "scan_blocked_by_%s at %d,%d,%d", what, pb.x, pb.y, pb.z))
            return {}, "blocked_by_turtle"
        end
    end

    -- Record BEFORE placing, exactly as loader_state does: a crash between the
    -- write and the place leaves a false positive that recovery resolves
    -- harmlessly, while a crash the other way round loses the scanner for good.
    local p0 = base.getPos()
    if not scannerRecord(p0.x, p0.y - 1, p0.z) then
        print("[SCAN] ERROR: could not persist scanner placement — refusing to place")
        return {}, "placement_not_persisted"
    end

    if not turtle.placeDown() then
        -- A clean failure: turtle.place() only consumes the item on success, so
        -- nothing is out there and the record just written is a false positive.
        scannerClear()

        -- THE BOTTOM OF THE WORLD IS NOT A FAILURE. Near the service centre the
        -- chunks are old (pre-1.18) and the floor is bedrock at about y 0-4, so
        -- the square below this level simply does not exist to place into. Every
        -- T2 side test reported this as place_failed at Y=0 and handed the job
        -- back: side-h 16 times, and only 1 MINE completed in 3 h with 4 miners.
        -- Measured: every census that ran was Y 0..32, no scan ever succeeded
        -- below 0, and a failing miner's real height was y=2.
        --
        -- Reported as its own reason so the caller can finish the sector with
        -- the levels it managed instead of abandoning it.
        local _, below = turtle.inspectDown()
        if below and mine_flow.isWorldFloor(below.name) then
            print(string.format("[SCAN] Reached the bottom of the world at Y=%d "
                .. "(%s below) — this sector has no levels beneath this one",
                p0.y, below.name))
            return {}, "world_floor"
        end

        print("[SCAN] ERROR: failed to place geo scanner below")
        return {}, "place_failed"
    end
    print("[SCAN] Scanner placed — wrapping peripheral...")
    sleep(0.5)

    local sc = peripheral.wrap("bottom")
    if not sc then
        print("[SCAN] ERROR: peripheral.wrap('bottom') returned nil")
        turtle.select(S_SCANNER)
        -- A refusal keeps the record, which is what boot recovery needs.
        if reclaimScanner() then scannerClear() end
        return {}, "peripheral_wrap_failed"
    end
    print("[SCAN] Scanning radius " .. SCAN_RADIUS .. "...")

    -- pcall'd so a scanner fault cannot skip the recovery below and abandon the
    -- block. The scan is the one call here that talks to a peripheral and can
    -- throw for reasons outside this program.
    local scanOk, raw = pcall(sc.scan, SCAN_RADIUS)
    turtle.select(S_SCANNER)
    if reclaimScanner() then
        scannerClear()
    else
        print("[SCAN] WARNING: scanner left placed — record kept for boot recovery")
    end

    if not scanOk then
        print("[SCAN] ERROR: sc.scan() threw: " .. tostring(raw))
        return {}, "scan_threw"
    end
    if not raw then
        print("[SCAN] ERROR: sc.scan() returned nil")
        return {}, "scan_returned_nil"
    end
    print("[SCAN] Raw scan: " .. #raw .. " blocks")

    local p    = base.getPos()
    local ores = {}
    for _, b in ipairs(raw) do
        if isOre(b.name, b.tags) then
            table.insert(ores, {
                name = b.name,
                x    = p.x + b.x,
                y    = (p.y - 1) + b.y,
                z    = p.z + b.z,
            })
        end
    end
    -- Drop ore the fence will not let us reach. The scanner sees 33 blocks wide
    -- and the lease is 32, so roughly 6% of every scan sits outside it -- ore
    -- that belongs to the neighbouring sector and is mined when that lease is
    -- issued. Counting it here credited it to the wrong sector and made every
    -- sector look like it left 6% behind.
    -- TIER 1 CENSUS (coordinate ore-index card). Every block, not just ore,
    -- counted by name -- "mostly removing the isOre filter", as the design put
    -- it. Built here because this is the only place the raw scan exists.
    --
    -- DEDUPLICATED BY BAND, NOT BY POSITION. The scan levels overlap, and ore
    -- gets away with a position set because there are tens of it; a census is
    -- tens of THOUSANDS of positions per sector. mine_flow.censusBand gives
    -- each level the slice of Y it owns, which tiles -68..32 exactly once -- so
    -- a block is counted by whichever level owns its height and by no other.
    --
    -- Inside the lease, for the same reason the ore count is: the scanner reads
    -- 33 blocks wide against a 32-wide lease, so about 6% of every scan belongs
    -- to the neighbouring sector. geofence.contains is called per block, which
    -- is the one loop here over the whole raw scan; everything else in this
    -- function already walks it.
    -- THE BOUNDS ARE HOISTED, NOT ASKED PER BLOCK. The first version called
    -- geofence.contains for every block of a 30,000-block scan, four levels per
    -- sector. It worked and it was far too slow: the below-floor scenario,
    -- which had been passing, ran 12 simulated hours without the miner getting
    -- past its first scan level. This project has been here before -- the
    -- per-ore table.sort was the miners' single largest CPU cost -- and the
    -- card's size estimate (114 entries, 3,924 bytes) said nothing about the
    -- cost of PRODUCING it.
    --
    -- So the lease is read once and the test becomes four integer comparisons
    -- inline. The Y band already excludes most of the column before any of
    -- them run, which is the cheapest filter available and so goes first.
    local census, censusTotal = {}, 0
    local watched = {}
    local bandLo, bandHi = mine_flow.censusBand(levelIndex, SCAN_LEVELS, SCAN_RADIUS)
    local lz = geofence.lease()
    local lx1 = lz and lz.x1 or -math.huge
    local lx2 = lz and lz.x2 or math.huge
    local lz1 = lz and lz.z1 or -math.huge
    local lz2 = lz and lz.z2 or math.huge
    if bandLo then
        local py, px, pz = p.y - 1, p.x, p.z
        for _, b in ipairs(raw) do
            local wy = py + b.y
            if wy >= bandLo and wy <= bandHi then
                local wx, wz = px + b.x, pz + b.z
                if wx >= lx1 and wx <= lx2 and wz >= lz1 and wz <= lz2 then
                    local n = b.name
                    census[n] = (census[n] or 0) + 1
                    censusTotal = censusTotal + 1
                    -- TIER 2, in the SAME pass. The census already walks every
                    -- block inside the lease and band; a second loop for the
                    -- watchlist would double the one expensive thing here.
                    if WATCHLIST[n] then
                        watched[#watched + 1] = { x = wx, y = wy, z = wz }
                    end
                end
            end
        end
        print(string.format("[SCAN] Census: %d blocks in Y %d..%d, %d distinct kinds",
            censusTotal, bandLo, bandHi, (function()
                local k = 0; for _ in pairs(census) do k = k + 1 end; return k
            end)()))
    else
        print("[SCAN] Census skipped: no owned Y band for this level")
    end

    -- SAY WHICH LEVEL. "at this level" named no level, and that one omission
    -- cost the spec owner an investigation on 2026-11-12: four consecutive
    -- "Found N ore blocks at this level" lines from node_179 read as the same
    -- level being scanned over and over, and the question reached me as "do the
    -- repeated Y=16 scans mean ore is being mined, or the level redone?".
    --
    -- They were the four DIFFERENT levels of the survey pass -- Y=16, 0, -32
    -- and -52, with 2018, 1827, 1175 and 686 ore. The phase line above names
    -- the level correctly; this one did not, and it is the one carrying the
    -- number a reader compares.
    local reachable, dropped = mine_flow.filterToLease(ores)
    if dropped > 0 then
        print(string.format("[SCAN] Found %d ore blocks at Y=%d before "
            .. "cross-level dedup (%d outside the lease, left for the "
            .. "neighbouring sector)", #reachable, SCAN_LEVELS[levelIndex], dropped))
    else
        print(string.format("[SCAN] Found %d ore blocks at Y=%d before "
            .. "cross-level dedup", #reachable, SCAN_LEVELS[levelIndex]))
    end
    -- The dropped count comes back as well as being printed. A survey that
    -- cannot report its own blind spots is the ore-index card's condition 6,
    -- and a log line is not something a planner can read.
    -- SLOT 2 IS THE FAILURE REASON AND NOTHING ELSE. nil here means the scan
    -- ran; the extra numbers go after it.
    --
    -- This cost a release. 1.9.162 returned `reachable, dropped` -- putting the
    -- outside-lease COUNT where the caller reads `scanFail` -- so every
    -- successful scan with any ore outside the lease (about 6% of scans always
    -- have some) looked like a refusal: three retries, then
    -- "scan_level_incomplete", then the sector abandoned. Every sector, every
    -- job. The below-floor scenario caught it by running 12 simulated hours
    -- without the miner finishing one sector, where it had taken 0.3.
    return reachable, nil, dropped, census, watched
end

-- ── Mining ───────────────────────────────────────────────────────────────────

-- Returns reached, why. The reason is base.move.to's own and is passed through
-- rather than discarded: mineOreList buckets it, so a sector that refuses every
-- ore says WHICH refusal instead of printing a bare count. See
-- mine_flow.classifySkip.
-- Dig an ore that is ALREADY next to us instead of stepping into its cell.
--
-- Stepping in costs a dig and a move; digging from where we stand costs the
-- dig alone. With sandbox/timings.lua as fitted on T2 at 1x that is 600 ms
-- against 200 ms, so one move -- 400 ms and 1 fuel -- per ore it applies to.
-- In a vein of 5-10 contiguous blocks the next ore is usually adjacent to the
-- one just taken, which is where this is meant to pay.
--
-- DELIBERATELY ONLY WHEN WE ARE ALREADY ADJACENT. GeoMiner approaches every
-- ore to a neighbouring cell on purpose, and that is NOT what this does,
-- because it would often cost more: reaching a chosen neighbour through solid
-- stone is itself a dig plus a move, and then the dig makes three actions where
-- stepping in needed two. This version can never cost more than before -- one
-- dig replaces a dig and a move, and no extra turn is made that move.to would
-- not have made anyway -- so the only open question is how often it applies and
-- whether standing one cell further from the vein costs moves later. That is
-- what sandbox/scenarios/w1_adjacent_dig_measure.lua is for, and the card says
-- measure before shipping.
--
-- Returns true when the ore is gone and taken; false, reason when the guard
-- refused because a fleet member is in that cell; and NIL when this does not
-- apply -- not adjacent, nothing there, the wrong block, or the dig failed --
-- so the caller falls back to the move-in path and behaves exactly as before.
--
-- The block is identified before it is dug, which the move-in path never did.
-- move.to digs whatever occupies the cell and the loop then counts it as
-- ore.name, so a stale scan entry has always been able to credit a block of
-- stone to an ore type. Here the name must match or this path declines, and the
-- fallback keeps the old behaviour rather than inventing a new refusal.
-- Looked up per call, never captured at load: a test that installs its own
-- turtle stubs after this file loads would otherwise be driving the real ones.
local function inspectAt(dir)
    local fn = dir == "up" and turtle.inspectUp
        or dir == "down" and turtle.inspectDown
        or turtle.inspect
    return fn()
end

local function digAdjacentOre(ore)
    -- The geometry is mine_flow.adjacentDir, where it can be tested without a
    -- world; what is left here is the turning, the look and the dig.
    local dir, face = mine_flow.adjacentDir(base.getPos(), ore)
    if not dir then return nil end
    if face then base.move.face(face) end

    local seen, block = inspectAt(dir)
    if not (seen and type(block) == "table" and block.name == ore.name) then return nil end

    local dug, why = mine_flow.digGuarded(dir)
    if dug then return true end
    -- A fleet member in that cell is a real refusal and must be reported as
    -- one, not retried by walking into it.
    -- EITHER REASON IS A REAL REFUSAL. Returning nil for a computer would read
    -- as "this path does not apply" and fall back to walking into the cell --
    -- turning a guard that protects the ATC into the collision it prevents.
    if why == "would_dig_turtle" or why == "would_dig_computer" then
        return false, why
    end
    return nil
end

-- Returns reached, why, how. `how` is "beside" when the ore was dug from where
-- the miner already stood and "stepped" when it had to move in, and it exists
-- because the adjacent-block card asks how OFTEN the shortcut applies -- a
-- question the first measurement could not answer. Both arms of that run came
-- back byte-identical (6645 ore, 231.5 min), which says either the saving is
-- exactly nil or the path never fired, and nothing in the log could tell those
-- apart. A count that is reported cannot be mistaken for a count that is zero.
local function navToOre(ore, jobId)
    checkFuel(jobId)
    local near, nearWhy = digAdjacentOre(ore)
    if near ~= nil then return near, nearWhy, "beside" end
    local p = base.getPos()
    local ok1, why1 = base.move.to(ore.x, p.y, ore.z)
    if not ok1 then return false, why1, "stepped" end
    checkFuel(jobId)
    local ok2, why2 = base.move.to(ore.x, ore.y, ore.z)
    return ok2, why2, "stepped"
end

-- Returns mined, byType, abortReason. abortReason is non-nil only when the
-- placed loader stopped beaconing: at that point mining is over for this
-- sector regardless of what is left in the list.
-- scanTotal / floorDropped: what the caller already knows about this scan --
-- how many deduplicated ore blocks it saw, and how many of those it removed for
-- being below MIN_ORE_Y before calling. Passed in rather than recomputed so the
-- skip line's denominators describe the SCAN, not the pre-filtered remnant of
-- it. Without them this function can only report the list it was handed, and
-- "0 below the floor" would be true of that list while the scan had dozens --
-- the exact kind of number that reads as "the ground was empty".
local function mineOreList(ores, jobId, sx, sz, sy, scanTotal, floorDropped)
    -- Greedy nearest-neighbour: re-pick the closest ore after every mine, so
    -- the miner stays in a vein until it's exhausted before jumping to a
    -- distant one. The pick is mine_flow.takeNearest -- one pass, no sort; see
    -- the note there for why sorting the whole list to read element 1 was the
    -- miners' single largest CPU cost (SPEC-OWNER, mail 2026-10-20).
    --
    -- The floor filter below is now a SECOND line of defence: the caller drops
    -- below-floor ore at scan time so it is never reported as found. It stays
    -- because this function must be safe for any caller, and because a miner
    -- navigating below -58 risks indestructible bedrock. Anything it catches is
    -- added to the caller's count rather than replacing it.
    local remaining  = {}
    local belowFloor = floorDropped or 0
    for _, o in ipairs(ores) do
        if o.y >= MIN_ORE_Y then table.insert(remaining, o)
        else belowFloor = belowFloor + 1 end
    end
    local attempted = #remaining
    local scanned   = scanTotal or (attempted + belowFloor)

    local SCAN_BATCH = 25   -- send one SECTOR_SCAN per N ores to avoid modem flood
    local mined       = 0
    local beside      = 0   -- of those, dug without stepping in
    local skipped     = 0
    local skipReasons = {}  -- bucket -> count; see mine_flow.classifySkip
    local byType      = {}
    local scanBatch  = {}   -- accumulated since last flush: oreName → count

    local function flushScanBatch()
        if next(scanBatch) then
            base.sendToServer(proto.MSG.SECTOR_SCAN,
                proto.payloadSectorScan(jobId, sx, sz, sy, {}, scanBatch))
            scanBatch = {}
        end
    end

    while #remaining > 0 do
        if base.isRecalled() then break end
        if not loaderStillAlive() then
            handleBeaconLoss()
            flushScanBatch()
            return mined, byType, "loader_beacon_lost"
        end
        if autonomousReturnDue() then
            -- Outage long enough that sitting here with a loader placed is the
            -- worse option. The trip home is what actually retrieves it.
            flushScanBatch()
            return mined, byType, "server_unreachable_autonomous_return"
        end
        local p = base.getPos()
        local ore = mine_flow.takeNearest(remaining, p)
        if inventoryFull() then dumpOres() end
        local reached, whyNot, how = navToOre(ore, jobId)
        if reached and how == "beside" then beside = beside + 1 end
        if not reached then
            -- Includes geofence refusals: an ore outside the placed loader's
            -- footprint is simply not minable this sector. Skipping it is
            -- correct; chasing it would strand the turtle in an unloaded chunk.
            skipped = skipped + 1
            local bucket = mine_flow.classifySkip(whyNot)
            skipReasons[bucket] = (skipReasons[bucket] or 0) + 1
        else
            byType[ore.name]    = (byType[ore.name]    or 0) + 1
            scanBatch[ore.name] = (scanBatch[ore.name] or 0) + 1
            mined = mined + 1
            if mined % SCAN_BATCH == 0 then flushScanBatch() end
            if mined % 25 == 0 and turtle.getFuelLevel() < FUEL_WARN then
                checkFuel(jobId)
            end
        end
    end
    flushScanBatch()   -- send any remainder before SECTOR_DONE
    -- Reported with the reason breakdown, and with how many of the scan's ores
    -- that was. "Skipped 134" next to "of 134 scanned" is the difference
    -- between a sector that had nothing and a sector that refused everything;
    -- the old line could not tell those apart and cost W3 an unanswerable
    -- question (2026-10-08).
    if skipped > 0 then
        print(string.format(
            "[MINER] Skipped %d of %d attempted (scan %d, %d below Y=%d): %s",
            skipped, attempted, scanned, belowFloor, MIN_ORE_Y,
            mine_flow.renderSkipReasons(skipReasons)))
    end
    -- How often the shortcut applied, reported rather than inferred. The
    -- adjacent-block card asks exactly this, and its first measurement could
    -- not answer it: both arms came back byte-identical, which is what "the
    -- saving is nil" and "the path never fired" both look like from outside.
    -- Printed only when something was mined, so an empty sector stays quiet.
    if mined > 0 then
        print(string.format(
            "[MINER] Mined %d: %d dug from beside, %d stepped into",
            mined, beside, mined - beside))
    end
    return mined, byType, nil
end

-- Wait for SECTOR_ASSIGN or MINE_COMPLETE. On timeout (server restart wiped
-- the in-memory zone) retry once with a fresh SECTOR_REQUEST so the server
-- can recreate the zone from on-disk persistentZones and respond correctly.
local function waitSectorResponse(jobId)
    local msg = waitMsg({ proto.MSG.SECTOR_ASSIGN, proto.MSG.MINE_COMPLETE }, 20)
    if msg or base.isRecalled() then return msg end
    base.sendProgress("sector response timeout — server restart? retrying SECTOR_REQUEST")
    base.sendToServer(proto.MSG.SECTOR_REQUEST, proto.payloadSectorRequest(jobId))
    return waitMsg({ proto.MSG.SECTOR_ASSIGN, proto.MSG.MINE_COMPLETE }, 30)
end

-- ── Placed loader: approach and retrieval ────────────────────────────────────

-- The square to stand on to dig the loader back up, and the facing to do it
-- from. mine_flow.retrieveLoader verifies the block ahead against the persisted
-- record by exact position, so being anywhere else fails with
-- loader_position_mismatch — this is what makes retrieval work after a reboot,
-- when the standing square we used at placement time is no longer in memory.
--
-- Approach from the side we are already on so the leg in never has to pass
-- through the loader itself.
local function approachFor(rec, from)
    if from.z > rec.z then return rec.x, rec.y, rec.z + 1, 0 end   -- stand south, face north
    if from.z < rec.z then return rec.x, rec.y, rec.z - 1, 2 end   -- stand north, face south
    if from.x > rec.x then return rec.x + 1, rec.y, rec.z, 3 end   -- stand east,  face west
    return rec.x - 1, rec.y, rec.z, 1                              -- stand west,  face east
end

-- Fly to the placed loader and take it back. `stand` is the square we actually
-- placed from when we still know it; otherwise one is derived from the record.
local function retrievePlacedLoader(stand)
    local rec = loader_state.get()
    if not rec then return false, "no_loader_recorded" end

    -- Get a true position before working out the approach.
    --
    -- The stand square and the loader's recorded position were both captured at
    -- the moment the loader went down. Everything since is dead reckoning across
    -- a whole sector of mining, and it drifts. Observed in-world: two miners came
    -- back believing they stood one block west of where they actually were,
    -- walked to that belief, found something other than their loader in front of
    -- them, and correctly refused to dig. Both jobs died and both loaders were
    -- left standing.
    --
    -- move.to cannot catch this on its own: it loops until its own tracked
    -- position equals the target, so a drifted turtle arrives "successfully" at
    -- the wrong block. One GPS fix puts the turtle back in the same frame the
    -- record was written in, so the approach lands on the real square.
    --
    -- Fails soft by contract -- base.gpsSync() logs and returns false without
    -- raising, leaving the dead-reckoned position, which is exactly today's
    -- behaviour. So this can only improve the odds, never make them worse.
    --
    -- This does NOT fix the drift itself, only stop it costing a job and a
    -- stranded loader. The source of the lost block is still unknown.
    base.gpsSync()

    -- Make room BEFORE digging the loader up, on every path.
    --
    -- turtle.dig() with no room for the drop still returns TRUE: the block is
    -- destroyed and the item is simply lost. mine_flow documents this and
    -- detects it afterwards as loader_lost_after_dig -- but detection is too
    -- late, because by then a physical loader turtle no longer exists.
    --
    -- Observed live after a server restart: four miners resumed boot recovery
    -- carrying a full load of ore from the interrupted job, dug up their
    -- loaders, and TWO of the four destroyed them outright. A third had partial
    -- room and the loader landed in a mining slot rather than its home slot.
    --
    -- soloReturn already dumped first; boot recovery and the sector-end
    -- retrieval did not. Putting it here rather than at the call sites means no
    -- future path can forget it -- the dig is the thing that needs the room, so
    -- the guard belongs next to the dig.
    dumpIfInventoryTight("loader retrieval")

    -- Approach, and retry on a position mismatch rather than giving up.
    --
    -- A single attempt cannot be made reliable. The record is written from the
    -- miner's dead-reckoned belief at placement, that belief drifts over a
    -- sector of mining, and move.to loops until its OWN tracked position matches
    -- the target -- so a drifted turtle arrives "successfully" at the wrong
    -- block and the mismatch check correctly refuses to dig. Resyncing before
    -- the approach did not fix it (1.9.28): the approach is itself a long
    -- flight, and turtle_base resyncs every 50 moves, so a correction can land
    -- after move.to has already declared victory.
    --
    -- So make the operation self-correcting instead, using the one authority
    -- that is not guessing: the loader broadcasts its own gps.locate() fix every
    -- 5 seconds. On a mismatch we resync, listen for that beacon, believe it
    -- over our record, and go again.
    local lastReason
    for attempt = 1, RETRIEVE_ATTEMPTS do
        if attempt > 1 then
            -- Fresh fix first: cheap, and corrects the common case where only
            -- our own position was wrong.
            base.gpsSync()

            -- Then ask the loader where IT thinks it is. The modem is still on
            -- at this point -- retrieveLoader's position check runs before
            -- retrievalSwapIn -- so beacons can still reach us. Only beacons
            -- within NEAR_MISS_RADIUS of the record are believed, and sectors
            -- are 32 blocks apart, so nothing but our own loader can qualify.
            print(string.format(
                "[MINER] Retrieval attempt %d/%d — listening %ds for the loader's own position",
                attempt, RETRIEVE_ATTEMPTS, RETRIEVE_BEACON_WAIT))
            local deadline = os.epoch("utc") / 1000 + RETRIEVE_BEACON_WAIT
            while os.epoch("utc") / 1000 < deadline do
                if mine_flow.nearbyBeaconPos() then break end
                pump(1)
            end

            local beaconPos = mine_flow.nearbyBeaconPos()
            if beaconPos then
                print(string.format(
                    "[MINER] Loader reports %d,%d,%d — record said %d,%d,%d; believing the loader",
                    beaconPos.x, beaconPos.y, beaconPos.z, rec.x, rec.y, rec.z))
                base.sendProgress(string.format(
                    "loader_record_corrected to %d,%d,%d from %d,%d,%d",
                    beaconPos.x, beaconPos.y, beaconPos.z, rec.x, rec.y, rec.z))
                -- correctPosition, not record: the latter takes the label as
                -- its last argument and this call used to omit it, dropping the
                -- label on the one path that only runs during reboot recovery.
                loader_state.correctPosition(beaconPos.x, beaconPos.y, beaconPos.z)
                rec = loader_state.get() or rec
                -- The stand square was derived from the stale record, so it is
                -- stale too. Derive a fresh one from the corrected position.
                stand = nil
            else
                print("[MINER] No loader beacon heard — retrying on the resynced position alone")
            end
        end

        local sx, sy, sz, facing
        if stand then
            sx, sy, sz, facing = stand.x, stand.y, stand.z, stand.facing
        else
            sx, sy, sz, facing = approachFor(rec, base.getPos())
        end

        -- move.to is vertical-first. Climbing while still in the loader's OWN
        -- x/z column would run straight into it from below: turtle_base sees a
        -- turtle block, refuses to dig it, and waits out its 2-minute blocked
        -- deadline. Stepping to the approach column at the current altitude
        -- first avoids the loader entirely. Only done when we are actually in
        -- its column, so the normal end-of-sector retrieval still ascends
        -- before travelling.
        -- Drop the LEASE before climbing, keeping the chunk anchor.
        --
        -- The loader stands at travel altitude and the lease ceiling is 160, so
        -- an armed lease fails this ascent at y=161: approach_failed, and the
        -- miner cannot reach its own loader. mine_flow.retrieveLoader does clear
        -- the fence, but only AFTER the dig -- which is on the far side of this
        -- climb, so it cannot help here.
        --
        -- The chunk anchor deliberately survives: it is what keeps us inside
        -- loaded chunks for the climb, and retrieveLoader drops it at the right
        -- moment. Releasing both here would ascend unfenced.
        mine_flow.releaseLeaseForAscent()

        local here = base.getPos()
        if here.x == rec.x and here.z == rec.z and here.y ~= sy then
            base.move.to(sx, here.y, sz)
        end

        local ok, err = base.move.to(sx, sy, sz)
        if not ok then return false, "approach_failed: " .. tostring(err) end
        base.move.face(facing)

        -- Make room AGAIN, now that we have actually arrived.
        --
        -- The dump at the top of this function happens before the approach, and
        -- the approach refills the inventory: base.move.to digs through any
        -- static obstruction and CC collects what it breaks. Climbing ~200
        -- blocks from mining depth to a loader at y=200 is easily enough stone
        -- to consume every slot that dump just freed.
        --
        -- Observed in-world: node_139 lost a loader to loader_lost_after_dig on
        -- 1.9.30, which already carried the pre-approach dump. turtle.dig() with
        -- no room returns TRUE and the drop never reaches the pack -- it lands
        -- on the ground behind the turtle and despawns -- so the loader turtle
        -- was gone: not standing, and not recoverable once the item timer ran
        -- out. (This said "destroys the drop" until 2026-11-24; measured from
        -- the cc-tweaked jar, it is dropped, not destroyed.)
        --
        -- Room has to be guaranteed at the instant of the dig, not before the
        -- journey to it. This is the check that actually protects the loader;
        -- the earlier one just avoids travelling with a full load.
        dumpIfInventoryTight("loader dig")

        local got, reason = mine_flow.retrieveLoader()
        -- retrieveLoader ends in equipment.retrievalSwapOut on both its success
        -- and most of its failure paths, which moves the modem to the other
        -- side.
        base.recoverModem()
        if got then
            if attempt > 1 then
                print(string.format("[MINER] Loader recovered on attempt %d.", attempt))
            end
            return true
        end

        lastReason = reason
        -- Only a position mismatch is worth another go. Everything else --
        -- chunky missing, nothing in front, the dig failing -- is a different
        -- problem that a fresh position cannot solve, and retrying would just
        -- burn fuel and time before failing the same way.
        if not (reason and tostring(reason):match("^loader_position_mismatch")) then
            return false, reason
        end
        print(string.format("[MINER] Attempt %d/%d: %s",
            attempt, RETRIEVE_ATTEMPTS, tostring(reason)))
    end

    return false, lastReason
end

-- ── Boot recovery (Task 5b, deferred to here) ────────────────────────────────
-- A reboot with a loader still placed would otherwise abandon it: the turtle is
-- lost from the fleet and its chunk stays force-loaded with nothing recording
-- why. Runs before base.run, so recovery always precedes accepting new work.
--
-- Deliberately does NOT call equipment.reconcile(). comms.init already runs it
-- at boot for the one state it exists to fix (modem in inventory, not
-- equipped), and calling it here would raise a false chunky_unrecoverable on
-- every healthy mine-mode boot: a miner mid-sector legitimately carries the
-- chunky item with both upgrade sides full, which is exactly reconcile's
-- failure signature.
--
-- The approach mode is chunky + pickaxe (equipment's "retrieve" mode): loaded
-- AND able to dig, which is the only combination that can climb out of a
-- half-mined shaft without ever being unloaded. Comms are down for the flight —
-- the RETRIEVING phase report goes out first so the server expects the gap —
-- and come back when retrieveLoader swaps the modem in at the end.
-- Returns true when a recorded loader placement was provably stale and has been
-- cleared. Used both at boot and at the pre-departure guard, so a turtle handed
-- a replacement loader recovers without needing a reboot to notice.
local function clearStaleLoaderRecord()
    if not loader_state.hasPlaced() then return false end
    local s = loader_state.get()

    -- Possession settles the record before anything else is attempted.
    --
    -- Invariant D says the record is "cleared only after confirmed retrieval",
    -- and a loader turtle sitting in this turtle's inventory IS that
    -- confirmation: the same physical object cannot be carried and standing in
    -- the world at once. That makes this positive evidence, not the
    -- beacon-silence INFERENCE that D rules out -- and the distinction is real,
    -- because a loader placed by turtle.place() is powered off and beacons
    -- nothing at all. Silence proves nothing; possession proves it.
    --
    -- The case this gets wrong is an operator supplying a REPLACEMENT loader
    -- while the original is still standing somewhere. That is no worse than the
    -- remedy it replaces -- deleting loader_state.dat by hand, which an operator
    -- does in exactly those circumstances -- and unlike the manual delete it
    -- leaves the coordinates in the log and reports them to the server, so the
    -- dashboard's orphan check can still flag a loader that really is out there.
    --
    -- Searches the whole inventory rather than slot 2 alone: a loader displaced
    -- into a mining slot is still a loader we are carrying, and the operator's
    -- intent when they drop one in is unambiguous either way.
    -- Possession is only proof if we can tell WHAT we possess.
    --
    -- The reasoning below is still right -- the same physical object cannot be
    -- carried and standing at once -- but its premise broke: every advanced
    -- turtle in the fleet is computercraft:turtle_advanced, so "a loader turtle
    -- in our inventory" was really "an advanced turtle in our inventory", and a
    -- mined-up miner satisfied it. Clearing on that evidence abandons a loader
    -- that really is out there.
    --
    -- With a label configured, findLoaderSlot answers the real question and the
    -- original convenience stands. Without one, refuse and say so: the operator
    -- remedy is then the documented loader_state.dat delete, which is explicit
    -- about what it is asserting. Fails toward keeping a record we might not
    -- need, never toward forgetting a loader that is standing in the world.
    -- PROOF BY LABEL FIRST (2026-10-08).
    --
    -- placeLoader records the label it read off the item before putting it down,
    -- so a carried turtle wearing that exact label is the loader we placed --
    -- positive evidence, not the beacon-silence inference Invariant D rules out.
    -- This is what the unlabelled refusal below could never do, and every rescue
    -- until now ended with the operator deleting loader_state.dat by hand
    -- (node_184, 2026-10-08: dug out at depth, loader collected by hand, then
    -- "cannot prove it is ours" every minute at the dock).
    --
    -- It also settles the restart-mid-retrieval case: a miner that rebooted
    -- after digging its loader up but before clearing the record used to take
    -- the refusal below and then fly to the recorded position carrying the very
    -- loader it was going to look for.
    local byLabel = mine_flow.carriedLoaderSlotByLabel(s.label)
    if byLabel then
        print(string.format(
            "[MINER] Carrying %s, the loader recorded at %d,%d,%d — record is "
            .. "stale, clearing.", tostring(s.label), s.x, s.y, s.z))
        base.sendProgress(string.format(
            "stale_loader_record_cleared at %d,%d,%d (carrying %s in slot %d)",
            s.x, s.y, s.z, tostring(s.label), byLabel))
        loader_state.clear()
        return true
    end

    local carried = equipment.findLoaderSlot()
    if carried and equipment.LOADER_LABEL == nil then
        reportForeignTurtle(carried, turtle.getItemDetail(carried))
        print("[MINER] Carrying an advanced turtle but loaders are unlabelled — "
            .. "cannot prove it is ours, keeping the record at "
            .. string.format("%d,%d,%d", s.x, s.y, s.z))
        base.sendProgress(string.format(
            "loader_record_kept at %d,%d,%d (carried turtle in slot %d is not "
            .. "provably a loader; set equipment.LOADER_LABEL or delete "
            .. "loader_state.dat)", s.x, s.y, s.z, carried))
        return false
    end
    if carried then
        print(string.format(
            "[MINER] Loader recorded at %d,%d,%d, but one is carried in slot %d — "
            .. "record is stale, clearing.", s.x, s.y, s.z, carried))
        base.sendProgress(string.format(
            "stale_loader_record_cleared at %d,%d,%d (loader carried in slot %d)",
            s.x, s.y, s.z, carried))
        loader_state.clear()
        return true
    end
    return false
end

-- What this miner was doing when it last placed its loader, read off disk by
-- boot recovery before the retrieval clears it. nil means there is nothing to
-- resume, which is also the answer between sectors.
local _resumeOrder = nil
-- The scan level to resume at, taken from the same record. Cleared as soon as
-- the level list is built, so it can only ever affect the sector it was read
-- for.
local _resumeLevel = nil

local function recoverPlacedLoader()
    if clearStaleLoaderRecord() then return end
    if not loader_state.hasPlaced() then return end
    local s = loader_state.get()

    print(string.format("[MINER] Boot: loader recorded at %d,%d,%d — recovering",
        s.x, s.y, s.z))
    base.sendProgress(string.format("recovering abandoned loader at %d,%d", s.x, s.z))

    -- Re-establish beacon tracking: _expectedLoaderPos is in-memory only, so
    -- without this every beacon from a loader that IS still alive is ignored.
    mine_flow.adoptRecordedLoader()

    -- A REAL POSITION FIRST (2026-10-05). After a world restart the GPS hosts can
    -- come up after the turtles; a miner that booted without a fix believed it
    -- was at 0,0,0 and flew off after its loader in the wrong place -- four lost.
    -- Both the depot check below and the whole flight depend on where we are.
    base.waitForPositionFix(string.format("boot recovery of the loader at %d,%d,%d", s.x, s.y, s.z))

    -- Never fly (or dig) out of the depot. If a stale record survived a trip
    -- home, an operator has to resolve it: leaving the building under our own
    -- navigation would mean digging through the building itself.
    if base.isInsideBuilding(base.getPos()) then
        print("[MINER] Loader recorded but we are docked — NOT flying out. " ..
              "Collect it by hand or clear loader_state.dat.")
        base.sendProgress(string.format(
            "orphan_loader_at %d,%d,%d (miner is docked)", s.x, s.y, s.z))
        return
    end

    reportPhase(proto.PHASE.RETRIEVING,
        string.format("boot recovery — loader at %d,%d,%d", s.x, s.y, s.z))
    base.setAutonomousReturn(true)

    -- Reach chunky + pickaxe from wherever the reboot left us. base.init
    -- guarantees a modem is equipped by this point (comms.init errors out
    -- otherwise), so exactly one of these two transitions applies.
    local ready, why
    if not equipment.sideOf("chunky") then
        ready, why = equipment.retrievalSwapIn()   -- mine mode:   modem -> chunky
    elseif not equipment.sideOf("pickaxe") then
        ready, why = equipment.toRetrieveMode()    -- travel mode: modem -> pickaxe
    else
        ready = true                                -- already chunky + pickaxe
    end
    if not ready then
        print("[MINER] Loader recovery blocked — cannot reach chunky+pickaxe: " .. tostring(why))
        base.sendProgress("loader_recovery_blocked: " .. tostring(why))
        base.setAutonomousReturn(false)
        return
    end

    -- READ THE ORDER BEFORE THE RETRIEVAL CLEARS IT. loader_state.clear() takes
    -- the recorded sector with it, and it is the only copy: the server withholds
    -- the sector on re-registration whenever the turtle is not awaiting one, and
    -- the held sector has already left the zone's list, so nothing else knows.
    _resumeOrder = loader_state.order()
    _resumeLevel = _resumeOrder and _resumeOrder.level or nil

    local ok, reason = retrievePlacedLoader(nil)
    if ok then
        print("[MINER] Loader recovered.")   -- mine_flow cleared the record
        base.sendProgress("loader recovered on boot")
    else
        -- Report loudly and leave the record in place: an operator needs to
        -- know a loader is standing out there, and the next boot retries.
        print("[MINER] Loader recovery FAILED: " .. tostring(reason))
        base.sendProgress("loader_recovery_failed: " .. tostring(reason))
    end

    -- Chunk loading first, comms later: a failed retrieval can leave us
    -- underground, where the pickaxe is what gets us out. On the success path
    -- retrieveLoader has already put the modem back, so this is a no-op there.
    -- STAY WHERE WE ARE IF THERE IS A SECTOR TO COME BACK TO.
    --
    -- This is the card. Measured live on the 2026-11-03 13:02 UTC restart, all
    -- five miners mid-job about 2,000 blocks out: recovery at 13:02:56, docked
    -- 13:20-13:22, departing again 13:21-13:26, and node_178 did not mine again
    -- until 13:39:36. About 36 minutes each, nearly all of it a round trip to
    -- fetch a job the server re-sends anyway, every single day.
    --
    -- The loader is in the pack by now, not abandoned, which is what makes this
    -- safe to do: the worst case if no job ever arrives is a turtle idling in
    -- the field instead of at its dock -- recallable, visible, and carrying its
    -- own loader -- rather than an orphaned loader force-loading a chunk with
    -- nothing recording why. The job runner makes the real decision when the
    -- re-sent job reaches it (mine_flow.resumeDecision), and point 3 of the
    -- card explicitly allows re-placing the loader on the spot.
    if ok and _resumeOrder then
        print(string.format(
            "[MINER] Boot: holding position for %s sector (%d,%d) instead of "
            .. "flying home — the server re-sends the job on registration",
            _resumeOrder.jobId, _resumeOrder.sx, _resumeOrder.sz))
        base.sendProgress(string.format("holding position to resume %s (%d,%d)",
            _resumeOrder.jobId, _resumeOrder.sx, _resumeOrder.sz))
        base.setAutonomousReturn(false)
        local restoredHere, whyHere = restoreTravelMode()
        if not restoredHere then
            -- Travel mode is what the job runner needs to fly to the sector. If
            -- it cannot be reached, the resume is off and the old flight home is
            -- the honest fallback.
            print("[MINER] Cannot restore travel mode where we stand ("
                .. tostring(whyHere) .. ") — flying home after all")
            _resumeOrder = nil
        else
            base.setStatus(proto.STATUS.IDLE)
            return
        end
    end

    local flyable, why2 = prepareToFly()
    if flyable then
        geofence.clear()
    else
        -- Same rule as soloReturn: never trade an armed fence for an unloaded
        -- flight. Boot recovery never arms one itself, so this only matters if
        -- something else did.
        print("[MINER] WARNING: no chunk loading of our own for the trip home: " .. tostring(why2))
    end

    -- Come home under our own navigation; the server may not even be up.
    --
    -- Report each leg explicitly. Position reaches the dashboard on heartbeats,
    -- heartbeats are sent only by the control loop, and the control loop does
    -- not start until base.run() -- which is AFTER this entire recovery. So for
    -- the whole retrieval and flight the dashboard holds whatever position the
    -- turtle last reported, and an operator cannot tell a turtle flying home
    -- from one that has died in the field. Observed live: four miners appeared
    -- frozen at their loader coordinates for several minutes and only jumped to
    -- the dock on arrival.
    --
    -- base.sendProgress is the only public call that carries base.getPos(), so
    -- the legs report through it. Coarse -- three fixes for the trip rather than
    -- one every five seconds -- but it distinguishes moving from stopped, which
    -- is the question actually being asked. A no-op if the retrieval left comms
    -- down; that case is reported as loader_recovered_comms_down above.
    local function legReport(what)
        -- ALSO INTO THE TURTLE'S OWN LOG. This flight is flown with the chunk
        -- loader fitted and the modem off, so the radio report below is dropped
        -- every time on the path it was written for. The local log is kept and
        -- delivered after docking, so it is the only record the flight will ever
        -- have. 2026-09-30: node_118's log had a 15-minute hole here, 18:18 to
        -- 18:33 UTC -- 'Loader recovered', then nothing until the arrivals hole.
        local at = base.getPos() or {}
        print(string.format("[MINER] boot recovery: %s (at %s,%s,%s)", what,
            tostring(at.x), tostring(at.y), tostring(at.z)))
        base.sendProgress("boot recovery: " .. what)
    end

    local p = base.getPos()
    base.setSkyReturn(true)
    legReport("ascending to the sky lane")
    base.move.to(p.x, SKY_Y, p.z)
    legReport("flying to arrivals")
    base.move.to(W.ARRIVALS_HOLE.x, SKY_Y, W.ARRIVALS_HOLE.z)
    legReport("descending to dock")
    local docked, dockErr = base.returnToDockFromSky()
    base.setSkyReturn(false)
    base.setAutonomousReturn(false)

    local restored, why3 = restoreTravelMode()
    if not restored then
        print("[MINER] WARNING: could not restore travel mode: " .. tostring(why3))
    end

    -- Hand the turtle back as dispatchable. base.returnToDockFromSky() above
    -- sets STATUS.RETURNING, and the ONLY things that reset it to IDLE are
    -- sendComplete and sendFailed -- both of which report the outcome of a JOB.
    -- Boot recovery is not a job, so neither is ever called, and without this
    -- line the turtle finishes recovery parked at its dock, fully healthy, in a
    -- state registry.getIdle() rejects. It can then never be dispatched again.
    --
    -- Observed live: all four miners recovered their loaders after a server
    -- restart, flew home correctly, and then sat at the dock showing RETURNING
    -- while their four jobs stayed PENDING behind "idle=0 fuel>=500". The
    -- recovery worked perfectly and the fleet was still deadlocked.
    --
    -- ONLY when the dock was actually reached, though. returnToDockFromSky sets
    -- STATUS.ERROR and returns false when the descent or the return route fails
    -- -- which is what happens to the LAST miner home when the others are still
    -- queued at the single-block arrivals hole. Forcing IDLE unconditionally
    -- overwrote that ERROR and reported DOCKED, so a turtle stranded above the
    -- arrivals hole announced itself parked at its bay and was dispatched again
    -- from the wrong place. That was this line's fault, added in 1.9.22.
    --
    -- On failure the ERROR status is left standing: a miner sitting in the
    -- arrivals chokepoint must be visible and must NOT be handed more work,
    -- because flying it out from there is how the hole stays blocked.
    if docked == false then
        print("[MINER] Boot recovery did NOT reach the dock: " .. tostring(dockErr))
        base.sendProgress("dock_not_reached: " .. tostring(dockErr))
        return
    end
    tidyAtDock()
    base.setStatus(proto.STATUS.IDLE)
    reportPhase(proto.PHASE.DOCKED)
end

-- ── Job handler ──────────────────────────────────────────────────────────────

local function mineJob(job)
    local jobId    = job.id
    local totalOre = 0
    _jobId         = jobId

    -- Per-miner altitude slot: concurrent miners each get a unique vertical
    -- band so they never occupy the same Y during inter-sector transit.
    -- Slot 0 (default) = baseline constants; slot N adds N*10 to each.
    local yOff           = (job.params.travelYOffset or 0)
    local SKY_Y          = 200 + yOff   -- shadows module-level constant
    local SURVEY_TRAVEL_Y = 175 + yOff  -- shadows module-level constant

    -- The square this sector's loader was placed from, so retrieval can stand
    -- exactly where mine_flow expects. nil whenever no loader is out.
    local stand           = nil
    local _serverDownSince = nil

    -- Solo return. No partner to coordinate with, so this is just: take the
    -- loader with us if one is still placed — leaving it behind loses a turtle
    -- and permanently loads a chunk — make sure we are self-loading, then fly
    -- home.
    local function soloReturn()
        -- The trip home is never abandoned, whatever was set for the way out.
        base.setMoveAbort(nil)
        reportPhase(proto.PHASE.RETURNING)
        -- Dump first: the pickaxe is still on during a normal sector end, and
        -- withDigTool covers the cases where it is not.
        dumpOres()

        if loader_state.hasPlaced() then
            local ok, reason = retrievePlacedLoader(stand)
            if not ok then
                print("[MINER] WARNING: could not retrieve loader: " .. tostring(reason))
                base.sendProgress("loader_left_behind: " .. tostring(reason))
            end
            stand = nil
            -- Re-report RETURNING now that the modem is back. Without this the
            -- last phase the server heard was RETRIEVING, and nothing else is
            -- reported until DOCKED — so the whole flight home displayed as a
            -- comms gap, and past the grace window as "Stuck in loader swap".
            reportPhase(proto.PHASE.RETURNING)
        end

        -- Restore our own chunk loading regardless of how the retrieval went,
        -- so we can get home either way. The modem comes back at the dock, not
        -- here: a failed retrieval can leave us underground, where the pickaxe
        -- is what gets us out.
        local flyable, why = prepareToFly()
        if flyable then
            -- Self-loading: the fence has nothing left to describe and would
            -- only block the way home.
            geofence.clear()
        else
            -- Chunky could not be restored. If a loader is still standing, that
            -- fence is now the ONLY thing keeping us inside loaded chunks —
            -- clearing it and flying is exactly "unloaded and outside the
            -- loaded area". Stay fenced and let the movement below refuse at
            -- the boundary; a miner parked inside a loaded footprint is
            -- recoverable, one frozen in an unloaded chunk is not.
            print("[MINER] WARNING: no chunk loading of our own for the trip home: " .. tostring(why))
            base.sendProgress("returning_without_chunk_loading: " .. tostring(why))
            if not geofence.isActive() then
                print("[MINER] No fence and no chunky — flying home unprotected.")
            end
        end

        checkFuel(jobId)
        local p = base.getPos()
        base.setSkyReturn(true)
        base.move.to(p.x, SKY_Y, p.z)
        base.move.to(W.ARRIVALS_HOLE.x, SKY_Y, W.ARRIVALS_HOLE.z)
        local docked, dockErr = base.returnToDockFromSky()
        base.setSkyReturn(false)

        local restored, why2 = restoreTravelMode()
        if not restored then
            print("[MINER] WARNING: could not restore travel mode: " .. tostring(why2))
            base.sendProgress("travel_mode_not_restored: " .. tostring(why2))
        end

        -- Do not claim DOCKED when the dock was not reached. The failure is
        -- reachable and routine: the last miner home finds the single-block
        -- arrivals hole still occupied by the others, the return route fails,
        -- and returnToDockFromSky sets STATUS.ERROR. Reporting DOCKED over that
        -- told the dashboard a stranded turtle was parked at its bay.
        --
        -- sendComplete/sendFailed will follow this and set IDLE either way --
        -- this job really is over -- but the operator gets told where the turtle
        -- actually is rather than where it was supposed to end up.
        if docked == false then
            print("[MINER] Did NOT reach the dock: " .. tostring(dockErr))
            base.sendProgress("dock_not_reached: " .. tostring(dockErr))
            return
        end
        tidyAtDock()
        reportPhase(proto.PHASE.DOCKED)
    end

    local function recallReturn(failReason, failRecoverable)
        soloReturn()
        base.sendFailed(failReason or "recalled", failRecoverable ~= nil and failRecoverable or false)
        _jobId = nil
    end

    -- A REAL POSITION BEFORE WE DECIDE WHERE WE ARE (2026-10-06).
    --
    -- The next three lines ask "did I reboot mid-job?" by looking at where we
    -- are, and answer it by flying home. On an unfixed position that question
    -- is ALWAYS answered yes -- a turtle tracking from 0,0,0 is not inside the
    -- depot -- so a miner that booted before the GPS hosts came up and was then
    -- handed a job flew a solo return from a guess. That is the same mechanism
    -- that lost node_118/119/138/139 on 2026-10-05, on the path 1.9.132 did not
    -- cover: it fixed recoverPlacedLoader, which is boot recovery, while this is
    -- the job runner's own reboot recovery.
    --
    -- The no_gps_fix refusal further down would have stopped it, but it sits
    -- after this branch, which has already flown by then.
    --
    -- Waiting rather than refusing, exactly as recoverPlacedLoader does: a miner
    -- that really did reboot in the field has to come home, and it can do that
    -- as soon as a fix arrives. Returns immediately when the fix is already in.
    base.waitForPositionFix("deciding whether this job rebooted mid-flight")

    local startPos = base.getPos()
    local resuming = false
    if not base.isInsideBuilding(startPos) then
        -- REBOOTED IN THE FIELD. Today this always flew home, and the server
        -- then re-sent this very job -- 36 minutes per miner on the 2026-11-03
        -- restart, nearly all of it the round trip. Decide instead, and say
        -- which single reason sends it home when one does.
        --
        -- The facts are gathered here and judged in mine_flow.resumeDecision,
        -- which is pure and tested without a world: this file cannot be loaded
        -- headlessly, and a nine-branch rule that only a simulated restart ever
        -- exercises is a rule nobody can check.
        --
        -- loaderFound is nil on purpose: boot recovery has already put the
        -- loader back in the pack, so there is none standing to find. fuelToWork
        -- uses the whole-zone estimate, which is more than this one sector
        -- needs -- erring toward coming home while it still can.
        local slotsOk, slotsWhy = preflightSlots()
        local verdict, why = mine_flow.resumeDecision({
            hasFix       = startPos ~= nil,
            facingKnown  = base.getFacing() ~= nil,
            recalled     = base.isRecalled(),
            jobId        = _resumeOrder and _resumeOrder.jobId or nil,
            slotsOk      = slotsOk,
            slotsWhy     = slotsWhy,
            fuel         = turtle.getFuelLevel(),
            fuelToReturn = fuelToReturn(),
            fuelToWork   = fuelForZone(job.params, SKY_Y),
            invFull      = inventoryFull(),
            loaderFound  = nil,
        })

        -- The job the server re-sent must be the job we wrote down. A different
        -- one means the zone moved on while we were down, and resuming someone
        -- else's sector is the "mined twice" the card lists as a FAILED IF.
        if verdict == "resume" and _resumeOrder.jobId ~= jobId then
            verdict, why = "home", "order_is_for_another_job"
        end

        if verdict ~= "resume" then
            print("[MINER] Rebooted mid-job — going home: " .. tostring(why))
            base.sendProgress("reboot_recovery_home: " .. tostring(why))
            recallReturn("reboot_recovery: " .. tostring(why), true)
            return
        end

        resuming = true
        print(string.format(
            "[MINER] Rebooted mid-job — resuming sector (%d,%d) where we stand, "
            .. "not flying home", _resumeOrder.sx, _resumeOrder.sz))
        base.sendProgress(string.format("reboot_resume: sector %d,%d",
            _resumeOrder.sx, _resumeOrder.sz))
    end
    -- ── Pre-departure preflight ──────────────────────────────────────────────
    -- Both checks below MUST run before base.depart, not after it.
    --
    -- A miner whose retrieval failed still has its loader standing in the world
    -- and nothing in slot 2, so equipment.validate("travel") returns
    -- loader_turtle_missing. Run after departing, that produced: FAILED job ->
    -- server auto-respawns a replacement MINE job -> the dispatcher hands it
    -- straight back to the same (now idle) miner -> repeat. Roughly once a
    -- minute, forever, since no sector can ever complete -- and each cycle left
    -- the miner parked at the dispatch hole instead of its dock, burning fuel on
    -- the way there. Nothing cleared it: recoverPlacedLoader's docked branch
    -- deliberately returns with the record intact.
    --
    -- Checking first means the miner never leaves its dock, and the distinct
    -- non-retryable reasons tell an operator which of the two states it is in.
    -- A loader we are demonstrably carrying cannot also be standing out there.
    -- Checked here as well as at boot so an operator who drops a replacement
    -- into a docked miner does not additionally have to reboot it.
    clearStaleLoaderRecord()
    if loader_state.hasPlaced() then
        local s = loader_state.get()
        local detail = string.format("loader_outstanding at %d,%d,%d", s.x, s.y, s.z)
        print("[MINER] Refusing job — " .. detail)
        base.sendProgress(detail .. " — put a loader turtle in slot "
            .. S_LOADER .. " and it will clear itself, or delete loader_state.dat")
        base.sendFailed(detail, false)
        _jobId = nil
        return
    end

    -- Everything below depends on being in travel mode with a loader aboard.
    local eqOk, eqReason = equipment.validate("travel")
    if not eqOk then
        print("[MINER] Equipment check failed: " .. tostring(eqReason))
        base.sendProgress("equipment_invalid: " .. tostring(eqReason))
        base.sendFailed("equipment_invalid: " .. tostring(eqReason), false)
        _jobId = nil
        return
    end

    -- Slot and fuel preflight. Both MUST run before base.depart, for the same
    -- reason the two checks above do: a refusal after departing produces a
    -- FAILED job, an auto-respawned replacement, and a miner parked at the
    -- dispatch hole burning fuel on every cycle.
    -- A confirmed position, before anything moves. Without a GPS fix the turtle
    -- navigates from (0,0,0) and flies the wrong delta across the world -- see
    -- the boot-time wait for what that cost in the field. Re-checked here rather
    -- than trusting the boot result, because the hosts can go down again while
    -- the miner sits idle at its dock.
    if not base.gpsSync() then
        local detail = "no_gps_fix: cannot confirm position, refusing to depart"
        print("[MINER] Refusing job — " .. detail)
        base.sendProgress(detail)
        base.sendFailed(detail, true)   -- recoverable: retry when the hosts return
        _jobId = nil
        return
    end

    local slotOk, slotReason = preflightSlots()
    if not slotOk then
        print("[MINER] Refusing job — " .. slotReason)
        base.sendProgress(slotReason .. " — fix the inventory layout")
        base.sendFailed(slotReason, false)
        _jobId = nil
        return
    end

    local needFuel = fuelForZone(job.params, SKY_Y)
    if turtle.getFuelLevel() < needFuel then
        -- Try to top up first. dockRefuel falls back to the coal ender chest as
        -- of 1.9.8, so a miner sitting on a dry dock chest can still recover
        -- here instead of being stuck low forever.
        print(string.format("[MINER] Need ~%d fuel for this zone, have %d — refuelling",
            needFuel, turtle.getFuelLevel()))
        base.fuel.dockRefuel()
    end
    if turtle.getFuelLevel() < needFuel then
        local detail = string.format("insufficient_fuel_for_zone: have %d, need ~%d",
            turtle.getFuelLevel(), needFuel)
        print("[MINER] Refusing job — " .. detail)
        base.sendProgress(detail .. " — stock the coal ender chest")
        -- Recoverable: the job returns to PENDING, and the server's own
        -- distance-aware gate holds it until some miner can actually afford it.
        base.sendFailed(detail, true)
        _jobId = nil
        return
    end

    base.setStatus(proto.STATUS.TRAVELLING, jobId)
    base.sendProgress("Departing for mining zone")
    reportPhase(proto.PHASE.DEPARTING)

    -- A RESUME IS ALREADY OUTSIDE. base.depart leaves the dock building and the
    -- climb that follows it is the start of the outbound flight; a turtle
    -- standing at its sector needs neither, and doing them is the round trip
    -- this card exists to remove.
    if not resuming then
        local ok, err = base.depart(true)  -- stay at floor level, ascend directly
        if not ok then
            base.sendFailed("departure_failed: " .. (err or "?"), true)
            _jobId = nil
            return
        end

        checkFuel(jobId)
        local p = base.getPos()
        base.move.to(p.x, SKY_Y, p.z)
    else
        checkFuel(jobId)
    end

    -- ── Sector loop ──────────────────────────────────────────────────────────
    -- Request first sector. Thereafter: place loader → scan → mine → retrieve
    -- loader → SECTOR_DONE → request next.

    local msg
    if resuming then
        -- THE ORDER WE WROTE DOWN, not one asked for. SECTOR_REQUEST pops the
        -- next UNHELD sector, and the one this turtle was working left the
        -- zone's list when it was assigned -- asking would therefore start a
        -- different sector and silently abandon this one, which is the "sector
        -- skipped" the card lists as a FAILED IF.
        --
        -- Built with the server's own constructor so the payload is identical
        -- to a real assignment, lease and ceiling included. Hand-rolling it
        -- would be the one place the fence could quietly go unarmed.
        --
        -- SECTOR granularity, and that is worth being precise about: the sector
        -- restarts at its first scan level, not at the exact ore. Nothing is
        -- mined twice -- what was already taken is no longer there to find --
        -- and nothing is skipped, but the scans before the reboot are redone.
        -- Per-ore resume needs the server's per-sector progress and is a
        -- separate card.
        msg = { type = proto.MSG.SECTOR_ASSIGN,
                payload = proto.payloadSectorAssign(jobId, _resumeOrder.sx,
                    _resumeOrder.sz, nil, _resumeOrder.surveyMode) }
        _resumeOrder = nil
    else
        base.sendToServer(proto.MSG.SECTOR_REQUEST, proto.payloadSectorRequest(jobId))
        msg = waitSectorResponse(jobId)
    end

    local useSkyTravel = false  -- true after first mine sector; switches to SKY_Y=200

    while msg and msg.type == proto.MSG.SECTOR_ASSIGN do
        if base.isRecalled() then
            recallReturn()
            return
        end

        -- Between-sectors case: no loader is placed here (it was retrieved
        -- before SECTOR_DONE), so the elapsed check alone applies. The
        -- mid-sector case — the one that matters, and the one a check in this
        -- position can never catch — is handled by autonomousReturnDue() in the
        -- mining loops and by the escape hook in tryMove's hold.
        if serverDownTooLong() then
            print("[MINER] Server unreachable 5min — autonomous return")
            base.setAutonomousReturn(true)
            soloReturn()
            base.setAutonomousReturn(false)
            base.sendFailed("server_unreachable_autonomous_return", true)
            _jobId = nil
            return
        end

        local sx         = msg.payload.sectorX
        local sz         = msg.payload.sectorZ
        local surveyMode = msg.payload.surveyMode == true
        -- Additive (P6): nil from a server that predates leases, and every use
        -- below tolerates that by doing nothing.
        local lease      = msg.payload.lease
        local orphanSaid = false   -- report an orphan once per sector, not per level
        local modeTag    = surveyMode and "[SURVEY] " or ""

        -- RECALLED BEFORE WE EVEN SET OFF.
        --
        -- 2026-09-22: node_119 logged "RECALL: job_cancelled" at 08:59 and flew
        -- 1,700 blocks anyway, placed its loader at 09:08 and began scanning --
        -- nine minutes after being told to come home, with no job on the server.
        -- The control loop sets isRecalled() the moment RECALL arrives; nothing
        -- between here and the mining loop asked.
        if base.isRecalled() then
            base.sendProgress("recalled before departing for the sector")
            recallReturn()
            return
        end

        base.setStatus(proto.STATUS.TRAVELLING, jobId)
        base.sendProgress(string.format("%sTravelling to sector %d,%d", modeTag, sx, sz))
        reportPhase(proto.PHASE.TRAVELLING, string.format("sector %d,%d", sx, sz))

        -- Survey sectors and the first mine sector travel at SURVEY_TRAVEL_Y;
        -- from mine sector 2 onwards, at SKY_Y.
        checkFuel(jobId)
        local travelY = (surveyMode or not useSkyTravel) and SURVEY_TRAVEL_Y or SKY_Y
        if not surveyMode then useSkyTravel = true end

        -- Every sector starts in travel mode with a loader aboard; anything
        -- else and placement would fail with the loader already half-committed.
        local tOk, tReason = equipment.validate("travel")
        if not tOk then
            print("[MINER] Equipment check failed: " .. tostring(tReason))
            base.sendProgress("equipment_invalid: " .. tostring(tReason))
            soloReturn()
            base.sendFailed("equipment_invalid: " .. tostring(tReason), false)
            _jobId = nil
            return
        end

        -- Fly lateral-then-vertical when descending so the long horizontal leg
        -- happens at the altitude we arrived at.
        local standX, standZ = sx + STAND_OFFSET, sz + STAND_OFFSET
        local curPos = base.getPos()
        -- A recall that arrives mid-flight stops the flight at the next block
        -- (base.setMoveAbort). Cleared before anything else moves the turtle:
        -- the trip home below must never be abandoned the same way.
        base.setMoveAbort(base.isRecalled)
        if curPos.y > travelY then
            base.move.to(standX, curPos.y, standZ)
        end
        -- The result MUST be checked. placeLoader records the loader from the
        -- turtle's ACTUAL position, while `stand` below used to record the
        -- intended one -- so a move that ran out of retries (another miner in
        -- the way, most often) left the two describing different squares. The
        -- loader went down wherever the turtle really was, retrieval flew to
        -- where it meant to be, and the block ahead failed the record check
        -- with loader_position_mismatch. That is a non-recoverable failure, so
        -- the miner went home and left its loader standing -- which then
        -- blocked it from taking any further job via the loader_outstanding
        -- guard. Two miners were lost that way in one run.
        local mOk, mErr = base.move.to(standX, travelY, standZ)
        base.setMoveAbort(nil)
        if base.isRecalled() then
            base.sendProgress("recalled in flight -- turning back before the sector")
            recallReturn()
            return
        end
        if not mOk then
            print("[MINER] Cannot reach the placement square: " .. tostring(mErr))
            base.sendProgress("sector_setup_failed: approach_failed: " .. tostring(mErr))
            soloReturn()
            base.sendFailed("sector_setup_failed: approach_failed: " .. tostring(mErr), true)
            _jobId = nil
            return
        end
        base.move.face(PLACE_FACING)

        -- Hand chunk duty to the placed loader before giving up our own. The
        -- fence must end up on the LOADER's chunk, which is the sector's anchor
        -- chunk: placing one chunk off would leave the sector's far edge
        -- unloaded.
        local acx, acz = geofence.chunkOf(sx, sz)
        -- Taken from where the turtle ACTUALLY is, never from where it was told
        -- to go. placeLoader records the loader relative to base.getPos() too,
        -- so both now describe the same square by construction and cannot drift
        -- apart even if the move above ever succeeds only partially.
        local standPos = base.getPos()
        stand = { x = standPos.x, y = standPos.y, z = standPos.z,
                  facing = base.getFacing() }
        _beaconLost     = false
        _lastBeaconPoll = os.epoch("utc") / 1000

        -- THE POINT OF NO RETURN, and the second place the 09-22 recall was
        -- ignored. A recall that arrives during the flight lands here: putting
        -- the loader down commits this turtle to a sector the server no longer
        -- has a job for, and leaves a chunk loader standing that nobody expects.
        if base.isRecalled() then
            base.sendProgress("recalled on arrival — not placing the loader")
            recallReturn()
            return
        end

        local placed, placeErr =
            mine_flow.placeLoader(FENCE_CHUNK_RADIUS, { cx = acx, cz = acz })
        if not placed then
            print("[MINER] Cannot start sector: " .. tostring(placeErr))
            base.sendProgress("sector_setup_failed: " .. tostring(placeErr))
            -- soloReturn takes the loader back with us if it did go down before
            -- the failure (loader_state is the authority, not the fence).
            soloReturn()
            base.sendFailed("sector_setup_failed: " .. tostring(placeErr), true)
            _jobId = nil
            return
        end

        -- WRITE DOWN WHAT WE ARE HERE TO DO, now the loader is standing.
        --
        -- A reboot mid-sector loses the order with the job coroutine, and the
        -- server will not re-send it: on re-registration it withholds the
        -- sector whenever the turtle is not awaiting one ("mid-sector, it
        -- already has its order"), which is true after a RE_REGISTER and false
        -- after a reboot. SECTOR_REQUEST cannot recover it either -- the held
        -- sector left the zone's list when it was assigned. So the order goes
        -- on disk beside the loader record, whose lifetime is exactly the same:
        -- placed while this sector is being worked, cleared on retrieval.
        --
        -- Not fatal if it fails. A miner with a standing loader and no order
        -- recorded is where every miner was before this, and boot recovery's
        -- flight home still covers it; losing the sector is worth less than
        -- losing the sector AND refusing to mine it.
        local orderOk, orderWhy = loader_state.setOrder({
            jobId = jobId, sx = sx, sz = sz, surveyMode = surveyMode })
        if not orderOk then
            print("[MINER] WARNING: could not record the sector order: "
                .. tostring(orderWhy) .. " — a reboot here would fly home")
        end

        -- Scan every depth level; only mine if not in survey mode.
        -- seenOres deduplicates across depth levels: scan spheres overlap
        -- (Y=16 covers Y 0-32, Y=8 covers Y -8 to 24 — 24-block overlap),
        -- so the same ore block appears in multiple raw scan results.
        local count       = 0
        local sectorFound = {}   -- {[name]=count} from geo scan (deduplicated)
        local sectorMined = {}   -- {[name]=count} actually mined (0 during survey)
        -- WHAT THIS SURVEY COULD NOT SEE, totalled across the sector's levels.
        -- The ore-index card's condition 6: "Each sector should carry the count
        -- dropped as unreachable (below floor, outside lease) alongside the
        -- usable count. A survey that cannot report its own blind spots is the
        -- failure mode this project keeps hitting -- a number whose pass state
        -- and no-data state look identical." Both numbers already exist per
        -- level and were printed and thrown away.
        local sectorBelowFloor  = 0
        local sectorOutsideLease = 0
        -- TIER 1 CENSUS for the whole sector: name -> block count, each block
        -- counted once because the levels own disjoint slices of Y.
        local sectorCensus = {}
        -- TIER 2: watchlisted block positions for the whole sector, packed and
        -- sent once at the end rather than per level.
        local sectorWatched = {}
        -- WHICH Y THE CENSUS ACTUALLY COVERS, which is not always the whole
        -- column. A resumed sector skips the levels it already finished, so its
        -- census describes a SLICE while SCAN_LEVELS still describes the lot.
        -- Reporting the nominal band there would under-report every count and
        -- say nothing about it -- the exact failure the "absent, never zero"
        -- rule exists to prevent, except worse, because a short count looks
        -- like a fact rather than a gap.
        -- Which LEVELS produced one; the band itself is derived from this by
        -- mine_flow.coveredBand, where it can be unit-tested.
        local censusRan   = {}
        local seenOres    = {}   -- "x,y,z" → true; prevents double-counting
        local abort       = nil  -- non-nil once the sector must be abandoned
        -- RESUME AT THE LEVEL WE REACHED, not at the first one. Redoing the
        -- finished levels is most of what a resume still costs: measured 10
        -- minutes from boot to mining again against the card's bar of 5, and
        -- only 2 of those minutes were the loader. A level already finished
        -- holds no ore for us -- it has been dug -- so redoing it is pure
        -- travel and re-scanning.
        --
        -- Built as a LIST rather than a guard inside the loop: the body is
        -- three hundred lines and wrapping it in an `if` would re-indent all of
        -- it, which is the kind of diff that hides a real change inside a
        -- whitespace storm.
        local todo = {}
        for i, sy in ipairs(SCAN_LEVELS) do
            if i >= (_resumeLevel or 1) then todo[#todo + 1] = { i = i, sy = sy } end
        end
        _resumeLevel = nil
        for _, lv in ipairs(todo) do
            local i, sy = lv.i, lv.sy
            if not loaderStillAlive() then
                handleBeaconLoss()
                abort = "loader_beacon_lost"
                break
            end
            if autonomousReturnDue() then
                abort = "server_unreachable_autonomous_return"
                break
            end
            checkFuel(jobId)
            base.move.to(sx, sy, sz)
            -- Arm the lease HERE, not in placeLoader.
            --
            -- The loader goes down from travel altitude (175 or 200) and the
            -- ceiling is 160, so arming at placement would fail every direction
            -- at once and strand the miner on the placement square with its
            -- loader already deployed. By this point we have descended to a
            -- scan level, which is far below the ceiling.
            --
            -- Called every level rather than once: armLease is idempotent, and
            -- a single call site that always runs beats one that has to be
            -- reasoned about. It refuses on its own if we are somehow high.
            if lease then
                local armed, why = mine_flow.armLease(lease)
                if not armed and why ~= "already_armed" then
                    base.sendProgress("lease_not_armed: " .. tostring(why))
                end
            end

            -- An orphan loader standing in our leased sector (§4.2). Reported,
            -- never collected: recovery is a different job from mining, and a
            -- miner already carrying its own loader cannot tell two of them
            -- apart while loaders are unlabelled. The dig guard means movement
            -- refuses to dig it anyway, so "work around it" needs no code --
            -- only somebody being told it is there, which is the part that has
            -- been missing every time this has happened.
            if not orphanSaid then
                local orphan = mine_flow.orphanLoaderInLease()
                if orphan then
                    orphanSaid = true
                    local at = string.format("orphan_loader at %d,%d,%d",
                        orphan.x, orphan.y, orphan.z)
                    print("[MINER] " .. at .. " — working around it")
                    base.sendProgress(at)
                end
            end
            base.setStatus(proto.STATUS.WORKING, jobId)
            base.sendProgress(string.format("%sScanning %d,%d depth %d/%d (Y=%d)",
                modeTag, sx, sz, i, #SCAN_LEVELS, sy))
            reportPhase(proto.PHASE.SCANNING, string.format("%d,%d Y=%d", sx, sz, sy))
            -- The level goes on disk as it STARTS, not as it finishes: a reboot
            -- part-way through a level must redo that level, not skip it. An
            -- already-dug level simply scans empty, which is cheap; a skipped
            -- one leaves ore behind, which is the fault this whole card is
            -- about. Best-effort -- a failed write only costs a re-scan.
            pcall(loader_state.setOrder, { jobId = jobId, sx = sx, sz = sz,
                                           surveyMode = surveyMode, level = i })
            local rawOres, scanFail, outsideLease, levelCensus, levelWatched = scanSector(i)
            sectorOutsideLease = sectorOutsideLease + (outsideLease or 0)
            for name, n in pairs(levelCensus or {}) do
                sectorCensus[name] = (sectorCensus[name] or 0) + n
            end
            for _, w in ipairs(levelWatched or {}) do
                sectorWatched[#sectorWatched + 1] = w
            end
            -- RECORD THAT THIS LEVEL RAN. levelCensus is nil on every scan
            -- refusal, so a level that did not happen cannot enter the set --
            -- which is what keeps the reported band honest after a resume.
            if levelCensus then censusRan[i] = true end
            -- A LEVEL THAT DID NOT HAPPEN IS NOT A LEVEL WITH NO ORE. scanSector
            -- used to hand back a bare empty list from seven different refusals,
            -- so the loop counted the level as scanned, the sector was reported
            -- done with 0 ore, and the server never re-queued it -- job_0058,
            -- where node_138 reported (1888,-2912) done with 0 ore and node_139
            -- had found 81 there. The refusal to dig a turtle is right; this is
            -- the accounting that followed it.
            --
            -- Retried first, because the usual cause is a turtle crossing the
            -- scan square on its way somewhere and the sector is still perfectly
            -- workable ten seconds later. Only a refusal that outlasts the
            -- retries abandons the sector -- through `abort`, the same path
            -- loader_beacon_lost already takes: go home, report the job failed
            -- but recoverable, and let the server re-dispatch the sector to
            -- somebody. That is the whole fix: the sector must not come back
            -- marked finished.
            -- THE FLOOR ENDS THE DESCENT, before any retry: retrying a level
            -- that is below the bedrock cannot ever succeed, and three retries
            -- of five seconds each per sector is pure delay. The sector then
            -- finishes with the levels it managed, and the covered band it
            -- reports narrows to match (1.9.167), so nothing downstream is told
            -- the column was surveyed when it was not.
            if scanFail == "world_floor" then
                print(string.format("[MINER] Sector %d,%d bottoms out above Y=%d "
                    .. "— finishing with the %d level(s) that ran", sx, sz, sy, i - 1))
                break
            end
            if scanFail then
                for try = 1, SCAN_RETRIES do
                    print(string.format(
                        "[SCAN] Level Y=%d did not run (%s) — retry %d of %d in %ds",
                        sy, scanFail, try, SCAN_RETRIES, SCAN_RETRY_WAIT))
                    sleep(SCAN_RETRY_WAIT)
                    rawOres, scanFail, outsideLease, levelCensus, levelWatched = scanSector(i)
                    if not scanFail then
                        print(string.format("[SCAN] Level Y=%d ran on retry %d", sy, try))
                        break
                    end
                end
            end
            if scanFail then
                abort = string.format("scan_level_incomplete: %s at Y=%d after %d retries",
                    scanFail, sy, SCAN_RETRIES)
                break
            end
            -- Deduplicate: only keep ore blocks not seen at a previous depth level.
            --
            -- AND DO NOT REPORT ORE WE ARE FORBIDDEN TO DIG. The scanner sees
            -- further than the miner is allowed to go: radius 16 from the
            -- deepest level (Y=-52) reaches Y=-68, while MIN_ORE_Y is -58. Only
            -- that level crosses the floor; the other three cannot.
            --
            -- sectorFound travels to the server as SECTOR_DONE.foundOres, and it
            -- used to be built BEFORE the floor was applied -- so the server was
            -- told about ore the miner would then silently drop. It saw "ore
            -- remains" on the rescan, re-queued the sector, the miner dropped
            -- the same ore again and reported 0 mined, and that loop only ended
            -- at "re-mine exhausted". W6 measured 12 wasted sectors and ~35
            -- miner-minutes on node_139 alone (2026-09-10); on 2026-09-11 jobs
            -- 0043/0044 found 454 ores across 20 types and mined 0 of every one.
            --
            -- Counted and printed, never silently dropped: a sector whose deep
            -- ore is unreachable should say so, or the next person reads
            -- "found 0" and concludes the ground was empty.
            local fresh = {}
            for _, o in ipairs(rawOres) do
                local key = o.x .. "," .. o.y .. "," .. o.z
                if not seenOres[key] then
                    seenOres[key] = true
                    fresh[#fresh + 1] = o
                end
            end
            -- The split lives in mine_flow so it can be tested; ore_turtle
            -- cannot be loaded headlessly.
            local ores, belowFloor = mine_flow.dropBelowFloor(fresh, MIN_ORE_Y)
            sectorBelowFloor = sectorBelowFloor + belowFloor
            -- CONDITION 3 OF THE ORE-INDEX CARD, said in the log rather than
            -- left to be inferred. Adjacent scan levels overlap by 24 blocks,
            -- so the same ore is seen two or three times and the per-level
            -- lines above overcount by roughly 3-4x. The TRANSMITTED count has
            -- always been right -- seenOres dedups by exact position, which is
            -- what `fresh` is -- but anything built by reading the log would be
            -- wrong, and the card warns about exactly that. So the running
            -- sector total is printed beside the level's own number.
            local sectorNew = 0
            for _, n in pairs(sectorFound) do sectorNew = sectorNew + n end
            print(string.format(
                "[SCAN] %d new ore at this level after dedup; %d for the sector "
                .. "so far (the per-level numbers above overlap, this one does not)",
                #ores, sectorNew + #ores))
            local scanFound = {}
            for _, o in ipairs(ores) do
                scanFound[o.name]   = (scanFound[o.name]   or 0) + 1
                sectorFound[o.name] = (sectorFound[o.name] or 0) + 1
            end
            if belowFloor > 0 then
                print(string.format(
                    "[SCAN] %d ore below the Y=%d dig floor at scan level Y=%d "
                    .. "— not reported as found, so the server cannot re-queue "
                    .. "this sector for ore nobody may dig",
                    belowFloor, MIN_ORE_Y, sy))
            end
            -- Report scan results immediately so the dashboard updates in real time.
            if next(scanFound) then
                base.sendToServer(proto.MSG.SECTOR_SCAN,
                    proto.payloadSectorScan(jobId, sx, sz, sy, scanFound))
            end
            -- During survey: report ores found but do not mine them
            if #ores > 0 and not surveyMode then
                base.sendProgress(string.format("Mining %d ores at Y=%d", #ores, sy))
                reportPhase(proto.PHASE.MINING, string.format("%d ores at Y=%d", #ores, sy))
                local c, byType, mineAbort = mineOreList(ores, jobId, sx, sz, sy,
                    #ores + belowFloor, belowFloor)
                count = count + c
                for name, n in pairs(byType) do
                    sectorMined[name] = (sectorMined[name] or 0) + n
                end
                if mineAbort then abort = mineAbort; break end
            end
            if base.isRecalled() then break end
        end

        if count > 0 or inventoryFull() then dumpOres() end
        totalOre = totalOre + count

        -- Either the loader stopped proving it was alive (chunk loading is
        -- already back on our own upgrade via handleBeaconLoss) or the server
        -- has been unreachable too long to keep waiting. Both end the same way:
        -- take the loader home and let the server re-dispatch.
        if abort then
            base.sendProgress("sector abandoned: " .. abort)
            -- The trip home must not be held by tryMove's serverDown wait, and
            -- on the beacon-loss path our modem is off until the retrieval
            -- swap-out, so the hold would otherwise engage and never release.
            base.setAutonomousReturn(true)
            soloReturn()
            base.setAutonomousReturn(false)
            base.sendFailed(abort, true)
            _jobId = nil
            return
        end

        if base.isRecalled() then
            recallReturn()
            return
        end

        -- Take the loader back BEFORE reporting the sector done: the next
        -- SECTOR_ASSIGN arrives immediately and travel must start in travel
        -- mode with the loader aboard.
        local got, retErr = retrievePlacedLoader(stand)
        if not got then
            print("[MINER] Cannot retrieve loader: " .. tostring(retErr))
            base.sendProgress("loader_retrieve_failed: " .. tostring(retErr))
            -- Do not keep mining. soloReturn restores our own chunk loading,
            -- releases the fence, and retries the retrieval once on the way
            -- out (loader_state still records it as standing).
            soloReturn()
            base.sendFailed("loader_retrieve_failed: " .. tostring(retErr), false)
            _jobId = nil
            return
        end
        stand = nil

        -- SAY WHAT THE SURVEY COVERS, in the log, before sending it.
        --
        -- Every other field of this payload was unreadable by anyone until the
        -- server stores it, which is a separate card on someone else's file. So
        -- the one claim this turtle makes about its own survey -- the Y it
        -- covered and how many of its levels it got through -- had no observer
        -- at all: not the simulator, which only sees prints, and not the live
        -- watcher, which only reads /logs. A field whose correctness nothing can
        -- check is indistinguishable from a field that is wrong.
        local censusLo, censusHi, censusLevels =
            mine_flow.coveredBand(censusRan, SCAN_LEVELS, SCAN_RADIUS)
        censusLevels = censusLevels or 0
        if censusLevels > 0 then
            print(string.format(
                "[SCAN] Sector %d,%d survey: Y %d..%d from %d of %d levels, "
                .. "%d distinct kinds%s", sx, sz, censusLo, censusHi,
                censusLevels, #SCAN_LEVELS,
                (function()
                    local k = 0; for _ in pairs(sectorCensus) do k = k + 1 end
                    return k
                end)(),
                censusLevels < #SCAN_LEVELS
                    and " -- PARTIAL, this sector resumed part-way" or ""))
        else
            print(string.format("[SCAN] Sector %d,%d survey: none -- no level "
                .. "was censused, so no census is sent", sx, sz))
        end

        -- Report done; server immediately replies with next SECTOR_ASSIGN or MINE_COMPLETE
        base.sendToServer(proto.MSG.SECTOR_DONE,
            proto.payloadSectorDone(jobId, sx, sz, count, sectorFound, sectorMined,
                { belowFloor = sectorBelowFloor, outsideLease = sectorOutsideLease,
                  floorY = MIN_ORE_Y },
                -- THE BAND THE CENSUS ACTUALLY COVERS, not the nominal column.
                -- They are the same whenever the sector ran all its levels, and
                -- they differ exactly when it resumed part-way -- which is the
                -- case a consumer must not be lied to about. Nil when no level
                -- was censused, because "absent" is the only honest answer there.
                censusLevels > 0 and { minY = censusLo, maxY = censusHi,
                                       levels = censusLevels,
                                       ofLevels = #SCAN_LEVELS } or nil,
                { at = os.epoch("utc"), surveyOnly = surveyMode == true,
                  countsAre = "blocks" },
                censusLevels > 0 and sectorCensus or nil,
                (function()
                    -- Packed against the floor of the band we actually covered,
                    -- so a reader needs nothing this payload does not carry.
                    if censusLevels == 0 then return nil end
                    local lo = censusLo
                    local packed, kept, over =
                        mine_flow.packCoords(sectorWatched, sx, sz, lo, WATCH_CAP)
                    -- NOT nil on kept == 0. A sector with no iron in it has been
                    -- indexed and found none, which is a fact worth having: the
                    -- server can skip re-surveying it. Returning nil there said
                    -- "I did not look", and the difference is a wasted flight.
                    if over > 0 then
                        print(string.format(
                            "[SCAN] Watchlist cap reached: %d coordinates kept, "
                            .. "%d refused -- a survey that drops coordinates "
                            .. "silently is worse than one that says so",
                            kept, over))
                    end
                    return { packed = packed, kept = kept, refused = over,
                             bytesPerBlock = 3, originX = sx - 16, originZ = sz - 16,
                             originY = lo }
                end)()))

        msg = waitSectorResponse(jobId)
        if not msg then
            if base.isRecalled() then
                recallReturn()
            elseif serverDownTooLong() then
                -- waitMsg gave up on the freeze rather than waiting out the
                -- outage; go home unaided instead of reporting a timeout that
                -- would never reach the server anyway.
                print("[MINER] Server unreachable 5min — autonomous return")
                base.setAutonomousReturn(true)
                recallReturn("server_unreachable_autonomous_return", true)
                base.setAutonomousReturn(false)
            else
                recallReturn("sector_request_timeout", true)
            end
            return
        end
    end

    -- ── Return home ──────────────────────────────────────────────────────────
    base.sendProgress(string.format("All sectors done — %d ore mined. Returning.", totalOre))
    soloReturn()
    base.sendComplete({ oreCount = totalOre })
    _jobId = nil
end

initProtectedSlots()

-- THE MINER'S OWN FITNESS CHECK (ruled 2026-10-01), reported while it is idle at
-- its dock. Exactly the checks that refuse a job at departure -- preflightSlots,
-- and a loader recorded as still standing in the world -- so a miner that cannot
-- work is benched BEFORE it is offered work, and released as soon as someone
-- fixes it. node_118 lost its ore chest in the outage of 2026-09-30 and was
-- offered three jobs it could only refuse.
--
-- clearStaleLoaderRecord first, so a loader handed back is noticed without a
-- reboot -- but at most once a minute: on one rare path it sends a progress
-- message every call, and this runs on every idle heartbeat.
base.setHardwareCheck((function()
    local lastClear = -math.huge
    return function()
        local ok, why = preflightSlots()
        if not ok then return why end
        if os.clock() - lastClear >= 60 then
            lastClear = os.clock()
            clearStaleLoaderRecord()
        end
        if loader_state.hasPlaced() then
            local s = loader_state.get()
            return string.format("loader_outstanding at %d,%d,%d", s.x, s.y, s.z)
        end
        return "ok"
    end
end)())

-- Wait for the GPS constellation before doing ANYTHING that moves.
--
-- turtle_base's initPosition falls back to "Tracking from (0,0,0)" when
-- gps.locate() returns nothing, and then lets the turtle navigate anyway. Every
-- movement after that is computed in a false frame: flying home means flying the
-- delta from the ORIGIN to the arrivals hole, from wherever the turtle actually
-- is.
--
-- That is not theoretical. After a server shutdown on 2026-08-21, two of four
-- miners ended up 1,200 and 1,900 blocks from the depot, at FLOOR_Y, reporting
-- DOCKED, with their loaders abandoned untouched at the recorded positions. The
-- axis-by-axis distances match an origin-frame flight almost exactly. A
-- 1,900-block error cannot accumulate a block at a time -- it is a frame error,
-- not drift.
--
-- The cause is timing, so the fix is to wait rather than to invent a position:
-- on a server restart everything boots at once and a turtle can query GPS before
-- the host computers are up and triangulating. Retrying for a couple of minutes
-- costs a stalled job; flying blind costs a lost turtle, an abandoned loader and
-- a permanently force-loaded chunk.
local GPS_WAIT_ATTEMPTS = 6
local GPS_RETRY_SECONDS = 20
local _haveGpsFix = false
for attempt = 1, GPS_WAIT_ATTEMPTS do
    if base.gpsSync() then
        _haveGpsFix = true
        break
    end
    print(string.format(
        "[MINER] No GPS fix (attempt %d/%d) — GPS hosts may still be booting. Retrying in %ds.",
        attempt, GPS_WAIT_ATTEMPTS, GPS_RETRY_SECONDS))
    if attempt < GPS_WAIT_ATTEMPTS then sleep(GPS_RETRY_SECONDS) end
end

if not _haveGpsFix then
    -- STAY PUT, BUT NEVER GIVE UP.
    --
    -- Refusing to move without a fix is right and stays. What was wrong was
    -- giving up after two minutes: the loop above ran out of attempts, nothing
    -- ever retried, and recoverPlacedLoader below was skipped entirely. A field
    -- miner whose GPS came back late therefore stranded FOREVER, with its loader
    -- standing and its chunk force-loaded, long after the fix was available.
    -- Measured on master by the head engineer and by W3's
    -- sandbox/scenarios/world_restart_gps_late.lua, which fails on the old code.
    --
    -- base.waitForPositionFix is the right instrument and already existed: it
    -- retries forever, measures facing as well as position, and -- since
    -- 1.9.136 -- reports stuck_no_fix with its coordinates once a minute and
    -- flushes its log, so the server raises NEEDS HANDS. Parked and shouting is
    -- what we want; parked and silent is what killed node_184 and node_182.
    print("[MINER] NO GPS FIX after " .. (GPS_WAIT_ATTEMPTS * GPS_RETRY_SECONDS)
        .. "s — staying put and retrying until the GPS hosts are up.")
    base.sendProgress("no_gps_fix: parked, retrying until the GPS hosts are up")
    base.waitForPositionFix("boot recovery after a late GPS start")
end

-- The ledger FIRST: the ore chest is adjacent and cheap, and the loader
-- recovery below flies to the sector, so a chest left by the same reboot would
-- be abandoned for the whole trip. base.run calls recoverLedger itself, but
-- that is after this file's own recovery, which is why turtle_base exports it.
local ledOk, ledErr = pcall(base.recoverLedger)
if not ledOk then
    print("[MINER] Ledger recovery crashed: " .. tostring(ledErr))
end

-- Recover an abandoned loader before any job can be accepted.
--
-- Outside the `if` deliberately: a miner that had to wait for GPS needs this
-- MORE than one that never lost it, because the restart that took GPS away is
-- exactly the restart that left its loader standing. Skipping recovery on the
-- no-fix path is what made the stranding permanent.
local rok, rerr = pcall(recoverPlacedLoader)
if not rok then
    print("[MINER] Loader recovery crashed: " .. tostring(rerr))
end
-- Same for the geo scanner. Runs after the loader because the loader is the
-- expensive one -- a whole turtle plus a permanently force-loaded chunk -- and
-- both are pcall'd separately so a failure in either still lets the other run.
local sok, serr = pcall(recoverPlacedScanner)
if not sok then
    print("[MINER] Scanner recovery crashed: " .. tostring(serr))
end
-- REBOOTED OUTSIDE THE BASE WITH NOTHING TO RECOVER: GO HOME (2026-10-06).
-- turtle_base defers an out-of-base miner to us, and the only thing here that
-- moved it was recoverPlacedLoader -- so a miner rebooted mid-flight with its
-- loader aboard hovered where it stopped until a person fetched it (node_182
-- and node_183, after the 06:14 restart). Recall did not reach it either: it
-- sets a flag for a job runner that is not running. Measured position and
-- facing first, then the same sky route a recall would take.
local hok, herr = pcall(function()
    -- HOLDING POSITION TO RESUME IS NOT "NOTHING TO RECOVER". recoverPlacedLoader
    -- has just put the loader back in the pack and chosen to stay out, so
    -- hasPlaced() is false here and this block -- which exists for a miner
    -- rebooted mid-FLIGHT with nothing to do -- would fly it home anyway and
    -- undo the whole resume. Found by the simulator: the hold was logged, the
    -- job runner's resume branch never ran, and a DOCKED line appeared.
    if _resumeOrder then
        print("[MINER] Not flying home: holding position to resume "
            .. tostring(_resumeOrder.jobId))
        return
    end
    if loader_state.hasPlaced() then return end
    -- ON THE FLOOR, not merely over the footprint (base.isHomeOnFloor). These two guards mean "I am already home,
    -- there is nothing to fly": with the old half-space check a miner stranded on the sky lane ABOVE the base
    -- answered yes to that and never flew home at all. node_183, 2026-12-01, 209,200,-2813.
    if base.isHomeOnFloor(base.getPos()) then return end
    base.waitForPositionFix("rebooted outside the base with no loader to recover")
    if base.isHomeOnFloor(base.getPos()) then return end
    print("[MINER] Rebooted outside the base with nothing to recover -- flying home")
    base.sendProgress("rebooted_outside_base: flying home")
    -- Flown as an autonomous return, like boot recovery's flight: a server down
    -- for a second reboot must not hold it mid-air waiting for permission.
    base.setAutonomousReturn(true)
    local docked, dockErr = base.returnToDockFromSky()
    base.setAutonomousReturn(false)
    -- HANDED BACK AS IDLE (2026-10-08). node_181, 183 and 184 took this path
    -- after the double reboot, docked at 23:14 and sat RETURNING: the status
    -- returnToDockFromSky sets, with nothing here setting it back and no DOCKED
    -- sent, so the server never offered them work -- the deadlock that
    -- recoverPlacedLoader's own tail fixed in 1.9.22. Ends the same way, and
    -- likewise never claims a dock it did not reach.
    if docked == false then
        print("[MINER] Flying home after an out-of-base reboot did NOT reach the dock: "
            .. tostring(dockErr))
        base.sendProgress("dock_not_reached: " .. tostring(dockErr))
        return
    end
    tidyAtDock()
    base.setStatus(proto.STATUS.IDLE)
    reportPhase(proto.PHASE.DOCKED)
end)
if not hok then
    print("[MINER] Going home after an out-of-base reboot crashed: " .. tostring(herr))
end
-- IF THE JOB NEVER COMES BACK, COME HOME. The counterpart to holding position:
-- a miner that stayed out is waiting for the job the server re-sends on its
-- first heartbeat, and if that job was cancelled while it was down, nothing
-- arrives and nothing ever will. Measured in the simulator -- "Recall-all
-- cancelled 1 unfinished job(s)", then "Held re-send of job_0001 to node_11
-- dropped: no longer its job" -- and the miner stood in the field
-- indefinitely. It could not even hear the recall: boot recovery has the modem
-- swapped out for the chunk loader.
--
-- Three minutes, which is several heartbeats and well short of the 36-minute
-- round trip this card removes. Only ever fires for a turtle that chose to hold
-- position: _resumeOrder is nil for every other path, so no other behaviour
-- changes.
base.setIdleAction(function()
    if not _resumeOrder then return end
    -- Likewise: home means ON the floor. A miner holding position in the sky over the base is not home, and dropping
    -- its resume order here would have left it hovering with nothing to go back to.
    if base.isHomeOnFloor(base.getPos()) then _resumeOrder = nil; return end
    local why = base.isRecalled() and "job_recalled" or "no_job_came_back"
    print("[MINER] Held position for 3 min and no job arrived — going home: " .. why)
    base.sendProgress("reboot_recovery_home: " .. why)
    _resumeOrder = nil
    base.setAutonomousReturn(true)
    local docked, dockErr = base.returnToDockFromSky()
    base.setAutonomousReturn(false)
    if docked == false then
        print("[MINER] Hold-expiry flight home did NOT reach the dock: " .. tostring(dockErr))
        base.sendProgress("dock_not_reached: " .. tostring(dockErr))
        return
    end
    tidyAtDock()
    base.setStatus(proto.STATUS.IDLE)
    reportPhase(proto.PHASE.DOCKED)
end, 180)

local ok, err = pcall(base.run, mineJob)
if not ok then
    -- Unhandled crash. Print so it's visible on the terminal, then reboot
    -- so the turtle re-registers with the server and can be re-dispatched.
    -- The 20s pause keeps the error readable before the screen clears.
    print("[MINER] Fatal crash: " .. tostring(err))
    print("[MINER] Rebooting in 20s...")
    -- SHIP IT BEFORE REBOOTING. print is logship's, so both lines above are
    -- queued on disk, and the control loop that would have flushed them died
    -- with base.run -- so the single most valuable line a miner ever writes was
    -- the one least likely to reach the log. os.reboot() below then clears the
    -- screen, and the only copy was the queue. pcall'd because a flush that
    -- raises must not cost the reboot: a miner left sitting at a shell is worse
    -- than a crash nobody read.
    pcall(base.flushLogs)
    sleep(20)
end
os.reboot()
