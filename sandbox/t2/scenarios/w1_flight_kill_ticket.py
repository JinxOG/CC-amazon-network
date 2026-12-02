"""W1: does anything hold a flying miner's chunk across a hard server kill? The last blocker before the 24 h.

THE FAILURE (head engineer, from shakeout-replay-k, d87d86f, 20 ticks). 156 of 160 turtles fine -- 0 timer waits, 0
jams, 0 stale holds, 0 "Server unreachable" -- and the only four failures were MINERS, frozen in flight at sky height
and silent from the restart burst to the end of the run:

    node_269 552,210,-2425   node_461 552,210,-2253   node_487 552,210,-2635   node_449 353,210,-2813

W3's journal evidence, which settles WHAT happened and leaves only WHY: all four journal.dat files were last written at
the instant of the burst's first kill, none wrote again, and of every computer with a journal in the world these four and
only these four stopped there. Every other turtle wrote again, so it ran. The same shape appeared in payload-i: 8 miners
in the sky, silent from about 0:33.

MY OWN EARLIER MEASUREMENT IS THE OTHER HALF, and it is why this is worth a run rather than an opinion. In
w1-lane-ticket-d a miner flew the whole lane holding its OWN Forge chunk ticket -- 11 of 11 in-flight readings, computer
running, chunk loaded -- so while it is RUNNING a flying miner keeps its own chunk up and needs nobody's help.

That makes the suspected mechanism circular, which is exactly why it would strand a turtle for good: the ticket is held
by a running computer, and a computer can only run if its chunk is loaded. Kill the process while the miner is in flight
and nothing is left to hold the chunk; when the world comes back nothing loads it; so the computer never ticks, never
runs, and never re-acquires the ticket.

WHAT IS UNKNOWN AND MEASURED HERE, in the head engineer's words: does ANYTHING hold that chunk across the kill -- the
turtle's own chunky upgrade, Advanced Peripherals' saved tickets (chunkLoadValidTime 600), or the second chunk-loader
mod? Note the kill is `Control.server_crash`, which kills the Minecraft process WITHOUT SAVING, so a ticket AP never
wrote cannot be restored.

THIS ASSERTS ONLY THAT THE EXPERIMENT WAS VALIDLY STAGED. What happens after the kill is RECORDED for a human, because a
test that asserts the answer it expects is not an experiment -- and either outcome is worth having. If something does
hold the chunk, the four frozen miners have another cause and I would rather know that than confirm a tidy story.

1x, and one kill rather than the burst's five: if the first kill strands a flying miner, the other four add nothing but
time; if it does not, the burst is the wrong suspect anyway.

WHAT THE THIRD SLOT (w1-flight-kill-crash-c) TAUGHT, written down because all three of its faults were mine:

1. The "nothing else is holding this chunk" check counted the FLYER ITSELF. `chunk list` reports a flying miner among the
   ticket holders -- that is this card's own premise, measured in w1-lane-ticket-d -- so the check could not be satisfied
   by any position in the world. It now excludes the miner's own ticket, which is the subject of the measurement rather
   than a confound.
2. It staged a miner at sky height over the BASE (171,200,-2813) while still climbing out, with 17 other turtles' parked
   loaders in that same chunk. Height alone is satisfied by the climb, so "alone" is now part of what the run WAITS for
   instead of only what it checks afterwards.
3. It crashed the server anyway after both staging checks had failed, which is the most expensive possible way to
   produce no reading. A failed stage now returns before the kill.
"""
import os
import re
import time

NAME = "w1_flight_kill_ticket"

# Far enough east that the miner is a long way from the base and from any other
# turtle's loader when the kill lands -- the condition all four failures shared.
ZONE = {"x1": 1920, "z1": -2624, "x2": 1920, "z2": -2624, "minerCount": 1}

# y 200, NOT 150. W3's sharper measurement of replay-k splits the outcome by
# height, and the split is the whole mechanism:
#   y 185, over their sectors BESIDE THEIR OWN PLACED LOADERS -- node_245, 415,
#          427 -- all three resumed at once after the restarts;
#   y 210, on the sky lanes with the loader CARRIED -- node_269, 449, 461, 487
#          and node_243 -- all five froze at the kill second.
# So the discriminator is not "in flight", it is whether anything other than the
# turtle's own running computer is holding that chunk. A threshold of 150 would
# have accepted a y-185 miner beside its placed loader and answered a different
# question entirely.
LANE_Y = 200
SETTLE_GAME_S = 240

# Which kill to use. The spec owner asked for both, separately:
#   crash   -- Control.server_crash: kills the Minecraft process with NO SAVE,
#              which is what the shakeout's restart_burst5 does. A ticket AP
#              never wrote cannot be restored.
#   restart -- Control.world_restart: a clean stop that SAVES, then a start.
# They are different questions and the answer may differ, so the run id says
# which was used and the report records it.
KILL_MODE = (os.environ.get("W1_KILL_MODE") or "crash").strip().lower()


def others_holding(cid, x, z, loaders):
    """Chunk tickets within 2 chunks that are NOT this miner's own.

    EXCLUDING ITSELF IS THE WHOLE POINT. `chunk list` reports a flying miner
    among the ticket holders -- that is my own run w1-lane-ticket-d's finding
    and the premise of this card -- so a check that counted every ticket near
    the turtle counted the turtle, and could never be satisfied by any
    position in the world. Run crash-c failed on exactly that.

    What the card needs is whether anything OTHER than its own running
    computer is holding the chunk up, because that is W3's split: a miner
    over its own sector sits beside a loader standing in the world and
    resumed in every case they measured; a miner on the lane carries its
    loader and has nothing but itself."""
    near = []
    for l in loaders:
        try:
            lid = int(l.get("computer"))
        except (TypeError, ValueError):
            lid = None
        lx, lz = l.get("chunk_x"), l.get("chunk_z")
        if lx is None or lz is None or lid == cid:
            continue
        if max(abs(lx - (x >> 4)), abs(lz - (z >> 4))) <= 2:
            near.append((lid, lx, lz))
    return near


def steps(ctx):
    ctx.wait_registered(14, 300)
    c = ctx.control

    miners = sorted(int(n.replace("node_", "")) for n, t in (ctx.state().get("turtles") or {}).items()
                    if isinstance(t, dict) and (t.get("role") or "").upper() == "MINER"
                    and n.replace("node_", "").isdigit())
    ctx.expect(bool(miners), "found miners (%s)" % miners)
    if not miners:
        return

    # THE ARRIVALS SIDE MUST BE MADE TO TICK, or the recovery below measures the test world instead of the fleet.
    # The chunk column at x 224-239 beside the arrivals hole does not tick in this world: turtles freeze at
    # 228,67,-2801 and reboot. A turtle coming home the proper way comes down THAT hole, so without this the flight
    # home would fail for a reason that has nothing to do with the code under test. Recorded as an intervention,
    # which it is -- and live must load this area by its own means.
    ctx.note("forceload of the arrivals column: %s" % c.command("forceload add 224 -2801").strip()[:120])

    ctx.dispatch("ORDER_MINE", ZONE)

    # ---- find a miner actually in flight at sky height, from the GAME ----
    # control.computers() is computercraft dump: the real block position and
    # whether the computer is RUNNING. /state would give a lagging reported
    # position, which is the mistake that cost run w1-lane-ticket-a.
    flyer = {"id": None, "pos": None, "near": None}

    def in_flight():
        # ALONE as well as high. Crash-c staged node_183 at 171,200,-2813, which
        # is sky height over the BASE: it had not departed, it was climbing, and
        # 17 other turtles' loaders were parked in that same chunk. Height alone
        # is satisfied by the climb out, so the condition the card is about --
        # nothing but the turtle holding its chunk -- has to be part of WAITING,
        # not only of checking afterwards. Otherwise the wait ends at the first
        # moment that looks right and the check then refuses it.
        dump = c.computers()
        loaders = c.chunk_loaders()
        for cid in miners:
            row = dump.get(cid)
            if not (row and row.get("pos") and row["pos"][1] >= LANE_Y and row.get("on")):
                continue
            px, _, pz = row["pos"]
            near = others_holding(cid, px, pz, loaders)
            if near:
                continue
            flyer["id"], flyer["pos"], flyer["near"] = cid, row["pos"], near
            return True
        return False

    up = ctx.wait_until(in_flight, 2 * 3600, poll=15)
    ctx.expect(bool(up) and flyer["id"] is not None,
               "a miner is in flight above y %d with its computer running and NOTHING ELSE holding its chunk (%s at %s) "
               "-- on the ground, at its dock, or still climbing over the base beside everyone's parked loaders, this "
               "would be testing something else entirely" % (LANE_Y, flyer["id"], flyer["pos"]))
    if not up or flyer["id"] is None:
        ctx.note("INCONCLUSIVE: no miner was ever alone at sky height, so nothing was staged and nothing was killed")
        return

    cid, pos = flyer["id"], flyer["pos"]
    x, y, z = pos
    ctx.note("staged: node_%d in flight at %d,%d,%d" % (cid, x, y, z))

    # ---- and that it holds its OWN ticket and its chunk is up, BEFORE the kill ----
    # Re-read rather than trust the wait: loaders get placed and picked up while
    # we are talking to the server, so the state at the kill is the one that counts.
    loaded_before = "passed" in c.command("execute if loaded %d %d %d" % (x, y, z)).lower()
    loaders_before = c.chunk_loaders()
    ticket_before = cid in {int(l.get("computer")) for l in loaders_before}
    near = others_holding(cid, x, z, loaders_before)
    ctx.note("before the kill: chunk loaded=%s, holds its own ticket=%s, OTHER ticket holders within 2 chunks=%s"
             % (loaded_before, ticket_before, near or "none"))
    ctx.expect(not near,
               "NOTHING ELSE is holding this chunk at the kill (other holders within 2 chunks: %s) -- a miner beside a "
               "placed loader resumed in every case W3 measured, so staging that case would answer a different question"
               % (near or "none"))
    ctx.expect(loaded_before,
               "its chunk is loaded before the kill (%s) -- if it were already down, the kill would not be what "
               "stranded it and this run would say nothing" % loaded_before)

    # DO NOT KILL A SERVER THE RUN CANNOT READ A VERDICT FROM. Crash-c failed both
    # of these and crashed the server anyway, costing a slot to produce no reading:
    # after a failed stage the kill cannot answer the question, and a crashed server
    # is the most expensive way to say "inconclusive".
    if near or not loaded_before:
        ctx.note("INCONCLUSIVE: staging invalid at the kill, so the server was left alone")
        return

    # ---- THE TEST: kill the Minecraft process unsaved, then relaunch ----
    if KILL_MODE == "restart":
        ctx.note("CLEAN world_restart (the world is SAVED), then a start on the same run folder")
        c.world_restart()
    else:
        ctx.note("server_crash: killing the Minecraft process with NO SAVE, the burst's own verb, then relaunching")
        c.server_crash()
        c.restart_after_crash()

    # WAIT FOR THE SERVER TO ANSWER BEFORE ASKING FOR THE GAME CLOCK.
    #
    # Run w1-flight-kill-crash died here with "no game time from the server":
    # ctx.gametime retries 8 times at 3 s, so it gives up after 24 seconds, and a
    # relaunched server needs longer than that to accept rcon. Control.command
    # reconnects on its own (it nulls _rcon and retries), so poll it directly
    # until the server speaks, then use the clock.
    back = None
    for attempt in range(60):                     # up to ~5 minutes of real time
        try:
            if c.command("list"):
                back = attempt
                break
        except Exception:                          # noqa: BLE001 - not up yet
            pass
        time.sleep(5)
    ctx.note("server answered rcon again after about %s s" % ("%d" % (back * 5) if back is not None else ">300"))
    ctx.expect(back is not None,
               "the server came back and answered rcon -- without that, nothing below is a reading about the turtle")
    if back is None:
        return

    # ---- THE CHUNK QUESTION, ASKED AT ONCE, BEFORE THE TURTLE CAN MOVE ----
    #
    # This used to be read after SETTLE_GAME_S, and on the clean-restart arm that is long enough for a recovered
    # miner to fly home. Run w1-recovery-proof-a then compared the chunk at the turtle's OLD position against the
    # turtle's LIVE state and called it "CONTRADICTORY: computer running while the game says its chunk is not
    # loaded". Nothing was contradictory: the turtle had come back, flown the sky lane and DOCKED, so the chunk it
    # was killed in had quite properly unloaded behind it. The position in that same note was 167,67,-2806 -- its
    # dock. The run had proved both releases and its own bookkeeping hid it.
    #
    # So the ticket question is asked immediately, where "its chunk" still means where it was killed, and the
    # recovery question is asked after the settle, below.
    loaded_after = "passed" in c.command("execute if loaded %d %d %d" % (x, y, z)).lower()
    row_at_once = c.computers().get(cid) or {}
    running_after = bool(row_at_once.get("on"))
    ctx.note("the instant the server answered: chunk %d,%d loaded=%s, computer in the dump=%s, running=%s"
             % (x >> 4, z >> 4, loaded_after, row_at_once or None, running_after))

    ctx.wait_game(SETTLE_GAME_S)

    # ---- and what it did with itself afterwards ----
    dump_after = c.computers()
    row = dump_after.get(cid) or {}
    pos_after = row.get("pos")
    ticket_after = cid in {int(l.get("computer")) for l in c.chunk_loaders()}
    booted = len([l for l in ctx.log_lines("node_%d" % cid) if "booting ===" in l])
    # CAME BACK AT ALL is a question about the TURTLE, not about the chunk it left. Gating the recovery checks on
    # "its old chunk is still loaded" made a successful fly-home read as "the turtle did not come back".
    came_back = bool(row.get("on")) or running_after or booted > 0

    ctx.note("after the restart: chunk loaded=%s, computer running=%s, position=%s, holds a ticket=%s, boot lines=%d"
             % (loaded_after, running_after, pos_after, ticket_after, booted))
    try:
        ctx.note("chunk status after restart: %s" % c.t2("chunk status"))
    except Exception as e:  # noqa: BLE001
        ctx.note("chunk status unavailable: %s" % e)

    # THE VERDICT, recorded not asserted -- see the header.
    #
    # EACH BRANCH MUST NAME ITS OWN ARM. The first version of this text said a surviving chunk means "a hard kill in
    # flight does NOT strand it and replay-k's four frozen miners have another cause" -- and then ran on the CLEAN
    # restart arm, where no hard kill happened at all. replay-k's burst uses server_crash, the unsaved verb, which
    # w1-flight-kill-crash-d showed DOES strand a flyer. So that sentence would have told a reader the exact opposite of
    # what both runs measured. The two arms are different questions (that is why the spec owner asked for both), and a
    # verdict that does not say which one it came from is worse than no verdict.
    saved = KILL_MODE == "restart"
    if loaded_after and running_after:
        verdict = ("SOMETHING HELD THE CHUNK: its chunk came back loaded and its computer is running. " + (
            "This was the CLEAN restart, which SAVES, so the saved chunk/ticket state was restored -- it says nothing "
            "about an unsaved crash, and nothing about replay-k, whose burst uses server_crash."
            if saved else
            "This was the UNSAVED kill, so something outside the turtle's own running computer held that chunk, and "
            "replay-k's frozen miners need another explanation."))
    elif loaded_after and not running_after:
        verdict = ("CHUNK BACK BUT COMPUTER OFF: the chunk is loaded and the computer did not restart, so the chunk is "
                   "not what stranded it -- something has to turn an off computer back on")
    elif running_after:
        verdict = "CONTRADICTORY: computer running while the game says its chunk is not loaded; re-read before trusting"
    else:
        verdict = ("STRANDED: chunk not loaded and computer not running afterwards. Nothing held this flying miner's "
                   "chunk across a %s, so the ticket is held only by a running computer and a computer can only run in "
                   "a loaded chunk -- it can never recover on its own"
                   % ("CLEAN saved restart, which is the stronger result of the two" if saved else "hard unsaved kill"))
    ctx.note("MECHANISM VERDICT (%s): %s" % (KILL_MODE, verdict))
    ctx.expect(verdict is not None, "the experiment produced a reading: %s" % verdict)

    # ---- AND THEN: DOES IT ACTUALLY GET HOME? The T2 proof of 1.9.174 and 1.9.175. ----
    #
    # w1-flight-restart-b answered the chunk question yes and then found a second fault: the miner came back, booted
    # perfectly, and could not get home. It judged itself "inside the building" from y 200 (isInsideBuilding is a
    # half-space), took the INTERNAL TAXIWAY, landed on the base roof at y 88 -- and then announced "Ready ...
    # Pos:209,88,-2813" as IDLE, so the server dispatched it and job_0206 failed after three departure retries.
    #
    # 1.9.174 routes the sky case into the field-reboot return the fleet already proves every run: the sky holding
    # line and the arrivals hole under the ATC (an ORDINARY arrival, no priority -- W3's ruling). 1.9.175 withholds
    # Ready for every role while the turtle is off its dock and reports RETURNING instead.
    #
    # Anchored on the turtle having come back at all, so a run where nothing returned reports INCONCLUSIVE rather
    # than passing on an empty window.
    if not came_back:
        ctx.note("INCONCLUSIVE for the recovery: the turtle never came back at all (no boot line, not in the dump), "
                 "so there was nothing to watch come home")
        return

    dock = None
    for l in ctx.log_lines("Assigned dock"):
        if ("node_%d#" % cid) in l:
            m = re.search(r"\((-?\d+),(-?\d+),(-?\d+)\)", l)
            if m:
                dock = tuple(int(g) for g in m.groups())
    ctx.note("its dock, from its own registration line: %s" % (dock,))
    ctx.expect(dock is not None,
               "we know where its dock is (%s) -- without that, 'did it get home' cannot be asked of the world" % (dock,))
    if not dock:
        return

    def at_dock():
        row = c.computers().get(cid) or {}
        p = row.get("pos")
        return bool(p and p[0] == dock[0] and p[2] == dock[2] and p[1] == dock[1])

    home = ctx.wait_until(at_dock, 2 * 3600, poll=20)
    row = c.computers().get(cid) or {}
    ctx.note("after the recovery: position=%s, running=%s" % (row.get("pos"), row.get("on")))

    # RULE (b) FIRST, because it holds whether or not the flight succeeds: while it was off its dock it must have
    # said RETURNING rather than Ready. This is the exact line 1.9.175 added.
    held = [l for l in ctx.log_lines("RETURNING, not ready for work") if ("node_%d#" % cid) in l]
    ctx.note("'RETURNING, not ready for work' lines from node_%d: %d" % (cid, len(held)))
    ctx.expect(bool(held),
               "it reported RETURNING instead of Ready while off its dock (%d lines) -- node_183 announced itself "
               "Ready from the base roof and the server dispatched it on that word" % len(held))

    # RULE (a): it came home, and by the proper route rather than straight down.
    jammed = [l for l in ctx.log_lines("could not reach arrivals hole") if ("node_%d#" % cid) in l]
    plunged = [l for l in ctx.log_lines("internal return failed") if ("node_%d#" % cid) in l]
    sky = [l for l in ctx.log_lines("Sky arrival") if ("node_%d#" % cid) in l]
    ctx.note("route evidence for node_%d: sky-arrival lines=%d, 'internal return failed'=%d, "
             "'could not reach arrivals hole'=%d" % (cid, len(sky), len(plunged), len(jammed)))
    ctx.expect(not plunged,
               "it did not try the internal taxiway from the sky (%d 'internal return failed' lines) -- that is the "
               "branch that walked it onto the roof" % len(plunged))
    ctx.expect(bool(home) and at_dock(),
               "and it reached its own dock at %s (now at %s) -- the whole point of both releases"
               % (dock, row.get("pos")))

    # AND ONLY THEN Ready: the first Ready line must come after it docked, not before.
    ready = [l for l in ctx.log_lines("Ready. Fuel") if ("node_%d#" % cid) in l]
    ctx.note("'Ready. Fuel' lines from node_%d after the restart: %d" % (cid, len(ready)))
    for l in ready[-2:]:
        ctx.note("ready line: %s" % l.strip()[-120:])
    offdock_ready = [l for l in ready if ("%d,%d,%d" % (dock[0], dock[1], dock[2])) not in l]
    # SAYING WHAT ZERO MEANS, so this cannot read as proof when it is merely empty. With 1.9.175 the expected count
    # here is ZERO: finishBoot runs once, at boot, and a turtle that boots off its dock reports RETURNING and never
    # logs Ready at all -- it docks later through its job handler, which logs DOCKED instead. So this check can only
    # ever catch a Ready logged from the WRONG PLACE, which is exactly node_183's "Ready ... Pos:209,88,-2813". The
    # positive evidence that rule (b) fired is the RETURNING assertion above, and that it docked is the one before.
    ctx.expect(not offdock_ready,
               "no Ready names anywhere but its own dock (%d Ready lines in all, %d of them away from the dock: %s) "
               "-- zero Ready lines is the EXPECTED result here and is not itself evidence; this check exists to "
               "catch a Ready logged from the roof"
               % (len(ready), len(offdock_ready), [l.strip()[-80:] for l in offdock_ready[:2]] or "none"))
