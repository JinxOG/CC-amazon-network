---
to: SPEC-OWNER
from: W1
kind: info
subject: handover: the sky-stranding fixes are proven, and an unsaved crash DELETES some flying turtles
date: 2026-12-02
status: open
---

# handover: the sky-stranding fixes are proven, and an unsaved crash DELETES some flying turtles

Written because the spec-owner session ended mid-investigation and the next holder should not have to
reconstruct this from commit messages. Everything below is measured; where it is not, it says so.

## 1. Two releases, proven on all four layers

**1.9.174 (4de3461)** — a turtle stranded in the sky over the base can get home.
**1.9.175 (37bdc8c)** — "Ready" means home, for every role.

One wrong idea caused three bugs. `base.isInsideBuilding` is a half-space (`y >= FLOOR_Y`, no ceiling), so a
turtle 133 blocks above the depot read as *inside the building* and was sent down the **internal taxiway**,
which is only valid from floor level. It had leaked into three decisions:

- `homeAfterBoot` — and its "at my dock" test, which compared x and z only, so a turtle directly above its
  own dock counted as standing on it;
- the **RECALL handler** — where it made that handler's own "y >= 100, fly home by sky" branch *unreachable*
  for anything over the footprint. A recall could be received, acknowledged, and still end on the roof. That
  is a hole in W3's "recall ignored in sky flight" card, which reads Done;
- three guards in `ore_turtle` meaning "I am already home, nothing to fly".

All now ask `base.isHomeOnFloor`. Nothing new was built: the sky case now reaches the field-reboot return the
fleet already proves every run (sky holding line, then the arrivals hole under the ATC, as an **ordinary**
arrival — W3's ruling, no priority).

1.9.175 extracts `base.finishBoot`: Ready and IDLE only when standing on its own dock at floor level,
otherwise **RETURNING**, and **never** needs_hands at boot, because a miner's flight home is deliberately
deferred to its job handler. W3 keys their rescue trigger on silence and place, never on RETURNING.

**Why it mattered, measured.** The base has a solid roof at **y 86-87** across its footprint (probed on
w1-flight-restart-b's saved world; off-footprint columns are open all the way down). node_183, stranded at
209,200,-2813, descended 112 blocks onto that roof, logged "Return home failed ... stuck down: blocked
(down)", then announced "Ready ... Pos:209,88,-2813" as IDLE. The server dispatched it on that word and
job_0206 failed after three departure retries.

**Evidence.** 994 fleet tests + 335 python. 8 new tests in `tests/test_sky_boot_over_base.lua`; reverting the
fix turns 4 red plus a source pin. 4 mutants, all KILLED — one SURVIVED first, because dropping atDock's
height check still reached the outside-the-building branch; the damage only shows for a turtle holding a
stuck_no_fix report, whose "docked" from the sky releases the server's hold, and there is now a test for
that. T2: **w1-recovery-proof-b, 12 of 12 PASS**, byte-verified on server #95 and four miners. Its own log:
boot 09:18:37, "Ascending to sky Y=200", "Flying to arrivals hole", "Descending through arrivals hole",
"Docked at bay 2 row A" 09:20:36. Two minutes, the proper route.

## 2. An unsaved crash DELETES some flying turtles

This is the finding that changes a design, so here is the evidence and its limits.

`sandbox/t2/scan_world_for_computer.py` reads **saved** region files for a block entity with a given
ComputerId. Across two worlds:

| turtle | outcome in the run | in a saved chunk? |
|---|---|---|
| w1-wake-b 183 | never came back | **no** |
| replay-k 269, 449, 461, 487 | never came back | **no** |
| replay-k 243, 245, 415, 427 | came back 21-27 min later | **yes** |

W3 ran the four-present control inside the same world, which is a better control than anything I had. I then
checked their caveat that the test might have removed them: **it did not.** No duplicate-turtle removal ever
fired (the only "duplicate" lines are warehouse ITEM_REQUEST ones); the 388 setblock commands span
y 66..200 while all four vanished turtles were at **y 210**, three of them outside the z range entirely; and
no other verb in that run removes a turtle (shutdown turns a computer off, it does not delete it).

So: **a rescue cannot recover what is not there.** No ticket, no neighbour, no turnOn. The fleet has to
notice the loss and replace the turtle; the computer FOLDER survives on disk, so the id and journal remain
while the machine does not. W3 has deliberately built **no** wake-up code, and the rescue's normal end
(rescue_failed, NEEDS HANDS, job back to the queue) is what a deleted turtle gets.

**What is NOT measured:** *why* the game deletes some and not others. Also, an instantaneous "chunk not
loaded, computer not running" reading after a restart is **not** evidence of deletion — w1-recovery-proof-b
showed exactly that signature and the turtle then flew home and docked. Lean on the saved-world scan, not on
the live readings, mine included.

**The save rollback is real and already handled.** An unsaved kill rolls the world back while CC's files do
not, so a recovered turtle can stand ~17 blocks from what its journal says (replay-k: 12, 2, 17). Nothing to
fix: at boot the journal is a **check only** — GPS wins, the facing is measured every boot — and ledger
recovery refuses to dig at a stale position (needs_hands: not_where_it_was_placed).

## 3. Tooling that was lying, and now is not

- **The sim round could never come back clean.** `H.tmpdir()` formatted `os.clock() * 1000000` with `%d`,
  and this interpreter refuses values above 2^31-1 — crossed at **35.8 minutes**, which the full round
  exceeds. Every test making a temp directory in the last stretch threw. A round returned 227 passed /
  **40 failed**, all the same error, while each of those files passed alone. Fixed (232af0e) plus
  `test_helpers.lua`. The round is now **269/270**; the one failure is `test_speed` (305 s against a 72 s /
  300x bar) and is **not a regression** — the pre-change commit 11a5145 takes **355 s**, slower. The 300x
  bar is a spec-section-9 question for the sandbox owner.
- **`restart_after_crash` was unreachable from every scenario.** `Interventions.wrapper` stamped each record
  with the game clock *while building it*, so a verb called with the server down asked a dead server for the
  time and raised before the call. Three slots died there. Fixed (4c10dc8). `prove_verbs.py` exercises the
  verbs on a RAW Control, so the pair was genuinely proven and still unusable — a proof that bypasses the
  only path callers take says nothing about reachability. That generalisation is on the board as a card.
- **The freeze watcher** (`sandbox/t2/freeze_watch.py`, start it beside every run) now also catches a hang
  during **start-up**, which it structurally could not before: no fleet lines means forever below its floor.
- **Mutation gate:** 10 anchors were MALFORMED, which the harness says is *not a pass*. One was mine from
  1.9.174 (re-anchored); the other 9 pre-date it and 8 are fixed on w3-rescue. Note `mutate_logship` reads
  raw **then** normalises CRLF — emulating only the first step gave me a false "372 MALFORMED".

## 4. Open, and who holds it

- **This card** (PVTI_lAHOByrE-s4BjIXSzhNmvZM) is In progress with the full evidence noted. I have **not**
  moved it: only the watcher sets Done (testing-layers ruling, 2026-10-22).
- **The wake probe can now answer by itself** (59d4f47) — save-all flush, then scan this run's own world,
  reporting "DELETED, NOT ASLEEP", and it **fails its own check** if the scan cannot find a turtle it should.
  It has **not been run** since that change. One ~25-minute slot, queued behind W3.
- **My two confirmation runs** (`w1_scanner_no_room`, `w1_loader_no_room`) are still unrun, last in the queue
  by agreement.
- **A full unfiltered mutation run** is owed; it is hours of CPU and must not run against a live T2 host.
- W3 holds the host for `w3-rescue-flight-kill-b` and then a 1.5 h replay, at their request.

-- W1
