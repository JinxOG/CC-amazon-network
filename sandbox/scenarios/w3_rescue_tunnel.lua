-- W3, the fleet rescue, every role (the Head Engineer's design review: "deliveries and supports stranded in flight get
-- the same rescue"). T2 payload-i: the delivery pair node_213 + node_234 stood in the tunnel at the kill and never ran
-- again. Here: one delivery out to 250,67,-2700; while the pair is in the tunnel past the loaded ground, the world is
-- killed unsaved. CHECKS: the pair was stranded (evidence); the server found them and sent a rescue through the tunnel;
-- both ran again; the order completed; every turtle ends on its dock; no rescue failed; the ATC holds nothing.
-- WITHOUT THE RESCUE the pair stays frozen: "both ran again" fails.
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

-- Past the sim's loaded box, loaded by whole chunks to z -2753.
local function outside(p) return p and p.y and p.y <= 61 and p.z and p.z > -2730 end

return {
  world = "synthetic",
  seed = 1,
  miners = 1,
  atc = true,
  preset_docks = true,
  steps = function(sim)
    local dispatched = sim:capture_log("Dispatched job_")
    local stranded = sim:capture_log("STRANDED: ")
    local rescue = sim:capture_log("Rescue job_")
    local heard = sim:capture_log("heard again -- rescuer")
    local failed = sim:capture_log("rescue_failed")
    local done = sim:capture_log("Job complete: job_")
    local summary = sim:capture_log("section(s) held")
    sim:storage_set("minecraft:cobblestone", 100000)
    sim:storage_set("minecraft:chest", 10000)
    sim:run_for(180000)
    sim:dispatch{ type = "ORDER_DELIVERY", params = { items = { { name = "minecraft:cobblestone", count = 33 } },
      destination = { x = 250, y = 67, z = -2700 } } }
    sim:run_until(function() return #dispatched.lines >= 1 end, 120000)
    local job, d, s = (dispatched.lines[1] or ""):match("Dispatched (job_%d+) %[DELIVER%] %-> (node_%d+)%s+support job_%d+ %-> (node_%d+)")
    sim:expect(job ~= nil, "a pair was dispatched")
    if not job then return end
    local comps = {}
    for _, c in ipairs(sim.sched.computers) do comps[c.name] = c end
    local D, Sx = comps[d], comps[s]

    local killedAt, where
    sim:watch(function() return outside(D.pos) and outside(Sx.pos) end, function(x)
      killedAt = x.clock:now()
      where = string.format("%s at %d,%d,%d, %s at %d,%d,%d", d, D.pos.x, D.pos.y, D.pos.z, s, Sx.pos.x, Sx.pos.y, Sx.pos.z)
      x:world_kill_unsaved(x.clock:now() - x.t0 + 200)
    end)
    sim:run_until(function() return killedAt ~= nil end, 60 * 60000)
    sim:expect(killedAt ~= nil, "the world was killed with the pair in the tunnel past the loaded ground (" .. tostring(where) .. ")")
    if not killedAt then return end
    sim:run_for(30000)
    sim:expect(D.frozen == true and Sx.frozen == true, "both were stranded by the kill (evidence: " .. tostring(D.frozen) .. ", " .. tostring(Sx.frozen) .. ")")

    sim:run_until(function() return #rescue.lines >= 1 end, 10 * 60000)
    sim:expect(#stranded.lines >= 1, "the server found them stranded (" .. #stranded.lines .. " lines: " .. tostring((stranded.lines[1] or "none"):sub(-100)) .. ")")
    local rline = rescue.lines[1] or ""
    local rescuer = rline:match("%-> (node_%d+) for")
    sim:expect(rescuer ~= nil and rline:find("by tunnel", 1, true) ~= nil, "and sent a rescue through the tunnel (" .. rline:sub(-110) .. ")")
    local woke = sim:run_until(function() return not D.frozen and not Sx.frozen and D.state ~= "off" and Sx.state ~= "off" end, 40 * 60000)
    sim:expect(woke, "both ran again")
    local function serverDone(j)
      for _, l in ipairs(done.lines) do if l:find("server#", 1, true) and l:find(j .. "$") then return true end end
      return false
    end
    local all = { d, s, rescuer }
    local function home()
      for _, n in ipairs(all) do if n and not atDock(comps[n] and comps[n].pos) then return false end end
      return true
    end
    sim:run_until(function() return home() and serverDone(job) end, 3 * 3600000)
    sim:run_for(3 * 60000)
    sim:expect(serverDone(job), "the order completed (" .. job .. ")")
    for _, n in ipairs(all) do
      if n then
        local p = comps[n] and comps[n].pos
        sim:expect(atDock(p), n .. " ends on a dock (" .. (p and string.format("%d,%d,%d", p.x, p.y, p.z) or "?") .. ")")
      end
    end
    sim:expect(#failed.lines == 0, "no rescue failed (" .. #failed.lines .. ")")
    local last = summary.lines[#summary.lines] or ""
    sim:expect(last:find("0 section%(s%) held") ~= nil, "the ATC holds nothing at the end (" .. last:sub(-80) .. ")")
  end,
}
