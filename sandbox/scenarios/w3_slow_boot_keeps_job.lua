-- W3, the Head Engineer's ruling (2026-12-02): A STRANDED TURTLE KEEPS ITS JOB.
--
-- T2 replay-k, re-judged: after a restart burst four miners booted 0.5-6 min late, and at 23:38:06 the server's
-- 5-min "Absent-turtle" requeue took job_0207/0220/0208/0212 from them. Each woke holding its order (its loader in
-- the ground, its sector written down) while its job had gone back to the queue -- the handback conflict. The
-- ruling: while a rescue for a silent turtle is in line or out, the timers leave its job with it; the job goes
-- only on a conclusion (the rescue fails, the turtle says it has no job, or a player releases it).
--
-- This stages it: one miner mid-sector goes down and comes back 9 minutes late, past turtle_timeout's 240 s plus one
-- whole health tick (it runs every 240 s), so the timer is certain to have looked at it while it was silent.
--
-- CHECKS, positives first so an absence cannot pass on a run where nothing happened:
--   * the miner was mid-sector, and booted more than 5 min after the restart (the window really was crossed);
--   * the server found it silent and put a rescue in line or out for it (what holds the job);
--   * its job was never sent back to the queue -- no "Absent-turtle job" line and no "back to queue (from <it>"
--     line from the restart on;
--   * it resumed its own sector, the job completed, no sector done twice, and no rescue failed.
--
-- On the code before the ruling (398034b) "Job job_0001 back to queue (from node_11: turtle_timeout)" appears while it
-- is down. A world restart's absent requeue is covered by the unit tests (test_rescue): the server checks it only
-- every 240 s, so a sim boot must be over 12 min late to reach it, and why replay-k's miners booted that late is not
-- yet measured.
local function node(sim, role)
  for _, c in ipairs(sim.sched.computers) do if c.role == role then return c end end
end

local LATE_MS = 9 * 60000   -- past HEARTBEAT_TIMEOUT (240 s) plus a whole health tick (240 s)

return {
  world = "synthetic",
  seed = 1,
  miners = 1,
  atc = true,
  preset_docks = true,
  steps = function(sim)
    local disp     = sim:capture_log("Dispatched job_")
    local mining   = sim:capture_log("phase: MINING")
    local resumed  = sim:capture_log("resuming sector (")
    local stranded = sim:capture_log("STRANDED: ")
    local absent   = sim:capture_log("Absent-turtle job")
    local back     = sim:capture_log("back to queue (from ")
    local failed   = sim:capture_log("rescue_failed")
    local done     = sim:capture_log("done by")
    local complete = sim:capture_log("Job complete: ")

    sim:run_for(120000)
    local miner = node(sim, "miner")
    sim:expect(miner ~= nil, "found a miner")
    if not miner then return end
    local area = sim.world:meta().areas[1]
    sim:dispatch{ type = "ORDER_MINE",
      params = { x1 = area.x1, z1 = area.z1, x2 = area.x1, z2 = area.z1, minerCount = 1 } }
    sim:run_until(function() return #disp.lines >= 1 end, 10 * 60000)
    local job = disp.lines[1] and disp.lines[1]:match("Dispatched (job_%d+)")
    sim:expect(job ~= nil, "the job was dispatched")
    if not job then return end

    local atWork = sim:run_until(function() return #mining.lines >= 1 end, 4 * 3600000)
    sim:expect(atWork, "the miner reached the MINING phase before the restart (" .. #mining.lines .. " lines)")
    if not atWork then return end
    sim:run_for(60000)

    local mid = miner.name
    local gen0 = miner.gen
    local s0, a0, b0 = #stranded.lines, #absent.lines, #back.lines
    local restartAt = sim.clock:now() + 1000
    -- The miner alone goes down and comes back LATE_MS later (a computer slow to boot). The server keeps running,
    -- so it has the miner online with its job: the timer that would take it is turtle_timeout.
    sim.sched:after(1000, function()
      miner:shutdown()
      local gen = miner.gen
      sim.sched:after(LATE_MS, function() if miner.gen == gen then miner:boot() end end)
    end)

    local cameBack = sim:run_until(function() return miner.gen ~= gen0 and miner.state ~= "off" end, 20 * 60000)
    local lateBy = (sim.clock:now() - restartAt) / 60000
    sim.results.miner_booted_min_after_restart = string.format("%.1f", lateBy)
    sim:expect(cameBack and lateBy > 5, string.format(
      "the miner booted more than 5 min after going down (%.1f min; came back %s)", lateBy, tostring(cameBack)))

    local held = {}
    for i = s0 + 1, #stranded.lines do
      if stranded.lines[i]:find("STRANDED: " .. mid .. " ", 1, true) then held[#held + 1] = stranded.lines[i] end
    end
    sim:expect(#held >= 1, "the server found it silent and put a rescue in for it ("
      .. tostring((held[1] or "none"):sub(-110)) .. ")")

    local saidResume = sim:run_until(function() return #resumed.lines >= 1 end, 15 * 60000)
    sim:expect(saidResume, "it resumed its own sector (" .. tostring((resumed.lines[1] or "none"):sub(-90)) .. ")")

    local finished = sim:run_until(function() return #complete.lines >= 1 end, 6 * 3600000)
    sim:expect(finished, "the job completed after the restart")

    local taken = {}
    for i = a0 + 1, #absent.lines do taken[#taken + 1] = absent.lines[i] end
    for i = b0 + 1, #back.lines do
      if back.lines[i]:find("(from " .. mid .. ":", 1, true) then taken[#taken + 1] = back.lines[i] end
    end
    sim.results.job_taken_lines = #taken
    sim:expect(#taken == 0, "its job was never sent back to the queue (" .. #taken .. ": "
      .. tostring((taken[1] or ""):sub(-110)) .. ")")

    local seen, dupes = {}, 0
    for _, l in ipairs(done.lines) do
      local sx, sz = l:match("Sector %((-?%d+),(-?%d+)%) done by")
      if sx then
        local k = sx .. "," .. sz
        if seen[k] then dupes = dupes + 1 end
        seen[k] = true
      end
    end
    sim:expect(dupes == 0, "no sector was done twice (" .. dupes .. " of " .. #done.lines .. ")")
    sim:expect(#failed.lines == 0, "no rescue failed (" .. #failed.lines .. ")")
  end,
}
