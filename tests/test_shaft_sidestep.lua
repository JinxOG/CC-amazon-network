-- A head-on meeting in a one-block shaft (2026-09-16, job_0058).
--
-- node_139 climbing and node_138 descending met in one column. Each waited 120 s
-- for the other, and the climber's job failed for good. A forward meeting had a
-- bypass; a vertical one had nothing. The rule now: the DESCENDING turtle steps
-- sideways after ~3 s; a climber does the same only after ~35 s, so a head-on
-- pair always resolves with the descender moving. Never near the depot, whose
-- holes are one-block shafts turtles queue in on purpose.
local stub = require("tests.stub_cc")

sleep = function() end
os.epoch = os.epoch or function() return os.time() * 1000 end

local TURTLE = "computercraft:turtle_advanced"

local function fresh(opts)
    local c = stub.install(opts)
    gps = { locate = function() return c.pos.x, c.pos.y, c.pos.z end }
    package.loaded["turtle_base"] = nil
    package.loaded["geofence"]    = nil
    local base = require("turtle_base")
    base.gpsSync()
    return base, c
end

-- tryMove waits out a turtle against os.clock() + 120 and sleep is a no-op
-- here, so the clock is made to jump. Restore is mandatory.
local function fastClock(step)
    local saved, t = os.clock, os.clock()
    os.clock = function() t = t + (step or 1); return t end
    return function() os.clock = saved end
end

local function key(x, y, z) return x .. "," .. y .. "," .. z end

-- A DELIVERY turtle booting at `pos` (or a few blocks off its real dock when
-- pos is nil), GPS working, guard armed, every radio message recorded. The
-- first movement is snapshotted -- and, unless letMove, stopped there, since the
-- tests care about what happened BEFORE the turtle set off.
local function bootAt(pos, world, opts)
    opts = opts or {}
    stub.install({})
    package.loaded["waypoints"] = nil
    local proto = require("protocol")
    local dock = require("waypoints").assignDock(proto.ROLE.DELIVERY, "node_r3_test")
    pos = pos or { x = dock.x + (opts.dx or 0), y = dock.y, z = dock.z }
    local c = stub.install({ pos = { x = pos.x, y = pos.y, z = pos.z, facing = 2 },
                             equipped = { left = "minecraft:diamond_pickaxe" }, world = world })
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
    base.setRoleForTest(opts.role or proto.ROLE.DELIVERY)
    base.setDockForTest(dock)
    base.setBootGuardForTest(true)
    local r = { base = base, c = c, sent = sent }
    function r.said(text)
        for _, b in ipairs(sent) do if b:find(text, 1, true) then return true end end
        return false
    end
    base.gpsSync(); base.detectFacingForTest()          -- measured, as the guard requires
    local moves = 0
    for _, f in ipairs({ "forward", "back", "up", "down" }) do
        local real = turtle[f]
        turtle[f] = function(...)
            moves = moves + 1
            if moves == 1 and not r.atFirstMove then
                r.atFirstMove = { recovering = r.said("recovering"),
                                  ledgerEmpty = base.ledger.get("fuel_chest") == nil,
                                  partner = base.getPartnerId() }
                if not opts.letMove then error("test: stopped at the first move", 0) end
            end
            if moves > 2000 then error("runaway", 0) end
            return real(...)
        end
    end
    return r
end

return {
    ["a descending turtle steps out of a shared shaft instead of waiting it out"] =
    function(assert_eq)
        local base, c = fresh({
            pos   = { x = 0, y = 60, z = 0, facing = 0 },
            world = { [key(0, 59, 0)] = TURTLE },          -- a turtle below, climbing
        })
        local restore = fastClock(1)
        local ok = base.move.down()
        restore()
        local p = base.getPos()
        assert_eq(ok, true, "job_0058 failed permanently here instead")
        assert_eq(p.y, 60, "it moved sideways, not down")
        assert_eq(math.abs(p.x) + math.abs(p.z), 1, "exactly one block out of the column")
        assert_eq(c.world[key(0, 59, 0)], TURTLE, "and the other turtle was never dug")
    end,

    ["move.to still arrives after stepping aside"] =
    function(assert_eq)
        local base, c = fresh({
            pos   = { x = 0, y = 60, z = 0, facing = 0 },
            world = { [key(0, 59, 0)] = TURTLE },
        })
        local restore = fastClock(1)
        local ok = base.move.to(0, 55, 0)
        restore()
        local p = base.getPos()
        assert_eq(ok, true, "the descent finishes in the next column")
        assert_eq(p.x .. "," .. p.y .. "," .. p.z, "0,55,0",
            "and the horizontal pass brings it back to the target")
    end,

    ["a climber gives the descender time to move first"] =
    function(assert_eq)
        -- How long each waits before stepping aside, in clock readings (the
        -- wait loop reads the clock every time round). The two must differ by
        -- a wide margin, or a head-on pair can step aside together and meet
        -- again in the next column.
        local function readingsBeforeStep(dir)
            local above = dir == "up"
            local base, c = fresh({
                pos   = { x = 0, y = 60, z = 0, facing = 0 },
                world = { [key(0, above and 61 or 59, 0)] = TURTLE },
            })
            local n, at = 0, nil
            local saved, t = os.clock, os.clock()
            os.clock = function() n = n + 1; t = t + 1; return t end
            local step = base.sidestepOutOfColumn
            base.sidestepOutOfColumn = function() at = at or n; return step() end
            if above then base.move.up() else base.move.down() end
            os.clock = saved
            return at
        end
        local down, up = readingsBeforeStep("down"), readingsBeforeStep("up")
        assert_eq(down ~= nil and up ~= nil, true, "both do step aside in the end")
        assert_eq(up >= 3 * down, true, string.format(
            "the climber waits far longer (%s vs %s readings)", tostring(up), tostring(down)))
    end,

    ["a climber under something that never moves still gets out"] =
    function(assert_eq)
        local base, c = fresh({
            pos   = { x = 0, y = 60, z = 0, facing = 0 },
            world = { [key(0, 61, 0)] = TURTLE },          -- e.g. a standing loader
        })
        local restore = fastClock(1)
        local ok = base.move.up()
        restore()
        local p = base.getPos()
        assert_eq(ok, true)
        assert_eq(math.abs(p.x) + math.abs(p.z), 1, "out of the column")
    end,

    ["no turtle steps sideways near the depot, where the holes are shared on purpose"] =
    function(assert_eq)
        local base, c = fresh({
            pos   = { x = 228, y = 120, z = -2782, facing = 0 },   -- over the arrivals hole
            world = { [key(228, 119, -2782)] = TURTLE },
        })
        local restore = fastClock(10)
        local ok = base.move.down()
        restore()
        local p = base.getPos()
        assert_eq(ok, false, "it waits its turn in the queue")
        assert_eq(p.x .. "," .. p.z, "228,-2782", "and never digs sideways into the building")
    end,

    ["a turtle boxed in by turtles does not step anywhere"] =
    function(assert_eq)
        -- WITH a pickaxe. Without one this passed whatever the guards did: the
        -- stub cannot dig with no tool, so nothing could ever be dug. The
        -- side-step's two turtle guards are what this is about, so the tool
        -- that could defeat them has to be there.
        local base, c = fresh({
            equipped = { left = "minecraft:diamond_pickaxe" },
            pos   = { x = 0, y = 60, z = 0, facing = 0 },
            world = {
                [key(0, 59, 0)] = TURTLE,
                [key(1, 60, 0)] = TURTLE, [key(-1, 60, 0)] = TURTLE,
                [key(0, 60, 1)] = TURTLE, [key(0, 60, -1)] = TURTLE,
            },
        })
        local restore = fastClock(10)
        local ok = base.move.down()
        restore()
        local p = base.getPos()
        assert_eq(ok, false)
        assert_eq(p.x .. "," .. p.y .. "," .. p.z, "0,60,0", "no turtle is ever dug to make a way")
        for _, k in ipairs({ key(1, 60, 0), key(-1, 60, 0), key(0, 60, 1), key(0, 60, -1) }) do
            assert_eq(c.world[k], TURTLE, "neighbour at " .. k .. " untouched")
        end
    end,

    -- A recall mid-flight (2026-09-22): node_119 was recalled at 08:59 and flew
    -- 1,700 blocks on regardless. An abort predicate stops move.to at the next
    -- block; it is set only around the outbound flight.
    ["a flight with an abort set stops at the next block once it fires"] =
    function(assert_eq)
        local base, c = fresh({ pos = { x = 0, y = 60, z = 0, facing = 0 } })
        local steps = 0
        base.setMoveAbort(function() steps = steps + 1; return steps > 3 end)
        local ok, why = base.move.to(20, 60, 0)
        base.setMoveAbort(nil)
        local p = base.getPos()
        assert_eq(ok, false)
        assert_eq(why, "aborted")
        assert_eq(p.x, 3, "three blocks flown, then it stopped -- not twenty")
    end,

    ["with no abort set, a flight is exactly what it was"] =
    function(assert_eq)
        local base, c = fresh({ pos = { x = 0, y = 60, z = 0, facing = 0 } })
        local ok = base.move.to(5, 62, -4)
        local p = base.getPos()
        assert_eq(ok, true)
        assert_eq(p.x .. "," .. p.y .. "," .. p.z, "5,62,-4")
    end,

    ["the abort is checked on every axis, climbing included"] =
    function(assert_eq)
        local base, c = fresh({ pos = { x = 0, y = 60, z = 0, facing = 0 } })
        base.setMoveAbort(function() return true end)
        local okUp   = base.move.to(0, 70, 0)
        local okDown = base.move.to(0, 50, 0)
        local okZ    = base.move.to(0, 60, 9)
        base.setMoveAbort(nil)
        local p = base.getPos()
        assert_eq(okUp == false and okDown == false and okZ == false, true)
        assert_eq(p.x .. "," .. p.y .. "," .. p.z, "0,60,0", "not one block moved")
    end,

    ["the miner arms the abort for the way out only (SOURCE-ONLY, weaker)"] =
    function(assert_eq)
        local f = io.open("ore_turtle.lua", "r"); local src = f:read("*a"); f:close()
        local armAt   = src:find("base.setMoveAbort(base.isRecalled)", 1, true)
        local moveAt  = armAt and src:find("local mOk, mErr = base.move.to(standX, travelY, standZ)", armAt, true)
        local clearAt = moveAt and src:find("base.setMoveAbort(nil)", moveAt, true)
        local turnAt  = clearAt and src:find("recallReturn()", clearAt, true)
        local failAt  = clearAt and src:find("if not mOk then", clearAt, true)
        assert_eq(armAt ~= nil and moveAt ~= nil and clearAt ~= nil, true,
            "armed before the outbound flight, cleared after it")
        assert_eq(turnAt ~= nil and failAt ~= nil and turnAt < failAt, true,
            "a recall is answered before the flight is judged to have failed")
        local home = src:match("local function soloReturn%(%)(.-)reportPhase")
        assert_eq(home and home:find("base.setMoveAbort(nil)", 1, true) ~= nil, true,
            "and the trip home clears it first, whatever was left set")
    end,

    -- Never fly on a guessed position (2026-10-05): four miners booted after a
    -- world restart with no GPS fix, believed they were at 0,0,0, and flew off.
    ["a turtle with no GPS fix waits for one, standing still, then knows where and which way"] =
    function(assert_eq)
        local c = stub.install({ pos = { x = 500, y = 80, z = -300, facing = 2 } })
        local calls = 0
        gps = { locate = function()
            calls = calls + 1
            if calls <= 3 then return nil end              -- hosts still down
            return c.pos.x, c.pos.y, c.pos.z
        end }
        package.loaded["turtle_base"] = nil
        package.loaded["geofence"]    = nil
        local base = require("turtle_base")
        base.gpsSync()                                     -- fails: no fix yet
        local before = base.hasPositionFix()
        local ok = base.waitForPositionFix("test")
        local p = base.getPos()
        assert_eq(before, false, "a failed sync is not a fix")
        assert_eq(ok, true)
        assert_eq(base.hasPositionFix(), true)
        assert_eq(p.x .. "," .. p.y .. "," .. p.z, "500,80,-300",
            "the real position, not 0,0,0 -- and not one block moved while waiting")
    end,

    ["a turtle that already has a fix does not wait"] =
    function(assert_eq)
        local base, c = fresh({ pos = { x = 7, y = 70, z = 7, facing = 0 } })
        base.detectFacingForTest()                      -- position AND facing measured
        local calls = 0
        local real = gps.locate
        gps.locate = function(...) calls = calls + 1; return real(...) end
        base.waitForPositionFix("test")
        assert_eq(base.hasPositionFix(), true)
        assert_eq(calls, 0, "no GPS round trip when the fix is already there")
    end,

    ["boot recovery waits for a real position before anything else (SOURCE-ONLY, weaker)"] =
    function(assert_eq)
        local f = io.open("ore_turtle.lua", "r"); local src = f:read("*a"); f:close()
        local body = src:match("local function recoverPlacedLoader%(%)(.-)\nend\n")
        assert_eq(body ~= nil, true, "recoverPlacedLoader exists")
        local waitAt  = body and body:find("base.waitForPositionFix(", 1, true)
        local depotAt = body and body:find("base.isInsideBuilding(base.getPos())", 1, true)
        local flyAt   = body and body:find("reportPhase(proto.PHASE.RETRIEVING,", 1, true)
        assert_eq(waitAt ~= nil and depotAt ~= nil and flyAt ~= nil, true)
        assert_eq(waitAt < depotAt and waitAt < flyAt, true,
            "the depot check and the flight both use the position; the fix comes first")
    end,

    -- A guessed facing (2026-10-06): node_182 logged "GPS lost during facing
    -- detection. Assuming north." and flew ~1,000 blocks the wrong way.
    ["a facing that could not be measured is unknown, and the wait measures it before moving"] =
    function(assert_eq)
        local c = stub.install({ pos = { x = 40, y = 120, z = 40, facing = 1 } })   -- really east
        local calls = 0
        gps = { locate = function()
            calls = calls + 1
            -- 1: gpsSync, 2: detection's first fix, 3: its second fix -- lost
            -- there, mid-detection, as on node_182.
            if calls == 3 then return nil end
            return c.pos.x, c.pos.y, c.pos.z
        end }
        package.loaded["turtle_base"] = nil
        package.loaded["geofence"]    = nil
        local base = require("turtle_base")
        base.gpsSync()
        base.detectFacingForTest()
        local before = base.hasPositionFix()
        base.waitForPositionFix("test")
        local after = base.hasPositionFix()
        base.move.forward()
        local p = base.getPos()
        assert_eq(before, false, "a facing lost mid-detection is not a facing")
        assert_eq(after, true, "measured before anything moves")
        assert_eq(p.x .. "," .. p.z, "41,40", "and a step forward goes where the turtle thinks: east")
    end,

    ["a turtle boxed in on all sides that cannot dig does not claim a facing"] =
    function(assert_eq)
        local base, c = fresh({
            pos   = { x = 0, y = 60, z = 0, facing = 0 },
            -- A pickaxe IS fitted: canDig is the rule under test, not the tool.
            equipped = { left = "minecraft:diamond_pickaxe" },
            world = { [key(1, 60, 0)] = "minecraft:stone", [key(-1, 60, 0)] = "minecraft:stone",
                      [key(0, 60, 1)] = "minecraft:stone", [key(0, 60, -1)] = "minecraft:stone" },
        })
        base.setCanDig(false)
        local ok = base.detectFacingForTest()
        assert_eq(ok, false, "no step, no measurement")
        assert_eq(base.hasPositionFix(), false)
    end,

    -- A stuck turtle says so (2026-10-08). node_184 and node_182 registered at
    -- 12:07:56 and were never heard from again: the wait runs before base.run
    -- starts heartbeats, so they sent nothing, the server pruned them, and only
    -- a screenshot showed what was wrong. Once a minute while waiting, a turtle
    -- now reports where it is and ships its log lines.
    ["a turtle stuck waiting for a fix says where it is, once a minute"] =
    function(assert_eq)
        local base, c = fresh({
            pos   = { x = 0, y = 60, z = 0, facing = 0 },
            world = { [key(1, 60, 0)] = "minecraft:stone", [key(-1, 60, 0)] = "minecraft:stone",
                      [key(0, 60, 1)] = "minecraft:stone", [key(0, 60, -1)] = "minecraft:stone" },
        })
        base.setCanDig(false)
        local sent = {}
        local savedFind, savedSleep = peripheral.find, sleep
        peripheral.find = function()
            return { transmit = function(ch, reply, body) sent[#sent + 1] = tostring(body) end,
                     open = function() end, isOpen = function() return true end, close = function() end }
        end
        base.recoverModem()
        local naps = 0
        sleep = function()
            naps = naps + 1
            if naps == 13 then c.world[key(1, 60, 0)] = nil end       -- someone digs it a hole
        end
        base.waitForPositionFix("test")
        peripheral.find, sleep = savedFind, savedSleep
        local stuck, logs = 0, 0
        for _, b in ipairs(sent) do
            if b:find("stuck_no_fix: facing unknown at 0,60,0 (test)", 1, true) then stuck = stuck + 1 end
            if b:find("NOT moving until both are measured", 1, true) then logs = logs + 1 end
        end
        assert_eq(base.hasPositionFix(), true, "and it carries on once it can measure")
        assert_eq(stuck, 3, "tries 1, 7 and 13: once a minute, not every 10 s")
        assert_eq(logs >= 1, true, "its log lines go out too")
    end,

    -- Boxed in by rock after a reboot (2026-10-08). The 12:05 restart caught
    -- node_184 and node_182 mining at depth, stone on all four sides. 1.9.134
    -- would not move without a measured facing, could not step to measure it,
    -- and retried every 10 s for good: safe, and stuck until a player dug it a
    -- hole. A miner carries a pickaxe for exactly this.
    ["a miner boxed in by rock digs one block out and measures its facing"] =
    function(assert_eq)
        local base, c = fresh({
            pos      = { x = 0, y = 60, z = 0, facing = 1 },          -- really east
            equipped = { left = "minecraft:diamond_pickaxe" },
            world    = { [key(1, 60, 0)] = "minecraft:stone", [key(-1, 60, 0)] = "minecraft:stone",
                         [key(0, 60, 1)] = "minecraft:stone", [key(0, 60, -1)] = "minecraft:stone" },
        })
        local ok = base.detectFacingForTest()
        local p = base.getPos()
        local left = 0
        for _, k in ipairs({ key(1, 60, 0), key(-1, 60, 0), key(0, 60, 1), key(0, 60, -1) }) do
            if c.world[k] then left = left + 1 end
        end
        base.move.forward()
        local q = base.getPos()
        assert_eq(ok, true, "measured, not stuck")
        assert_eq(base.hasPositionFix(), true)
        assert_eq(p.x .. "," .. p.y .. "," .. p.z, "0,60,0", "back where it started")
        assert_eq(left, 3, "exactly one block dug")
        assert_eq(q.x .. "," .. q.z, "1,0", "and the facing it measured is the real one: east")
    end,

    -- Boxed in mid-flight (2026-10-08 22:57). The second of two reboots caught
    -- node_178 climbing its own one-block shaft in travel mode: chunky and
    -- modem equipped, pickaxe stowed in slot 3. The dig-out tried the tool in
    -- hand, had none, and it waited. A miner borrows its pickaxe to dig the
    -- way every other travel-mode dig does (ore_turtle's withDigTool).
    ["a miner boxed in with its pickaxe stowed borrows it to dig out"] =
    function(assert_eq)
        local base, c = fresh({
            pos      = { x = 0, y = 60, z = 0, facing = 1 },
            equipped = { left = "computercraft:wireless_modem_advanced",
                         right = "advancedperipherals:chunk_controller" },
            world    = { [key(1, 60, 0)] = "minecraft:stone", [key(-1, 60, 0)] = "minecraft:stone",
                         [key(0, 60, 1)] = "minecraft:stone", [key(0, 60, -1)] = "minecraft:stone" },
        })
        local borrowed, during = 0, nil
        base.setDigToolWrapper(function(what, fn)
            borrowed = borrowed + 1
            local saved = c.equipped.left
            c.equipped.left = "minecraft:diamond_pickaxe"         -- modem side, as withDigTool
            local ok, err = pcall(fn)
            during = c.equipped.right
            c.equipped.left = saved
            if not ok then error(err, 0) end
            return true
        end)
        local ok = base.detectFacingForTest()
        base.setDigToolWrapper(nil)
        local left = 0
        for _, k in ipairs({ key(1, 60, 0), key(-1, 60, 0), key(0, 60, 1), key(0, 60, -1) }) do
            if c.world[k] then left = left + 1 end
        end
        assert_eq(ok, true, "measured, not stuck")
        assert_eq(borrowed, 1, "the pickaxe was borrowed once")
        assert_eq(during, "advancedperipherals:chunk_controller", "chunky stayed on: never unloaded")
        assert_eq(left, 3, "exactly one block dug")
        assert_eq(c.equipped.left, "computercraft:wireless_modem_advanced", "and the modem is back")
    end,

    ["a miner boxed in by turtles digs none of them"] =
    function(assert_eq)
        local base, c = fresh({
            pos      = { x = 0, y = 60, z = 0, facing = 0 },
            equipped = { left = "minecraft:diamond_pickaxe" },
            world    = { [key(1, 60, 0)] = TURTLE, [key(-1, 60, 0)] = TURTLE,
                         [key(0, 60, 1)] = TURTLE, [key(0, 60, -1)] = TURTLE },
        })
        local ok = base.detectFacingForTest()
        local left = 0
        for _, k in ipairs({ key(1, 60, 0), key(-1, 60, 0), key(0, 60, 1), key(0, 60, -1) }) do
            if c.world[k] == TURTLE then left = left + 1 end
        end
        assert_eq(ok, false)
        assert_eq(left, 4, "never dig a turtle -- a loader is one")
    end,

    ["a miner boxed in near the depot digs nothing"] =
    function(assert_eq)
        local base, c = fresh({
            pos      = { x = 180, y = 40, z = -2800, facing = 0 },
            equipped = { left = "minecraft:diamond_pickaxe" },
            world    = { [key(181, 40, -2800)] = "minecraft:stone", [key(179, 40, -2800)] = "minecraft:stone",
                         [key(180, 40, -2799)] = "minecraft:stone", [key(180, 40, -2801)] = "minecraft:stone" },
        })
        local ok = base.detectFacingForTest()
        local left = 0
        for k in pairs(c.world) do left = left + 1 end
        assert_eq(ok, false, "the depot's walls and shafts are not rock to clear")
        assert_eq(left, 4)
    end,

    ["a miner boxed in at the edge of its fence digs nothing"] =
    function(assert_eq)
        local base, c = fresh({
            pos      = { x = 15, y = 60, z = 8, facing = 0 },         -- east edge of chunk 0,0
            equipped = { left = "minecraft:diamond_pickaxe" },
            world    = { [key(16, 60, 8)] = "minecraft:stone", [key(14, 60, 8)] = "minecraft:stone",
                         [key(15, 60, 9)] = "minecraft:stone", [key(15, 60, 7)] = "minecraft:stone" },
        })
        base.geofence.setAnchorBlock(8, 8, 0)                       -- fence = chunk 0,0 only
        local ok = base.detectFacingForTest()
        local left = 0
        for k in pairs(c.world) do left = left + 1 end
        base.geofence.clear()
        assert_eq(ok, false, "facing unknown, so any of the four could be the one leaving the fence")
        assert_eq(left, 4)
    end,

    ["a miner rebooted outside the base with nothing to recover flies home (SOURCE-ONLY, weaker)"] =
    function(assert_eq)
        local f = io.open("ore_turtle.lua", "r"); local src = f:read("*a"); f:close()
        local scanAt = src:find("local sok, serr = pcall(recoverPlacedScanner)", 1, true)
        local homeAt = src:find('base.waitForPositionFix("rebooted outside the base with no loader to recover")', 1, true)
        local flyAt  = homeAt and src:find("base.returnToDockFromSky()", homeAt, true)
        local runAt  = src:find("local ok, err = pcall(base.run, mineJob)", 1, true)
        assert_eq(scanAt ~= nil and homeAt ~= nil and flyAt ~= nil and runAt ~= nil, true)
        assert_eq(scanAt < homeAt and flyAt < runAt, true,
            "after both recoveries, before any job is taken")
        local guard = src:sub(scanAt, homeAt)
        assert_eq(guard:find("if loader_state.hasPlaced() then return end", 1, true) ~= nil, true,
            "a standing loader is boot recovery's job, not this")
        assert_eq(guard:find("if base.isHomeOnFloor(base.getPos()) then return end", 1, true) ~= nil, true,
            "ON the floor, not merely over the footprint: the half-space check made a miner stranded on the sky "
            .. "lane above the base answer 'I am already home' and never fly (node_183, 2026-12-01)")
    end,

    -- The double reboot of 2026-10-08: node_181, 183 and 184 took this path,
    -- docked at 23:14 -- and sat there RETURNING. returnToDockFromSky sets that
    -- status, nothing on this path set it back, and no DOCKED went out, so the
    -- server never offered them work: the exact deadlock recoverPlacedLoader's
    -- own tail fixed in 1.9.22. It now ends the same way.
    ["a miner home with nothing to recover is handed back as idle (SOURCE-ONLY, weaker)"] =
    function(assert_eq)
        local f = io.open("ore_turtle.lua", "r"); local src = f:read("*a"); f:close()
        local homeAt = src:find('base.waitForPositionFix("rebooted outside the base with no loader to recover")', 1, true)
        local runAt  = src:find("local ok, err = pcall(base.run, mineJob)", 1, true)
        local body   = homeAt and runAt and src:sub(homeAt, runAt) or ""
        local function at(s) return body:find(s, 1, true) end
        local fly, failed = at("base.returnToDockFromSky()"), at("if docked == false then")
        local idle, phase = at("base.setStatus(proto.STATUS.IDLE)"), at("reportPhase(proto.PHASE.DOCKED)")
        local auto = at("base.setAutonomousReturn(true)")
        assert_eq(fly ~= nil and failed ~= nil and idle ~= nil and phase ~= nil and auto ~= nil, true,
            "flies as an autonomous return, checks it docked, then says IDLE and DOCKED")
        assert_eq(auto < fly and fly < failed and failed < idle and idle < phase, true,
            "in that order: never IDLE for a dock it did not reach")
    end,

    -- The boot guard for every role (recovery layer release 2, task 5). Only
    -- miners ever called waitForPositionFix; delivery and support moved on
    -- whatever initPosition guessed -- "Facing assumed north" -- the failure
    -- that lost four miners on 2026-10-05. Now no turtle moves after boot until
    -- position and facing are measured, and the guard lives in tryMove, so it
    -- holds however a role first moves.
    ["a booted turtle with no GPS fix does not move until it has one"] =
    function(assert_eq)
        local c = stub.install({ pos = { x = 20, y = 70, z = 20, facing = 1 } })   -- really east
        local calls, movedBeforeFix = 0, false
        gps = { locate = function()
            calls = calls + 1
            if calls <= 3 then
                if c.pos.x ~= 20 or c.pos.z ~= 20 then movedBeforeFix = true end
                return nil
            end
            return c.pos.x, c.pos.y, c.pos.z
        end }
        package.loaded["turtle_base"] = nil
        package.loaded["geofence"]    = nil
        local base = require("turtle_base")
        base.setBootGuardForTest(true)
        base.move.forward()
        local p = base.getPos()
        assert_eq(movedBeforeFix, false, "not one step on a guess")
        assert_eq(base.hasPositionFix(), true)
        assert_eq(p.x .. "," .. p.z, "21,20", "and the step it took went east, where it really faces")
    end,

    -- Position known, facing not: the 10-06 case (node_182, "Assuming north").
    ["a booted turtle that knows where it is but not which way it faces measures first"] =
    function(assert_eq)
        local base, c = fresh({ pos = { x = 20, y = 70, z = 20, facing = 1 } })   -- really east
        assert_eq(base.hasPositionFix(), false, "position fixed, facing never measured")
        base.setBootGuardForTest(true)
        base.move.forward()
        local p = base.getPos()
        assert_eq(c.pos.x .. "," .. c.pos.z, "21,20", "it really went east")
        assert_eq(p.x .. "," .. p.z, "21,20", "and knows it went east, not north")
    end,

    ["a turtle with a measured fix moves at once"] =
    function(assert_eq)
        local base, c = fresh({ pos = { x = 7, y = 70, z = 7, facing = 0 } })
        base.detectFacingForTest()
        base.setBootGuardForTest(true)
        local calls = 0
        local real = gps.locate
        gps.locate = function(...) calls = calls + 1; return real(...) end
        base.move.forward()
        assert_eq(calls, 0, "no GPS round trip when the fix is already there")
        assert_eq(base.getPos().z, 6)
    end,

    ["the guard is off until boot arms it"] =
    function(assert_eq)
        local c = stub.install({ pos = { x = 0, y = 70, z = 0, facing = 0 } })
        local calls = 0
        gps = { locate = function() calls = calls + 1; return nil end }
        package.loaded["turtle_base"] = nil
        package.loaded["geofence"]    = nil
        local base = require("turtle_base")
        local ok = base.move.forward()
        assert_eq(ok, true, "a test, or a tool, that never booted moves as it always did")
        assert_eq(calls, 0)
    end,

    -- Review finding #1 (release 2, Critical). With GPS down at boot, base.init
    -- chose the route home from (0,0,0) -- never "inside" -- so a DOCKED delivery
    -- turtle took the outside route: its first step waited for the fix (the
    -- guard), then it dug down through its own station chest and the floor.
    -- The route is now chosen from a measured position.
    ["a docked delivery turtle with no GPS at boot stays at its dock"] =
    function(assert_eq)
        stub.install({})
        package.loaded["waypoints"] = nil
        local proto = require("protocol")
        local dock  = require("waypoints").assignDock(proto.ROLE.DELIVERY, "node_boot_test")
        local below = dock.x .. "," .. (dock.y - 1) .. "," .. dock.z
        local c = stub.install({ pos = { x = dock.x, y = dock.y, z = dock.z, facing = 2 },
                                 equipped = { left = "minecraft:diamond_pickaxe" },
                                 world = { [below] = "minecraft:chest" } })
        local calls = 0
        gps = { locate = function()
            calls = calls + 1
            if calls <= 3 then return nil end
            return c.pos.x, c.pos.y, c.pos.z
        end }
        package.loaded["turtle_base"] = nil
        package.loaded["geofence"]    = nil
        local base = require("turtle_base")
        base.setRoleForTest(proto.ROLE.DELIVERY)
        base.setDockForTest(dock)
        base.setBootGuardForTest(true)
        -- Zero moves are expected; a cap turns any runaway route into a clean
        -- failure instead of a hang.
        local moves = 0
        for _, f in ipairs({ "forward", "back", "up", "down" }) do
            local real = turtle[f]
            turtle[f] = function(...)
                moves = moves + 1
                if moves > 200 then error("runaway: 200 moves", 0) end
                return real(...)
            end
        end
        local ok, err = pcall(base.homeAfterBoot)
        assert_eq(ok, true, tostring(err))
        assert_eq(c.world[below], "minecraft:chest", "its station chest is never dug")
        assert_eq(c.pos.x .. "," .. c.pos.y .. "," .. c.pos.z,
            dock.x .. "," .. dock.y .. "," .. dock.z, "and it never left its dock")
    end,

    -- Recovery layer release 3: every role, rebooted outside the base, says it
    -- is recovering and recovers its ledger -- from base.homeAfterBoot, the one
    -- place they all pass -- before the first step toward home.
    -- A SUPPORT since 2026-12-02: a delivery woken alone out there no longer sets off at all (below).
    ["a turtle rebooted outside the base says it is recovering and recovers its ledger before it moves"] =
    function(assert_eq)
        local r = bootAt({ x = 500, y = 80, z = 500 }, { [ "500,81,500" ] = "enderstorage:ender_chest" },
            { role = require("protocol").ROLE.SUPPORT })
        r.base.ledger.record("fuel_chest", { x = 500, y = 81, z = 500, face = "up",
                                             turtleAt = { x = 500, y = 80, z = 500 } })
        pcall(r.base.homeAfterBoot)
        assert_eq(r.atFirstMove ~= nil, true, "it did set off for home")
        assert_eq(r.atFirstMove.recovering, true, "it said 'recovering' before its first step")
        assert_eq(r.atFirstMove.ledgerEmpty, true, "and had taken its chest back first")
        -- CHEST_SLOT is still the default 16 here: base.init, which moves it to 15
        -- for delivery, is not run.
        assert_eq(r.c.inv[16] and r.c.inv[16].name, "enderstorage:ender_chest")
    end,

    -- THE RESCUER IS ITS NEW SUPPORT (the Head Engineer's ruling, 2026-12-02). A delivery has no chunk loader of its
    -- own: sim w3_retrace_long_walk (OTHER) woke node_34 alone, it walked 6-13 blocks and froze again, 10 times in 43
    -- min. Woken alone outside the loaded base it holds still and says so, until the server names it a partner.
    ["a delivery woken alone outside the base holds still and says it is alone"] =
    function(assert_eq)
        local r = bootAt({ x = 500, y = 60, z = 500 }, {})
        pcall(r.base.homeAfterBoot)                 -- no partner comes: the stub runs out of events while it waits
        assert_eq(r.atFirstMove, nil, "it never moved")
        assert_eq(r.said("recovering"), true, "it said it is recovering")
        assert_eq(r.said("alone: at 500,60,500"), true, "and that it is alone, where")
    end,

    ["a delivery woken alone goes home once the server names it a partner, with that partner"] =
    function(assert_eq)
        local r = bootAt({ x = 500, y = 60, z = 500 }, {})
        local proto = require("protocol")
        r.base.setIdForTest("node_34")
        os.queueEvent("modem_message", "top", 1, 1,
            proto.encode(proto.MSG.RESCUE_PAIR, "server", "node_34", { partnerId = "node_57", jobId = "job_9" }), 5)
        pcall(r.base.homeAfterBoot)
        assert_eq(r.atFirstMove ~= nil, true, "it set off for home")
        assert_eq(r.atFirstMove and r.atFirstMove.partner, "node_57", "with its rescuer as its partner")
    end,

    ["a delivery rebooted inside the loaded base goes home alone as before"] =
    function(assert_eq)
        local r = bootAt({ x = 180, y = 60, z = -2813 }, {})    -- the departures' tunnel under the base
        pcall(r.base.homeAfterBoot)
        assert_eq(r.atFirstMove ~= nil, true, "it set off for home")
        assert_eq(r.said("alone:"), false, "without waiting for a partner")
    end,

    ["a turtle inside the base but off its dock does not say it is recovering"] =
    function(assert_eq)
        local r = bootAt(nil, {}, { dx = 2 })
        pcall(r.base.homeAfterBoot)
        assert_eq(r.said("recovering"), false, "a taxi home inside the building is not a recovery")
    end,

    -- 144 of 150 turtles sat held for five hours (sim, 2026-11-03): each could not measure facing at once at boot
    -- (the ATC let one per bay side step into the aisle at a time), so it told the server stuck_no_fix -- which
    -- holds a turtle until it reports docked -- and, already on its own dock, it never went home to say so.
    ["a turtle that said it was stuck at boot, on its own dock, says docked"] =
    function(assert_eq)
        local r = bootAt(nil, {}, { dx = 0, letMove = true })
        r.base.setFacingUnknownForTest()
        local refused = 0
        for _, f in ipairs({ "forward", "back" }) do
            local inner = turtle[f]
            turtle[f] = function(...)
                if refused < 6 then refused = refused + 1; return false, "Movement obstructed" end
                return inner(...)
            end
        end
        local ok, why = pcall(r.base.homeAfterBoot)
        assert_eq(ok, true, tostring(why))
        assert_eq(r.said("stuck_no_fix"), true, "it did report itself stuck first (the case under test)")
        assert_eq(r.said("docked"), true, "and then that it is docked, which releases the server's hold")
        -- T2 shakeout-side-a: one that measured and went straight to work never said docked, and kept NEEDS HANDS.
        assert_eq(r.said("measured:"), true, "and, as soon as it could, that it had measured (clears the flag, docked or not)")
    end,

    -- Supports whose delivery never called them went "home" from their docks the underground way: down through
    -- the floor, which a support cannot dig (sim, 2026-11-03). On the floor of the building, home is inside.
    ["returnToDock from the building's floor goes home inside, never down through the floor"] =
    function(assert_eq)
        local r = bootAt(nil, {}, { dx = 2, letMove = true })
        local lowest = r.c.pos.y
        local down = turtle.down
        turtle.down = function(...)
            local ok, why = down(...)
            if r.c.pos.y < lowest then lowest = r.c.pos.y end
            return ok, why
        end
        local ok, why = pcall(r.base.returnToDock)
        turtle.down = down
        assert_eq(ok, true, tostring(why))
        assert_eq(lowest, 67, "it never went below the floor")
        assert_eq(r.said("docked"), true, "and it got home")
    end,

    ["a turtle that reaches its dock says docked"] =
    function(assert_eq)
        local r = bootAt(nil, {}, { dx = 2, letMove = true })
        local ok, why = pcall(r.base.homeAfterBoot)
        assert_eq(ok, true, tostring(why))
        assert_eq(r.said("docked"), true, "so the server can release a recovering turtle of any role")
    end,
}
