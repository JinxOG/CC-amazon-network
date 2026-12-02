-- W3, the fleet rescue (the user's ruling, 2026-12-01; the Head Engineer's design review). T2 w1-flight-kill-crash-d,
-- replay-k (node_269/449/461/487) and payload-i: an UNSAVED kill strands a miner flying a sky lane away from any loader:
-- its chunky ticket does not come back, its chunk is not loaded, and its computer never runs again. The server notices
-- the silence (120 s, counted from when it could have heard it), and sends an idle support along the miner's own
-- route; the support's ticket loads the miner's chunk, the miner wakes and registers, the server tells the support,
-- and the support flies home.
--
-- Here: one mine order; while the miner flies its sky lane outside the base, the world is killed unsaved
-- (world_kill_unsaved). CHECKS: the miner was stranded (frozen after the kill -- evidence the fault bit); the server
-- logged it STRANDED and sent a rescue to a support; the miner ran again; the rescuer was told it is done and came home
-- to its dock; no "rescue_failed"; the ATC holds nothing at the end.
-- WITHOUT THE RESCUE the miner stays frozen to the end: "the miner ran again" fails.
local function node(sim, role)
  for _, c in ipairs(sim.sched.computers) do if c.role == role then return c end end
end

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

-- Outside every loaded ground the sim knows -- its base_loaded box is loaded by WHOLE chunks, so x up to 271 and z up
-- to -2753 are still loaded (the first run killed at 271,200,-2813 and nothing froze) -- and the server's base box.
local function outside(p) return p and p.y and p.y >= 150 and (p.x > 300 or p.x < 90 or p.z > -2730 or p.z < -2870) end

return {
  world = "synthetic",
  seed = 1,
  miners = 1,
  atc = true,
  preset_docks = true,
  steps = function(sim)
    local disp = sim:capture_log("Dispatched job_")
    local stranded = sim:capture_log("STRANDED: ")
    local rescue = sim:capture_log("Rescue job_")
    local heard = sim:capture_log("heard again -- rescuer")
    local failed = sim:capture_log("rescue_failed")
    local summary = sim:capture_log("section(s) held")
    local area = sim.world:meta().areas[1]
    sim:run_for(120000)
    sim:dispatch{ type = "ORDER_MINE", params = { x1 = area.x1, z1 = area.z1, x2 = area.x1, z2 = area.z1, minerCount = 1 } }
    sim:run_until(function() return #disp.lines >= 1 end, 10 * 60000)
    local miner = node(sim, "miner")
    sim:expect(miner ~= nil and #disp.lines >= 1, "a miner was dispatched")
    if not miner then return end

    -- THE FAULT: killed unsaved while it flies a sky lane outside the base.
    local killedAt, where
    sim:watch(function() return outside(miner.pos) end, function(x)
      killedAt = x.clock:now()
      where = string.format("%d,%d,%d", miner.pos.x, miner.pos.y, miner.pos.z)
      x:world_kill_unsaved(x.clock:now() - x.t0 + 200)
    end)
    sim:run_until(function() return killedAt ~= nil end, 60 * 60000)
    sim:expect(killedAt ~= nil, "the world was killed with the miner on a sky lane outside the base (" .. tostring(where) .. ")")
    if not killedAt then return end
    sim:run_for(30000)
    local L = sim.sched.loading
    local mp = miner.pos or {}
    local mcx, mcz = math.floor((mp.x or 0) / 16), math.floor((mp.z or 0) / 16)
    local holders = {}
    for identity, tk in pairs(L.tickets) do
      if math.abs(mcx - tk.cx) <= tk.r and math.abs(mcz - tk.cz) <= tk.r then
        holders[#holders + 1] = tostring(identity) .. "(" .. tostring(tk.owner and tk.owner.role) .. ")"
      end
    end
    sim:expect(miner.frozen == true and miner.state == "off", string.format(
      "the miner was stranded by the kill (evidence: frozen %s, state %s, at %s,%s,%s, chunk %d,%d loaded %s by %s)",
      tostring(miner.frozen), tostring(miner.state), tostring(mp.x), tostring(mp.y), tostring(mp.z), mcx, mcz,
      tostring(L:is_loaded(mcx, mcz)), table.concat(holders, " ")))

    sim:run_until(function() return #stranded.lines >= 1 and #rescue.lines >= 1 end, 10 * 60000)
    local mid = miner.name or ("node_" .. tostring(miner.id))
    sim:expect(#stranded.lines >= 1, "the server found it stranded (" .. tostring((stranded.lines[1] or "none"):sub(-110)) .. ")")
    local rline = rescue.lines[1] or ""
    local rescuer = rline:match("%-> (node_%d+) for")
    sim:expect(rescuer ~= nil, "and sent a support to rescue it (" .. rline:sub(-110) .. ")")

    local woke = sim:run_until(function() return not miner.frozen and miner.state ~= "off" end, 40 * 60000)
    sim:expect(woke, "the miner ran again")
    sim:run_until(function() return #heard.lines >= 1 end, 10 * 60000)
    sim:expect(#heard.lines >= 1, "the rescuer was told it is done (" .. tostring((heard.lines[1] or "none"):sub(-100)) .. ")")
    local comps = {}
    for _, c in ipairs(sim.sched.computers) do comps[c.name] = c end
    local home = sim:run_until(function() return rescuer and comps[rescuer] and atDock(comps[rescuer].pos) end, 60 * 60000)
    local rp = rescuer and comps[rescuer] and comps[rescuer].pos
    sim:expect(home, "the rescuer came home to its dock (" .. (rp and string.format("%d,%d,%d", rp.x, rp.y, rp.z) or "?") .. ")")
    sim:run_for(3 * 60000)
    sim:expect(#failed.lines == 0, "no rescue failed (" .. #failed.lines .. ")")
    local last = summary.lines[#summary.lines] or ""
    sim:expect(last:find("0 section%(s%) held") ~= nil, "the ATC holds nothing at the end (" .. last:sub(-80) .. ")")
  end,
}
