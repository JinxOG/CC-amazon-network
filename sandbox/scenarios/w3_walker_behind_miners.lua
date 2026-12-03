-- W3, 2026-12-02 (T2 shakeout-24h-d, pin aaacf04): the restart burst left node_230, a support, rebooted out in the tunnel. It
-- walked back the way it came and stood at the shaft's foot asking for its climb. Departing deliveries waited for the cell it
-- stood in, miners waited behind those deliveries, and it was held back "after an older request" behind the miners: nothing
-- went in or out of the base again.
--
-- Here: one pair out to 196,67,-2761, switched off out in the tunnel. A stand-in holds J1 while a second pair (to 182,67,-2741: the
-- same way out) and then the miners ask to leave; the first pair is switched on, its support walks back to the shaft's foot and
-- asks last; the stand-in lets J1 go.
-- CHECKS: the walker and at least four departures were waiting when J1 came free (evidence);
-- nobody waits 12 min for the ATC; the support ends on its dock; the miners got out of the base and the deliveries were done.
-- Control: on aaacf04 the support waits "after an older request" to the end.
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

local DEST = { x = 196, y = 67, z = -2761 }
local MINERS = 6

return {
  world = "synthetic",
  seed = 1,
  miners = MINERS,
  atc = true,
  preset_docks = true,
  steps = function(sim)
    local dispatched = sim:capture_log("Dispatched job_")
    local done = sim:capture_log("Job complete: job_")
    local retrace = sim:capture_log("retracing the")
    local waits = sim:capture_log("Still waiting")
    sim:storage_set("minecraft:cobblestone", 100000)
    sim:storage_set("minecraft:chest", 10000)
    sim:run_for(180000)
    local comps = {}
    for _, c in ipairs(sim.sched.computers) do comps[c.name] = c end
    local function order()
      sim:dispatch{ type = "ORDER_DELIVERY", params = { items = { { name = "minecraft:cobblestone", count = 33 } }, destination = DEST } }
    end
    order()
    sim:run_until(function() return #dispatched.lines >= 1 end, 120000)
    local job, d, s = (dispatched.lines[1] or ""):match("Dispatched (job_%d+) %[DELIVER%] %-> (node_%d+)%s+support job_%d+ %-> (node_%d+)")
    sim:expect(job ~= nil, "a pair was dispatched")
    if not job then return end
    sim:run_until(function()
      local p = comps[s].pos
      return p and p.y == 60 and p.z >= -2790
    end, 30 * 60000)
    sim:shutdown(s); sim:shutdown(d)
    local seq = 990100
    local function ghost(t)
      seq = seq + 1
      sim:send_radio(7, 1, string.format('{type="%s",from="node_fake",to="atc",seq=%d,ts=0,payload={sec="J1",ch=1}}', t, seq), { from = "node_11" })
    end
    local function hold(ms)                                -- the stand-in keeps its section by saying so
      for _ = 1, math.ceil(ms / 20000) do ghost("ATC_ENTER"); sim:run_for(20000) end
    end
    ghost("ATC_ENTER"); sim:run_for(2000)
    sim:dispatch{ type = "ORDER_DELIVERY", params = { items = { { name = "minecraft:cobblestone", count = 33 } }, destination = { x = 182, y = 67, z = -2741 } } }
    hold(20000)
    local a = sim.world:meta().areas[1]
    sim:dispatch{ type = "ORDER_MINE", params = { x1 = a.x1, z1 = a.z1, x2 = a.x2, z2 = a.z2, minerCount = MINERS } }
    hold(200000)
    sim:reboot(s); sim:reboot(d)
    local atFoot
    for _ = 1, 60 do
      local p = comps[s].pos
      atFoot = p and p.x == 144 and p.y == 60 and p.z == -2813
      if atFoot then break end
      hold(10000)
    end
    sim:expect(atFoot, s .. " rebooted out in the tunnel and walked back to the shaft's foot")
    if not atFoot then return end
    hold(40000)
    local queued, walkerWaits = {}, false                   -- who was waiting when J1 came free
    for _, l in ipairs(waits.lines) do
      local n = l:match("(node_%d+)#")
      if n and l:find("ATC: departure", 1, true) then queued[n] = true end
      if n == s and l:find("back the way I came waiting", 1, true) then walkerWaits = true end
    end
    local nq = 0
    for _ in pairs(queued) do nq = nq + 1 end
    ghost("ATC_LEAVE")
    local tFree = sim.clock:now()
    local miners = {}
    local function outside()
      local n = 0
      for _, l in ipairs(dispatched.lines) do
        local m = l:match("%[MINE%] %-> (node_%d+)")
        local p = m and comps[m].pos
        if p and p.y and p.y >= 150 then miners[m] = true end
      end
      for _ in pairs(miners) do n = n + 1 end
      return n
    end
    sim:run_until(function() return outside() >= 3 and atDock(comps[s].pos) end, 40 * 60000)
    local tOut = sim.clock:now() - tFree
    sim:run_for(15 * 60000)

    local long = {}
    for _, l in ipairs(waits.lines) do
      local secs = tonumber(l:match("Still waiting (%d+)s"))
      if secs and secs >= 720 and l:find("ATC", 1, true) then long[#long + 1] = l end
    end
    sim:expect(walkerWaits and nq >= 4, nq .. " turtles were waiting to leave and the walker for its climb when J1 came free (" .. tostring(walkerWaits) .. ")")
    sim:expect(#long == 0, "nobody waited 12 min for the ATC (" .. #long .. ": " .. tostring((long[1] or ""):sub(-150)) .. ")")
    local p = comps[s].pos
    sim:expect(atDock(p), s .. " ends on a dock (" .. (p and string.format("%d,%d,%d", p.x, p.y, p.z) or "?") .. ")")
    sim:expect(outside() >= 3, string.format("%d miners got out, the walker home and 3 of them out %.0f min after J1 was free", outside(), tOut / 60000))
    local n = 0
    for _, l in ipairs(done.lines) do if l:find("server#", 1, true) then n = n + 1 end end
    sim:expect(n >= 2, n .. " job(s) done")
  end,
}
