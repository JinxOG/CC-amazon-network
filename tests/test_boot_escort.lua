-- BOOTED OUT OF THE BASE WITH A DELIVERY (support_turtle base.bootEscort).
package.path = "./?.lua;" .. package.path
local stub = require("tests.stub_cc")
stub.install({})

-- The support script run for real up to base.init, which takes a turtle booted in the field home (2026-12-02: with
-- bootEscort set after base.init, sim w3_rescue_tunnel's support went home at once and left its delivery to freeze).
-- `script(base)` is called from base.init with base.bootEscort as the script left it.
local function supportBoot(script)
    local STOP = { "stop" }
    local noop = function() end
    local anything = { __index = function() return noop end }
    local fake = setmetatable({ fuel = setmetatable({}, anything), ledger = setmetatable({}, anything) }, anything)
    fake.init = function() script(fake); error(STOP, 0) end
    local saved, savedPrint = package.loaded["turtle_base"], print
    package.loaded["turtle_base"] = fake
    print = function() end
    local ok, err = pcall(assert(loadfile("support_turtle.lua")))
    package.loaded["turtle_base"], print = saved, savedPrint
    if not ok and err == STOP then return nil end
    return tostring(err)
end

-- What a support that booted out with node_34 does, given what it hears (a list of messages, one per wait).
local function escortWith(heard, opts)
    opts = opts or {}
    local savedEpoch = os.epoch
    local clock, i, out = 1000000, 0, { followed = false, said = {} }
    os.epoch = function() return clock end
    local proto = require("protocol")
    local failed = supportBoot(function(base)
        if not rawget(base, "bootEscort") then out.missing = true; return end
        base.heardAnyAt = function() return clock end
        base.partnerHeardAt = function() return 0 end
        base.rescueDone = function() return opts.doneAt ~= nil and i >= opts.doneAt end
        base.rescuePair = function() return opts.pair end
        base.isRecalled = function() return out.followed end
        base.sendProgress = function(d) out.said[#out.said + 1] = d end
        base.setPartnerId = function(id) out.partner = out.partner or id; out.partnerNow = id end
        base.resetRescuePair = function() out.followed = true end       -- it goes on to follow; the follow ends (recalled)
        base.receive = function() i = i + 1; clock = clock + 5000; return heard[i] end
        local ok, err = pcall(base.bootEscort, { partnerId = "node_34", jobId = "job_1" })
        out.err = (not ok) and tostring(err) or nil
    end)
    os.epoch = savedEpoch
    out.waits, out.failed = i, failed
    return out, proto
end

return {
    ["a support knows how to wait for its delivery before base.init takes it home"] = function(assert_eq)
        local out = escortWith({}, { doneAt = 1 })
        assert_eq(out.failed, nil, "the script reached base.init")
        assert_eq(out.missing, nil, "with bootEscort already there")
    end,

    ["a support booted out follows its delivery home when the server pairs them"] = function(assert_eq)
        local out = escortWith({}, { pair = { partnerId = "node_34", jobId = "job_1" } })
        assert_eq(out.err, nil)
        assert_eq(out.partner, "node_34", "its partner while it waits")
        assert_eq(out.followed, true, "it follows")
        assert_eq(out.partnerNow, nil, "and lets go of it at the end")
    end,

    ["a support booted out follows its delivery on its word that it travels"] = function(assert_eq)
        local proto = require("protocol")
        local out = escortWith({ { type = proto.MSG.SUPPORT_WHERE, from = "node_34", payload = {} } })
        assert_eq(out.followed, true, "the server's word lost, its delivery's own is enough")
    end,

    ["a support booted out stays with a delivery that did not reboot"] = function(assert_eq)
        local proto = require("protocol")
        local out = escortWith({ [2] = { type = proto.MSG.ASCENDING, from = "node_34", payload = {} } })
        assert_eq(out.followed, true, "delivering up there, it is not left alone")
    end,

    ["a support booted out goes home when its delivery gave up on it"] = function(assert_eq)
        local proto = require("protocol")
        local out = escortWith({ [2] = { type = proto.MSG.PAIR_ALIVE, from = "node_34", payload = {} },
                                 [4] = { type = proto.MSG.PARTNER_LEFT, from = "node_34", payload = {} } })
        assert_eq(out.followed, false, "gone without it")
        assert_eq(out.waits, 4, "PAIR_ALIVE alone does not end the wait; its word does (" .. out.waits .. ")")
    end,

    ["a support booted out goes home when the server says its delivery needs none"] = function(assert_eq)
        local out = escortWith({}, { doneAt = 3 })
        assert_eq(out.followed, false)
        assert_eq(out.waits, 3, "as soon as it is told (" .. out.waits .. ")")
        assert_eq(out.said[1], "with: node_34 -- waiting for its word", "having asked")
    end,

    ["a support booted out is not held for good by a delivery that really died"] = function(assert_eq)
        local out = escortWith({})
        assert_eq(out.followed, false)
        assert_eq(out.waits > 55 and out.waits <= 61, true, "300 s, the same last line as the follow (" .. out.waits .. ")")
    end,
}
