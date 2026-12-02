-- T2 shakeout-payload-h (2026-11-24): after the restart burst -- five server kills with no save -- two physical turtles
-- carried computer id 397. They transmitted at the same moment with their own seq counters (07:54:59.199: seq 21 from
-- 238,200,-2780 and seq 11 from 239,200,-2780), the ATC held the whole arrivals chain for them, and two docked turtles
-- beside N2 waited to the end of the run. The Head Engineer's ruling: detect it at the server -- two seq streams both
-- advancing, interleaved; a reboot resets seq but its old stream stops -- and raise NEEDS HANDS (a player has to remove
-- one copy); hold the id from work, tell both copies to park, and have the ATC drop and refuse the id.
local stub = require("tests.stub_cc")
local proto

local function server()
    stub.install({})
    proto = require("protocol")
    local savedEpoch = os.epoch
    local clock = 1000000
    os.epoch = function() return clock end
    _G.__CC_SERVER_TEST = true
    package.loaded["central_server"] = nil
    package.loaded["waypoints"] = nil
    local T = require("central_server")._test
    T.sent = {}
    T.state.modem = { isOpen = function() return true end, open = function() end,
        transmit = function(ch, reply, body) T.sent[#T.sent + 1] = { channel = ch, body = body } end }
    T.state.registry["node_9"] = { id = "node_9", role = proto.ROLE.MINER, status = proto.STATUS.IDLE, fuel = 100000,
        online = true, lastSeen = clock }
    local function at(ms) clock = 1000000 + ms end
    local restore = function() os.epoch = savedEpoch; _G.__CC_SERVER_TEST = nil; package.loaded["central_server"] = nil end
    return T, at, restore
end

local function msg(seq, pos)
    return { type = proto.MSG.HEARTBEAT, from = "node_9", to = "server", seq = seq, ts = 0,
             payload = { position = pos } }
end

local function sent(T, mtype, ch)
    local n = 0
    for _, m in ipairs(T.sent) do
        local ok, d = pcall(textutils.unserialise, m.body)
        if ok and type(d) == "table" and d.type == mtype and (ch == nil or m.channel == ch) then n = n + 1 end
    end
    return n
end

local A = { x = 238, y = 200, z = -2780 }
local B = { x = 239, y = 200, z = -2780 }

return {
    ["two seq streams from one id, both advancing, interleaved, are a duplicated turtle"] = function(assert_eq)
        local T, at, restore = server()
        local ok, err = pcall(function()
            for k = 0, 9 do
                at(k * 600)
                T.registry.dupCheck(msg(21 + k, A))
                at(k * 600 + 50)
                T.registry.dupCheck(msg(11 + k, B))
            end
        end)
        local t = T.state.registry["node_9"]
        local held = T.state.operatorHolds and T.state.operatorHolds["node_9"]
        local park, ban = sent(T, proto.MSG.PARK), sent(T, proto.MSG.ATC_BAN, proto.CH_ATC)
        restore()
        assert_eq(ok, true, tostring(err))
        assert_eq(tostring(t.needsHands), "duplicate_id: node_9 heard at 238,200,-2780 and 239,200,-2780",
            "NEEDS HANDS with its own code and both places")
        assert_eq(type(held) == "string" and held:find("^duplicate_id") ~= nil, true, "held from work, the hold saved with its reason (" .. tostring(held) .. ")")
        assert_eq(park >= 1, true, "both copies are told to park (" .. park .. ")")
        assert_eq(ban, 1, "and the ATC is told, once (" .. ban .. ")")
    end,

    -- T2 shakeout-payload-i: the restart burst at 11:57 left node_215 as THREE turtles, at 191, 207 and 223,67,-2801,
    -- each with its own seq (at 12:44:08, seq 3960 and 3943 still interleaving). Two streams are not the only case.
    ["three seq streams from one id, interleaved, are a duplicated turtle"] = function(assert_eq)
        local T, at, restore = server()
        local C = { x = 223, y = 67, z = -2801 }
        local ok, err = pcall(function()
            for k = 0, 9 do
                at(k * 600);       T.registry.dupCheck(msg(6 + k, A))
                at(k * 600 + 200); T.registry.dupCheck(msg(17 + k, B))
                at(k * 600 + 400); T.registry.dupCheck(msg(40 + k, C))
            end
        end)
        local t = T.state.registry["node_9"]
        local ban = sent(T, proto.MSG.ATC_BAN, proto.CH_ATC)
        restore()
        assert_eq(ok, true, tostring(err))
        assert_eq(tostring(t.needsHands):find("^duplicate_id: node_9 heard at ") ~= nil, true,
            "NEEDS HANDS duplicate_id (" .. tostring(t.needsHands) .. ")")
        -- Every copy named (Head Engineer, 2026-11-24): a player removing all but the first named, then releasing,
        -- must not unpark two live copies. The newest stream's (highest seq) first.
        local named = {}
        for x, y, z in tostring(t.needsHands):gmatch("(-?%d+),(-?%d+),(-?%d+)") do named[#named + 1] = x .. "," .. y .. "," .. z end
        assert_eq(#named, 3, "all three copies named (" .. tostring(t.needsHands) .. ")")
        assert_eq(named[1], "223,67,-2801", "the newest stream's first (" .. tostring(named[1]) .. ")")
        local seen = {}
        for _, p in ipairs(named) do seen[p] = true end
        assert_eq(seen["238,200,-2780"] and seen["239,200,-2780"] and true or false, true, "and the other two")
        assert_eq(ban, 1, "and the ATC is told, once (" .. ban .. ")")
    end,

    -- What the server hears of copies waiting in boot recovery: each one's recovery_wait report every 20 s, its seq
    -- moved on by the ATC asks in between (node_215's copies: about 30 per 20 s), each copy at its own moment.
    ["copies heard only every 20 s each are found within three minutes"] = function(assert_eq)
        local T, at, restore = server()
        local C = { x = 223, y = 67, z = -2801 }
        local found
        for k = 0, 8 do
            for i, c in ipairs({ { 6, A, 0 }, { 17, B, 6700 }, { 40, C, 13300 } }) do
                at(k * 20000 + c[3]); T.registry.dupCheck(msg(c[1] + 30 * k, c[2]))
                if not found and T.state.registry["node_9"].needsHands then found = k * 20000 + c[3] end
            end
        end
        restore()
        assert_eq(found ~= nil and found <= 180000, true, "found at " .. tostring(found and found / 1000) .. " s")
    end,

    -- The user's ruling (2026-11-24): the test models a player, who removes one copy and clears the hold
    -- (RELEASE_TURTLE). From there the fleet must recover by itself: the one left unparks, the ATC takes it again,
    -- and a later duplicate of the same id is caught again.
    ["releasing a duplicate_id hold unparks the turtle and lifts the ATC ban"] = function(assert_eq)
        local T, at, restore = server()
        for k = 0, 9 do
            at(k * 600); T.registry.dupCheck(msg(21 + k, A))
            at(k * 600 + 50); T.registry.dupCheck(msg(11 + k, B))
        end
        T.sent = {}
        T.registry.release("node_9")
        local t = T.state.registry["node_9"]
        local held = T.state.operatorHolds and T.state.operatorHolds["node_9"]
        local unpark, unban = sent(T, proto.MSG.UNPARK), sent(T, proto.MSG.ATC_UNBAN, proto.CH_ATC)
        local cleared = t.needsHands
        -- a later duplicate is caught again
        for k = 0, 9 do
            at(20000 + k * 600); T.registry.dupCheck(msg(40 + k, A))
            at(20000 + k * 600 + 50); T.registry.dupCheck(msg(31 + k, B))
        end
        local again = T.state.registry["node_9"].needsHands
        restore()
        assert_eq(held, nil, "the hold is gone")
        assert_eq(cleared, nil, "and the NEEDS HANDS (" .. tostring(cleared) .. ")")
        assert_eq(unpark >= 1, true, "the turtle is told to unpark (" .. unpark .. ")")
        assert_eq(unban, 1, "the ATC is told to take it again (" .. unban .. ")")
        assert_eq(tostring(again):find("^duplicate_id") ~= nil, true, "a later duplicate is caught again (" .. tostring(again) .. ")")
    end,

    -- w3-duplicate-id-c (2026-11-25): a copy in boot recovery never read the one PARK (no control loop reading
    -- messages). Like the cancel re-send, the server repeats PARK whenever it hears from an id it has parked as a
    -- duplicate, at most every 30 s (Head Engineer).
    ["a parked duplicate that is heard again is told PARK again"] = function(assert_eq)
        local T, at, restore = server()
        for k = 0, 9 do
            at(k * 600); T.registry.dupCheck(msg(21 + k, A))
            at(k * 600 + 50); T.registry.dupCheck(msg(11 + k, B))
        end
        T.sent = {}
        at(40000); T.registry.dupCheck(msg(60, A))
        local first = sent(T, proto.MSG.PARK)
        at(50000); T.registry.dupCheck(msg(30, B))
        local within = sent(T, proto.MSG.PARK)
        at(80000); T.registry.dupCheck(msg(31, B))
        local later = sent(T, proto.MSG.PARK)
        restore()
        assert_eq(first, 1, "heard again: PARK again (" .. first .. ")")
        assert_eq(within, 1, "not again within 30 s (" .. within .. ")")
        assert_eq(later, 2, "and again 30 s on (" .. later .. ")")
    end,

    ["a released id is not told PARK again"] = function(assert_eq)
        local T, at, restore = server()
        for k = 0, 9 do
            at(k * 600); T.registry.dupCheck(msg(21 + k, A))
            at(k * 600 + 50); T.registry.dupCheck(msg(11 + k, B))
        end
        T.registry.release("node_9")
        T.sent = {}
        at(80000); T.registry.dupCheck(msg(60, A))
        local n = sent(T, proto.MSG.PARK)
        restore()
        assert_eq(n, 0, "no PARK once released (" .. n .. ")")
    end,

    ["a reboot starts the seq again, and is not a duplicate"] = function(assert_eq)
        local T, at, restore = server()
        for k = 0, 9 do at(k * 600); T.registry.dupCheck(msg(500 + k, A)) end
        for k = 0, 19 do at(8000 + k * 600); T.registry.dupCheck(msg(1 + k, A)) end   -- rebooted: from 1, the old stream stops
        local t = T.state.registry["node_9"]
        local park = sent(T, proto.MSG.PARK)
        restore()
        assert_eq(t.needsHands, nil, "no duplicate_id (" .. tostring(t.needsHands) .. ")")
        assert_eq(park, 0, "nobody told to park")
    end,

    ["one turtle's own stream is never a duplicate"] = function(assert_eq)
        local T, at, restore = server()
        for k = 0, 40 do at(k * 300); T.registry.dupCheck(msg(1 + k, k % 2 == 0 and A or B)) end
        local t = T.state.registry["node_9"]
        restore()
        assert_eq(t.needsHands, nil, "no duplicate_id (" .. tostring(t.needsHands) .. ")")
    end,
}
