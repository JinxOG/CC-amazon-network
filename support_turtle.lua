-- support_turtle.lua
-- Chunk-loader support turtle for DELIVER job pairs only.
-- Waits for the delivery turtle to reach the dispatch hole, then follows the
-- same underground route to keep the delivery turtle chunk-loaded.
-- Mining is solo since v1.9.0 (the miner carries its own chunk loader), so
-- this turtle no longer has a mining-support mode.

local base  = require("turtle_base")
local proto = require("protocol")


-- The two types the pre-departure wait accepts. Named so base.receive can leave
-- everything else queued instead of returning it here to be discarded.
local WAIT_FOR_HOLE = {
    [proto.MSG.HOLE_READY] = true,
    [proto.MSG.JOB_ABORT]  = true,
    -- Its delivery is still coming, held by the ATC (2026-11-16, the one change
    -- unfrozen in this file): each one restarts the wait below.
    [proto.MSG.HOLE_PENDING] = true,
}

base.setCanDig(false)

-- ─── THE FLEET RESCUE ────────────────────────────────────────────────────────
-- The user's ruling (2026-12-01), the Head Engineer's design review. A turtle stranded by an unsaved
-- kill -- its chunk unloaded, its computer never running again -- wakes only when a chunk loader comes
-- into its chunk. This support is that loader (chunky, radius 0: its own chunk only). It follows the
-- turtle's OWN route: the same departure, the same height, the same legs (move.to: X, then Z) towards
-- the route's far end -- the last known place can be 14 blocks and a chunk stale. It holds where it
-- meets the turtle (the turtle frozen on the lane ahead of it) or where the server says it is heard
-- (RESCUE_DONE: any message from it). Then it flies home. Its one timer is the last line: no answer
-- RESCUE_HOLD_S after it reached the turtle's chunk -- the rescue failed, and a person is asked for.
local RESCUE_HOLD_S = 300

local DIR_STEP = { [0] = { 0, -1 }, [1] = { 1, 0 }, [2] = { 0, 1 }, [3] = { -1, 0 } }

-- FOLLOWING A DELIVERY, 1 block behind it, until it says it is home (RETURN_TO_DOCK) or gives up (JOB_ABORT), or
-- falls silent. The pair code itself: supportJob follows its delivery with it, and since 2026-12-02 a rescuer
-- named the partner of a delivery it woke follows that delivery home with it (the Head Engineer: "the rescuer IS
-- the new support"). Its partner is set by the caller.
local function followDelivery(partnerId)
    local ascending = false
    -- R4: when it last heard its delivery itself -- any message from it, its
    -- PAIR_ALIVE every 20 s among them. Only its delivery's word, or its silence,
    -- ends the follow; the server's online flag never does (side-e node_218).
    local PARTNER_SILENT_S = 300
    local heardAt = os.epoch("utc")

    while true do
        -- base.receive, not proto.receive. Left UNFILTERED, exactly as it was:
        -- this loop legitimately takes whatever the partner sends. The win is
        -- that control traffic is no longer eligible to be swallowed here --
        -- base.receive only ever returns job-plane messages, so a HEARTBEAT_ACK
        -- can no longer be absorbed by a following support turtle.
        -- POSITION_UPDATE is transient and never queued, so it still arrives
        -- live rather than stale. Authorised by the spec owner's scoped
        -- Invariant H exception, 2026-09-02: three call sites, no other change.
        local msg = base.receive(15)

        if base.isRecalled() then
            print("[SUPPORT] Recalled mid-follow — returning to dock")
            break
        end

        if msg and msg.from == partnerId then heardAt = os.epoch("utc") end
        heardAt = math.max(heardAt, base.partnerHeardAt())
        -- Hearing nobody at all (a radio blackout), its delivery's silence is no
        -- news: that time is nobody's silence, as at the ATC. Three supports left
        -- their deliveries in side test sim's 5-minute blackout before this.
        if os.epoch("utc") - base.heardAnyAt() > 10000 then heardAt = os.epoch("utc") end
        -- Its "come home", however it arrived (noted as it came in, R4).
        if not (msg and msg.type == proto.MSG.RETURN_TO_DOCK) and base.partnerHome() then
            msg = { type = proto.MSG.RETURN_TO_DOCK, from = partnerId, payload = {} }
        end

        if not msg then
            -- Its delivery says nothing for minutes while it waits for the
            -- warehouse: that is not news. Only a long silence from the delivery
            -- itself -- it sends PAIR_ALIVE every 20 s -- means it is gone: the
            -- last line, for a delivery that really died. Asked instead, the
            -- server answered "offline" for a delivery it had simply not heard
            -- since its own crash (T2 shakeout-side-e, 02:13:29).
            local silent = (os.epoch("utc") - heardAt) / 1000
            if silent > PARTNER_SILENT_S then
                print(string.format("Partner %s silent %ds -- taken for gone. Returning to dock.", tostring(partnerId), math.floor(silent)))
                break
            end

        elseif msg.from == partnerId then

            -- ITS POSITION HEARD WHILE HOLDING IS ITS DESCENDED (R4, 2026-11-17). A
            -- delivery broadcasts its position only while it travels underground --
            -- none while it is up delivering -- so one heard now means it is on its
            -- way again. DESCENDED is sent once: lost in a radio loss, the support
            -- held on, its delivery went home alone and out of range, and the support
            -- went home alone 300 s later (sim w3_side_atc, node_55).
            -- ITS DELIVERY AT A CHUNK'S EDGE (base.awaitSupportInChunk): up behind it by
            -- its own cells, then where it stands. It only asks while travelling, so this
            -- is also its DESCENDED, as a position heard while holding is (R4).
            if msg.type == proto.MSG.SUPPORT_WHERE then
                ascending = false
                base.followPartner(msg.payload)
                local p = base.getPos()
                base.signalPartnerDirect(proto.MSG.SUPPORT_HERE, partnerId, { x = p.x, y = p.y, z = p.z })
            end
            if msg.type == proto.MSG.POSITION_UPDATE and ascending then
                ascending = false
                print("Delivery moving again -- resuming follow (its DESCENDED did not reach me)")
            end
            if msg.type == proto.MSG.POSITION_UPDATE and not ascending then
                -- To where delivery just was (1 block behind), by its own cells (base.followPartner)
                local pl = msg.payload
                if type(pl) == "table" and (type(pl.tail) == "table" or type(pl.prev) == "table") then
                    base.followPartner(pl)
                else
                    print("[SUPPORT] Invalid POSITION_UPDATE payload, skipping move")
                end

            elseif msg.type == proto.MSG.ASCENDING then
                -- Delivery going up to deliver — hold current position. Repeated
                -- every 10 s while it holds (side-h): said once.
                if not ascending then print("Delivery ascending — holding position") end
                ascending = true
                -- At the holding line it names its slot and its path (R3): come up
                -- behind it along its own dug cells, not wherever this one lagged.
                if msg.payload and msg.payload.slot then base.walkPartnerTrail() end
                base.sendProgress("Holding while delivery delivers")

            elseif msg.type == proto.MSG.DESCENDED then
                -- Delivery back underground — resume following
                ascending = false
                print("Delivery descended — resuming follow")

            elseif msg.type == proto.MSG.RETURN_TO_DOCK then
                -- Delivery is inside building but still near arrivals hole.
                -- Wait for it to clear the area before ascending.
                print("Delivery inside — waiting for it to clear arrivals hole...")
                sleep(8)
                -- Up its delivery's own cells first (T2 shakeout-side-h, node_219: its
                -- hold notice lost, it planned its own way from 6 cells off, into rock,
                -- and retraced 158 steps). The come-home carries the path too.
                base.walkPartnerTrail()
                print("Ascending and returning to dock independently")
                break

            elseif msg.type == proto.MSG.JOB_ABORT then
                print("JOB_ABORT received mid-job — returning to dock immediately.")
                break

            end
        end
    end
end

-- BOOTED OUT OF THE BASE WITH A DELIVERY (the server's REGISTER_ACK names it; sim w3_rescue_tunnel, 2026-12-02). Going
-- home at once, it left a delivery that had rebooted too -- which holds still, alone, with no chunk loader -- or met its
-- rescuer head-on. So it waits for that delivery's word: named its partner (RESCUE_PAIR), or told it travels or delivers
-- (WITH_ME), it follows it home -- a delivery is never left alone out there; that it is gone without it (any other word),
-- it goes home. PAIR_ALIVE alone says neither. The server ends the wait if the delivery is home or this half is over
-- (RESCUE_DONE, its answer to "with:" every 20 s).
local WITH_ME = { [proto.MSG.SUPPORT_WHERE] = true, [proto.MSG.POSITION_UPDATE] = true, [proto.MSG.ASCENDING] = true,
                  [proto.MSG.DESCENDED] = true, [proto.MSG.RETURN_TO_DOCK] = true }
local ESCORT_SILENT_S = 300        -- the last line, as in followDelivery: a delivery that really died
base.bootEscort = function(e)
    local pid = e.partnerId
    base.resetRescueDone()
    base.setPartnerId(pid, e.jobId)
    print("[SUPPORT] Booted out with " .. tostring(pid) .. " -- waiting for its word")
    local heardAt, said = os.epoch("utc"), nil
    while true do
        local now = os.epoch("utc")
        if not said or now - said >= 20000 then
            said = now
            pcall(base.sendProgress, "with: " .. tostring(pid) .. " -- waiting for its word")
        end
        local m = base.receive(2)
        now = os.epoch("utc")
        local pr = base.rescuePair()
        local word = m and m.from == pid and m.type or nil
        if (pr and pr.partnerId == pid) or (word and WITH_ME[word]) then
            base.resetRescuePair()
            print("[SUPPORT] " .. tostring(pid) .. " is out here (" .. tostring(word or "alone") .. ") -- with it again")
            followDelivery(pid)
            break
        elseif word == proto.MSG.PAIR_ALIVE then
            heardAt = now
        elseif word then
            print("[SUPPORT] " .. tostring(pid) .. " goes on without me (" .. tostring(word) .. ") -- going home")
            break
        elseif base.rescueDone() then
            print("[SUPPORT] The server says " .. tostring(pid) .. " needs no support -- going home")
            break
        end
        if now - base.heardAnyAt() > 10000 then heardAt = now end      -- a radio blackout is nobody's silence
        if (now - heardAt) / 1000 > ESCORT_SILENT_S then
            print("[SUPPORT] " .. tostring(pid) .. " silent " .. ESCORT_SILENT_S .. "s -- taken for gone. Going home.")
            break
        end
    end
    base.resetRescueDone()
    base.setPartnerId(nil)
end

-- Only now: base.init takes a turtle booted in the field home, and asks base.bootEscort (above) first.
base.init(proto.ROLE.SUPPORT)
base.fuel.dockRefuel()

local function rescueJob(job)
    local p = job.params or {}
    base.resetRescueDone()
    base.resetRescuePair()
    base.setStatus(proto.STATUS.WORKING, job.id)
    local sky = p.via == "sky"
    local function done() return base.rescueDone() or base.isRecalled() end
    print(string.format("[RESCUE] for %s: by %s at y %s, towards %s,%s (last heard at %s,%s,%s)",
        table.concat(p.targets or {}, ","), tostring(p.via), tostring(p.y), tostring(p.toX), tostring(p.toZ),
        tostring(p.lastX), tostring(p.lastY), tostring(p.lastZ)))

    -- The target's departure: a sky turtle left at floor level and climbed the dispatch hole's column;
    -- a tunnel turtle went down the hole.
    local ok, err = base.depart(sky)
    if not ok then return base.sendFailed("departure_failed: " .. tostring(err), true) end
    local q = base.getPos()
    if sky and not done() then base.move.to(q.x, p.y, q.z) end

    -- Its legs, one cell at a time, looking ahead before each step: a turtle on the lane ahead is the
    -- one it came for (frozen; nothing else flies a stranded turtle's height band or its tunnel).
    local met = false
    for _, axis in ipairs({ "x", "z" }) do
        while not done() and not met do
            q = base.getPos()
            local goal = (axis == "x") and p.toX or p.toZ
            local cur = (axis == "x") and q.x or q.z
            if not goal or cur == goal then break end
            local dir = (axis == "x") and ((goal > cur) and 1 or 3) or ((goal > cur) and 2 or 0)
            base.move.face(dir)
            local okI, data = turtle.inspect()
            if okI and type(data) == "table" and tostring(data.name):find("turtle") then
                met = true
                print(string.format("[RESCUE] a turtle ahead at %d,%d,%d -- holding here", q.x + DIR_STEP[dir][1], q.y, q.z + DIR_STEP[dir][2]))
                -- Radius 0: in ITS chunk. Met across a chunk border, come alongside over it (the sky only;
                -- a tunnel is one wide, and the near side is the way home).
                local nx, nz = q.x + DIR_STEP[dir][1], q.z + DIR_STEP[dir][2]
                if sky and (math.floor(nx / 16) ~= math.floor(q.x / 16) or math.floor(nz / 16) ~= math.floor(q.z / 16)) then
                    base.move.to(q.x, q.y + 1, q.z)
                    base.move.to(nx, q.y + 1, nz)
                end
                break
            end
            local nx, nz = q.x + DIR_STEP[dir][1], q.z + DIR_STEP[dir][2]
            if not base.move.to(nx, q.y, nz) then met = true; break end
        end
        if met or done() then break end
    end

    -- HOLD, counted from here: in its chunk, or at the route's far end when it was never met.
    local holdFrom = os.epoch("utc")
    local reported = 0
    while not done() and not base.rescuePair() and os.epoch("utc") - holdFrom < RESCUE_HOLD_S * 1000 do
        local now = os.epoch("utc")
        if now - reported >= 20000 then
            reported = now
            q = base.getPos()
            base.sendProgress(string.format("rescue_hold: %ds at %d,%d,%d for %s", math.floor((now - holdFrom) / 1000),
                q.x, q.y, q.z, table.concat(p.targets or {}, ",")))
        end
        sleep(2)
    end
    -- THE RESCUER IS ITS NEW SUPPORT (the Head Engineer's ruling, 2026-12-02): a delivery it woke has no chunk loader
    -- of its own and holds still, alone, until it is given a partner; the server names this rescuer. The two come home
    -- as a pair -- the chunk gate, SUPPORT_WHERE/HERE, its come-home -- with the pair code itself (followDelivery).
    local pr = base.rescuePair()
    if pr and not base.isRecalled() then
        base.resetRescuePair()
        print(string.format("[RESCUE] paired with %s -- bringing it home as its support", tostring(pr.partnerId)))
        base.setPartnerId(pr.partnerId, job.id)
        base.setStatus(proto.STATUS.TRAVELLING, job.id)
        followDelivery(pr.partnerId)
        base.setPartnerId(nil)
        base.returnToDock()
        base.resetRescueDone()
        return base.sendComplete()
    end
    local heard = base.rescueDone()
    q = base.getPos()
    if heard then
        print("[RESCUE] heard again -- going home")
    else
        print(string.format("[RESCUE] no answer in %ds at %d,%d,%d -- going home; a person is asked for", RESCUE_HOLD_S, q.x, q.y, q.z))
    end
    if sky then base.returnToDockFromSky() else base.returnToDock() end
    base.resetRescueDone()
    if heard then return base.sendComplete() end
    return base.sendFailed(string.format("rescue_failed: no answer in %ds at %d,%d,%d", RESCUE_HOLD_S, q.x, q.y, q.z), false)
end

local function supportJob(job)
    if job.type == proto.JOB.RESCUE then return rescueJob(job) end
    local params      = job.params
    local partnerId   = params.partnerId
    local masterJobId = params.masterJobId
    -- dest is passed from the dispatcher for informational use; navigation is
    -- handled by following the delivery turtle's POSITION_UPDATE broadcasts.

    base.setPartnerId(partnerId, masterJobId)
    base.setStatus(proto.STATUS.WORKING, job.id)

    -- Mining no longer uses a support turtle: since v1.9.0 the miner carries its
    -- own chunk loader and places it at each sector. A SUPPORT_FOLLOW job with
    -- fuelManage set means a stale job survived the upgrade — fail it rather
    -- than fly out to shadow a miner that is not expecting a partner.
    if params.fuelManage then
        print("[SUPPORT] Stale mining-support job — mining is solo since v1.9.0")
        return base.sendFailed("mining_support_deprecated", false)
    end

    -- ── Step 0 (R2): ask for the way out with the delivery, from this dock ───
    -- The ATC lets the pair in as one unit; until then both wait on their docks.
    local booked, why = base.prebookDeparture()
    if not booked then
        print("[SUPPORT] Not let out with my delivery (" .. tostring(why) .. ") -- staying docked")
        if why == "recalled" then return base.sendFailed("recalled", false) end
        return base.sendFailed("departure_failed: " .. tostring(why), true)
    end

    -- ── Step 1: Wait for HOLE_READY from delivery turtle ─────────────────────
    -- Delivery sends this when it reaches the dispatch hole entrance

    base.sendProgress("Waiting for HOLE_READY from " .. partnerId)
    print("Waiting for hole signal from " .. partnerId .. "...")

    local signalReceived = false
    local aborted        = false
    -- Normal flow: 3 min. If rebooted mid-job (outside building), give delivery
    -- 10 min to restart, re-register, and reach the hole before giving up.
    local holeTimeout = base.isInsideBuilding(base.getPos()) and 180 or 600
    local deadline = os.epoch("utc") / 1000 + holeTimeout
    while os.epoch("utc") / 1000 < deadline do
        if base.isServerDown() then
            -- Frozen while the server is unreachable -- and still listening: a sleep(2) here
            -- ate the one HOLE_READY its delivery sent, admitted with the server down, while
            -- the control loop slept between registration retries; its 180 s ran out with its
            -- delivery at the hole (sim w3_admitted_server_down).
            deadline = os.epoch("utc") / 1000 + holeTimeout
        end
        -- base.receive, not proto.receive: proto.receive returned the first
        -- message of ANY type and the type tests below discarded the rest --
        -- the same loss that caused the registration storm, and here it means a
        -- HOLE_READY that arrives a moment early is gone. Naming the two types
        -- this wait accepts leaves everything else queued for its own reader.
        -- Authorised by the spec owner's scoped Invariant H exception,
        -- 2026-09-02: three call sites, no other change.
        local msg = base.receive(5, WAIT_FOR_HOLE)
        if base.isRecalled() then
            print("[SUPPORT] Recalled while waiting — aborting")
            return base.sendFailed("recalled", false)
        end
        if msg and msg.from == partnerId then
            if msg.type == proto.MSG.HOLE_READY then
                print("HOLE_READY received — heading to dispatch hole!")
                signalReceived = true
                break
            elseif msg.type == proto.MSG.JOB_ABORT then
                print("JOB_ABORT received — delivery failed. Returning to dock.")
                aborted = true
                break
            elseif msg.type == proto.MSG.HOLE_PENDING then
                -- Still coming: give it the full wait again from now.
                deadline = os.epoch("utc") / 1000 + holeTimeout
            end
        end
    end

    if aborted then
        base.returnToDock()
        return base.sendFailed("partner_aborted_pre_hole", false)
    end

    if not signalReceived then
        -- Delivery partner never reached the hole (crashed, stuck, or wrong partner).
        -- Do NOT descend — that causes pile-ups with other pairs at the hole.
        -- Return to dock and fail the job so the server can re-queue it.
        print("No HOLE_READY signal after 180s — delivery partner timed out. Returning to dock.")
        base.returnToDock()
        return base.sendFailed("no_hole_ready_from_delivery", true)
    end

    -- ── Step 2: Depart depot via dispatch hole ────────────────────────────────
    -- base.depart() handles: navigate to staging → send SUPPORT_STAGED → descend

    -- Pre-flight fuel check
    base.fuel.dockRefuel()
    if base.fuel.isCritical() then
        print("[SUPPORT] Insufficient fuel to begin job — aborting")
        return base.sendFailed("insufficient_fuel", false)
    end

    local ok, err = base.depart()
    if not ok then
        return base.sendFailed("departure_failed: " .. (err or "?"), true)
    end

    -- ── Step 3+4: Follow delivery in real-time ───────────────────────────────
    -- Delivery broadcasts its previous position after every move on CH_LOCAL.
    -- Support moves to that position = always 1 block behind delivery.
    -- When delivery sends ASCENDING, support holds still (clear of descent path).
    -- When delivery sends DESCENDED, support resumes following.

    base.setStatus(proto.STATUS.TRAVELLING, job.id)
    base.sendProgress("Following " .. partnerId)
    print("Following " .. partnerId .. " (1 block behind)")

    followDelivery(partnerId)

    -- ── Step 5: Return to dock ────────────────────────────────────────────────

    base.returnToDock()
    base.sendComplete()
end

local ok, err = pcall(base.run, supportJob)
if not ok then
    print("[SUPPORT] Fatal crash: " .. tostring(err))
    print("[SUPPORT] Rebooting in 20s...")
    pcall(base.flushLogs)
    sleep(20)
end
os.reboot()
