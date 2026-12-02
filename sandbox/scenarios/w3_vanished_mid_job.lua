-- W3, 2026-12-02 (the head engineer's ruling): an unsaved crash can DELETE a flying turtle from the world (T2 replay-k: 4 of
-- 160). That is the game's doing and is accepted; what the fleet owes is that the turtle's job goes to another by the existing
-- timers and nothing else stays stuck.
--
-- Here: one mine order for one miner, and one delivery. The miner is taken out of the world while it flies outside the base,
-- and the delivery while it is out in the tunnel with its support. Neither ever comes back.
-- CHECKS: each was on its job when it vanished and stayed gone (evidence); another miner finished the mining job; another
-- delivery finished the order; every turtle still in the world is home and idle; the ATC holds nothing; a second order to
-- the same place goes out and is delivered.
-- Control: with the server's reassign of a silent turtle's job taken out, neither job is ever finished.
local function atDock(p)
  if not p or p.y ~= 67 then return false end
  for _, row in ipairs({ -2806, -2810, -2797, -2793 }) do
    if p.z == row then
      for b = 0, 4 do
        local dx = p.x - (157 + 14 * b)
        if dx ~= 0 and dx >= -4 and dx <= 4 then return true end
      end
    end
  end
  return false
end

local DEST = { x = 196, y = 67, z = -2761 }        -- south of the base: the delivery goes out under it, along the tunnel

return {
  world = "synthetic",
  seed = 1,
  miners = 2,
  atc = true,
  preset_docks = true,
  steps = function(sim)
    local dispatched = sim:capture_log("Dispatched job_")
    local done = sim:capture_log("Job complete: job_")
    local summary = sim:capture_log("section(s) held")
    sim:storage_set("minecraft:cobblestone", 100000)
    sim:storage_set("minecraft:chest", 10000)
    sim:run_for(180000)
    local comps = {}
    for _, c in ipairs(sim.sched.computers) do comps[c.name] = c end
    local function given(kind, job)                       -- every turtle the server sent that kind of job (or that job) to
      local out = {}
      for _, l in ipairs(dispatched.lines) do
        local j, n = l:match("Dispatched (job_%d+) %[" .. kind .. "%] %-> (node_%d+)")
        if j and (not job or j == job) then out[#out + 1] = { job = j, node = n, support = l:match("support job_%d+ %-> (node_%d+)") } end
      end
      return out
    end
    local function serverDone(j)
      for _, l in ipairs(done.lines) do if l:find("server#", 1, true) and l:find(j .. "%s*$") then return true end end
      return false
    end
    local function where(p) return p and p.x and string.format("%d,%d,%d", p.x, p.y, p.z) or "nowhere" end
    -- THE FAULT: the turtle's block is gone from the world, and everything it carried with it. Nothing boots it again.
    local function vanish(name)
      local at = where(comps[name].pos)
      sim.sched.hooks.pickup({ name = "the unsaved crash" }, comps[name])
      return at
    end

    local area = sim.world:meta().areas[1]
    sim:dispatch{ type = "ORDER_MINE", params = { x1 = area.x1, z1 = area.z1, x2 = area.x1, z2 = area.z1, minerCount = 1 } }
    sim:run_until(function() return #given("MINE") >= 1 end, 10 * 60000)
    local m = given("MINE")[1]
    sim:expect(m ~= nil, "a miner was dispatched")
    if not m then return end
    local mAt
    sim:run_until(function()
      local p = comps[m.node].pos
      return p and p.y and p.y >= 150 and (p.x > 300 or p.x < 90 or p.z > -2730 or p.z < -2870)
    end, 60 * 60000)
    mAt = vanish(m.node)

    sim:dispatch{ type = "ORDER_DELIVERY", params = { items = { { name = "minecraft:cobblestone", count = 33 } }, destination = DEST } }
    sim:run_until(function() return #given("DELIVER") >= 1 end, 10 * 60000)
    local d = given("DELIVER")[1]
    sim:expect(d ~= nil and d.support ~= nil, "a pair was dispatched")
    if not d then return end
    local out = sim:run_until(function()
      local p, s = comps[d.node].pos, comps[d.support].pos
      return p and s and p.y == 60 and s.y == 60 and p.z >= -2785 and s.z >= -2790
    end, 60 * 60000)
    sim:expect(out, "the pair was out in the tunnel (" .. d.node .. " " .. where(comps[d.node].pos) .. ", " .. d.support .. " " .. where(comps[d.support].pos) .. ")")
    if not out then return end
    sim:expect(not serverDone(m.job) and not serverDone(d.job), "neither job was done yet")
    local dAt = vanish(d.node)
    local t0 = sim.clock:now()

    sim:run_until(function() return serverDone(d.job) end, 3 * 3600000)
    local tD = sim.clock:now() - t0
    sim:run_until(function() return serverDone(m.job) end, 8 * 3600000)
    local before = #given("DELIVER")
    sim:dispatch{ type = "ORDER_DELIVERY", params = { items = { { name = "minecraft:cobblestone", count = 33 } }, destination = DEST } }
    sim:run_until(function() local g = given("DELIVER"); return #g > before and serverDone(g[#g].job) end, 2 * 3600000)
    local g2 = given("DELIVER")
    sim:run_for(30 * 60000)

    local function judge(name, at, job, kind)
      local c = comps[name]
      sim:expect(c.state == "off" and c.carried == true, name .. " vanished at " .. at .. " on " .. job .. " and stayed gone")
      local holders = given(kind, job)
      local last = holders[#holders]
      sim:expect(serverDone(job) and last.node ~= name, job .. " was finished by another turtle (" .. tostring(last.node)
        .. ", " .. #holders .. " dispatches, done " .. tostring(serverDone(job)) .. ")")
    end
    judge(m.node, mAt, m.job, "MINE")
    judge(d.node, dAt, d.job, "DELIVER")
    sim:expect(serverDone(d.job) and tD < 60 * 60000, string.format("the delivery was done %.0f min after it vanished", tD / 60000))
    sim:expect(#g2 > before and serverDone(g2[#g2].job), "a second order to the same place was delivered (" .. tostring(g2[#g2].job) .. ")")
    local off, seen = {}, 0
    for _, c in ipairs(sim.sched.computers) do
      if c.kind == "turtle" and not c.carried then
        seen = seen + 1
        if not atDock(c.pos) then off[#off + 1] = c.name .. "@" .. where(c.pos) end
      end
    end
    sim:expect(#off == 0 and seen > 0, seen .. " turtles still in the world, every one on a dock (" .. table.concat(off, " ") .. ")")
    local last = summary.lines[#summary.lines] or ""
    sim:expect(last:find(" 0 section(s) held", 1, true) ~= nil, "the ATC holds nothing at the end (" .. last:sub(-110) .. ")")
  end,
}
