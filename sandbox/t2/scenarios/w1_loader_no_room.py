"""W1 card "A loader dig with no free slot destroys the loader", LAYER 2 -- making the guard actually FIRE.

WHAT IS AND IS NOT ALREADY PROVEN. The fix (4005f4b, 1.9.126) refuses the retrieval dig when nothing is free and returns
`no_room_for_loader`, leaving the loader STANDING instead of destroyed. The live record says the FAULT is gone: across the 13
days in retention there were about 132 completed sectors -- one loader retrieval each -- with zero `loader_lost_after_dig`.

But there were also zero `no_room_for_loader`, which means THE GUARD HAS NEVER FIRED IN THE WORLD. The pre-approach dump kept
room in all 132, so what is proven live is the absence of the fault, not the behaviour of the refusal. That path rests on a unit
test and two mutants. This run is the attempt to exercise it for real, which is the honest reason the card's layer 2 said NOT
RUN and should not have been left there.

HOW THE PACK IS MADE UNBANKABLE, and why the obvious way no longer works. The field fault was node_139 carrying raw thorium
that had been recorded as protected hardware, so the dump kept it and freed nothing. That route is CLOSED by current code: the
init scan now prints "Slot N holds X -- not hardware, so it will be banked, not protected" and deliberately does not record a
non-hardware item, because recording one filled all four miners with deepslate on 2026-10-03. Reproducing the original
staging would therefore test a bug that has already been fixed somewhere else.

So the pack is filled with a GENUINE hardware name, `enderstorage:ender_chest`. `equipment.isHardwareItem` returns true for
it, `shouldDump` keeps anything whose name is in protectedItemNames, and the ore chest's name is there because the miner
carries one in slot 16. The dump therefore banks nothing, every mining slot stays occupied, and the retrieval dig meets a full
pack -- which is exactly the state the guard exists for.

THE STAGING IS ARTIFICIAL AND THE CODE PATH IS REAL. No miner would carry nine ender chests. What this run exercises is
`freeSlots == 0` at the instant of the dig, reached by a route the fleet can genuinely reach (an unbankable pack), and the
refusal, the surviving loader and the absence of a destroyed one are all real behaviour. Said plainly rather than dressed up as
a field reproduction.

AND IT MAY NOT GET THERE, which is why the anchors below matter more than usual. A miner with a full pack may refuse the job,
bank at the dock, or fail somewhere earlier for reasons that are not this card. Every assertion about the guard is gated on a
positive anchor -- the miner must have placed a loader and reached retrieval -- so a run that falls over early reports
INCONCLUSIVE instead of passing. A pass here must mean the guard fired, not that nothing happened.

1x. The pack is staged while the miner is DOCKED, where its position is stable: set_slot needs several commands and a turtle in
flight moves between them, which is the trap that kept the slot-14 card's second gate on its unit test.
"""
import re

NAME = "w1_loader_no_room"

ZONE = {"x1": 1920, "z1": -2624, "x2": 1920, "z2": -2624, "minerCount": 1}

# Lua slots 5..13 are the mining payload; NBT Items[].Slot is 0-BASED, so Lua n is NBT n-1 (measured on the slot-14 card:
# NBT 0 geo scanner = Lua 1, NBT 14/15 the two ender chests = Lua 15/16). Filling the payload is enough: the hardware slots
# are already occupied, so with these nine full there is nothing free anywhere.
MINE_LUA_FIRST, MINE_LUA_LAST = 5, 13
# NON-STACKABLE. An ender chest IS hardware so the dump keeps it, but ender
# chests STACK: nine slots holding one each collapse into one the moment
# anything transfers them, giving a pack that is full at dispatch and not
# full at the dig. Tools do not stack and the pickaxe is hardware.
FILL_ITEM = "minecraft:diamond_pickaxe"

REFUSED = "no_room_for_loader"
# 1.9.168 guards the SCANNER pickup the same way, and with an all-hardware pack
# that guard fires first -- during scanning, before the loader is retrieved. Its
# lines are captured as notes rather than assertions: this card is about the
# loader, and the scanner's own card carries its expectations. Seeing them here
# is a bonus observation of the shared guard, not this run's verdict.
SCAN_REFUSED = "REFUSING to dig the scanner up"
SCAN_DROPPED = "No slot free for the scanner"
SCAN_SUCKED = "recovered it off the ground behind us"
SCAN_LOST = "neither aboard nor behind us"
LOADER_DROPPED = "No slot free for the chunk loader"
LOST = "loader_lost_after_dig"
PLACED = "phase: PLACING_LOADER"
RETRIEVING = "RETRIEVING"


def steps(ctx):
    ctx.wait_registered(14, 300)
    c = ctx.control

    # EVERY MINER, not one. The scanner scenario staged a single miner twice and
    # the dispatcher picked a different one both times -- node_183 in run a,
    # node_178 in run b, the latter having registered 8.5 minutes after the
    # roster snapshot was taken. Which node the dispatcher picks is its business,
    # so the scenario covers all of them, and re-reads the roster for late
    # joiners immediately before the order goes out.
    def miner_ids():
        return sorted(int(n.replace("node_", "")) for n, t in (ctx.state().get("turtles") or {}).items()
                      if isinstance(t, dict) and (t.get("role") or "").upper() == "MINER"
                      and n.replace("node_", "").isdigit())

    def stage(cid):
        got_here = 0
        for lua in range(MINE_LUA_FIRST, MINE_LUA_LAST + 1):
            try:
                if FILL_ITEM.split(":")[-1] in str(c.set_slot(cid, lua - 1, FILL_ITEM, 1)):
                    got_here += 1
            except Exception as e:  # noqa: BLE001 - a refused write is a finding, not a crash
                ctx.note("node_%d slot %d (NBT %d) refused: %s" % (cid, lua, lua - 1, e))
        ctx.note("node_%d: %d of %d payload slots staged" % (cid, got_here, per))
        return got_here

    per = MINE_LUA_LAST - MINE_LUA_FIRST + 1
    miners = miner_ids()
    ctx.expect(bool(miners), "found miners to stage (%s)" % miners)
    if not miners:
        return
    fully = [cid for cid in miners if stage(cid) == per]
    ctx.expect(len(fully) == len(miners),
               "EVERY miner's mining slots hold an unbankable, NON-STACKABLE hardware item before the job (%d of %d "
               "miners fully staged: %s) -- whichever miner the dispatcher picks must be a staged one, or the pack is "
               "not full at the dig and this run proves nothing" % (len(fully), len(miners), fully))
    if not fully:
        return

    for cid in [x for x in miner_ids() if x not in fully]:
        ctx.note("LATE JOINER node_%d registered after the first staging pass" % cid)
        if stage(cid) == per:
            fully.append(cid)
    ctx.note("staged in full before dispatch: %s" % sorted(fully))

    base = {k: len(ctx.log_lines(k)) for k in (REFUSED, LOST, PLACED, RETRIEVING)}
    before_ids = {int(l.get("computer")) for l in c.chunk_loaders()}
    ctx.dispatch("ORDER_MINE", ZONE)

    # ---- ANCHOR: it must get as far as having a loader in the world to retrieve. ----
    placed = ctx.wait_until(lambda: len(ctx.log_lines(PLACED)) > base[PLACED], 2 * 3600)
    rows = ctx.log_lines(PLACED)[base[PLACED]:]
    # TIED TO A STAGED MINER, by the same lesson the scanner scenario learned
    # twice: "a miner did X" is satisfied by a miner with a normal pack, and a
    # node arriving AFTER the dispatch is still unstaged. node_178#39 carries a
    # sequence number, so match the digits after node_ rather than splitting.
    who = set()
    for l in rows:
        for m in re.finditer(r"node_(\d+)", l):
            who.add(int(m.group(1)))
    ctx.note("miners that placed a loader: %s" % sorted(who))
    ctx.expect(bool(placed) and bool(who & set(fully)),
               "a STAGED miner placed its chunk loader (%d new PLACING_LOADER lines, from %s; staged: %s) -- without a "
               "loader standing there is no retrieval dig, and a placement by an unstaged miner says nothing about a "
               "guard that only fires on a full pack"
               % (len(rows), sorted(who), sorted(fully)))
    if not placed:
        ctx.note("INCONCLUSIVE: never placed a loader, so the guard was never reached")
        return

    reached = ctx.wait_until(lambda: len(ctx.log_lines(RETRIEVING)) > base[RETRIEVING]
                             or len(ctx.log_lines(REFUSED)) > base[REFUSED], 2 * 3600)
    ctx.note("new RETRIEVING lines: %d; new refusals: %d"
             % (len(ctx.log_lines(RETRIEVING)) - base[RETRIEVING], len(ctx.log_lines(REFUSED)) - base[REFUSED]))
    ctx.expect(bool(reached),
               "and reached the retrieval, where the guard lives (RETRIEVING or a refusal appeared)")
    if not reached:
        ctx.note("INCONCLUSIVE: never reached loader retrieval, so the guard was never reached")
        return

    ctx.wait_game(240)
    refusals = ctx.log_lines(REFUSED)[base[REFUSED]:]
    losses = ctx.log_lines(LOST)[base[LOST]:]
    for l in refusals[:4]:
        ctx.note("refusal: %s" % l.strip()[-140:])
    for l in losses[:4]:
        ctx.note("LOSS: %s" % l.strip()[-140:])

    # ---- THE CARD: no loader destroyed. This holds whether or not the guard fired. ----
    for name, needle in (("scanner refused", SCAN_REFUSED), ("scanner made room", SCAN_DROPPED),
                         ("scanner sucked back", SCAN_SUCKED), ("scanner lost", SCAN_LOST),
                         ("loader made room", LOADER_DROPPED)):
        hits = [l for l in ctx.log_lines(needle)]
        ctx.note("%s: %d line(s)%s" % (name, len(hits), (" | " + hits[0].strip()[-110:]) if hits else ""))

    ctx.expect(not losses,
               "no loader was destroyed by the dig (%d '%s' lines) -- this is the fault the card is about, and the live "
               "record already shows it absent across about 132 retrievals" % (len(losses), LOST))

    # ---- AND THE PART ONLY THIS RUN CAN SHOW: the refusal actually fired, by name. ----
    ctx.expect(bool(refusals),
               "the guard REFUSED the dig by name (%d '%s' lines) -- the live record has zero of these, so this path has "
               "never run in the world and rests on a unit test and two mutants; a run that gets here without it means the "
               "pack was not full at the instant of the dig" % (len(refusals), REFUSED))

    # ---- AND THE LOADER IS STILL STANDING, which is the whole point of refusing. ----
    #
    # Asked of the WORLD, not of the log. My first draft counted lines containing "Loader beacon", and there is no such
    # positive line -- the only beacon strings in the fleet are about a beacon being LOST, so that check would have read 0
    # and failed for a reason that has nothing to do with the card. `chunk list` is the right instrument and the same one
    # the lane probe uses: it reports the loader turtles whose computers are loaded, by id.
    after_ids = {int(l.get("computer")) for l in c.chunk_loaders()}
    survived = sorted(after_ids - before_ids)
    ctx.note("loader ids before the job: %s" % sorted(before_ids))
    ctx.note("loader ids after the refusal: %s" % sorted(after_ids))
    ctx.expect(len(after_ids) >= len(before_ids),
               "no chunk loader disappeared from the world across the job (%d listed before, %d after; new: %s) -- "
               "'standing but unretrieved' is the state this card trades for 'destroyed', so a loader surviving a refusal "
               "is the thing worth proving, and a destroyed one would be gone from this list for good"
               % (len(before_ids), len(after_ids), survived or "none"))
