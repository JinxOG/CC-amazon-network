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
"""
import re

NAME = "w1_flight_kill_ticket"

# Far enough east that the miner is a long way from the base and from any other
# turtle's loader when the kill lands -- the condition all four failures shared.
ZONE = {"x1": 1920, "z1": -2624, "x2": 1920, "z2": -2624, "minerCount": 1}

TRAVEL_Y = 150          # the sky lane runs at y 200-210; well above working depth
SETTLE_GAME_S = 240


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

    # ---- find a miner actually in flight at sky height, from the GAME ----
    # control.computers() is computercraft dump: the real block position and
    # whether the computer is RUNNING. /state would give a lagging reported
    # position, which is the mistake that cost run w1-lane-ticket-a.
    flyer = {"id": None, "pos": None}

    def in_flight():
        dump = c.computers()
        for cid in miners:
            row = dump.get(cid)
            if row and row.get("pos") and row["pos"][1] >= TRAVEL_Y and row.get("on"):
                flyer["id"], flyer["pos"] = cid, row["pos"]
                return True
        return False

    up = ctx.wait_until(in_flight, 2 * 3600, poll=15)
    ctx.expect(bool(up) and flyer["id"] is not None,
               "a miner is in flight above y %d with its computer running (%s at %s) -- on the ground or at its dock "
               "this would be testing something else entirely" % (TRAVEL_Y, flyer["id"], flyer["pos"]))
    if not up or flyer["id"] is None:
        ctx.note("INCONCLUSIVE: no miner reached sky height, so nothing was staged")
        return

    cid, pos = flyer["id"], flyer["pos"]
    x, y, z = pos
    ctx.note("staged: node_%d in flight at %d,%d,%d" % (cid, x, y, z))

    # ---- and that it holds its OWN ticket and its chunk is up, BEFORE the kill ----
    loaded_before = "passed" in c.command("execute if loaded %d %d %d" % (x, y, z)).lower()
    ticket_before = cid in {int(l.get("computer")) for l in c.chunk_loaders()}
    ctx.note("before the kill: chunk loaded=%s, listed as holding a ticket=%s" % (loaded_before, ticket_before))
    ctx.expect(loaded_before,
               "its chunk is loaded before the kill (%s) -- if it were already down, the kill would not be what "
               "stranded it and this run would say nothing" % loaded_before)

    # ---- THE TEST: kill the Minecraft process unsaved, then relaunch ----
    ctx.note("killing the Minecraft process (server_crash: no save), then relaunching")
    c.server_crash()
    c.restart_after_crash()
    ctx.wait_game(SETTLE_GAME_S)

    # ---- what came back ----
    loaded_after = "passed" in c.command("execute if loaded %d %d %d" % (x, y, z)).lower()
    dump_after = c.computers()
    row = dump_after.get(cid) or {}
    running_after = bool(row.get("on"))
    pos_after = row.get("pos")
    ticket_after = cid in {int(l.get("computer")) for l in c.chunk_loaders()}
    booted = len([l for l in ctx.log_lines("node_%d" % cid) if "booting ===" in l])

    ctx.note("after the restart: chunk loaded=%s, computer running=%s, position=%s, holds a ticket=%s, boot lines=%d"
             % (loaded_after, running_after, pos_after, ticket_after, booted))
    try:
        ctx.note("chunk status after restart: %s" % c.t2("chunk status"))
    except Exception as e:  # noqa: BLE001
        ctx.note("chunk status unavailable: %s" % e)

    # THE VERDICT, recorded not asserted -- see the header.
    if loaded_after and running_after:
        verdict = ("SOMETHING HELD THE CHUNK: the miner's chunk came back loaded and its computer is running, so a hard "
                   "kill in flight does NOT strand it and replay-k's four frozen miners have another cause")
    elif loaded_after and not running_after:
        verdict = ("CHUNK BACK BUT COMPUTER OFF: the chunk is loaded and the computer did not restart, so the chunk is "
                   "not what stranded it -- something has to turn an off computer back on")
    elif running_after:
        verdict = "CONTRADICTORY: computer running while the game says its chunk is not loaded; re-read before trusting"
    else:
        verdict = ("STRANDED: chunk not loaded and computer not running after the restart. Nothing holds a flying "
                   "miner's chunk across a hard kill, so the ticket is held only by a running computer and a computer "
                   "can only run in a loaded chunk -- it can never recover on its own")
    ctx.note("MECHANISM VERDICT: %s" % verdict)
    ctx.expect(verdict is not None, "the experiment produced a reading: %s" % verdict)
