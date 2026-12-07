-- W3, 2026-12-07 (T2 shakeout-24h-e, 2026-12-03): node_237, a support rebooted out in the tunnel, asked to walk back the way it
-- came. Every time the pair out ahead of it had walked past, the next pair out asked first and went: three pairs in a row while
-- it waited, and its delivery, boxed in ahead of it, could not even turn round.
--
-- Here: one pair out to 196,67,-2761; out in the tunnel under the base its support and delivery reboot, and four more deliveries
-- are ordered at once, each to its own place along the same way out.
-- CHECKS: the support walked back and asked while pairs were going out (evidence: at least two pairs let out after its first
-- wait); while it waited to walk back, at most one pair was let out past it; every order is delivered; every turtle ends on
-- a dock.
-- NOTE: this does not reproduce the T2 starvation: 98713e5 passes too (no pair went past the walker in the sim). The unit test
-- "a pair's way out waits for an older turtle waiting to walk back along it" holds that; this scenario guards the change.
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

local DESTS = { { x = 196, y = 67, z = -2761 }, { x = 182, y = 67, z = -2741 }, { x = 200, y = 67, z = -2741 },
                { x = 190, y = 67, z = -2751 }, { x = 206, y = 67, z = -2756 } }

return {
  world = "synthetic",
  seed = 1,
  miners = 1,
  atc = true,
  preset_docks = true,
  steps = function(sim)
    local dispatched = sim:capture_log("Dispatched job_")
    local done = sim:capture_log("Job complete: job_")
    local admitted = sim:capture_log("[ATC] admitted")
    local waits = sim:capture_log("back the way I came")
    sim:storage_set("minecraft:cobblestone", 100000)
    sim:storage_set("minecraft:chest", 10000)
    sim:run_for(180000)
    local comps = {}
    for _, c in ipairs(sim.sched.computers) do comps[c.name] = c end
    local function order(i)
      sim:dispatch{ type = "ORDER_DELIVERY", params = { items = { { name = "minecraft:cobblestone", count = 33 } }, destination = DESTS[i] } }
    end
    order(1)
    sim:run_until(function() return #dispatched.lines >= 1 end, 120000)
    local job, d, s = (dispatched.lines[1] or ""):match("Dispatched (job_%d+) %[DELIVER%] %-> (node_%d+)%s+support job_%d+ %-> (node_%d+)")
    sim:expect(job ~= nil, "a pair was dispatched")
    if not job then return end
    sim:run_until(function() local p = comps[s].pos; return p and p.y == 60 and p.z >= -2790 end, 30 * 60000)
    sim:reboot(s); sim:reboot(d)
    for i = 2, #DESTS do order(i) end
    local function serverDone()                          -- DELIVER jobs the server calls complete
      local mine, n = {}, 0
      for _, l in ipairs(dispatched.lines) do local j = l:match("Dispatched (job_%d+) %[DELIVER%]"); if j then mine[j] = true end end
      for _, l in ipairs(done.lines) do
        local j = l:match("(job_%d+)%s*$")
        if l:find("server#", 1, true) and j and mine[j] then n = n + 1 end
      end
      return n
    end
    local function allHome()
      for _, c in ipairs(sim.sched.computers) do if c.kind == "turtle" and c.pos and c.pos.x and not atDock(c.pos) then return false end end
      return true
    end
    sim:run_until(function() return serverDone() >= #DESTS end, 4 * 3600000)
    sim:run_until(allHome, 3600000)

    -- when the support first waited to walk back, and when it was let in on that walk
    local function at(l) return l:match("T(%d+:%d+:%d+%.%d+)") or "" end
    local firstWait, letIn
    for _, l in ipairs(waits.lines) do
      if l:find(s .. "#", 1, true) and l:find("waiting to be let in", 1, true) and not firstWait then firstWait = at(l) end
    end
    for _, l in ipairs(admitted.lines) do
      if firstWait and not letIn and l:find("admitted " .. s .. ":", 1, true) and at(l) > firstWait then letIn = at(l) end
    end
    local passed, after = 0, 0
    for _, l in ipairs(admitted.lines) do
      if l:find("admitted pair", 1, true) and firstWait and at(l) > firstWait then
        after = after + 1
        if not letIn or at(l) < letIn then passed = passed + 1 end
      end
    end
    sim:expect(firstWait ~= nil and after >= 2, string.format("%s waited to walk back (first at %s) and %d pairs went out after that", s, tostring(firstWait), after))
    sim:expect(letIn ~= nil and passed <= 1, string.format("%d pair(s) went out past it while it waited (let in at %s)", passed, tostring(letIn)))
    local off = {}
    for _, c in ipairs(sim.sched.computers) do
      if c.kind == "turtle" and c.pos and c.pos.x and not atDock(c.pos) then off[#off + 1] = c.name .. "@" .. (c.pos and (tostring(c.pos.x) .. "," .. tostring(c.pos.y) .. "," .. tostring(c.pos.z)) or "?") end
    end
    sim:expect(#off == 0, "every turtle ends on a dock, " .. s .. " and " .. d .. " too (" .. table.concat(off, " ") .. ")")
    sim:expect(serverDone() >= #DESTS, serverDone() .. " of " .. #DESTS .. " orders delivered")
  end,
}
