"""Does anything bring a stranded turtle BACK? The load-bearing assumption under the whole fleet rescue.

WHY THIS RUN EXISTS. w1-flight-kill-crash-d measured that an unsaved kill leaves a flying miner with its chunk
unloaded AND its computer off, and it never speaks again. The rescue the user ruled for sends a support to the
turtle's area so its chunk ticket loads the chunk, on the assumption that the turtle then boots. Nothing has measured
that assumption. The one case cited as evidence -- node_178 in w3-rescue-flight-kill-a -- does not show it: node_178
booted and REGISTERED at 01:32:39-42 on its own, before it was declared stranded at 01:34:54, and its rescuer's last
logged position was 37 chunks short of it. W3 agrees.

There is indirect evidence for "yes" (the head engineer's node_243, which came back 27 minutes later when something
else loaded its chunk, and node_211 rebooting on reload in payload-g) and none from this exact staging. So this run
stages it exactly and RECORDS the answer. It asserts only that the experiment was validly staged, because a test that
asserts the answer it hopes for is not an experiment.

THE TRICK THAT MAKES IT MEASURABLE, and which the rescue itself cannot use: after the kill the turtle is in an
unloaded chunk, so `computercraft dump` cannot see it and nothing in the world can say where it is. This scenario
knows, because it WATCHED -- it records the real block position from the dump before the kill. That is the
chicken-and-egg W3 and I agreed the rescue has to route around; a scenario is allowed to cheat here, the fleet is not.

THREE ARMS, as the head engineer asked, and one of them is not possible from outside -- see arm 3.

  1  forceload the turtle's own chunk SOON after the restart, and watch for a boot line, a REGISTER and dump "on".
  2  the same after a LONGER gap, because node_243 came back after 27 minutes and time may matter.
  3  the decisive one for W3's design: can a turtle WAKE ITS NEIGHBOUR -- peripheral.wrap on the adjacent block
     returning a computer peripheral, getID(), isOn() false, turnOn() booting it. That needs Lua running ON a turtle,
     which is M7, deliberately not built because no clean way exists to run Lua on a computer from outside. So this
     run measures the nearest thing that IS reachable from the console and that settles the CAPABILITY rather than
     the API: with the chunk loaded, does `computercraft turn-on #<id>` boot it? If that is no, no neighbour can wake
     it either and the rescue needs something else entirely. If it is yes, the remaining question is only whether the
     peripheral API exposes it, which needs a turtle-side probe and its own run.

W1_WAKE_GAP_S sets arm 2's gap (default 1200 game seconds, 20 min). One arm per run: the first forceload loads the
chunk for good, so the "longer gap" arm has to be a separate run with the gap before the forceload.
"""
import glob
import os
import re
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import run as runmod                                   # noqa: E402  - for the run's world folder
from w1_flight_kill_ticket import others_holding          # ONE definition of "is anything else holding this chunk"

NAME = "w1_wake_a_stranded_turtle"

ZONE = {"x1": 1920, "z1": -2624, "x2": 1920, "z2": -2624, "minerCount": 1}
LANE_Y = 200
# Far enough east that the staging is clear of the base AND of the x 224-239 chunk column that does not tick in
# this world. replay-k's four frozen miners were at x 353-552, so this is also the representative ground.
MIN_EAST_X = float(os.environ.get("W1_WAKE_MIN_X") or 400)
# How long to wait, in game seconds, before the forceload. 0 = arm 1 (soon). Set it for arm 2 (a long gap).
WAKE_GAP_S = float(os.environ.get("W1_WAKE_GAP_S") or 0)
# How long to watch after the chunk is loaded before calling it a no.
WATCH_S = float(os.environ.get("W1_WAKE_WATCH_S") or 420)


def steps(ctx):
    ctx.wait_registered(14, 300)
    c = ctx.control

    miners = sorted(int(n.replace("node_", "")) for n, t in (ctx.state().get("turtles") or {}).items()
                    if isinstance(t, dict) and (t.get("role") or "").upper() == "MINER"
                    and n.replace("node_", "").isdigit())
    ctx.expect(bool(miners), "found miners (%s)" % miners)
    if not miners:
        return
    ctx.dispatch("ORDER_MINE", ZONE)

    # ---- stage a miner alone in flight, exactly as w1-flight-kill-crash-d did ----
    flyer = {"id": None, "pos": None}

    def in_flight():
        dump = c.computers()
        loaders = c.chunk_loaders()
        for cid in miners:
            row = dump.get(cid)
            if not (row and row.get("pos") and row["pos"][1] >= LANE_Y and row.get("on")):
                continue
            px, _, pz = row["pos"]
            # WELL CLEAR OF THE BASE, not merely off it. w1-wake-a staged at x 244, which is chunk 15 -- next door to
            # the chunk column at x 224-239 that does not tick in this world, the one turtles freeze at and that T2
            # runs have to forceload. Staging a wake-up test on ground whose neighbours are known not to tick invites
            # a reading about the test world rather than the game. It is also unrepresentative: the four miners this
            # whole card came from froze at x 353-552, out on the lane.
            if px < MIN_EAST_X:
                continue
            if others_holding(cid, px, pz, loaders):
                continue
            flyer["id"], flyer["pos"] = cid, row["pos"]
            return True
        return False

    up = ctx.wait_until(in_flight, 2 * 3600, poll=15)
    ctx.expect(bool(up) and flyer["id"] is not None,
               "a miner is alone in flight above y %d with its computer running (%s at %s)"
               % (LANE_Y, flyer["id"], flyer["pos"]))
    if not up or flyer["id"] is None:
        ctx.note("INCONCLUSIVE: nothing was staged, so nothing was killed")
        return
    cid, (x, y, z) = flyer["id"], flyer["pos"]
    ctx.note("staged: node_%d at %d,%d,%d (chunk %d,%d) -- its REAL position, read from computercraft dump before "
             "the kill, which is the only reason this run knows where to look afterwards" % (cid, x, y, z, x >> 4, z >> 4))
    boots_before = len([l for l in ctx.log_lines("booting ===") if ("node_%d#" % cid) in l])

    # ---- the unsaved kill, the burst's own verb ----
    ctx.note("server_crash: killing the Minecraft process with NO SAVE, then relaunching")
    c.server_crash()
    c.restart_after_crash()
    back = None
    for attempt in range(60):
        try:
            if c.command("list"):
                back = attempt
                break
        except Exception:                                  # noqa: BLE001 - not up yet
            pass
        time.sleep(5)
    ctx.expect(back is not None, "the server came back and answered rcon")
    if back is None:
        return

    # ---- ANCHOR: it really is stranded. Without this the rest measures nothing. ----
    loaded = "passed" in c.command("execute if loaded %d %d %d" % (x, y, z)).lower()
    seen = c.computers().get(cid)
    ctx.note("after the restart: chunk loaded=%s, in the dump=%s" % (loaded, seen))
    ctx.expect(not loaded and not seen,
               "it IS stranded before we try to wake it: chunk not loaded (%s) and absent from the dump (%s) -- if it "
               "had come back on its own there would be nothing here to measure" % (loaded, seen))
    if loaded or seen:
        ctx.note("INCONCLUSIVE: not stranded, so the wake-up was never tested")
        return

    if WAKE_GAP_S:
        ctx.note("ARM 2: waiting %.0f game seconds before loading the chunk, because node_243 came back after 27 "
                 "minutes and time may matter" % WAKE_GAP_S)
        ctx.wait_game(WAKE_GAP_S)
    else:
        ctx.note("ARM 1: loading the chunk straight away")

    # ---- load the area its chunk is in, and prove the load took ----
    #
    # AN AREA, NOT THE ONE CHUNK, and this is not belt-and-braces. The head engineer measured replay-k's four late
    # miners booting 21-27 minutes after an unsaved kill, and three of them logged "JOURNAL DISAGREES WITH GPS" by 12,
    # 2 and 17 blocks; their reading is that the world rolls back to its last SAVE while CC's own files do not. So the
    # position I recorded from the dump is where the turtle was AT THE KILL, and after the restart it may stand up to
    # ~17 blocks away -- which can be over a chunk border. Forceloading the single chunk would then load a chunk the
    # turtle is not in, it would never wake, and this run would report a confident false "a chunk load is not enough".
    # +/-2 chunks covers that drift with room to spare.
    cx, cz = x >> 4, z >> 4
    ctx.note("forceload %d,%d..%d,%d (chunks %d,%d..%d,%d): %s"
             % ((cx - 2) * 16, (cz - 2) * 16, (cx + 2) * 16, (cz + 2) * 16, cx - 2, cz - 2, cx + 2, cz + 2,
                c.command("forceload add %d %d %d %d"
                          % ((cx - 2) * 16, (cz - 2) * 16, (cx + 2) * 16 + 15, (cz + 2) * 16 + 15)).strip()[:100]))
    # WAIT FOR IT. `forceload add` only MARKS the chunks; the server loads them over following ticks, and
    # `execute if loaded` asks whether the chunk is loaded AND ticking. Run w1-wake-a checked immediately, got False
    # from a forceload whose own reply said "Marked ... to be force loaded", and the guard correctly refused to
    # measure a wake-up that had never been offered a loaded chunk. That refusal was the run working as intended; the
    # missing wait was the bug.
    now_loaded = False
    for attempt in range(12):
        now_loaded = "passed" in c.command("execute if loaded %d %d %d" % (x, y, z)).lower()
        if now_loaded:
            ctx.note("the chunk reported loaded %d s after the forceload" % (attempt * 5))
            break
        time.sleep(5)
    if not now_loaded:
        # Say which of the two it is, rather than leaving a bare False. `forceload query` answers whether the mark is
        # even there, which separates "the server refused the mark" from "the mark is there and the chunk still is
        # not ticking" -- and the second is the known dead-column shape in this world.
        ctx.note("forceload query at the position: %s" % c.command("forceload query %d %d" % (x, z)).strip()[:160])
        try:
            ctx.note("chunk status: %s" % c.t2("chunk status"))
        except Exception as e:                           # noqa: BLE001
            ctx.note("chunk status unavailable: %s" % e)
    ctx.expect(now_loaded,
               "the forceload actually loaded the chunk it was in at the kill (%s, after up to 60 s of waiting) -- a "
               "wake-up that was never offered a loaded chunk is not a reading about waking" % now_loaded)
    if not now_loaded:
        return

    # ---- IS IT EVEN THERE? Asked of the SAVE, because the live view cannot tell. ----
    #
    # w1-wake-b had to end INCONCLUSIVE: the chunk was loaded and the turtle still never appeared, and from inside the
    # run "it did not wake" and "it is not there" look identical. The answer came afterwards, from reading the saved
    # world: node_183 was in NO saved chunk, while its three dock-mates were exactly where expected. That is the
    # instrument that works, so the run now carries it instead of leaving a human to go and look.
    #
    # save-all flush first, or the scan reads a save that predates the restart. It is an intervention and is recorded
    # as one; here it changes nothing the fleet does, it only makes the world on disk match the world in memory.
    present = None
    try:
        ctx.note("save-all flush: %s" % c.command("save-all flush").strip()[:100])
        time.sleep(10)
        sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        import scan_world_for_computer as scan          # noqa: E402  - the same tool, one definition
        world = os.path.join(runmod.run_dir(ctx.run_id), "world")
        hits = {}
        for region in sorted(glob.glob(os.path.join(world, "region", "*.mca"))):
            for ccx, ccz, rawc in scan.chunks_of(region):
                at = 0
                while True:
                    at = rawc.find(scan.CID, at)
                    if at < 0:
                        break
                    val = struct.unpack(">i", rawc[at + len(scan.CID):at + len(scan.CID) + 4])[0]
                    if val in (cid,) + tuple(m for m in miners if m != cid):
                        hits.setdefault(val, []).append((ccx, ccz))
                    at += 1
        present = cid in hits
        # THE CONTROL, every time. The tool's first version read the value one byte early and reported every turtle
        # missing, including three that were plainly at their docks. An absence is worth nothing unless ids known to
        # be present are found in the same pass.
        others = {m: len(v) for m, v in hits.items() if m != cid}
        ctx.note("SAVED-WORLD SCAN: node_%d present=%s (chunks %s); control siblings found=%s"
                 % (cid, present, hits.get(cid, [])[:3], others or "NONE"))
        ctx.expect(bool(others),
                   "the scan found at least one turtle it SHOULD find (%s) -- without a positive control, 'node_%d is "
                   "absent' could just mean the scan does not work" % (others or "none", cid))
    except Exception as e:                               # noqa: BLE001
        ctx.note("saved-world scan unavailable: %s" % e)

    # AND WHERE IS IT REALLY? Once a chunk is loaded its computer appears in the dump, so this is the first chance
    # since the kill to ask the world where the turtle actually stands -- which also measures the rollback the head
    # engineer inferred, rather than taking it on trust.
    found = None
    for _ in range(6):
        row = c.computers().get(cid)
        if row and row.get("pos"):
            found = row
            break
        time.sleep(10)
    if found:
        fx, fy, fz = found["pos"]
        ctx.note("IN THE DUMP after the load: at %d,%d,%d, on=%s. At the kill it was %d,%d,%d, so it moved %d blocks "
                 "(chunk %d,%d vs %d,%d) -- a non-zero figure here IS the save rollback, measured"
                 % (fx, fy, fz, found.get("on"), x, y, z,
                    abs(fx - x) + abs(fy - y) + abs(fz - z), fx >> 4, fz >> 4, cx, cz))
    else:
        ctx.note("NOT IN THE DUMP even with its chunk loaded -- so either the rollback put it outside the loaded "
                 "area, or a computer in a loaded chunk is not listed until it runs. Either way the wake-up reading "
                 "below is INCONCLUSIVE rather than a no.")

    # ---- THE MEASUREMENT: does a loaded chunk alone bring it back? ----
    def awake():
        row = c.computers().get(cid) or {}
        return bool(row.get("on"))

    woke = ctx.wait_until(awake, WATCH_S, poll=15)
    row = c.computers().get(cid) or {}
    boots_after = len([l for l in ctx.log_lines("booting ===") if ("node_%d#" % cid) in l])
    regs = len([l for l in ctx.log_lines("Registered successfully") if ("node_%d#" % cid) in l])
    ctx.note("CHUNK LOAD ALONE, after %.0f s of watching: in the dump=%s, on=%s, new boot lines=%d, REGISTER lines=%d"
             % (WATCH_S, row or None, row.get("on"), boots_after - boots_before, regs))
    chunk_woke_it = bool(woke) or boots_after > boots_before

    # ---- and if not, can it be turned on at all? (arm 3, as far as the console reaches) ----
    turn_on_woke_it = None
    if not chunk_woke_it:
        ctx.note("chunk load alone did NOT wake it, so asking whether it can be woken at all: "
                 "computercraft turn-on #%d" % cid)
        ctx.note("turn-on reply: %s" % c.command("computercraft turn-on #%d" % cid).strip()[:160])
        turned = ctx.wait_until(awake, 180, poll=10)
        boots_now = len([l for l in ctx.log_lines("booting ===") if ("node_%d#" % cid) in l])
        turn_on_woke_it = bool(turned) or boots_now > boots_after
        ctx.note("AFTER turn-on: on=%s, new boot lines=%d"
                 % ((c.computers().get(cid) or {}).get("on"), boots_now - boots_before))

    # ---- RECORDED, not asserted ----
    if chunk_woke_it:
        verdict = ("LOADING THE CHUNK IS ENOUGH: node_%d booted and came back once its own chunk was loaded, with no "
                   "other help. W3's rescue can rest on a ticket alone." % cid)
    elif turn_on_woke_it:
        verdict = ("A LOADED CHUNK IS NOT ENOUGH, BUT IT CAN BE TURNED ON: node_%d stayed off with its chunk loaded "
                   "and booted when told to. So the rescue needs something that switches it on rather than only "
                   "loading it -- and since an adjacent computer is what a turtle can reach, the next question is "
                   "whether the peripheral API exposes turnOn() to a neighbour (needs a turtle-side probe, M7)." % cid)
    elif present is False:
        # THE ANSWER w1-wake-b COULD NOT GIVE FROM INSIDE THE RUN. The saved world has no block entity with this id
        # anywhere, and the same pass found sibling turtles that ARE there, so the scan works. Nothing was asleep to
        # wake: the unsaved kill removed the turtle. This is the outcome the rescue cannot design around, because no
        # ticket, no neighbour and no turnOn reaches something that does not exist.
        verdict = ("DELETED, NOT ASLEEP: node_%d is in no saved chunk of this world, while sibling turtles were found "
                   "in the same scan. The unsaved kill removed the turtle; its computer FOLDER survives on disk, so "
                   "the id and journal remain while the machine does not. A rescue cannot recover it -- the fleet has "
                   "to notice the loss and replace it." % cid)
    elif not found:
        # STILL INCONCLUSIVE, but now only when the scan could not speak either -- it was unavailable, or it had no
        # positive control. "It did not wake" and "we looked in the wrong place" are indistinguishable from inside
        # the run, and a confident no would be the most expensive wrong answer available: W3 would redesign the
        # rescue around it.
        verdict = ("INCONCLUSIVE: node_%d never appeared in the dump with chunks %d,%d..%d,%d loaded, and the "
                   "saved-world scan did not settle it either (present=%s). Nothing here distinguishes 'did not wake' "
                   "from 'not where we looked'." % (cid, cx - 2, cz - 2, cx + 2, cz + 2, present))
    else:
        verdict = ("IT COULD NOT BE WOKEN AT ALL: it was listed in the dump at %s with its chunk loaded, turn-on was "
                   "issued, and node_%d never booted. If this holds up, a stranded flyer cannot be recovered by "
                   "anything in the world and the rescue as designed cannot work." % (found.get("pos"), cid))
    ctx.note("WAKE-UP VERDICT (arm %s): %s" % ("2, gap %.0fs" % WAKE_GAP_S if WAKE_GAP_S else "1, immediate", verdict))
    ctx.expect(True, "the experiment produced a reading: %s" % verdict)
