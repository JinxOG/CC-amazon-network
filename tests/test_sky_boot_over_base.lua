-- A TURTLE THAT BOOTS IN THE SKY OVER THE BASE (measured 2026-12-01, w1-flight-restart-b).
--
-- node_183 was stranded mid-flight at 209,200,-2813 by a server restart. Its boot recovery was faultless right up to
-- the moment it had to move: GPS fix, facing measured, "Journal: agrees with GPS", its old dock remembered, and
-- re-registered in 3.2 s. Then:
--
--     Not at dock (167,-2806) - homing from (209,-2813)...
--     Homing to dock from 209,200,-2813...
--     Return home failed at 209,88,-2813: internal return failed: stuck down: blocked (down)
--     Ready. Fuel:97929/100000  Pos:209,88,-2813  Dock:bay 2 row A
--
-- then the server dispatched it and job_0206 failed after three departure retries.
--
-- THE ROOT CAUSE is that `base.isInsideBuilding` is a HALF-SPACE: `pos.y >= CFG.FLOOR_Y` with no ceiling, so a turtle
-- 133 blocks above the depot is "inside the building" and gets sent down the INTERNAL TAXIWAY, whose own comment says
-- it "only runs when inside the building at floor level". Six places in turtle_base already pair the predicate with
-- `y == CFG.FLOOR_Y` for exactly this reason; the sites that decide how to get home do not.
--
-- Probed on that run's own saved world: the base has a solid roof at y 86-87 across its footprint, open above and open
-- just off it. So "descend straight down" lands on the roof and stops. There is nothing to dig here -- it is the
-- user's base -- and the fleet already has the right route: the sky holding line and the arrivals hole under the ATC,
-- which is what a field reboot outside the footprint uses.
--
-- The spec owner's two rules, and the user's rule behind them ("fix the turtle logic itself; a jam only a timer clears
-- is a FAILURE"):
--   (a) a turtle that boots in the sky goes home the way a returning turtle does, and never plunges into anything it
--       has not checked is open;
--   (b) a turtle not on its own dock never reports Ready for dispatch -- "Ready" means home. Otherwise it keeps
--       working its way home, and if it genuinely cannot, it asks for hands AND NAMES THE PLACE.
--
-- These tests are written against the fault, so every one of them fails on the code that produced the log above.
local stub = require("tests.stub_cc")

sleep = function() end
os.epoch = os.epoch or function() return os.time() * 1000 end

local FLOOR_Y = 67
local SKY_Y   = 200
-- Inside the footprint (x 143..228, z -2817..-2782), which is what makes the half-space bite.
local OVER_BASE = { x = 209, z = -2813 }

-- The dock this test's node id gets, without booting a turtle to find out (assignDock is deterministic).
local function dockOf(role)
    stub.install({})
    package.loaded["waypoints"] = nil
    local proto = require("protocol")
    return require("waypoints").assignDock(role or proto.ROLE.MINER, "node_sky_test")
end

-- A turtle booted at `pos`, with every route-home entry point replaced by a spy, so a test can see WHICH way home it
-- chose without needing a world it can actually fly through.
local function bootAt(pos, role)
    stub.install({})
    package.loaded["waypoints"] = nil
    local proto = require("protocol")
    local dock = require("waypoints").assignDock(role or proto.ROLE.MINER, "node_sky_test")
    local c = stub.install({ pos = { x = pos.x, y = pos.y, z = pos.z, facing = 2 },
                             equipped = { left = "minecraft:diamond_pickaxe" } })
    gps = { locate = function() return c.pos.x, c.pos.y, c.pos.z end }
    package.loaded["turtle_base"] = nil
    package.loaded["geofence"]    = nil
    local base = require("turtle_base")
    local sent = {}
    peripheral.find = function()
        return { transmit = function(ch, rr, body) sent[#sent + 1] = tostring(body) end,
                 open = function() end, isOpen = function() return true end, close = function() end }
    end
    base.recoverModem()
    base.setRoleForTest(role or proto.ROLE.MINER)
    base.setDockForTest(dock)
    base.setBootGuardForTest(true)
    base.gpsSync(); base.detectFacingForTest()

    local r = { base = base, c = c, sent = sent, dock = dock, took = {} }
    for _, name in ipairs({ "returnToDockInternal", "returnToDockFromSky", "returnToDock" }) do
        base[name] = function(...) r.took[#r.took + 1] = name; return true end
    end
    function r.said(text)
        for _, b in ipairs(sent) do if b:find(text, 1, true) then return true end end
        return false
    end
    function r.route() return r.took[1] end
    return r
end

return {
    -- ---- rule (a): which way home ----------------------------------------------------------------------------

    ["a miner booting in the sky OVER the base does not take the internal taxiway"] =
    function(assert_eq)
        local r = bootAt({ x = OVER_BASE.x, y = SKY_Y, z = OVER_BASE.z })
        pcall(r.base.homeAfterBoot)
        assert_eq(r.route() ~= "returnToDockInternal", true,
            "node_183 took the taxiway from y 200 and jammed on the base roof at y 88; the taxiway is only valid "
            .. "from the floor, as its own comment says")
    end,

    ["and it is treated as a field reboot, so it announces where it is"] =
    function(assert_eq)
        local r = bootAt({ x = OVER_BASE.x, y = SKY_Y, z = OVER_BASE.z })
        pcall(r.base.homeAfterBoot)
        assert_eq(r.said("209,200,-2813"), true,
            "a turtle outside the building says where it rebooted; over the footprint it said nothing at all, so "
            .. "the only record of the jam was the failed job")
    end,

    -- OVER_BASE is two blocks outside the always-loaded box (x 207): there a delivery holds for a partner instead
    -- (test_shaft_sidestep, the alone-hold tests). This one is about the route, so it boots on loaded ground.
    ["a DELIVERY booting in the sky over the base flies home by the arrivals hole"] =
    function(assert_eq)
        local proto = require("protocol")
        local r = bootAt({ x = 200, y = SKY_Y, z = OVER_BASE.z }, proto.ROLE.DELIVERY)
        assert_eq(r.base.inLoadedBase(r.base.getPos()), true, "the precondition: loaded ground")
        pcall(r.base.homeAfterBoot)
        assert_eq(r.route(), "returnToDock",
            "the fix is one safeguard for every role, not a miner-only patch")
    end,

    ["being in the sky directly above its own dock column is NOT being at its dock"] =
    function(assert_eq)
        local dock = dockOf()
        local r = bootAt({ x = dock.x, y = SKY_Y, z = dock.z })
        pcall(r.base.homeAfterBoot)
        local p = r.base.getPos()
        assert_eq(p.y, SKY_Y, "it has not moved yet; this is about the decision, not the flight")
        -- A miner's flight home is DELIBERATELY deferred to its job handler, so no route call happens here and
        -- "which route" is the wrong question. What must be true is that it was not mistaken for a docked turtle:
        -- it says where it rebooted, which only the outside-the-building branch does.
        assert_eq(r.route() ~= "returnToDockInternal", true, "and certainly not down the taxiway")
        assert_eq(r.said(string.format("%d,%d,%d", dock.x, SKY_Y, dock.z)), true,
            "atDock compared x and z only, so a turtle 133 blocks above its own dock counted as standing on it: "
            .. "it then said nothing and did nothing, and a turtle that had reported stuck_no_fix would have told "
            .. "the server it was docked from the sky, releasing the hold that was keeping it safe")
    end,

    ["a turtle on the floor inside the base, off its dock, still uses the taxiway"] =
    function(assert_eq)
        local dock = dockOf()
        local r = bootAt({ x = dock.x + 2, y = FLOOR_Y, z = dock.z })
        pcall(r.base.homeAfterBoot)
        assert_eq(r.route(), "returnToDockInternal",
            "the existing good behaviour: this is the case the taxiway is for, and it must not regress")
    end,

    ["a recall to a sky turtle over the base uses the floor-aware check (SOURCE-ONLY, weaker)"] =
    function(assert_eq)
        local f = io.open("turtle_base.lua", "r"); local src = f:read("*a"); f:close()
        -- The RECALL handler had the same half-space bug, and it made its own sky branch unreachable for the turtles
        -- it was written for: `insideBuilding` matched first for anything over the footprint, so a recalled turtle at
        -- y 200 took the internal taxiway into the roof and `_self.pos.y >= 100` could only fire outside the
        -- footprint. Source-only because driving a RECALL through the control loop is a much larger fixture; it pins
        -- the predicate, not the flight.
        local at = src:find("-- Idle turtle: navigate directly.", 1, true)
        assert_eq(at ~= nil, true, "the recall handler's idle branch is still there")
        local tail = src:sub(at, at + 1200)
        assert_eq(tail:find("base.isHomeOnFloor(_self.pos)", 1, true) ~= nil, true,
            "the recall's route choice must ask whether the turtle is ON the floor")
        assert_eq(tail:find("_self.pos.y >= 100", 1, true) ~= nil, true,
            "and its sky branch must still be there, now that it is reachable")
    end,

    ["a stuck turtle in the sky above its own dock does not tell the server it is docked"] =
    function(assert_eq)
        -- THE CASE THE HEIGHT CHECK ACTUALLY PROTECTS, found by the mutation gate: dropping `y == FLOOR_Y` from
        -- atDock left my first test green, because with the building check fixed the turtle still reached the
        -- outside-the-building branch. The damage only shows for a turtle that had reported stuck_no_fix -- the
        -- server holds such a turtle until it reports DOCKED, and "docked" from 133 blocks up releases the very
        -- hold that was keeping it off the dispatch list.
        local dock = dockOf()
        local r = bootAt({ x = dock.x, y = SKY_Y, z = dock.z })
        r.base.setSaidStuckNoFixForTest(true)
        pcall(r.base.homeAfterBoot)
        assert_eq(r.said("docked"), false,
            "it is in the sky; saying docked here hands it work it cannot do")
        assert_eq(r.said(string.format("%d,%d,%d", dock.x, SKY_Y, dock.z)), true,
            "and it still says where it really is")
    end,

    -- ---- rule (b): Ready means home, for every role -----------------------------------------------------------

    ["a turtle whose boot did not end on its dock reports RETURNING, not Ready"] =
    function(assert_eq)
        local proto = require("protocol")
        local dock = dockOf()
        local r = bootAt({ x = OVER_BASE.x, y = SKY_Y, z = OVER_BASE.z })
        assert_eq(type(r.base.finishBoot), "function", "finishBoot exists, so this test cannot pass vacuously")
        assert_eq(r.base.finishBoot(), false, "it did not finish on its dock")
        assert_eq(r.base.statusForTest(), proto.STATUS.RETURNING,
            "node_183 came out of boot on the base roof and logged 'Ready ... Pos:209,88,-2813' as IDLE; the server "
            .. "took it at its word and job_0206 failed after three departure retries")
    end,

    ["and it does NOT cry for hands at boot -- that belongs where the flight fails"] =
    function(assert_eq)
        local r = bootAt({ x = OVER_BASE.x, y = SKY_Y, z = OVER_BASE.z })
        r.base.finishBoot()
        assert_eq(r.said("needs_hands"), false,
            "a miner's flight home is deliberately deferred to its job handler, which has not run yet, so off-dock "
            .. "at the end of boot is not yet a failure -- crying here would fire on every healthy recovery")
    end,

    ["a DELIVERY off its dock is held back by the same rule"] =
    function(assert_eq)
        local proto = require("protocol")
        local r = bootAt({ x = OVER_BASE.x, y = SKY_Y, z = OVER_BASE.z }, proto.ROLE.DELIVERY)
        assert_eq(r.base.finishBoot(), false, "one rule for every role, not a miner-only patch")
        assert_eq(r.base.statusForTest(), proto.STATUS.RETURNING)
    end,

    ["a turtle that IS on its dock still comes up Ready and idle"] =
    function(assert_eq)
        local proto = require("protocol")
        local dock = dockOf()
        local r = bootAt({ x = dock.x, y = FLOOR_Y, z = dock.z })
        assert_eq(r.base.finishBoot(), true, "the normal boot must still come up takeable, or the fleet stops working")
        assert_eq(r.base.statusForTest(), proto.STATUS.IDLE)
        assert_eq(r.said("needs_hands"), false, "and it asks for nothing")
    end,

    ["a turtle in the sky directly above its own dock is also held back"] =
    function(assert_eq)
        -- The HEIGHT half of "am I home", which the x/z half hides: a turtle on the sky lane straight above its own
        -- dock column matches x and z exactly. Without the floor-level test it would come up IDLE and takeable from
        -- 133 blocks up -- the same shape of hole the mutation gate found in atDock earlier on this card.
        local proto = require("protocol")
        local dock = dockOf()
        local r = bootAt({ x = dock.x, y = SKY_Y, z = dock.z })
        assert_eq(r.base.finishBoot(), false, "matching x and z is not being home")
        assert_eq(r.base.statusForTest(), proto.STATUS.RETURNING)
    end,
}
