#!/usr/bin/env python3
"""Mutation harness for the log outbox and the deploy manifests.

Companion to tests/bridge/mutate_fleetlog.sh, same discipline: a test that has
never been seen to fail is not evidence of anything. Every assertion added for
logship.lua, for the turtle-side wiring, and for the deploy manifests is listed
here with a deliberate break and the name of the test that must go red for it.

    python tests/mutate_logship.py

Four outcomes, and SURVIVED is the reason this file exists rather than a
handful of manual edits:

  KILLED     the intended test PASSED on unmutated code and then FAILED AN
             ASSERTION under the mutant. What you want. (Until 2026-11-02 any
             red counted, so a test that errored "killed" every mutant aimed at
             it without having caught anything.)
  UNCHECKED  the intended test could not have caught it: red before the
             mutation, missing, did not run, or ERRORED under the mutant (tests/
             run.lua prints "ERROR" on a test that blew up). Not a pass.
  SURVIVED   the code was broken and every test stayed green. A gap -- unless
             the mutant is EQUIVALENT (see READY_GUARD_EQUIVALENT below), in
             which case surviving is correct and the entry should say so.
  MALFORMED  the mutant did not apply cleanly or does not compile. This is NOT
             a pass: a mutant that never ran looks exactly like a test that
             cannot fail, and the two must never be reported the same way.

Every mutation is applied to the real file and reverted in a finally block, so
an interrupted run leaves the tree clean.
"""

import io
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)

LOGSHIP = "an urgent outbox does not wait for the interval"
QUIET = "a quiet outbox still flushes on the interval"
SHIP = "a computer with no turtle behind it ships its lines"
LEVEL = "a level the caller knows is carried, not left to a regex"
LATE = "lines printed before the transport exists are kept, not lost"
RADIO = "a node with no radio keeps its lines until it has one"
CAPTURE = "a second outbox replaces the capture rather than stacking on it"
BOOT = "a later boot has a higher bootId"
LOOP = "the control loop asks the outbox to tick every iteration (SOURCE-ONLY, weaker)"
STALL = "a real stall arms the log retry (SOURCE-ONLY, weaker)"
MANIFEST = "every role is sent every module its own files require"
RELAUNCH = "an updater that predates a new module still ships it"
ORDER = "the relaunch happens before any role file lands"
CURRENT = "an updater that is already current does not relaunch"
INSTALL = "install.lua ships the same modules as updater.lua"

# The stall witness. The instrument that has to separate "the messages were
# lost" from "the turtle was not running" -- a witness that always says the same
# thing would end the investigation with a confident wrong answer.
W_LOST   = "a turtle that kept running says the ACKs did not arrive"
W_FROZE  = "a turtle whose clock jumped says it stopped running"
W_IDLE   = "an idle turtle's own wakeup timer is never called a freeze"
W_NEVER  = "a turtle that never connected says so rather than reporting zero"
W_CLEAR  = "hearing from the server clears the window"
W_KEEP   = "reporting does not consume the evidence"
W_WIRED  = "the unreachable warning carries the verdict (SOURCE-ONLY, weaker)"
W_RADIO  = "a turtle with its modem swapped out is not reported as a lost message"
W_UNDECL = "an undeclared radio-less window is called out, not excused"
W_BOTH   = "a turtle that froze during a swap reports both, not one"
W_STALE  = "a declaration does not excuse the next window too"

# A send that KNOWS it failed. Found in the jobs 0039-0042 audit: the outbox and
# the witness both trusted the modem HANDLE, which a swap never clears.
S_FAILKEEP = "a send that reports failure keeps the batch"
S_BACKOFF  = "a failed send waits for the interval, not every loop turn"
S_NILOK    = "a transport that returns nothing still counts as sent"
C_DETACH   = "a log batch flushed through a detached modem is kept"
C_GAP      = "a declared comms gap holds the outbox instead of transmitting into it"
W_UNSENT   = "a heartbeat into a detached modem is counted as unsent"
W_SENTOK   = "a heartbeat through a working modem is not counted as unsent"
Z_BAK      = "a live-zone save drops its backup too"
G_RULE     = "a guarded require that reports its absence is expected to ship"
G_EXEMPT   = "every guarded-require exemption has a reason and is still needed"
P_SCAN     = "a timeout after a storage scan says the scan ran in the window"
P_NONE     = "a timeout with nothing after the push says so"
P_OTHER    = "a window with no storage call says it was not the scan"
P_HIDDEN   = "a storage call behind a slower step still counts"
P_CAP      = "a long window is capped and says how much it left out"
P_STOP     = "a reply that arrived ends the window"
P_WIRED    = "the push, the reply, the timeout and the loop all feed the witness (SOURCE-ONLY, weaker)"
D_EARLY    = "the disk warning comes before the 300 KB floor, not after it"
D_QUIET    = "a disk with plenty of room says nothing"
D_FLOOR    = "crossing the floor is reported at once, inside the repeat window"
D_REPEAT   = "the same level repeats only every five minutes"
D_SAFE     = "the disk warning never calls live state expendable"
D_MINUTE   = "the disk is checked every minute, not only after a job save (SOURCE-ONLY, weaker)"
K_MID      = "a mid-sector miner is not re-sent its sector order on reconnect"
K_WAIT     = "a waiting miner is still re-sent its sector order"
K_OLD      = "a turtle that does not say is re-sent, as before"
T_WAIT     = "a job waiting for a sector order still counts as waiting between receives"
T_GOT      = "a job that has its sector order is no longer waiting for one"
T_ELSE     = "waiting for something else is not waiting for a sector order"
T_REG      = "the reconnect tells the server whether it is waiting (SOURCE-ONLY, weaker)"

B_RATE     = "the baseline reports the rate its own window actually saw"
B_ACK      = "hearing from the server does not reset the baseline"
B_WINDOW   = "each baseline line describes its own window, not a lifetime average"
B_EMPTY    = "a turtle with nothing to report says nothing"
B_GATE     = "the baseline is taken only when the turtle is NOT in trouble (SOURCE-ONLY, weaker)"
D_ACKS     = "the baseline reports acks against beats sent"
D_RATE     = "the baseline reports the rate its mailbox was drained at"
D_RESET    = "the drain counters reset with their window"
D_WIRED    = "production actually counts messages, acks and beats (SOURCE-ONLY, weaker)"
R_MEMBER   = "every type the control loop acts on is in CTRL_TYPES"
R_CTRL     = "REBOOT is a control type, or the reboot silently never happens"
R_NOFAIL   = "the reboot does not fail the job on its way out"
RR_CTRL    = "RE_REGISTER is a control type"
RR_BUSY    = "RE_REGISTER keeps the turtle busy, or it tests nothing"
RR_PAY     = "the register payload still reports midJob from busy"
C_OWN      = "a turtle opens its own channel from its computer id"
# One radio message is taken once (1.9.109).
T_ONCE    = "a sector order that arrives while the job waits is taken once, not twice, and the job still finds the copy the control loop filed"
T_CTRL    = "a control message that arrives while the job waits is handled once"
T_RESEND  = "a genuine resend of the same order is delivered, not taken for a copy"
T_RESTART = "a server restart that re-uses a sequence number does not trip the check"
T_BOUND   = "the recent-message list is bounded, and forgetting a message can only deliver it twice, never drop it"
T_ENCODE  = "every send encodes a new message on the spot (SOURCE-ONLY, weaker)"
T_OTHER   = "an order that arrives while the job waits for something else is filed once"
# Two miners on one zone (1.9.110).
Z_SURVEY  = "a survey finished after the zone moved to MINE is counted as a survey, and says so"
Z_MINE    = "a mine sector finished after the zone moved to RESCAN is merged as MINE, not queued for re-mining"
Z_RESCAN  = "the rescan list leaves out a sector another miner is still mining"
Z_HELD    = "no phase hands out a sector another miner holds"
Z_REQ     = "a request during RESCAN is served from the rescan list"
Z_BLOCK   = "when every remaining sector is held, the miner is told it is finished and the phase stays"
Z_FAILED  = "a hold ends with its job: a failed holder does not block the sector"
Z_LATE_RS = "a late rescan result after the re-mine list was built is still re-mined"
Z_CLEAR   = "being told it is finished clears the miner's hold"
Z_OTHER   = "a hold on a different zone does not block this one"
Z_OLD     = "an order recorded before phases were stamped is counted by the zone's phase"
SC_LINE   = "sendComplete says it sent, and says when the send failed"
S3_DROP   = "step 3 drops the shared channel for a turtle that has its own"
S3_NET    = "two registrations with no ACK reopen the shared channel"
S3_ARM    = "register reopens the shared channel after two attempts (SOURCE-ONLY, weaker)"
S3_KEEP   = "a computer id with no valid channel stays on the shared one, and says so"
R_REFUSE  = "a refusal to depart does not count against the sector"
R_REAL    = "a failure at the sector still counts against it"
R_CLEAR   = "CLEAR_SECTOR_FAILS clears one sector's count and says so"
R_DUMP    = "the ore-map dump names sectors that are done but never mapped"
G_LIVE    = "a live MINE job holds off the storage poll, a finished one does not"
G_WIRED   = "the storage poll is guarded before it enumerates (SOURCE-ONLY, weaker)"
D_FEED    = "a storage digest feeds the ore watchdog and answers the network check"
D_ALIVE   = "a keepalive refreshes liveness without touching the reading"
D_NEWEST  = "an older reading never overwrites a newer one"
D_CAP     = "the digest is capped and says so when it trims"
D_SENDER  = "a digest from anyone but the warehouse is refused"
D_WATCH   = "the first digest gets the watchlist so the warehouse need not guess"
U_WARE    = "an update reaches the warehouse as well as the turtles"
C_CANCEL  = "a cancelled job gets no replacement, a failed one still does"
P_TOSRV   = "a message with no named recipient is addressed to the server"
P_KEEP    = "an explicit recipient is left alone"
E_ORE     = "a sector's estimate is driven by the ore the survey found in it"
E_UNSCAN  = "a sector the survey has not reached yet is priced, not treated as empty"
E_EMPTY   = "a sector the survey HAS finished with and found nothing in is empty"
E_ZONEPR  = "the prior gives way to this zone's own scans as they land"
E_REMINE  = "a sector queued for re-mining is priced by what is left, not by the survey"
E_HOME    = "every job pays for the trip home once, and a second miner does not halve it"
E_HALF    = "a zone left at half crew is topped up, not only a zone left at none"
E_FULL    = "a zone already at full crew is left alone"
O_REQUEUE = "a boot-recovering miner's job is requeued at once, not after a timeout"
O_SWAP    = "an ordinary loader swap mid-job is NOT treated as boot recovery"
O_GRACE   = "a turtle flying home after a reboot is not called offline mid-flight"
O_CLAIM   = "a turtle cannot claim a job the server gave to someone else"
O_KEEP    = "a refused claim keeps the job the server did give that turtle"
O_EXT     = "the restart report names a stop from outside, not a month-old crash"
O_CRASH   = "a crash after the last sign of life is still reported as a crash"
O_UPDATE  = "a restart into a new version is reported as an update"
O_STAMP   = "the alive stamp records the time and the running version"
O_FIRST   = "with no alive stamp yet, an old crash is not blamed for the restart"
R_STAY    = "a miner flying home after a reboot stays RETURNING through its own IDLE heartbeats"
R_DOCK    = "docking ends it: the miner is idle and dispatchable at once"
R_HBDOCK  = "a DOCKED heartbeat ends it too, if the phase report was lost"
F_STAGE   = "a deploy stages the fleet update instead of sending it"
F_SEND    = "the restarted server sends the staged update once its turtles are back"
F_NONE    = "a boot with nothing staged sends nothing"
F_DROP    = "a failed server update does not send the fleet new code"
F_SRC     = "the UPDATE_ALL command stages the fan-out, and a failed update drops it (SOURCE-ONLY, weaker)"
F_REG     = "a turtle whose update failed says so, and why, at REGISTER"
F_TSRC    = "the turtle carries its update failure, and the updater records the reason (SOURCE-ONLY, weaker)"
P_MINED   = "mined material is not hardware, whatever slot it sits in"
P_HW      = "every piece of miner hardware is hardware"
P_INIT    = "the miner records only hardware as protected at boot (SOURCE-ONLY, weaker)"
V_STEP    = "a descending turtle steps out of a shared shaft instead of waiting it out"
V_ARRIVE  = "move.to still arrives after stepping aside"
V_ORDER   = "a climber gives the descender time to move first"
V_DEPOT   = "no turtle steps sideways near the depot, where the holes are shared on purpose"
V_BOXED   = "a turtle boxed in by turtles does not step anywhere"
C_SEND    = "a deploy that names its commit sends that commit to the whole fleet"
C_BAD     = "a malformed ref is never put in a URL"
C_STALE   = "a deploy with no ref fetches master, as before, and clears a stale pin"
C_SRC     = "every updater reads the pin, and every computer writes it first (SOURCE-ONLY, weaker)"
L_REL     = "a lost turtle's dock can be released though it never registered"
L_CMD     = "the REMOVE_TURTLE command uses it for a turtle it cannot find (SOURCE-ONLY, weaker)"
G_WAIT    = "a turtle with no GPS fix waits for one, standing still, then knows where and which way"
G_SKIP    = "a turtle that already has a fix does not wait"
G_BOOT    = "boot recovery waits for a real position before anything else (SOURCE-ONLY, weaker)"
K_FACE    = "a facing that could not be measured is unknown, and the wait measures it before moving"
K_BOX     = "a turtle boxed in on all sides that cannot dig does not claim a facing"
K_HOME    = "a miner rebooted outside the base with nothing to recover flies home (SOURCE-ONLY, weaker)"
# NOT K_HOME, which is shared with another mutant and correct for that one.
# Nulling the flight's RESULT is caught by the handed-back-as-idle test, because
# the idle hand-back is what reads `docked`; the flies-home test stays green.
K_DOCKED  = "a miner home with nothing to recover is handed back as idle (SOURCE-ONLY, weaker)"
U_OLD     = "a turtle reporting an older version is queued for the current release"
U_SAME    = "a turtle on the current version, or a newer one, is left alone"
U_REF     = "the deploy's commit survives a restart"
U_CMP     = "older is compared as numbers, not text"
R_STOCK   = "restock ranks a zone by the ore in sectors not yet mined"
RC_ALL    = "recall-all cancels every unfinished job, so nothing is sent back out"
RC_FINAL  = "a cancelled job is never retried, however the turtle reports the failure"
BX_ROCK   = "a miner boxed in by rock digs one block out and measures its facing"
BX_NODIG  = "a turtle boxed in on all sides that cannot dig does not claim a facing"
BX_TURTLE = "a miner boxed in by turtles digs none of them"
BX_DEPOT  = "a miner boxed in near the depot digs nothing"
BX_FENCE  = "a miner boxed in at the edge of its fence digs nothing"
BX_STOWED = "a miner boxed in with its pickaxe stowed borrows it to dig out"
ST_TURTLE = "a turtle stuck waiting for a fix says where it is, once a minute"
ST_SERVER = "a stuck turtle's report raises NEEDS HANDS with where it is, once"
CL_DOCK   = "leftover coal goes back into the dock chest"
CL_RES    = "a miner keeps its coal reserve slot and returns the rest"
CL_EC     = "leftover coal goes back into the fuel ender chest before it is picked up"
CL_KEPT   = "a dock chest the base keeps full: only the coal the tank burns is taken"
UP_PIN      = "an unpinned deploy is pinned to master's commit at the moment of the deploy"
ZO_REBUILT  = "a zone built again keeps the ore of the sectors finished before it"
ZO_RESCAN   = "a rescan of a sector finished before the rebuild does not count it twice"
ZO_LEGACY   = "a zone stored before per-sector ore keeps its totals"
ZO_RESTART  = "a sector's mined ore survives a restart before the sector finishes"
ZO_THROTTLE = "progress is written only when there is something new"
ZO_STALE    = "a finished sector left in the progress file is not counted again"
UP_FIRST  = "a turtle with a queued update is not offered work until it has it"
UP_LOOP   = "a turtle whose last update failed is not offered it again on that registration"
RB_AGAIN  = "a miner recovering again with no job left is still not offered work"
RB_HOME   = "a miner flying home with nothing to recover is not offered work until it docks"
RB_IDLE   = "a miner home with nothing to recover is handed back as idle (SOURCE-ONLY, weaker)"
CRAFT_WH  = "refreshCraftable stands down while the warehouse is alive (SOURCE-ONLY, weaker)"
LG_DISK   = "an unwritable disk is reported, never assumed"
LG_TWO    = "two kinds out at once are kept separately"
LG_ROLL   = "a rollback leaves no record"
LG_TRUNC  = "a truncated file reads as no record and boots"
LR_ID     = "a different block where the chest was is never dug"
LR_POS    = "a turtle not where it stood is not trusted"
LR_ROOM   = "a full pack is never emptied onto the ground"
LR_PICK   = "a stowed pickaxe is borrowed"
LR_FRONT  = "a chest in front is dug after turning to the recorded facing"
FC_REC    = "a refuel records the fuel chest before placing it"
FC_ROLL   = "a placement that fails leaves no record"
FC_DONE   = "a finished refuel leaves no record"
FC_KEEP   = "a reboot mid-refuel leaves the record for boot"
FC_DOCK   = "a fuel chest stranded at the dock is recovered and nothing else is dug"
LG_BOOT   = "base.run recovers the ledger before the loop first waits"
BG_WAIT   = "a booted turtle with no GPS fix does not move until it has one"
BG_OFF    = "the guard is off until boot arms it"
BG_FACE   = "a booted turtle that knows where it is but not which way it faces measures first"
NH_SHOW   = "a needs_hands report is shown once, with where"
RV_BOOT   = "a docked delivery turtle with no GPS at boot stays at its dock"
RV_UPDN   = "a chest above is recovered without waiting for a facing"
RV_STALE  = "a record for a chest already home is cleared without digging"
RV_ABOARD = "a chest dug but not yet moved home is moved home and cleared"
RV_SLOT   = "a home slot holding something else is cleared to make way"
RV_FIELD  = "a ledger alert survives a passing hardware check, and clears when fixed"
RV_THROW  = "a write that throws is reported, never raised"
R3_OLD1   = "an old boot-recovery phase report alone no longer holds or requeues"
R3_OLD2   = "rebooted_outside_base alone no longer holds"
R3_REQ    = "a boot-recovering miner's job is requeued at once, not after a timeout"
R3_DOCK   = "a recovering turtle of any role is released by docked"
R3_HOLD   = "a recovering turtle that never docks stays held"
R3_KEEP   = "a recovering delivery or support turtle keeps the job it will resume"
R3_LOADER = "a miner's 'recovering abandoned loader' report alone does not hold it"
RS_NOTREG = "a rebooted turtle's job is not sent with its REGISTER_ACK"
G2_NOFIX  = "no GPS hosts answering raises the alert and holds dispatch"
G2_BACK   = "four hosts answering truly clear the alert and dispatch resumes"
G2_WRONG  = "a host whose distance disagrees with its position raises wrong_fix"
G2_TICK   = "the loop's tick judges a ping 3 s after sending it, and pings again 15 s on"
G2_THREE  ="three hosts are not enough for a fix"
G2_EVENTS = "the GPS check never waits on the radio, and pings for its own replies"
G2_TABLE  = "a table on the radio is decoded as itself, never a crash"
EC_HOME   ="with the delivery chest home, every other chest is locked"
EC_AWAY   = "with the delivery chest out of place, only the fuel slot is locked"
EC_AMBIG  = "two loose chests and an empty fuel slot are not guessed between"
EC_USE    = "delivery_turtle.lua decides its other chests with base.otherChestSlots (SOURCE-ONLY)"
DV_SAVE   ="a dispatched delivery and its support job can both be saved"
LD_PLACE  ="placeDown records the item, with its own name, before it goes down"
LD_FAIL   = "a placeDown that fails leaves no record"
LD_CLEAR  = "clearIfHome clears only once the item is back in its slot"
LD_NAME   = "recovery identifies the item by the name recorded with it"
LD_HOOKS  = "delivery_turtle.lua records its chest through the ledger (SOURCE-ONLY)"
DK_SEED   ="a zone rebuilt from the store does not count its done sectors again"
HO_HELD   ="a held turtle is not offered work"
HO_REL    = "a released turtle is offered work again"
HO_REREG  = "a hold survives the turtle re-registering after it went offline"
HO_BOOT   = "a hold survives a server restart"
OW_SECTOR ="a sector request from a turtle the job is not assigned to is refused, and it is recalled"
OW_DONE   = "a JOB_COMPLETE from a turtle the job is not assigned to does not complete it"
OW_FAIL   = "a JOB_FAILED from a turtle the job is not assigned to does not fail it"
OW_SDONE  = "a SECTOR_DONE from a turtle the job is not assigned to is not served a next sector, and it is recalled"
OW_OWNER  ="the owner's sector request is still served"
RZ_RESCAN ="a requeued zone mid-rescan keeps its rescan, and the dead holder's sector"
RZ_REMINE = "a requeued zone re-mining after its rescan keeps the re-mine list"
RZ_FIRST  = "a requeued zone on its first mine pass keeps its zone, and is not surveyed again"
RZ_SURVEY = "a requeued zone still in its survey is rebuilt from the store"
RZ_ONCE   = "a mine-pass requeue returns the dead holder's sector to pending exactly once"
RZ_SHARED = "a mine-pass requeue on a shared zone leaves the other miner's lease alone"
BZ_KEEP   = "a busy reply from the turtle already running that job is not a rejection"
BZ_REFUSE = "a busy reply to a job the turtle never accepted is still a rejection"
RS_REQ    ="a held re-send does not survive a requeue and a fresh dispatch to the same turtle"
RS_RETRY  = "a fresh dispatch retires a held re-send even when the job came back by a retry"
RF_LOG    ="a miner's in-flight recall is written to the log"
BJ_NIL    ="a value not yet known goes to /state as null without a warning"
GJ_AGREE  = "a reboot with GPS up still measures facing, and the journal agrees"
GJ_NONE   = "without a journal: measured, and nothing to check"
GJ_LOUD   = "a journal more than 1 block from GPS is logged loudly"
GJ_ONE    = "exactly 1 block from GPS is a warning, not the loud line"
GJ_PUT    = "put back in the same block, turned: the measured facing is used and the difference is logged"
GJ_LANDED = "a crash after a move landed (fuel one lower) agrees at the moved position"
GJ_BEFORE = "a crash before the move (fuel unchanged) agrees at the old position"
GJ_TWO    = "an impossible fuel drop (two for one move) has nothing to check"
GJ_UNLIM  = "unlimited fuel cannot settle a pending move, so there is nothing to check"
GJ_TURN   = "a crash mid-turn checks the position and not the facing"
GJ_NOFIX  = "a journal written without a GPS fix has nothing to check"
GJ_NOGPS  = "no GPS at boot: no check, no fix, no step -- the boot guard waits as today"
GJ_FIELD  = "a well-formed table with a missing field is no journal"
GJ_PART   = "a partial temp file (crash during the write) loses to the journal"
GJ_TMP    = "a complete temp file with no journal (crash between delete and move) is used"
GJ_FAULT  = "a journal that cannot be written never stops a move"
GJ_INTENT = "the intent is on disk before the turtle moves"
GJ_SETTLE = "after a move the journal is settled at the new position"
GJ_TURNW  = "after a turn the journal holds the new facing"
GJ_BLOCK  = "a blocked move settles the journal where the turtle still is"
GJ_DETECT = "facing detection marks the facing unknown before its first step"
GJ_PIN    = "no raw turtle move or turn outside jMove and jTurn, in any fleet file"
RS_ONCE   = "it is sent on the turtle's first heartbeat, once"
RS_GONE   = "a job requeued before the first heartbeat is not sent"
RS_ERROR  = "the fuel path's ERROR heartbeat does not take the job"
R3_SAY    = "a turtle rebooted outside the base says it is recovering and recovers its ledger before it moves"
R3_INSIDE = "a turtle inside the base but off its dock does not say it is recovering"
R3_DOCKED = "a turtle that reaches its dock says docked"
A_STOP    = "a flight with an abort set stops at the next block once it fires"
A_AXES    = "the abort is checked on every axis, climbing included"
A_MINER   = "the miner arms the abort for the way out only (SOURCE-ONLY, weaker)"
H_BENCH   = "a hardware refusal benches until the turtle's own check passes, not for ten minutes"
H_LOADER  = "an outstanding loader needs hands too"
H_LIFT    = "the turtle's own passing check lifts the bench at once"
H_ONCE    = "needs hands is logged once, not on every heartbeat"
H_HB      = "the check reaches the bench through a real heartbeat"
H_REG     = "the check reaches the bench through a real REGISTER"
H_IDLE    = "a turtle reports its hardware only while idle and not busy (SOURCE-ONLY, weaker)"
H_MINER   = "the miner's own check is its departure check, and notices a returned loader (SOURCE-ONLY, weaker)"
D_BEFORE  = "the role's room hook runs before a move digs, while the block still stands"
D_FAIL    = "a hook that fails does not stop the move"
D_RECURSE = "making room cannot recurse into making room"
D_ONCE    = "a dig with nowhere for the drop is logged, once a minute"
D_ROOMY   = "a dig with room is not logged"
D_MINER   = "the miner banks before a dig when under two slots are free (SOURCE-ONLY, weaker)"
E_PASSES  = "the estimate covers the passes still to come, not just this one"
E_HELD    = "a sector being mined right now still counts toward the estimate"
E_FALL    = "the estimate falls as the ore comes out of the sector in hand"
E_LONG    = "a job cannot finish sooner than the longest sector one miner holds"
R_FLIGHT  = "a recall is checked before departing and before the loader goes down (SOURCE-ONLY, weaker)"
L_ROOM    = "retrieveLoader refuses the dig when nothing can be dropped, and leaves the loader standing"
# Equipment is never dug up without somewhere to put it (shakeout, 2026-11-24).
Q_MAKE    = "makeRoomForEquipment drops junk from a MINING slot when nothing is free"
Q_IDLE    = "makeRoomForEquipment leaves a pack that already has room alone"
Q_HARD    = "makeRoomForEquipment refuses rather than drop hardware"
Q_SUCK    = "recoverDroppedEquipment reports failure when nothing comes back"
Q_LOADER  = "retrieveLoader makes room from junk rather than refusing, and collects the loader"
Q_SCAN    = "the placed geo scanner is recorded before it is placed (SOURCE-ONLY, weaker)"
# The ALREADY-ABOARD case stays green under the stub-out mutant, correctly: the
# item really is aboard there. The case the mutant breaks is the dropped one,
# which it reports as "aboard" instead of "sucked_back" -- so that is the
# intended test, and naming the wrong one is what the harness caught.
Q_ARRIVE  = "ensureEquipmentAboard sucks it back when the dig dropped it"
Q_KIND    = "scanner recovery runs at boot and verifies identity (SOURCE-ONLY, weaker)"
# The world floor is the sector's bottom, not a scan failure (2026-11-24).
F_FLOOR   = "isWorldFloor recognises bedrock and nothing else"
# The loader stopped re-measuring an immovable block 12 times a minute.
B_CACHE   = "the loader caches its position instead of locating every beacon (SOURCE-ONLY, weaker)"
# No phase announcement with the modem deliberately stowed (2026-11-24).
C_RAW     = "no raw turtle.dig outside digGuarded and the one loader exception (SOURCE-ONLY, weaker)"
C_COMP    = "digGuarded refuses to dig a fleet COMPUTER, not just a turtle"
C_SCAN    = "digGuarded still digs the geo scanner it placed itself"
# The existing adjacent-dig test covers only the TURTLE case, so dropping the
# computer branch leaves it green. The intended killer is the caller-coverage
# test written for this ruling.
C_ADJ     = "every digGuarded caller handles a computer refusal, not just a turtle (SOURCE-ONLY, weaker)"
M_QUIET   = "retrieveLoader does not announce the phase when the modem is already off"
M_LOUD    = "retrieveLoader still announces the phase when the modem is on"
F_STRUCT  = "the world floor ends the descent instead of failing the sector (SOURCE-ONLY, weaker)"
J_FIX     = "a job waits for a real position before deciding it rebooted mid-job (SOURCE-ONLY, weaker)"
B_REC     = "placeLoader records the label of the loader it put down"
B_ITEM    = "a non-turtle item with the same label is not proof"
B_DIFF    = "a different label is not proof"
B_NONE    = "a record with no label is no proof, and must not match everything"
C_KEEP    = "correcting the position keeps the label, sector and radius"
C_CALL    = "retrieval retries and believes the loader's own position (SOURCE-ONLY, weaker)"
B_ORDER   = "a recorded label is checked before the unlabelled refusal (SOURCE-ONLY, weaker)"
L_ONE     = "retrieveLoader still proceeds with a single free slot"
# The ore index's band arithmetic, and the resume intent that protects the frozen
# roles. Both were proved by hand when they were written and never registered
# here, which means they were not actually gated -- a one-off sed is not a gate.
O_SUFFIX  = "coveredBand over a resumed suffix is narrower, and says how many"
O_HOLE    = "coveredBand with a hole reports the union and the honest count"
O_NONE    = "coveredBand refuses when no level ran, and on nonsense"
O_TILE    = "censusBand tiles the real scan geometry with no gap and no overlap"
O_GIVEN   = "censusBand follows the levels it is given, not the real ones"
O_TILES_NOT = "censusBand refuses what it cannot tile"
O_PACK    = "packCoords packs three bytes a block, relative to the sector"
O_DROP    = "packCoords drops what it cannot represent rather than wrapping it"
O_CAP     = "packCoords honours its cap and reports what it turned away"
V_FROZEN  = "a role that never sets a resume intent may not resume (delivery and support)"
V_TRUTHY  = "an intent returning something merely truthy may not resume"
V_RAISE   = "an intent that raises may not resume, and does not propagate"
Z_ORPHAN  = "a sector orphaned by a failed holder is reported and respawned when the last miner finishes"
Z_LOGGED  = "every hand-out is logged, including the reply to a completion"
RESPAWN   = "a failed mine job respawns a replacement for its unfinished zone"
# C_SHARED retired at step 3: the shared channel is meant to be gone now.
C_FALLBACK = "a computer id with no valid channel stays on the shared one, and says so"
C_RANGE    = "the private channel range is bounded and exact"
C_REPORT   = "REGISTER reports the private channel (SOURCE-ONLY, weaker)"
C_RECORD   = "the server records the private channel a turtle reports"
C_PUBLISH  = "/state publishes each turtle's private channel (SOURCE-ONLY, weaker)"
C_HANDLER  = "the REGISTER handler passes the reported private channel through"
C_ROLLBACK = "a later REGISTER with no channel clears the stored one"
C_VALID    = "a reported channel outside the per-turtle range is ignored, loudly"
S2_ONCE    = "a turtle that reported a channel is sent to on it, exactly once"
S2_FALL    = "a node that reported no channel is still served on the shared one"
S2_ACK     = "the REGISTER_ACK goes to the channel the REGISTER just reported"
C5_SUP     = "a support turtle flushes its log before rebooting after a crash"
C5_DEL     = "a delivery turtle flushes its log before rebooting after a crash"
C5_REBOOT  = "a delivery turtle reboots after its control loop crashes"
C5_CLEAN   = "a delivery turtle whose run loop returns reboots without a crash report"

# A lost JOB_ACK cost a whole job on 2026-09-14, and the operator says it had
# happened before without ever being diagnosable.
A_HB       = "a turtle reporting the job is treated as having accepted it"
A_SU       = "a status update also counts as the turtle reporting the job"
A_NORECALL = "the ack timeout does not recall a turtle that is reporting the job"
A_OTHER    = "a heartbeat naming someone else's job does not accept it"
A_REQUEUE  = "a job recalled for ack timeout is requeued, not recorded complete"
A_NORMAL   = "a job that was acknowledged still completes normally"

# (label, file, [(old, new), ...], test that must go red)
G_LATE    = "a late GPS start parks and retries, and still recovers the loader (SOURCE-ONLY, weaker)"

O_REC     = "banking records the chest, with the face it actually used, before placing it"
O_ASK     = "banking still asks the ledger to clear when the chest could not be taken back"
O_ROLL    = "a clean place failure rolls the record back"
O_WRITE   = "a record that cannot be written stops the placement"
O_WIRE    = "the ore chest is a registered ledger kind, recorded and recovered first (SOURCE-ONLY, weaker)"

N_PICK  = "takeNearest picks the nearest ore, not the first"
N_EMPTY = "takeNearest returns nil for an empty list, so the caller's loop ends"
N_KEEP  = "takeNearest loses no ore and repeats none while draining a list"
N_TIE   = "equidistant ores resolve to the earliest in list order"
N_MIN   = "takeNearest always returns a minimum-distance ore, ties included"
N_WIRED = ("the per-ore pick goes through mine_flow.takeNearest, with no sort "
           "left behind (SOURCE-ONLY, weaker)")
N_CLASS   = "skip reasons are classified from the strings move.to really returns"
N_TURTLE  = "a turtle in the way is not reported as an unbreakable block"
N_UNKNOWN = "an unrecognised or missing reason becomes unknown, never a nearby bucket"
N_RENDER  = "the skip breakdown renders in a stable order so two sectors can be diffed"
N_REASON  = ("a skipped ore's reason reaches the log, not just its count "
             "(SOURCE-ONLY, weaker)")
F_KEEP   = "dropBelowFloor keeps reachable ore and counts what is below the floor"
F_REFUSE = "dropBelowFloor refuses rather than guessing a floor"
F_ORDER  = "below-floor ore is dropped before it is counted as found (SOURCE-ONLY, weaker)"
S_LEVEL  = "a scan level that did not run is never counted as scanned (SOURCE-ONLY, weaker)"
S_RETRY  = S_LEVEL
C_SLOT   = "ore that lands in a reserved slot is still dumped (SOURCE-ONLY, weaker)"
M_CRASH  = "a miner flushes its log before rebooting after a crash"
A_DIR    = "adjacentDir refuses anything that is not exactly one cell on one axis"
R_ONE    = "resumeDecision names exactly one reason for each way home"
R_ORDER  = "resumeDecision reports the most fundamental reason when several apply"
R_EMPTY  = "resumeDecision sends a turtle with no facts home, not onward"
R_OK     = "resumeDecision lets a healthy miner carry on where it stands"
A_FACE   = "adjacentDir names the face for each of the six neighbours"
A_MALF   = "adjacentDir treats a malformed position or ore as not adjacent"
A_SAFE   = ("the adjacent dig identifies the block, refuses a turtle, and otherwise "
            "declines (SOURCE-ONLY, weaker)")
D_FREE  = "noDig banks on a free face while something is below, instead of refusing"
D_BACK  = "noDig still takes the chest back after the drop"
D_KEEP  = "noDig keeps the payload aboard when every face is occupied"
DT_WIRED = ("the dock tidy banks with noDig instead of refusing on the station chest "
           "(SOURCE-ONLY, weaker)")
D_CHAIN = "noDig survives every hop from the dock tidy to the bank (SOURCE-ONLY, weaker)"

# -- A turtle that boots in the sky OVER the base (2026-12-01, w1-flight-restart-b) --------------------------------
# isInsideBuilding is a half-space (y >= FLOOR_Y, no ceiling), so a turtle stranded on the sky lane above the depot
# read as "inside the building" and was sent down the INTERNAL TAXIWAY onto the base roof at y 86-87. These mutants
# put each half of the fix back the way it was.
SKY_TAXI   = "a miner booting in the sky OVER the base does not take the internal taxiway"
SKY_SAID   = "and it is treated as a field reboot, so it announces where it is"
SKY_DOCK   = "a stuck turtle in the sky above its own dock does not tell the server it is docked"
# NOT the "directly above its own dock column" test: with the building check fixed, dropping atDock's height
# still reaches the outside-the-building branch, so that test stayed green and the mutant SURVIVED. The damage
# only shows for a turtle holding a stuck_no_fix report, whose "docked" releases the server's hold.
SKY_RECALL = "a recall to a sky turtle over the base uses the floor-aware check (SOURCE-ONLY, weaker)"
SKY_READY  = "a turtle whose boot did not end on its dock reports RETURNING, not Ready"
SKY_ABOVE  = "a turtle in the sky directly above its own dock is also held back"

MUTANTS = [
    # ── The per-ore pick (replaces mineOreList's table.sort) ────────────────
    #
    # Deliberately NOT a mutant: removing `list[n] = nil`. The list then never
    # shrinks, `while #list > 0` never ends, and this harness has no per-mutant
    # timeout -- so the hang would look like a crashed run rather than a result.
    # Same reasoning as BOOT_GUARD_ALWAYS_ON_HANGS at the bottom of this file.
    # The behaviour is pinned by N_KEEP, which drains a list to completion.
    ("the pick takes the FARTHEST ore instead of the nearest", "mine_flow.lua",
     [('        if d < bestDist then bestIdx, bestDist = i, d end',
       '        if d > bestDist then bestIdx, bestDist = i, d end')], N_PICK),

    ("equidistant ores go to the LAST one rather than the first", "mine_flow.lua",
     [('        if d < bestDist then bestIdx, bestDist = i, d end',
       '        if d <= bestDist then bestIdx, bestDist = i, d end')], N_TIE),

    ("the scan skips the second ore in the list", "mine_flow.lua",
     [('    for i = 2, n do', '    for i = 3, n do')], N_PICK),

    ("the picked ore is left in the list and the last one dropped", "mine_flow.lua",
     [('    list[bestIdx] = list[n]', '')], N_KEEP),

    ("the reported distance no longer describes the ore returned", "mine_flow.lua",
     [('    return picked, bestDist', '    return picked, 0')], N_MIN),

    ("an empty list is indexed instead of refused", "mine_flow.lua",
     # Anchored on takeNearest's own `local n = #list`: mine_flow.coveredBand
     # added a second "if n == 0 then return nil end" in 1.9.167, which made
     # this anchor ambiguous and the mutant MALFORMED on every full run.
     [('    local n = #list\n    if n == 0 then return nil end',
       '    local n = #list\n')], N_EMPTY),

    ("the miner goes back to taking ores in list order", "ore_turtle.lua",
     [('        local ore = mine_flow.takeNearest(remaining, p)',
       '        local ore = table.remove(remaining, 1)')], N_WIRED),

    # ── Ore below the dig floor is not "found" (W6, 2026-09-10) ────────────
    ("the dig floor itself is treated as below the floor", "mine_flow.lua",
     [('if o.y and o.y < minY then dropped = dropped + 1',
       'if o.y and o.y <= minY then dropped = dropped + 1')], F_KEEP),

    ("the floor test is inverted, keeping only unreachable ore", "mine_flow.lua",
     [('if o.y and o.y < minY then dropped = dropped + 1',
       'if o.y and o.y > minY then dropped = dropped + 1')], F_KEEP),

    ("a missing floor is guessed instead of refused", "mine_flow.lua",
     [('    if type(minY) ~= "number" then return nil, "no_floor" end',
       '    if false then return nil, "no_floor" end')], F_REFUSE),

    ("the miner stops splitting its scan at the dig floor", "ore_turtle.lua",
     [('local ores, belowFloor = mine_flow.dropBelowFloor(fresh, MIN_ORE_Y)',
       'local ores, belowFloor = fresh, 0')], F_ORDER),

    ("found ore is tallied from the unfiltered scan again", "ore_turtle.lua",
     [('            for _, o in ipairs(ores) do',
       '            for _, o in ipairs(fresh) do')], F_ORDER),

    # ── A scan level that did not run is not a level with no ore (W3, job_0058)
    ("the turtle guard goes back to a silent empty scan", "ore_turtle.lua",
     [('            return {}, "blocked_by_turtle"', '            return {}')], S_LEVEL),

    ("a scan that threw goes back to a silent empty scan", "ore_turtle.lua",
     [('        return {}, "scan_threw"', '        return {}')], S_LEVEL),

    ("two refusals report the same reason, so the log cannot say which", "ore_turtle.lua",
     [('        return {}, "place_failed"', '        return {}, "scan_threw"')], S_LEVEL),

    ("the caller takes the ore list and drops the reason", "ore_turtle.lua",
     # RETARGETED 2026-11-24: scanSector's returns grew from 2 to 5 in 1.9.164,
     # so this anchor had matched nothing since and the mutant reported
     # MALFORMED on every full run. Found by auditing all 571 anchors.
     [('local rawOres, scanFail, outsideLease, levelCensus, levelWatched = scanSector(i)',
       'local rawOres, outsideLease, levelCensus, levelWatched = scanSector(i)\n            local scanFail = nil')], S_LEVEL),

    ("a level that never ran no longer abandons the sector", "ore_turtle.lua",
     [('            if scanFail then\n                abort = string.format("scan_level_incomplete: %s at Y=%d after %d retries",\n                    scanFail, sy, SCAN_RETRIES)\n                break\n            end', '')], S_LEVEL),

    ("the sector is abandoned on the first refusal, with no retry", "ore_turtle.lua",
     [('                for try = 1, SCAN_RETRIES do', '                for try = 1, 0 do')], S_RETRY),

    # ── Digging an ore we already stand beside (adjacent-block dig card) ───
    # ── Resume where it stands after a reboot (resume-after-restart card) ──
    ("a recalled job is resumed", "mine_flow.lua",
     [('    if f.recalled then return "home", "job_recalled" end',
       '')], R_ONE),

    ("a turtle with no position fix carries on anyway", "mine_flow.lua",
     [('    if not f.hasFix then return "home", "no_position_fix" end',
       '')], R_ONE),

    ("an unmeasured facing is good enough to resume on", "mine_flow.lua",
     [('    if not f.facingKnown then return "home", "facing_not_measured" end',
       '')], R_ONE),

    ("a miner that cannot afford the flight home stays out", "mine_flow.lua",
     [('    if fuel < toReturn then return "home", "fuel_cannot_return" end',
       '')], R_ONE),

    ("a sector it cannot finish is started anyway", "mine_flow.lua",
     [('    if fuel < toWork then return "home", "fuel_cannot_finish_sector" end',
       '')], R_ONE),

    ("a loader that is not where the record says is ignored", "mine_flow.lua",
     [('    if f.loaderFound == false then return "home", "loader_not_found" end',
       '')], R_ONE),

    ("no loader placed is treated as a missing loader", "mine_flow.lua",
     [('    if f.loaderFound == false then return "home", "loader_not_found" end',
       '    if not f.loaderFound then return "home", "loader_not_found" end')], R_OK),

    ("the recall only counts when a job came with it", "mine_flow.lua",
     [('    if f.recalled then return "home", "job_recalled" end',
       '    if f.recalled and f.jobId then return "home", "job_recalled" end')], R_ORDER),

    ("a turtle with no facts at all resumes", "mine_flow.lua",
     [('    local f = facts or {}',
       '    local f = facts or { hasFix = true, facingKnown = true, jobId = "x", slotsOk = true }')], R_EMPTY),

    ("its own cell counts as adjacent", "mine_flow.lua",
     [('    if math.abs(dx) + math.abs(dy) + math.abs(dz) ~= 1 then return nil end',
       '    if math.abs(dx) + math.abs(dy) + math.abs(dz) > 1 then return nil end')], A_DIR),

    ("two cells in a line count as adjacent", "mine_flow.lua",
     [('    if math.abs(dx) + math.abs(dy) + math.abs(dz) ~= 1 then return nil end',
       '    if math.abs(dx) + math.abs(dy) + math.abs(dz) > 2 then return nil end')], A_DIR),

    ("up and down are swapped", "mine_flow.lua",
     [('    if dy == 1 then return "up" end', '    if dy == 1 then return "down" end')], A_FACE),

    ("+x is mapped to the west face", "mine_flow.lua",
     [('    if dx == 1 then return "forward", 1 end', '    if dx == 1 then return "forward", 3 end')], A_FACE),

    ("+z is mapped to the north face", "mine_flow.lua",
     [('    if dz == 1 then return "forward", 2 end', '    if dz == 1 then return "forward", 0 end')], A_FACE),

    ("a missing coordinate is treated as adjacent rather than refused", "mine_flow.lua",
     [('    if not (p.x and p.y and p.z and ore.x and ore.y and ore.z) then return nil end', '')], A_MALF),

    ("the adjacent dig stops identifying the block before digging it", "ore_turtle.lua",
     [('    if not (seen and type(block) == "table" and block.name == ore.name) then return nil end',
       '    if not seen then return nil end')], A_SAFE),

    ("a fleet member beside the ore is walked into instead of refused", "ore_turtle.lua",
     # RETARGETED 2026-11-24: this branch grew a second reason the same day
     # (would_dig_computer, 1.9.172), so the old single-reason anchor matched
     # nothing. Removing the whole branch is still the mutation: it makes the
     # adjacent dig fall through to walking into the cell it declined to dig.
     [('    if why == "would_dig_turtle" or why == "would_dig_computer" then\n        return false, why\n    end', '')], A_SAFE),

    ("the caller treats a refusal as not-applicable", "ore_turtle.lua",
     [('    if near ~= nil then return near, nearWhy, "beside" end', '    if near then return near, nearWhy, "beside" end')], A_SAFE),

    # ── The miner's crash line is shipped before the reboot (§5.2 card 5) ──
    ("the miner's fatal line is queued and never sent", "ore_turtle.lua",
     # Anchored on the comment above the FATAL handler's flush: 1.9.165 added a
     # second pcall(base.flushLogs) to the degraded-boot path, which made both
     # of these anchors ambiguous and the mutants MALFORMED on every full run.
     [('    -- than a crash nobody read.\n    pcall(base.flushLogs)\n',
       '    -- than a crash nobody read.\n')], M_CRASH),

    ("the flush is named but never called", "ore_turtle.lua",
     [('    -- than a crash nobody read.\n    pcall(base.flushLogs)',
       '    -- than a crash nobody read.\n    local _ = base.flushLogs')], M_CRASH),

    # ── Slot 14 is exempt from banking only while it holds fuel (node_119) ──
    ("the whole coal slot is exempt from banking again", "ore_turtle.lua",
     [('            local coalSlotHoldingFuel =\n                s == S_COAL and mine_flow.isFuelItem(item and item.name)',
       '            local coalSlotHoldingFuel = s == S_COAL')], C_SLOT),

    ("the dock tidy stops noticing the fuel buffer", "ore_turtle.lua",
     [('    if not carrying and turtle.getItemCount(S_COAL) > 0 then',
       '    if false then')], DT_WIRED),

    ("the dock tidy treats coal in the buffer as cargo", "ore_turtle.lua",
     [('        if not mine_flow.isFuelItem(it and it.name) then carrying = true end',
       '        if mine_flow.isFuelItem(it and it.name) then carrying = true end')], DT_WIRED),

    ("the coal is banked and the junk is kept", "ore_turtle.lua",
     [('                s == S_COAL and mine_flow.isFuelItem(item and item.name)',
       '                s == S_COAL and not mine_flow.isFuelItem(item and item.name)')], C_SLOT),

    # ── Banking at a dock without digging (W3's measurement, 2026-10-08) ────
    ("noDig is ignored and an occupied face is dug anyway", "mine_flow.lua",
     [('        if f.detect() and opts.noDig then', '        if false then')], D_FREE),

    ("the chest is left standing because noDig also blocks the dig back",
     "mine_flow.lua",
     [('    mine_flow.digGuarded(face.name)\n    -- Asked whether or not the dig worked',
       '    if not opts.noDig then mine_flow.digGuarded(face.name) end\n    -- Asked whether or not the dig worked')],
     D_BACK),

    ("a noDig bank with no free face drops the payload on the floor",
     "mine_flow.lua",
     [('    if not face then return false, "chest_not_placed" end',
       '    if not face then face = BANK_FACES[1] end')], D_KEEP),

    ("the dock tidy banks WITH digging allowed", "ore_turtle.lua",
     [('    dumpOres(nil, true)', '    dumpOres()')], DT_WIRED),

    ("the dock tidy refuses again whenever anything is below", "ore_turtle.lua",
     [('    print("[MINER] Dock tidy: banking travel debris")',
       '    if turtle.detectDown() then return end\n    print("[MINER] Dock tidy: banking travel debris")')],
     DT_WIRED),

    ("the miner stops passing noDig through to the bank", "ore_turtle.lua",
     [('        noDig     = noDig,', '        noDig     = false,')], D_CHAIN),

    # ── Why an ore was skipped (W3's unanswerable question, 2026-10-08) ─────
    ("a fleet turtle in the way is reported as an unbreakable block", "mine_flow.lua",
     [('    if why:find("blocked by turtle", 1, true) then return "turtle"  end\n', '')],
     N_TURTLE),

    ("an unrecognised reason is absorbed into the blocked bucket", "mine_flow.lua",
     [('    return "unknown"\nend\n\n-- Render the buckets',
       '    return "blocked"\nend\n\n-- Render the buckets')], N_UNKNOWN),

    ("a missing reason is indexed as a string instead of refused", "mine_flow.lua",
     [('    if type(why) ~= "string" then return "unknown" end\n', '')], N_UNKNOWN),

    ("a geofence refusal is no longer recognised", "mine_flow.lua",
     [('    if why:find("geofence_breach",   1, true) then return "fenced"  end\n', '')],
     N_CLASS),

    ("the skip breakdown renders in an unstable order", "mine_flow.lua",
     [('    table.sort(names)', '    table.sort(names, function(a, b) return a > b end)')],
     N_RENDER),

    ("an empty breakdown renders as nothing at all", "mine_flow.lua",
     [('    if #names == 0 then return "no reason recorded" end\n', '')], N_RENDER),

    ("the miner discards move.to's reason again", "ore_turtle.lua",
     [('    local ok1, why1 = base.move.to(ore.x, p.y, ore.z)\n    if not ok1 then return false, why1, "stepped" end',
       '    local ok1 = base.move.to(ore.x, p.y, ore.z)\n    if not ok1 then return false, nil, "stepped" end')],
     N_REASON),

    ("the skip line goes back to a bare count", "ore_turtle.lua",
     [('            skipped, attempted, scanned, belowFloor, MIN_ORE_Y,\n            mine_flow.renderSkipReasons(skipReasons)))',
       '            skipped, attempted, scanned, belowFloor, MIN_ORE_Y,\n            "bedrock/fenced/blocked"))')],
     N_REASON),

    ("the ore chest is never recorded before it is placed", "mine_flow.lua",
     [('            if L and L.record then', '            if false then')], O_REC),

    ("a failed ledger write does not stop the placement", "mine_flow.lua",
     [('                if not recOk then return false, recWhy or "ledger_write_failed" end', '')], O_WRITE),

    ("a cleanly failed place leaves its record behind", "mine_flow.lua",
     [('            if L and L.rollback then L.rollback() end', '')], O_ROLL),

    ("banking never asks the ledger to clear the chest", "mine_flow.lua",
     [('    if opts.ledger and opts.ledger.clearIfHome then opts.ledger.clearIfHome() end', '')], O_ASK),

    ("the ore chest kind is never registered", "ore_turtle.lua",
     [('base.ledger.registerKind("ore_chest",\n    { blockName = ORE_CHEST_ITEM, homeSlot = S_ORE_EC })\n', '')], O_WIRE),

    ("the ledger is recovered after the loader instead of before", "ore_turtle.lua",
     [('local ledOk, ledErr = pcall(base.recoverLedger)', 'local ledOk, ledErr = true, nil')], O_WIRE),

    ("a late GPS start gives up instead of waiting", "ore_turtle.lua",
     [('    base.waitForPositionFix("boot recovery after a late GPS start")\n', '')], G_LATE),

    ("the loader recovery is skipped again when GPS was late", "ore_turtle.lua",
     [('local rok, rerr = pcall(recoverPlacedLoader)', 'local rok, rerr = true, nil\nif _haveGpsFix then rok, rerr = pcall(recoverPlacedLoader) end')], G_LATE),

    ("seq never advances", "logship.lua",
     [("    self._seq = self._seq + 1\n", "    self._seq = self._seq\n")], SHIP),

    ("level dropped from the entry", "logship.lua",
     [("        level = level,\n", "        level = nil,\n")], LEVEL),

    ("level sticks after it is cleared", "logship.lua",
     [("        level = level,\n", '        level = level or "WARN",\n')], LEVEL),

    ("tick no longer short-circuits on urgency", "logship.lua",
     [("    if self._urgent or now - self._lastFlush >= self.INTERVAL_MS then",
       "    if now - self._lastFlush >= self.INTERVAL_MS then")], LOGSHIP),

    ("high-water mark never trips", "logship.lua",
     [("    if #self._queue >= self.FLUSH_AT then self._urgent = true end",
       "    if false then self._urgent = true end")], LOGSHIP),

    ("interval stretched tenfold", "logship.lua",
     [("    if self._urgent or now - self._lastFlush >= self.INTERVAL_MS then",
       "    if self._urgent or now - self._lastFlush >= self.INTERVAL_MS * 10 then")], QUIET),

    ("no transport discards the queue", "logship.lua",
     [('    if type(self._send) ~= "function" then return false end',
       '    if type(self._send) ~= "function" then self._queue = {} return false end')], LATE),

    ("ready() no longer consulted", "logship.lua",
     [("    if self._ready and not self._ready() then return false end\n", "")], RADIO),

    # The guard MOVED rather than deleted: still present, but consulted only
    # after the batch has been pulled out of the queue, so the lines are gone
    # whether or not there was anywhere to send them. Two steps, because a
    # single-anchor version of this is an equivalent mutant -- see below.
    ("ready() moved below the queue drain", "logship.lua",
     [("    if self._ready and not self._ready() then return false end\n", ""),
      ("    if self._send(batch, self._bootId) == false then",
       "    if self._ready and not self._ready() then return false end\n"
       "    if self._send(batch, self._bootId) == false then")], RADIO),

    ("capture chains instead of replacing", "logship.lua",
     [("    if _G[RAW_KEY] == nil then _G[RAW_KEY] = print end\n    local raw  = _G[RAW_KEY]",
       "    local raw  = print")], CAPTURE),

    ("bootId is a constant", "logship.lua",
     [('        _bootId      = os.epoch("utc"),', "        _bootId      = 1,")], BOOT),

    # Turtle-side wiring. Both the deleted and the commented-out form, because
    # the first version of the loop assertion matched a COMMENTED-OUT call and
    # stayed green -- the mutation that found it is the reason both are here.
    ("control loop stops ticking the outbox", "turtle_base.lua",
     [("            _log:tick(now)", "            -- _log:tick(now)")], LOOP),

    ("control loop's tick call commented out", "turtle_base.lua",
     [("            _log:tick(now)", "            --[[ _log:tick(now) ]]")], LOOP),

    ("control loop stops realigning the interval", "turtle_base.lua",
     [('    _log:resetInterval(os.epoch("utc"))', "    -- realign removed")], LOOP),

    ("control loop's realign commented out", "turtle_base.lua",
     [('    _log:resetInterval(os.epoch("utc"))',
       '    --[[ _log:resetInterval(os.epoch("utc")) ]]')], LOOP),

    ("a real stall no longer arms the retry", "turtle_base.lua",
     [("        _log:markSuspect()\n        _missedHeartbeats = 0",
       "        _missedHeartbeats = 0")], STALL),

    # The updater's self-refresh. Every one of these anchors also appears in
    # updater.lua's PROSE, which is why the test strips comments before matching
    # -- and why the commented-out forms are mutated here explicitly.
    # The self-refresh. These four killed the two SOURCE-ORDERING assertions
    # originally written for it -- `if false and ...` leaves the text in place,
    # and so does moving the readSelf() that feeds it -- which is why the test
    # they point at now loads updater.lua into a fake CC computer and runs it.
    ("the self-change comparison can never fire", "updater.lua",
     [("if selfBefore and selfAfter and selfAfter ~= selfBefore then",
       "if false and selfBefore and selfAfter and selfAfter ~= selfBefore then")],
     RELAUNCH),

    ("selfAfter is read before the download instead of after", "updater.lua",
     [("local selfAfter = readSelf()\n", ""),
      ("local selfBefore = readSelf()",
       "local selfBefore = readSelf()\nlocal selfAfter = readSelf()")],
     RELAUNCH),

    ("the relaunch is commented out", "updater.lua",
     [('    shell.run("updater")\n    return',
       '    --[[ shell.run("updater") ]]\n    return')],
     RELAUNCH),

    # The updater still notices it replaced itself, but only once the role files
    # have already landed from the stale list -- 2026-09-10 again with an extra
    # reboot in it.
    ("the check moves below the role download", "updater.lua",
     [("local selfAfter = readSelf()\n"
       "if selfBefore and selfAfter and selfAfter ~= selfBefore then", "if false then"),
      ('print("Verifying...")',
       "local selfAfter = readSelf()\n"
       "if selfBefore and selfAfter and selfAfter ~= selfBefore then\n"
       '    shell.run("updater")\n    return\nend\n'
       'print("Verifying...")')],
     ORDER),

    # Relaunching every single run doubles the traffic of a fifteen-turtle
    # rollout and doubles the window in which a machine is mid-update.
    ("the updater relaunches unconditionally", "updater.lua",
     [("if selfBefore and selfAfter and selfAfter ~= selfBefore then",
       "if selfBefore and selfAfter then")],
     CURRENT),

    # ── Stall witness ────────────────────────────────────────────────────
    ("freeze bar drawn from the busy case, not the idle one", "turtle_base.lua",
     [("local WITNESS_FREEZE_MS = CFG.HEARTBEAT_INTERVAL * 1000 * 2",
       "local WITNESS_FREEZE_MS = CFG.HEARTBEAT_INTERVAL * 1000 / 2")], W_IDLE),

    ("freeze bar set so high nothing reaches it", "turtle_base.lua",
     [("local WITNESS_FREEZE_MS = CFG.HEARTBEAT_INTERVAL * 1000 * 2",
       "local WITNESS_FREEZE_MS = CFG.HEARTBEAT_INTERVAL * 1000 * 100")], W_FROZE),

    ("the worst pause is never recorded", "turtle_base.lua",
     [("        if gap > _loopGapMax then _loopGapMax = gap end",
       "        if false then _loopGapMax = gap end")], W_FROZE),

    ("loop turns are not counted", "turtle_base.lua",
     [("    _loopTurns    = _loopTurns + 1", "    _loopTurns    = _loopTurns")], W_IDLE),

    ("an ACK does not clear the worst pause", "turtle_base.lua",
     [("    _loopGapMax    = 0\nend", "end")], W_CLEAR),

    ("an ACK does not clear the beat count", "turtle_base.lua",
     [("    _beatsSinceAck = 0\n    _beatsUnsent   = 0", "    _beatsUnsent   = 0")], W_CLEAR),

    ("a turtle that never connected reports a zero elapsed time", "turtle_base.lua",
     [("    if _lastAckWall == 0 then", "    if false then")], W_NEVER),

    # The drain must land AFTER the string is built. An earlier version of this
    # mutant zeroed the gap on ENTRY, which makes both calls return the same
    # (wrong) line -- so "first == second" held and it survived for the wrong
    # reason. A mutant that does not model the fault is not evidence either way.
    ("reporting drains the evidence it just described", "turtle_base.lua",
     [('        _loopGapMax / 1000, table.concat(why, "; "))\nend',
       '        _loopGapMax / 1000, table.concat(why, "; "))\n'
       "    _loopGapMax = 0\n    _beatsSinceAck = 0\n    return __drained\nend"),
      ("    return string.format(\n"
       '        "%.1fs since last ACK, %d beats attempted, loop turned %dx, worst pause %.1fs [%s]",',
       "    local __drained = string.format(\n"
       '        "%.1fs since last ACK, %d beats attempted, loop turned %dx, worst pause %.1fs [%s]",')],
     W_KEEP),

    # The two production setters. Every behavioural test drives a seam instead,
    # so deleting either leaves them all green while the field report is wrong.
    ("sendHeartbeat stops counting the beat", "turtle_base.lua",
     [("    _beatsSinceAck  = _beatsSinceAck + 1\n", "")], W_WIRED),

    ("hearing from the server no longer clears the window", "turtle_base.lua",
     [("            witnessAck(os.epoch(\"utc\"))\n", "")], W_WIRED),

    ("the warning drops the verdict again", "turtle_base.lua",
     [("                witnessVerdict(os.epoch(\"utc\"))))", '                "waiting for reconnect..."))')],
     W_WIRED),

    ("the control loop stops witnessing", "turtle_base.lua",
     [("            witnessTurn(now)\n", "")], W_WIRED),

    # ── The third explanation, which the first capture in the world found ──
    # Guarded by the SOURCE-ONLY wiring test, not by a behavioural one: every
    # behavioural test reaches this counter through base._witnessBeat instead.
    # Now guarded BEHAVIOURALLY. Its first two versions were guarded only by a
    # source assertion -- and the check itself (`not _self.modem`) could never
    # fire in the field, which no source assertion could have noticed.
    ("a beat with no modem counts as sent", "turtle_base.lua",
     [("    if not sent then _beatsUnsent = _beatsUnsent + 1 end\n", "")], W_UNSENT),

    ("the radio clause is dropped from the verdict", "turtle_base.lua",
     [("    if _beatsUnsent > 0 then", "    if false then")], W_RADIO),

    ("a declared comms gap is never noticed", "turtle_base.lua",
     [("    if _self.commsGap then _commsGapSeen = true end\n", "")], W_WIRED),

    ("every radio-less window is excused as declared", "turtle_base.lua",
     [("            _commsGapSeen and \"a declared comms gap, nothing was lost\"",
       "            true and \"a declared comms gap, nothing was lost\"")], W_UNDECL),

    ("an ACK does not clear the comms-gap flag", "turtle_base.lua",
     [("    _commsGapSeen  = false\n", "")], W_STALE),

    ("an ACK does not clear the unsent count", "turtle_base.lua",
     [("    _beatsUnsent   = 0\n", "")], W_CLEAR),

    # Clauses ADDED, not chosen between: an either/or verdict hides whichever
    # condition it happens to test second.
    ("the verdict picks one clause instead of adding them", "turtle_base.lua",
     [("    if _loopGapMax >= WITNESS_FREEZE_MS then\n"
       '        why[#why + 1] = "this turtle stopped running"\n'
       "    end",
       "    if #why == 0 and _loopGapMax >= WITNESS_FREEZE_MS then\n"
       '        why[#why + 1] = "this turtle stopped running"\n'
       "    end")], W_BOTH),

    # ── A send that knows it failed ──────────────────────────────────────
    ("a failed send drops the batch", "logship.lua",
     [("        for i = #batch, 1, -1 do table.insert(self._queue, 1, batch[i]) end\n", "")],
     S_FAILKEEP),

    ("a transport returning nothing counts as failure", "logship.lua",
     [("    if self._send(batch, self._bootId) == false then",
       "    if not self._send(batch, self._bootId) then")], S_NILOK),

    ("a failed send is retried on every loop turn", "logship.lua",
     [("    if self._sendFailed and now - self._lastFlush < self.INTERVAL_MS then return false end\n", "")],
     S_BACKOFF),

    ("a successful send never lifts the backoff", "logship.lua",
     [("    self._sendFailed = false\n    return true", "    return true")], S_BACKOFF),

    ("a successful send reports nothing", "turtle_base.lua",
     [("        _sendFailures = 0\n        return true", "        _sendFailures = 0\n        return")],
     W_SENTOK),

    ("a failed send reports nothing", "turtle_base.lua",
     [("        pcall(base.recoverModem)\n    end\n    return false\nend",
       "        pcall(base.recoverModem)\n    end\nend")], C_DETACH),

    ("the log transport discards the send result", "turtle_base.lua",
     [("        return comms.toServer(proto.MSG.TURTLE_LOG", "        comms.toServer(proto.MSG.TURTLE_LOG")],
     C_DETACH),

    ("the outbox ignores a declared comms gap", "turtle_base.lua",
     [("return _self.modem ~= nil and not _self.commsGap end", "return _self.modem ~= nil end")],
     C_GAP),

    # The server disk: the live-zone save's backup, dropped at last.
    ("the live-zone save keeps its backup again", "central_server.lua",
     [("        dropBackupAfterVerify(ACTIVE_ZONES_FILE)\n", "")], Z_BAK),

    # ── Guarded requires the install check can now see ───────────────────
    # The one this card exists for: before it, removing cloudstore from the
    # server's list left the whole suite green.
    ("updater stops shipping cloudstore to the server", "updater.lua",
     [('        "cloudstore.lua",\n', "")], MANIFEST),

    ("install stops shipping logship to the warehouse", "install.lua",
     [('        { src = FILES.logship,        name = "logship.lua"         },\n', "")], INSTALL),

    ("the scanner stops recognising reports", "tests/test_deploy_manifest.lua",
     [("        if code:find(name .. phrase, 1, true) then return true end", "        if false then return true end")],
     G_RULE),

    ("every guarded require counts, reported or not", "tests/test_deploy_manifest.lua",
     [("        if isReported(src, name) then guarded[#guarded + 1] = name end",
       "        guarded[#guarded + 1] = name")], G_RULE),

    ("the delivery exemption is dropped", "tests/test_deploy_manifest.lua",
     [('            DELIVERY = "the load sits inside `if role == proto.ROLE.MINER`; a delivery turtle never runs it",\n', "")],
     MANIFEST),

    ("an exemption loses its reason", "tests/test_deploy_manifest.lua",
     [('            SUPPORT  = "the load sits inside `if role == proto.ROLE.MINER`; a support turtle never runs it",',
       '            SUPPORT  = "miner only",')], G_EXEMPT),

    # ── The push witness ─────────────────────────────────────────────────────
    ("the push's own turn is counted", "central_server.lua",
     [("    if w.skip then w.skip = false; w.cur = {}; return end\n", "")], P_NONE),

    ("the witness blames the scan for every window", "central_server.lua",
     [("    if PERIPHERAL_STEPS[name] then w.peripheral = true end", "    w.peripheral = true")], P_OTHER),

    ("the witness never blames the scan", "central_server.lua",
     [("    if PERIPHERAL_STEPS[name] then w.peripheral = true end", "    w.peripheral = false")], P_SCAN),

    ("an empty window is reported as a scan", "central_server.lua",
     [("    if w.turns == 0 then", "    if false then")], P_NONE),

    ("the trail drops the steps", "central_server.lua",
     [('    w.cur[#w.cur + 1] = string.format("%s %dms", name, ms)\n', "")], P_HIDDEN),

    ("a capped trail hides what it dropped", "central_server.lua",
     [('        more > 0 and string.format(" (+%d more)", more) or "",', '        "",')], P_CAP),

    ("the reply does not end the window", "central_server.lua",
     [("function pushWitness.stop() pushWitness.w = nil end", "function pushWitness.stop() end")], P_STOP),

    ("the timeout line drops the evidence", "central_server.lua",
     [("                    pushWitness.summary() or \"no window recorded\"))\n                pushWitness.stop()",
       "                    \"\"))\n                pushWitness.stop()")], P_WIRED),

    ("timed stops recording steps", "central_server.lua",
     [("        pushWitness.step(name, ms)\n", "")], P_WIRED),

    ("the loop stops counting turns", "central_server.lua",
     [("            pushWitness.turn(event)\n", "")], P_WIRED),

    # ── The low-disk warning ────────────────────────────────────────────────
    ("the warning threshold goes back to 120 KB", "central_server.lua",
     [("local DISK_WARN_BYTES  = 350000", "local DISK_WARN_BYTES  = 120000")], D_EARLY),

    ("the warning fires at any free space", "central_server.lua",
     [("(free < DISK_WARN_BYTES and 1) or 0", "1")], D_QUIET),

    ("a worse level waits for the repeat window", "central_server.lua",
     [("    if level <= _lastDiskLevel and now - _lastDiskWarn < DISK_WARN_EVERY then return end",
       "    if now - _lastDiskWarn < DISK_WARN_EVERY then return end")], D_FLOOR),

    ("the floor is only a warning", "central_server.lua",
     [("    if level == 2 then logError(msg) else logWarn(msg) end", "    logWarn(msg)")], D_FLOOR),

    ("the same level repeats every call", "central_server.lua",
     [("    if level <= _lastDiskLevel and now - _lastDiskWarn < DISK_WARN_EVERY then return end\n", "")],
     D_REPEAT),

    ("the warning calls live zones expendable again", "central_server.lua",
     [('"both LIVE state, do not delete them; a leftover active_zones.dat.bak "',
       '"zones are also in the cloud store, so the disk copy is expendable; "')], D_SAFE),

    ("the minute rollup stops checking the disk", "central_server.lua",
     [("                loopLastRollup = now2\n", "                loopLastRollup = now2\n                -- gone\n"),
      ("                warnIfDiskTight()\n            end", "            end")], D_MINUTE),

    # -- A lost JOB_ACK must not cost the job -----------------------------
    ("the heartbeat stops carrying the evidence", "central_server.lua",
     [('        jobQueue.noteWorking(p.jobId, msg.from)\n        jobQueue.recallCancelled(p.jobId, msg.from)\n', '        jobQueue.recallCancelled(p.jobId, msg.from)\n')],
     A_HB),

    ("the status update stops carrying the evidence", "central_server.lua",
     [("    jobQueue.noteWorking(p.jobId, msg.from)\n    jobQueue.progress", "    jobQueue.progress")],
     A_SU),

    ("any turtle can vouch for any job", "central_server.lua",
     [("    if job.assignedTo ~= turtleId then return end\n", "")], A_OTHER),

    ("the evidence does not clear the ack deadline", "central_server.lua",
     [("    job.ackBy     = nil\n    job.status    = JOB_STATUS.IN_PROGRESS",
       "    job.status    = JOB_STATUS.IN_PROGRESS")], A_HB),
    # Targeted at A_HB, not at the recall test. With the status already set to
    # IN_PROGRESS, checkAckTimeouts skips the job anyway, so dropping this line
    # does NOT bring the recall back -- it is belt-and-braces. What actually
    # guards it is A_HB's assertion that the deadline is cleared.

    ("a recall is not remembered", "central_server.lua",
     [("            job.recalledForAck = true\n", "")], A_REQUEUE),

    ("a recalled job is recorded complete again", "central_server.lua",
     [("    if job.recalledForAck and job.status == JOB_STATUS.ASSIGNED then",
       "    if false then")], A_REQUEUE),

    ("every completion is requeued", "central_server.lua",
     [("    if job.recalledForAck and job.status == JOB_STATUS.ASSIGNED then",
       "    if true then")], A_NORMAL),
    # ── The stale sector order after a reconnect ─────────────────────────────
    ("the server replays to every reconnecting miner again", "central_server.lua",
     [("                    if la and awaitingSector ~= false then", "                    if la then")],
     K_MID),

    ("the server replays only to a miner that says so", "central_server.lua",
     [("                    if la and awaitingSector ~= false then",
       "                    if la and awaitingSector == true then")], K_OLD),

    ("the server never replays", "central_server.lua",
     [("                    if la and awaitingSector ~= false then",
       "                    if false then")], K_WAIT),

    ("the handler drops the turtle's answer", "central_server.lua",
     [("p.midJob, p.awaitingSector, p.privateChannel)",
       "p.midJob, nil, p.privateChannel)")], K_MID),

    ("withholding is silent", "central_server.lua",
     [('                            "Withheld SECTOR_ASSIGN (%d,%d) from %s on re-link: "',
       '                            "SECTOR_ASSIGN (%d,%d) %s re-link: "')], K_MID),

    ("receive stops remembering what it waits for", "turtle_base.lua",
     [("    _jobAwaiting = (wantType == nil) and AWAIT_ANY or wantType\n", "")], T_WAIT),

    ("a timed-out receive forgets the wait", "turtle_base.lua",
     [("    if msg ~= nil then _jobAwaiting = nil end", "    _jobAwaiting = msg and nil or nil")],
     T_WAIT),

    ("a delivered message does not end the wait", "turtle_base.lua",
     [("    if msg ~= nil then _jobAwaiting = nil end\n", "")], T_GOT),

    ("any wait counts as waiting for a sector", "turtle_base.lua",
     [("    if type(w) == \"table\" then return w[t] == true end", "    if type(w) == \"table\" then return true end")],
     T_ELSE),

    ("the reconnect stops reporting", "turtle_base.lua",
     [("            awaitingSector = base.isAwaiting(proto.MSG.SECTOR_ASSIGN),\n", "")], T_REG),

    # -- Crash handlers, delivery and support (card 5, signed off 2026-09-11) --
    ("support stops flushing on a crash", "support_turtle.lua",
     [("    pcall(base.flushLogs)\n    sleep(20)", "    sleep(20)")], C5_SUP),

    ("delivery stops flushing on a crash", "delivery_turtle.lua",
     [('    print("[DELIVERY] Rebooting in 20s...")\n    pcall(base.flushLogs)\n',
       '    print("[DELIVERY] Rebooting in 20s...")\n')], C5_DEL),

    ("delivery calls its run loop bare again", "delivery_turtle.lua",
     [("local ok, err = pcall(base.run, function(job)", "local ok, err = true, nil; base.run(function(job)")],
     C5_REBOOT),

    ("delivery no longer reboots", "delivery_turtle.lua",
     [("    sleep(20)\nend\nos.reboot()", "    sleep(20)\nend")], C5_REBOOT),

    ("delivery reboots only after a crash", "delivery_turtle.lua",
     [("    sleep(20)\nend\nos.reboot()", "    sleep(20)\n    os.reboot()\nend")], C5_CLEAN),

    # -- The healthy baseline ---------------------------------------------
    ("the baseline is reset by an ACK like every other counter", "turtle_base.lua",
     [("    _commsGapSeen  = false\n    _loopTurns     = 0",
       "    _commsGapSeen  = false\n    _baseTurns     = 0\n    _loopTurns     = 0")], B_ACK),

    ("the baseline never resets, so it becomes a lifetime average", "turtle_base.lua",
     [("    _baseTurns, _baseGapMax, _baseSince = 0, 0, now\n", "")], B_WINDOW),

    ("the loop stops counting its own turns for the baseline", "turtle_base.lua",
     [("    _baseTurns    = _baseTurns + 1\n", "")], B_RATE),

    ("a turtle with no turns still claims a rate", "turtle_base.lua",
     [("    if _baseSince == 0 or _baseTurns == 0 then return nil end",
       "    if false then return nil end")], B_EMPTY),

    ("the rate is turns per window instead of per second", "turtle_base.lua",
     [("        _baseTurns / (span / 1000), _baseMsgs / (span / 1000),",
       "        _baseTurns, _baseMsgs / (span / 1000),")], B_RATE),

    ("the baseline is sampled during a disconnect too", "turtle_base.lua",
     [("if _heartbeatCount % BASELINE_EVERY == 0 and not _self.serverDown then",
       "if _heartbeatCount % BASELINE_EVERY == 0 then")], B_GATE),

    ("production never takes a baseline at all", "turtle_base.lua",
     [('        reportBaseline(os.epoch("utc"))\n', "")], B_GATE),

    # -- The drain measurement --------------------------------------------
    ("the loop stops counting the messages it handles", "turtle_base.lua",
     [("                _baseMsgs = _baseMsgs + 1\n", "")], D_WIRED),

    ("server traffic is not counted", "turtle_base.lua",
     [("            _baseAcks = _baseAcks + 1\n", "")], D_WIRED),

    ("beats sent are not counted", "turtle_base.lua",
     [("    _baseBeats      = _baseBeats + 1\n", "")], D_WIRED),

    ("the drain counters survive the window and become a lifetime average",
     "turtle_base.lua",
     [("    _baseMsgs, _baseAcks, _baseBeats = 0, 0, 0\n", "")], D_RESET),

    ("the drain rate is messages per window instead of per second",
     "turtle_base.lua",
     [("        _baseTurns / (span / 1000), _baseMsgs / (span / 1000),",
       "        _baseTurns / (span / 1000), _baseMsgs,")], D_RATE),

    ("acks and beats are reported the wrong way round", "turtle_base.lua",
     [("        _baseAcks, _baseBeats, span / 1000, _baseTurns, _baseGapMax / 1000)",
       "        _baseBeats, _baseAcks, span / 1000, _baseTurns, _baseGapMax / 1000)")],
     D_ACKS),

    # -- REBOOT, and the membership rule -----------------------------------
    ("REBOOT is dropped from CTRL_TYPES", "turtle_base.lua",
     [("    [proto.MSG.REBOOT]        = true,\n", "")], R_CTRL),

    ("the reboot fails the job on its way out", "turtle_base.lua",
     [("            _log:urgent()\n            sleep(1)",
       "            base.sendFailed(\"reboot\", false)\n            sleep(1)")], R_NOFAIL),

    ("the reboot branch does not reboot", "turtle_base.lua",
     [("            sleep(1)\n            os.reboot()",
       "            sleep(1)")], R_NOFAIL),
    # -- RE_REGISTER -------------------------------------------------------
    ("RE_REGISTER is dropped from CTRL_TYPES", "turtle_base.lua",
     [("    [proto.MSG.RE_REGISTER]   = true,\n", "")], RR_CTRL),

    ("re-registering clears busy, so it reads as a fresh boot", "turtle_base.lua",
     [("            local ok, err = pcall(register)",
       "            _self.busy = false\n            local ok, err = pcall(register)")],
     RR_BUSY),

    ("re-registering reboots after all", "turtle_base.lua",
     [("            local ok, err = pcall(register)",
       "            os.reboot()")], RR_BUSY),

    ("midJob stops coming from busy", "turtle_base.lua",
     [("            midJob   = _self.busy,",
       "            midJob   = false,")], RR_PAY),

    # -- One radio message is taken once --------------------------------------
    ("the job's wait takes a message the control loop already took", "turtle_base.lua",
     [("                    if firstSight(msg) then\n", "                    if true then\n")], T_ONCE),

    ("the control loop acts on a message the job already took", "turtle_base.lua",
     [("                       and firstSight(msg) then\n", "                       then\n")], T_ONCE),

    ("a waiting job does not look in its inbox for what the control loop filed", "turtle_base.lua",
     [("                    local ready2 = inboxPop(q, wantType)\n",
       "                    local ready2 = nil\n")], T_ONCE),

    ("a job waiting for something else files a second copy", "turtle_base.lua",
     [("                    if firstSight(msg) then\n", "                    if true then\n")], T_OTHER),

    ("beacons are claimed like any message, so the job's beacon wait starves", "turtle_base.lua",
     [("    if TRANSIENT_TYPES[msg.type] then return true end\n", "")], T_OTHER),

    ("the key ignores the sequence number", "turtle_base.lua",
     [('tostring(msg.from) .. "|" .. tostring(msg.seq) .. "|" .. tostring(msg.ts)',
       'tostring(msg.from) .. "|" .. tostring(msg.ts)')], T_RESEND),

    ("the key ignores the timestamp", "turtle_base.lua",
     [('tostring(msg.from) .. "|" .. tostring(msg.seq) .. "|" .. tostring(msg.ts)',
       'tostring(msg.from) .. "|" .. tostring(msg.seq)')], T_RESTART),

    ("the list is never trimmed", "turtle_base.lua",
     [("    while #_recentKeys > RECENT_MAX do\n", "    while false do\n")], T_BOUND),

    ("a trimmed key stays marked seen, so eviction drops", "turtle_base.lua",
     [("        _recentSet[table.remove(_recentKeys, 1)] = nil\n",
       "        table.remove(_recentKeys, 1)\n")], T_BOUND),

    ("a server send re-transmits a stored message", "central_server.lua",
     [("    local msg = proto.encode(msgType, \"server\", turtleId, payload)\n",
       "    local msg = state.lastSent or {}\n    state.lastSent = msg\n")], T_ENCODE),

    # -- Two miners on one zone -------------------------------------------------
    ("completions are classified by the zone's current phase again", "central_server.lua",
     [("        donePhase = doneLa.phase\n", "        donePhase = zonePhase\n")], Z_SURVEY),

    ("the same, seen from a late MINE", "central_server.lua",
     [("        donePhase = doneLa.phase\n", "        donePhase = zonePhase\n")], Z_MINE),

    ("the late-completion line is never written", "central_server.lua",
     [("    if donePhase ~= zonePhase then\n", "    if false then\n")], Z_SURVEY),

    ("assignments stop recording their phase", "central_server.lua",
     [('                                      phase = zone.phase or "MINE", jobId = jobId,\n',
       '                                      jobId = jobId,\n')], Z_SURVEY),

    ("an unstamped order is trusted anyway", "central_server.lua",
     [("    if doneLa and doneLa.phase and doneLa.x == p.sectorX",
       "    if doneLa and doneLa.x == p.sectorX")], Z_OLD),

    ("the rescan list includes held sectors", "central_server.lua",
     [("            if sectorHolder(zone, s.x, s.z, msg.from) then\n",
       "            if false then\n")], Z_RESCAN),

    ("sectors are handed out whoever holds them", "central_server.lua",
     [("        if not sectorHolder(zone, list[i].x, list[i].z, minerId) then\n",
       "        if true then\n")], Z_HELD),

    ("a blocked list reads as an empty one", "central_server.lua",
     [("    return nil, #list > 0\n", "    return nil, false\n")], Z_BLOCK),

    ("a failed job keeps its hold", "central_server.lua",
     [('    if not job or (job.status ~= "ASSIGNED" and job.status ~= "IN_PROGRESS") then\n',
       "    if not job then\n")], Z_FAILED),

    ("a hold on another zone counts", "central_server.lua",
     [("    return state.miningZones[jobId] == zone\n", "    return true\n")], Z_OTHER),

    ("finishing does not clear the hold", "central_server.lua",
     [("    if zone and zone.lastAssignments then zone.lastAssignments[minerId] = nil end\n", "")],
     Z_CLEAR),

    ("a RESCAN request pops the mine list again", "central_server.lua",
     [('    elseif zone.phase == "RESCAN" and zone.rescanSectors and #zone.rescanSectors > 0 then\n',
       '    elseif false then\n')], Z_REQ),

    ("a late rescan result goes to the list that was already used", "central_server.lua",
     [('        if hasOre and zonePhase == "MINE" and zone.postRescan then\n',
       "        if false then\n")], Z_LATE_RS),

    ("a completing job never checks for an orphaned zone", "central_server.lua",
     [("    respawnIfOrphaned(jobId, job, state.miningZones[jobId])\n    state.miningZones[jobId] = nil\n    saveJobs()\nend\n",
       "    state.miningZones[jobId] = nil\n    saveJobs()\nend\n")], Z_ORPHAN),

    ("an orphaned zone is respawned silently", "central_server.lua",
     [('        "Zone %s left with %d unmined sector(s) after %s %s and %d of %d miner(s) on it",',
       '        "Zone %s respawned (%d) after %s %s",')], Z_ORPHAN),

    ("the orphan check counts a live job on the zone as nobody", "central_server.lua",
     [("                if j2key == zone.persistentKey then onZone = onZone + 1 end\n", "")], E_FULL),

    ("a failed job no longer respawns", "central_server.lua",
     [("    if job.status == JOB_STATUS.FAILED or job.cancelledByOperator then\n        respawnIfOrphaned(jobId, job, zone)\n",
       "    if job.cancelledByOperator then\n        respawnIfOrphaned(jobId, job, zone)\n")], RESPAWN),

    ("hand-outs are not logged", "central_server.lua",
     [('    logInfo(string.format("Assigned sector (%d,%d)%s to %s [%s]",\n',
       '    (function() end)(string.format("Assigned sector (%d,%d)%s to %s [%s]",\n')], Z_LOGGED),

    ("the RESCAN-request fix leaves no trace", "central_server.lua",
     [('        logInfo(string.format("SECTOR_REQUEST from %s during RESCAN of %s',
       '        (function() end)(string.format("SECTOR_REQUEST from %s during RESCAN of %s')], Z_REQ),

    ("the late-rescan fix leaves no trace", "central_server.lua",
     [('                logInfo(string.format(\n                    "Late rescan (%d,%d)',
       '                ;(function() end)(string.format(\n                    "Late rescan (%d,%d)')], Z_LATE_RS),

    ("sendComplete logs nothing", "turtle_base.lua",
     [('    logInfo(string.format("JOB_COMPLETE sent for %s%s", tostring(_self.jobId),',
       '    ;(function() end)(string.format("JOB_COMPLETE sent for %s%s", tostring(_self.jobId),')], SC_LINE),

    ("sendComplete never reports a failed send", "turtle_base.lua",
     [('        sent and "" or " -- the send FAILED (no modem)"))', '        ""))')], SC_LINE),

    ("the dump never reports unmapped done sectors", "central_server.lua",
     [("            if #unmapped > 0 then\n", "            if false then\n")], R_DUMP),

    ("the dump counts a mapped sector as unmapped", "central_server.lua",
     [("                if not (pz.sectorOreMap or {})[sKey] then unmapped[#unmapped + 1] = sKey end\n",
       "                unmapped[#unmapped + 1] = sKey\n")], R_DUMP),

    ("the dump totals nothing", "central_server.lua",
     [("                    total = total + (tonumber(n) or 0)\n", "")], R_DUMP),

    ("the warehouse is left out of the update fan-out", "central_server.lua",
     [("    proto.send(state.modem, proto.CH_WAREHOUSE,\n        proto.encode(proto.MSG.UPDATE_ALL, \"server\", \"warehouse\", { ref = ref }))\n", "")], U_WARE),

    ("a busy turtle is skipped instead of staged", "central_server.lua",
     [("                tr.pendingUpdate = ref or true\n                nStaged = nStaged + 1\n",
       "                nStaged = nStaged + 1\n")], U_WARE),

    ("a cancel respawns a replacement again", "central_server.lua",
     [("    if job.cancelledByOperator then\n        logInfo(string.format(\"Zone %s has",
       "    if false then\n        logInfo(string.format(\"Zone %s has")], C_CANCEL),

    ("the cancel flag is never set", "central_server.lua",
     [("    job.cancelledByOperator = true\n", "")], C_CANCEL),

    ("a nil recipient stays nil, as it did for nine days", "protocol.lua",
     [("        to      = to or \"server\",", "        to      = to,")], P_TOSRV),

    ("every message is addressed to the server", "protocol.lua",
     [("        to      = to or \"server\",", "        to      = \"server\",")], P_KEEP),

    # -- Ore-priced job ETA (1.9.117, re-anchored for 1.9.118) ----------------
    ("the ore term is dropped, so every sector costs the same", "central_server.lua",
     [("    if left > 0 then return ETA.OVERHEAD_S + left * ETA.S_PER_ORE end\n",
       "    if left > 0 then return ETA.OVERHEAD_S end\n")], E_ORE),

    ("the work is not divided between the miners", "central_server.lua",
     [("    local secs = math.max(total / math.max(miners, holders), longest)\n",
       "    local secs = math.max(total, longest)\n")], E_ORE),

    ("a sector's depth levels are not summed", "central_server.lua",
     [("            for _, n in pairs(seen) do total = total + (tonumber(n) or 0) end\n",
       "            for _, n in pairs(seen) do total = tonumber(n) or 0 end\n")], E_ORE),

    ("an unpriced sector costs nothing at all", "central_server.lua",
     [("    return ETA.EMPTY_S\nend\n", "    return 0\nend\n")], E_EMPTY),

    ("the passes still to come are ignored", "central_server.lua",
     [("        queued = queued + all * ETA.RESCAN_S + all * ETA.EMPTY_S\n", "")], E_PASSES),

    # -- The sectors being mined right now (1.9.118) --------------------------
    #
    # This is the regression that read 191 minutes for two and a half hours of
    # digging. Each of these mutants is a way of not seeing the work in hand.
    ("the sectors in the miners' hands are not priced at all", "central_server.lua",
     [("        local secs = la.isSurvey and ETA.SURVEY_S or ETA.heldSecs(zone, la.x, la.z)\n",
       "        local secs = 0\n")], E_HELD),

    ("a sector is charged for ore that has already come out of it",
     "central_server.lua",
     [("    return math.max(0, ETA.foundOre(zone, x, z) - ETA.minedOre(zone, x, z))\n",
       "    return ETA.foundOre(zone, x, z)\n")], E_FALL),

    ("the setup overhead is charged again after the sector has started reporting",
     "central_server.lua",
     [("    if ETA.minedOre(zone, x, z) <= 0 then\n", "    if true then\n")], E_FALL),

    ("the deepest sector in one miner's hands is not a floor", "central_server.lua",
     [("    local secs = math.max(total / math.max(miners, holders), longest)\n",
       "    local secs = total / math.max(miners, holders)\n")], E_LONG),

    # -- What the survey has not seen, and the trip home (1.9.119) ------------
    #
    # Measured over job_0088: the estimate read 45 minutes for a 6h44m job while
    # the survey was out, jumped to 96 minutes with 22 left to run when the
    # rescan queued re-mine work, and sat 11-16 minutes short at all 68 samples
    # in between.
    ("an unscanned sector is priced as empty again", "central_server.lua",
     [("    if not ETA.hasScan(zone, x, z) and (zone.surveyDone or 0) < (zone.surveyTotal or 0) then\n"
       "        return ETA.OVERHEAD_S + ETA.meanOre(zone) * ETA.S_PER_ORE\n"
       "    end\n", "")], E_UNSCAN),

    ("the prior keeps charging after the survey has been everywhere",
     "central_server.lua",
     [("    if not ETA.hasScan(zone, x, z) and (zone.surveyDone or 0) < (zone.surveyTotal or 0) then\n",
       "    if not ETA.hasScan(zone, x, z) then\n")], E_EMPTY),

    ("this zone's own scans are ignored in favour of the fleet figure",
     "central_server.lua",
     [('    local mean = (n == 0) and ETA.UNKNOWN_ORE or (total / n)\n',
       '    local mean = ETA.UNKNOWN_ORE\n')], E_ZONEPR),

    ("a re-mine sector is charged for the survey's original view",
     "central_server.lua",
     [("    local left = ETA.oreLeft(zone, x, z)\n",
       "    local left = ETA.foundOre(zone, x, z)\n")], E_REMINE),

    ("the trip home is not priced at all", "central_server.lua",
     [("    return math.floor(secs + ETA.RETURN_S)\n",
       "    return math.floor(secs)\n")], E_HOME),

    ("the trip home is divided between the miners", "central_server.lua",
     [("    return math.floor(secs + ETA.RETURN_S)\n",
       "    return math.floor(secs + ETA.RETURN_S / miners)\n")], E_HOME),

    # -- A zone left short of miners (1.9.121) --------------------------------
    #
    # job_0095 joined a four-sector zone, worked two and a half minutes and
    # reported itself complete. The zone then ran on one miner instead of two,
    # because the respawn was written to notice a zone going SILENT and half a
    # crew is not silence.
    ("a zone at half crew counts as fully crewed", "central_server.lua",
     [("    if onZone >= wanted then return end\n",
       "    if onZone >= 1 then return end\n")], E_HALF),

    ("the crew size ignores how many sectors the zone has", "central_server.lua",
     [("    local wanted = math.max(1, math.min(\n        math.ceil((zone.total or 1) / SECTORS_PER_MINER), math.max(fleetMiners, 1)))\n",
       "    local wanted = 1\n")], E_HALF),

    ("a zone already at full crew is topped up anyway", "central_server.lua",
     [("    if onZone >= wanted then return end\n", "")], E_FULL),

    # -- A whole-host outage mid-job (1.9.122) ---------------------------------
    ('boot recovery is never recognised', "central_server.lua",
     [('    if type(p.detail) == "string" and p.detail:find("^recovering:") then\n        registry.beginRecovery', '    if false then\n        registry.beginRecovery')], O_REQUEUE),

    ('every loader swap is treated as boot recovery', "central_server.lua",
     [('    if not t.homeAfterReboot then t.commsGapGraceSec = nil end\nend\nhandlers[proto.MSG.MINE_PHASE] = handleMinePhase\n', '    if not t.homeAfterReboot then t.commsGapGraceSec = nil end\n    if p.phase == proto.PHASE.RETRIEVING then registry.beginRecovery(msg.from) end\nend\nhandlers[proto.MSG.MINE_PHASE] = handleMinePhase\n')], O_SWAP),

    ('the recovering turtle is left dispatchable', "central_server.lua",
     [('    t.status          = proto.STATUS.RETURNING\n', '')], O_REQUEUE),

    ('boot recovery gets only the short swap grace', "central_server.lua",
     [('    if not t.homeAfterReboot then t.commsGapGraceSec = nil end\nend\nhandlers[proto.MSG.MINE_PHASE]', '    t.commsGapGraceSec = nil\nend\nhandlers[proto.MSG.MINE_PHASE]')], O_REQUEUE),

    ('the offline timer ignores the per-turtle grace', "central_server.lua",
     [('            and (now - t.phaseAt) < ((t.commsGapGraceSec or CFG.COMMS_GAP_GRACE_SEC) * 1000)\n', '            and (now - t.phaseAt) < (CFG.COMMS_GAP_GRACE_SEC * 1000)\n')], O_GRACE),

    ('a turtle may claim any job it names', "central_server.lua",
     [('        if not (claimed and claimed.assignedTo == id) then\n', '        if false then\n')], O_CLAIM),

    ("a refused claim wipes the turtle's real job", "central_server.lua",
     [('            jobId = (own and own.assignedTo == id) and t.jobId or nil\n', '            jobId = nil\n')], O_KEEP),

    ('any crash on record is blamed for the restart', "central_server.lua",
     [('    elseif crashAt and crashAt >= alive - 1000 then\n', '    elseif crashAt then\n')], O_EXT),

    ('a fresh crash is not recognised as one', "central_server.lua",
     [('    elseif crashAt and crashAt >= alive - 1000 then\n', '    elseif false then\n')], O_CRASH),

    ('an update is not recognised as one', "central_server.lua",
     [('    elseif prevVer and prevVer ~= proto.VERSION then\n', '    elseif false then\n')], O_UPDATE),

    ('the alive stamp drops the version', "central_server.lua",
     [('        f.write(string.format("%d %s", nowMs or os.epoch("utc"), proto.VERSION))\n', '        f.write(string.format("%d", nowMs or os.epoch("utc")))\n')], O_STAMP),

    ("a restart with no alive stamp blames any crash on record", "central_server.lua",
     [('    if not alive then\n', '    if false then\n')], O_FIRST),

    ('the fan-out does not say which commit', 'central_server.lua',
     [('        nImmediate, nStaged, ref and ("pinned to " .. ref) or "from master (no commit named)"))\n', '        nImmediate, nStaged, "from master (no commit named)"))\n')], C_SEND),

    # -- A recall mid-flight turns the miner back (2026-09-22) ---------------
    ('the horizontal legs ignore the abort', 'turtle_base.lua',
     [('    while _self.pos.x ~= tx do\n        if _self.moveAbort and _self.moveAbort() then return false, "aborted" end\n', '    while _self.pos.x ~= tx do\n')], A_STOP),

    ('the climb ignores the abort', 'turtle_base.lua',
     [('    while _self.pos.y < ty do\n        if _self.moveAbort and _self.moveAbort() then return false, "aborted" end\n', '    while _self.pos.y < ty do\n')], A_AXES),

    ('the miner never arms the abort', 'ore_turtle.lua',
     [('        base.setMoveAbort(base.isRecalled)\n', '')], A_MINER),

    ('the trip home can be abandoned', 'ore_turtle.lua',
     [('        -- The trip home is never abandoned, whatever was set for the way out.\n        base.setMoveAbort(nil)\n', '')], A_MINER),

    # -- A recovering miner is held, job or no job (2026-10-08 double reboot) --
    ('a recovering miner with no job is not held', 'central_server.lua',
     [('    registry.holdUntilDocked(id)\n    t.commsGapGraceSec = CFG.BOOT_RECOVERY_GRACE_SEC\n', '    t.commsGapGraceSec = CFG.BOOT_RECOVERY_GRACE_SEC\n')], RB_AGAIN),

    # Release 3: rebooted_outside_base no longer holds (its own mutant above);
    # what can still go wrong for this miner is the DOCKED phase not releasing it.
    ('a miner\'s DOCKED phase report no longer releases it', 'central_server.lua',
     [('        registry.endRecovery(msg.from)\n    end\n    jobQueue.progress(', '    end\n    jobQueue.progress(')], RB_HOME),

    ('a stuck turtle is still offered work', 'central_server.lua',
     [('    registry.holdUntilDocked(id)\nend\n', 'end\n')], ST_SERVER),

    ('a miner home with nothing to recover stays RETURNING', 'ore_turtle.lua',
     [('    base.setStatus(proto.STATUS.IDLE)\n    reportPhase(proto.PHASE.DOCKED)\nend)\n', '    reportPhase(proto.PHASE.DOCKED)\nend)\n')], RB_IDLE),

    ('it claims a dock it never reached', 'ore_turtle.lua',
     [('    if docked == false then\n        print("[MINER] Flying home after an out-of-base reboot did NOT reach', '    if false then\n        print("[MINER] Flying home after an out-of-base reboot did NOT reach')], RB_IDLE),

    ('its flight home waits on a server that is down', 'ore_turtle.lua',
     # Anchored on the comment above the rebooted-outside-base flight: 1.9.161's
     # three-minute hold-expiry path added a SECOND identical sequence, which
     # made this anchor ambiguous and the mutant MALFORMED on every full run.
     [('    -- for a second reboot must not hold it mid-air waiting for permission.\n    base.setAutonomousReturn(true)\n    local docked, dockErr = base.returnToDockFromSky()\n    base.setAutonomousReturn(false)\n', '    -- for a second reboot must not hold it mid-air waiting for permission.\n    local docked, dockErr = base.returnToDockFromSky()\n    base.setAutonomousReturn(false)\n')], RB_IDLE),

    ('refreshCraftable polls with the warehouse alive', 'central_server.lua',
     [('        -- stalls, 588 ms. Same guard and window as refreshStorage\'s.\n        if os.epoch("utc") - (state.storageSenderSeenAt or 0) < 180000 then return end\n', "        -- stalls, 588 ms. Same guard and window as refreshStorage's.\n")], CRAFT_WH),

    # -- The placed-item ledger: storage (recovery layer release 2) -----------
    ('the ledger claims a record it could not write', 'turtle_base.lua',
     [('    if not f then\n        -- Leave the cache alone: claiming a placement we could not persist\n        -- would be a lie in memory as well as on disk.\n        return false, "ledger_write_failed"\n    end\n', '    if not f then\n        base.ledger._cache[kind], base.ledger._loaded[kind] = rec, true\n        return true\n    end\n')], LG_DISK),

    ('clearing one kind clears them all', 'turtle_base.lua',
     [('    local p = base.ledger.path(kind)\n    if fs.exists(p) then fs.delete(p) end\nend\n', '    for _, n in ipairs(fs.list("")) do\n        if n:match("^ledger_") then fs.delete(n) end\n    end\n    base.ledger._cache, base.ledger._loaded = {}, {}\nend\n')], LG_TWO),

    ('a rollback leaves the file on disk', 'turtle_base.lua',
     [('function base.ledger.rollback(kind)\n    base.ledger.clear(kind)\n', 'function base.ledger.rollback(kind)\n    base.ledger._cache[kind], base.ledger._loaded[kind] = nil, true\n')], LG_ROLL),

    ('a truncated ledger file raises at boot', 'turtle_base.lua',
     [('    local ok, data = pcall(textutils.unserialise, raw or "")\n', '    local ok, data = true, textutils.unserialise(raw or "")\n    if data == nil then error("ledger: unreadable", 0) end\n')], LG_TRUNC),

    # -- The placed-item ledger: recovery (recovery layer release 2) ----------
    ('recovery digs whatever is there', 'turtle_base.lua',
     [('    if not (seen and type(data) == "table" and data.name == blockName) then\n', '    if false then\n')], LR_ID),

    ('recovery trusts a turtle that has moved', 'turtle_base.lua',
     [('    if _self.pos.x ~= at.x or _self.pos.y ~= at.y or _self.pos.z ~= at.z then\n', '    if false then\n')], LR_POS),

    ('a failed recovery throws the record away', 'turtle_base.lua',
     [('    logWarn("Ledger: " .. detail)\n', '    logWarn("Ledger: " .. detail)\n    base.ledger.clear(kind)\n')], LR_ID),

    ('recovery drops cargo to make room', 'turtle_base.lua',
     [('    if not hasRoom() then base.makeRoomBeforeDig() end\n', '    if not hasRoom() then turtle.select(1); turtle.dropDown() end\n')], LR_ROOM),

    ('recovery never borrows the pickaxe', 'turtle_base.lua',
     [('    if _digToolWrapper then\n        if not pcall(_digToolWrapper, "recovering the " .. kind, dig) then dug = false end\n', '    if false then\n        if not pcall(_digToolWrapper, "recovering the " .. kind, dig) then dug = false end\n')], LR_PICK),

    ('recovery digs forward without turning', 'turtle_base.lua',
     [('            if _self.facing == e.facing then break end\n            move.turnRight()\n', '            if _self.facing == e.facing then break end\n')], LR_FRONT),

    # -- The fuel chest is the ledger's first entry (release 2) ---------------
    ('the fuel chest goes down unrecorded', 'turtle_base.lua',
     [('    local recorded, why = base.ledger.record("fuel_chest", {\n', '    local recorded, why = true, nil; local _unused = ({\n')], FC_REC),

    ('a failed placement leaves a false record', 'turtle_base.lua',
     [('        logWarn("Failed to place entangled chest.")\n        base.ledger.rollback("fuel_chest")\n', '        logWarn("Failed to place entangled chest.")\n')], FC_ROLL),

    ('the fuel chest record is cleared before the chest is home', 'turtle_base.lua',
     [('    if chestAt(CHEST_SLOT) then\n        base.ledger.clear("fuel_chest")\n    else\n', '    if true then\n        base.ledger.clear("fuel_chest")\n    else\n')], FC_KEEP),

    ('the fuel chest record is never cleared', 'turtle_base.lua',
     [('    if chestAt(CHEST_SLOT) then\n        base.ledger.clear("fuel_chest")\n', '    if chestAt(CHEST_SLOT) then\n')], FC_DONE),

    ('the fuel chest is not a kind the ledger knows', 'turtle_base.lua',
     [('base.ledger.registerKind("fuel_chest", { blockName = CHEST_ITEM,\n', 'local _unregistered = ({ blockName = CHEST_ITEM,\n')], FC_DOCK),

    ('a role boots without recovering its ledger', 'turtle_base.lua',
     [('    local lok, lerr = pcall(base.recoverLedger)\n', '    local lok, lerr = true, nil\n')], LG_BOOT),

    # -- No turtle of any role moves after boot on a guess (release 2) --------
    ('a booted turtle moves on a guessed position', 'turtle_base.lua',
     [('    if _self.bootGuard and not (_self.posFixed and _self.facingKnown) then\n', '    if false then\n')], BG_WAIT),

    ('the boot guard trusts a position with no facing', 'turtle_base.lua',
     [('    if _self.bootGuard and not (_self.posFixed and _self.facingKnown) then\n', '    if _self.bootGuard and not _self.posFixed then\n')], BG_FACE),

    # -- A ledger failure raises NEEDS HANDS (release 2) ----------------------
    ('a needs_hands report is ignored', 'central_server.lua',
     [('        registry.flagNeedsHands(msg.from, p.detail)\n', '')], NH_SHOW),

    ('a needs_hands report is logged every time', 'central_server.lua',
     [('    if t.ledgerNeedsHands ~= detail then\n        logError(string.format("NEEDS HANDS: %s — %s. The turtle keeps its record "\n', '    if true then\n        logError(string.format("NEEDS HANDS: %s — %s. The turtle keeps its record "\n')], NH_SHOW),

    ('a needs_hands report benches the turtle', 'central_server.lua',
     [('    t.ledgerNeedsHands = detail\nend\n\n-- verdict is what', '    t.ledgerNeedsHands = detail\n    registry.holdUntilDocked(id)\nend\n\n-- verdict is what')], NH_SHOW),

    # -- The release 2 review's fixes ------------------------------------------
    ('the boot route is chosen from a guessed position', 'turtle_base.lua',
     [('            base.waitForPositionFix("boot: choosing a route home")\n', '            gpsSync()\n')], RV_BOOT),

    ('an item above waits for a facing it does not need', 'turtle_base.lua',
     [('    base.waitForPositionFix("recovering the " .. kind, dir ~= "forward")\n', '    base.waitForPositionFix("recovering the " .. kind)\n')], RV_UPDN),

    ('a stale record sends someone to an empty block', 'turtle_base.lua',
     [('    if inHome and inHome.name == blockName then\n        L.clear(kind)\n', '    if false then\n        L.clear(kind)\n')], RV_STALE),

    ('a chest already aboard is looked for in the world', 'turtle_base.lua',
     [('        if L.bringHome(blockName, home) then\n            L.clear(kind)\n', '        if false then\n            L.clear(kind)\n')], RV_ABOARD),

    ('an occupied home slot is never cleared', 'turtle_base.lua',
     [('    if d then\n        for s = 1, 16 do\n            if s ~= home and turtle.getItemCount(s) == 0 then\n', '    if d then\n        for s = 1, 0 do\n            if s ~= home and turtle.getItemCount(s) == 0 then\n')], RV_SLOT),

    ('the ledger alert shares the hardware field again', 'central_server.lua',
     [('    t.ledgerNeedsHands = detail\nend', '    t.needsHands = detail\nend')], RV_FIELD),

    ('ledger_ok clears nothing', 'central_server.lua',
     [('            t.ledgerNeedsHands = nil\n', '')], RV_FIELD),

    ('a throwing ledger write escapes', 'turtle_base.lua',
     [('    local wrote = pcall(function()\n        f.write(textutils.serialise(rec))\n        f.close()\n    end)\n', '    f.write(textutils.serialise(rec))\n    f.close()\n    local wrote = true\n')], RV_THROW),

    # -- Release 3: one recovery message for every role -----------------------
    ('the old boot-recovery trigger is restored', 'central_server.lua',
     [('    if not t.homeAfterReboot then t.commsGapGraceSec = nil end\nend\nhandlers[proto.MSG.MINE_PHASE] = handleMinePhase\n', '    if not t.homeAfterReboot then t.commsGapGraceSec = nil end\n    if p.phase == proto.PHASE.RETRIEVING and type(p.detail) == "string" and p.detail:find("boot recovery", 1, true) then registry.beginRecovery(msg.from) end\nend\nhandlers[proto.MSG.MINE_PHASE] = handleMinePhase\n')], R3_OLD1),

    ('the old rebooted_outside_base trigger is restored', 'central_server.lua',
     [('    if type(p.detail) == "string" and p.detail:find("^recovering:") then\n', '    if type(p.detail) == "string" and (p.detail:find("^recovering:") or p.detail:find("^rebooted_outside_base")) then\n')], R3_OLD2),

    ('a recovering turtle keeps its job', 'central_server.lua',
     [('        jobQueue.reassign(jid, id, "boot_recovery")\n    end\n    registry.holdUntilDocked(id)\n', '    end\n    registry.holdUntilDocked(id)\n')], R3_REQ),

    # -- GPS 2: the server checks GPS itself -----------------------------------
    ('dispatch is not held while GPS is failing', 'central_server.lua',
     [('    if state.gpsHealth and state.gpsHealth.ok == false then\n        local now = os.epoch("utc")\n', '    if false then\n        local now = os.epoch("utc")\n')], G2_NOFIX),

    ('the GPS alert never clears', 'central_server.lua',
     [('    state.gpsHealth = { ok = reason == nil, reason = reason, hosts = n, checkedAt = now,', '    state.gpsHealth = { ok = (reason == nil) and not (was and was.ok == false), reason = reason, hosts = n, checkedAt = now,')], G2_BACK),

    ('a lying GPS host is accepted', 'central_server.lua',
     [('            if math.abs(real - h.d) > dispatcher.GPS_TOLERANCE then\n', '            if false then\n')], G2_WRONG),

    ('three GPS hosts count as a fix', 'central_server.lua',
     [('    local reason = wrong or (n < dispatcher.GPS_MIN_HOSTS\n', '    local reason = wrong or (n < 3\n')], G2_THREE),

    ('the GPS check pings without judging the last ping', 'central_server.lua',
     [('function dispatcher.checkGps()\n    dispatcher.evaluateGps()\n', 'function dispatcher.checkGps()\n')], G2_NOFIX),

    ('the GPS check locates itself in the loop', 'central_server.lua',
     [('function dispatcher.checkGps()\n    dispatcher.evaluateGps()\n', 'function dispatcher.checkGps()\n    pcall(gps.locate, 0.05)\n    dispatcher.evaluateGps()\n')], G2_EVENTS),

    ('the GPS ping is judged only at the next ping', 'central_server.lua',
     [('dispatcher.GPS_JUDGE_AFTER_MS = 3000\n', 'dispatcher.GPS_JUDGE_AFTER_MS = 15000\n')], G2_TICK),

    ('the GPS is pinged once a minute again', 'central_server.lua',
     [('dispatcher.GPS_PING_EVERY_MS  = 15000\n', 'dispatcher.GPS_PING_EVERY_MS  = 60000\n')], G2_TICK),

    ('a table on the radio is unserialised', 'central_server.lua',
     [('    if type(payload) == "table" then return payload end\n', '    if type(payload) == "table" then return textutils.unserialise(payload) end\n')], G2_TABLE),

    # -- Which ender chests are not the delivery chest ------------------------
    ('a wandered delivery chest stays locked', 'turtle_base.lua',
     [('    if isChest(fuelSlot) and #loose == 1 then others[loose[1]] = nil end\n', '')], EC_AWAY),

    ('a lone chest is unlocked with no fuel chest in its slot', 'turtle_base.lua',
     [('    if isChest(fuelSlot) and #loose == 1 then others[loose[1]] = nil end\n', '    if #loose >= 1 then others[loose[1]] = nil end\n')], EC_AMBIG),

    ('chests are unlocked even with the delivery chest home', 'turtle_base.lua',
     [('    if isChest(ecSlot) then return others end\n', '')], EC_HOME),

    ('delivery locks every chest again', 'delivery_turtle.lua',
     [('    otherECSlots = base.otherChestSlots(EC_SLOT, 15)\n', '    otherECSlots = {}\n    for s = 1, 15 do if isECItem(turtle.getItemDetail(s)) then otherECSlots[s] = true end end\n')], EC_USE),

    # -- A delivery's jobs can be saved ----------------------------------------
    ('the support job shares the worker destination table', 'central_server.lua',
     [('                    destination    = job.params.destination and {\n                        x = job.params.destination.x, y = job.params.destination.y,\n                        z = job.params.destination.z } or nil,\n', '                    destination    = job.params.destination,\n')], DV_SAVE),

    # -- Release 4: the delivery chest through the ledger ----------------------
    ('placeDown does not record the item name', 'turtle_base.lua',
     [('facing = _self.facing, blockName = item and item.name,', 'facing = _self.facing,')], LD_PLACE),

    ('a failed placeDown keeps its record', 'turtle_base.lua',
     [('    if not placed then base.ledger.rollback(kind) end\n    return placed, reason\n', '    return placed, reason\n')], LD_FAIL),

    ('clearIfHome clears while the item is still out', 'turtle_base.lua',
     [('    if d and d.name == (e.blockName or spec.blockName) then\n        base.ledger.clear(kind)\n', '    if true then\n        base.ledger.clear(kind)\n')], LD_CLEAR),

    ('recovery ignores the recorded name', 'turtle_base.lua',
     [('    local blockName = e.blockName or spec.blockName\n', '    local blockName = spec.blockName\n')], LD_NAME),

    ('delivery places its chest without recording it', 'delivery_turtle.lua',
     [('base.ledger.placeDown("delivery_ec", EC_SLOT, placeDownClear)', 'placeDownClear()')], LD_HOOKS),

    ('delivery never clears its chest record', 'delivery_turtle.lua',
     [('    base.ledger.clearIfHome("delivery_ec", EC_SLOT)\n', '')], LD_HOOKS),

    # -- A rebuilt zone knows which sectors it already counted ---------------
    ('a rebuilt zone forgets its counted sectors', 'central_server.lua',
     [('        doneKeys        = doneKeys,\n', '')], DK_SEED),

    # -- An operator hold ---------------------------------------------------
    ('a held turtle is offered work', 'central_server.lua',
     [('and fuelOk and blockedOk and updatingOk and heldOk and dockOk then', 'and fuelOk and blockedOk and updatingOk and dockOk then')], HO_HELD),

    ('a release does not clear the hold', 'central_server.lua',
     [('    state.operatorHolds[id] = nil\n    registry.saveHolds()\n', '    registry.saveHolds()\n')], HO_REL),

    ('a hold is kept on the registry entry', 'central_server.lua',
     [('local heldOk = not (state.operatorHolds and state.operatorHolds[t.id])', 'local heldOk = not t.operatorHold')], HO_REREG),

    ('holds are not read back at boot', 'central_server.lua',
     [('    for id, why in pairs(data) do state.operatorHolds[id] = why; n = n + 1 end\n', '')], HO_BOOT),

    # -- Only the job's owner speaks for it ----------------------------------
    ('a stray turtle is served sectors', 'central_server.lua',
     [('    if jobQueue.ownedByAnother(jobId, msg.from, "SECTOR_REQUEST") then\n', '    if false then\n')], OW_SECTOR),

    ('a stray turtle is refused but not recalled', 'central_server.lua',
     [('    if jobQueue.ownedByAnother(jobId, msg.from, "SECTOR_REQUEST") then\n        sendTo(msg.from, proto.MSG.RECALL, { reason = "not_your_job" })\n', '    if jobQueue.ownedByAnother(jobId, msg.from, "SECTOR_REQUEST") then\n')], OW_SECTOR),

    ('a stray SECTOR_DONE is refused but not recalled', 'central_server.lua',
     [('    if jobQueue.ownedByAnother(p.jobId, msg.from, "SECTOR_DONE") then\n        sendTo(msg.from, proto.MSG.RECALL, { reason = "not_your_job" })\n', '    if jobQueue.ownedByAnother(p.jobId, msg.from, "SECTOR_DONE") then\n')], OW_SDONE),

    ('a stray SECTOR_DONE is served the next sector', 'central_server.lua',
     [('    if jobQueue.ownedByAnother(p.jobId, msg.from, "SECTOR_DONE") then\n', '    if false then\n')], OW_SDONE),

    ('a stray JOB_COMPLETE completes the job', 'central_server.lua',
     [('    if jobQueue.ownedByAnother(msg.payload.jobId, msg.from, "JOB_COMPLETE") then return end\n', '')], OW_DONE),

    ('a stray JOB_FAILED fails the job', 'central_server.lua',
     [('    if jobQueue.ownedByAnother(p.jobId, msg.from, "JOB_FAILED") then return end\n', '')], OW_FAIL),

    ('the owner is refused too', 'central_server.lua',
     [('    if job and job.assignedTo and job.assignedTo ~= from then\n', '    if job and job.assignedTo then\n')], OW_OWNER),

    # -- A requeued zone keeps work the store cannot rebuild ------------------
    ('a requeued rescan zone is dropped again', 'central_server.lua',
     [('    if liveZone and (liveZone.phase == "RESCAN" or liveZone.phase == "MINE" or liveZone.postRescan) then\n', '    if false then\n')], RZ_RESCAN),

    ('a requeued re-mine zone is dropped again', 'central_server.lua',
     [('    if liveZone and (liveZone.phase == "RESCAN" or liveZone.phase == "MINE" or liveZone.postRescan) then\n', '    if liveZone and (liveZone.phase == "RESCAN" or (liveZone.phase == "MINE" and not liveZone.postRescan)) then\n')], RZ_REMINE),

    ('every requeued zone is kept', 'central_server.lua',
     [('    if liveZone and (liveZone.phase == "RESCAN" or liveZone.phase == "MINE" or liveZone.postRescan) then\n', '    if liveZone then\n')], RZ_SURVEY),

    ('a first-pass mine zone is dropped again', 'central_server.lua',
     [('    if liveZone and (liveZone.phase == "RESCAN" or liveZone.phase == "MINE" or liveZone.postRescan) then\n', '    if liveZone and (liveZone.phase == "RESCAN" or liveZone.postRescan) then\n')], RZ_FIRST),

    ('a mine-pass requeue releases every miner on the zone', 'central_server.lua',
     [('        releaseLease(jobId, fromId, "reassign")\n        logInfo(string.format("Job %s keeps its', '        for m in pairs(liveZone.lastAssignments or {}) do releaseLease(jobId, m, "reassign") end\n        logInfo(string.format("Job %s keeps its')], RZ_SHARED),

    ('a released lease keeps its claim', 'central_server.lua',
     [('    zone.lastAssignments[minerId] = nil\n\n    local sKey', '\n    local sKey')], RZ_ONCE),

    ('a released rescan sector goes to pending', 'central_server.lua',
     [('local listName = (la.isSurvey and zone.phase == "RESCAN") and "rescanSectors" or "pending"', 'local listName = "pending"')], RZ_RESCAN),

    # -- A rebooted turtle's job, re-sent on its first heartbeat -------------
    ('the job is re-sent with the REGISTER_ACK again', 'central_server.lua',
     [('        if rt then rt.reSendJobId = reSendJob.id end\n', '        if rt then rt.reSendJobId = reSendJob.id end\n        sendTo(msg.from, proto.MSG.JOB_ASSIGN, proto.payloadJobAssign(reSendJob.id, reSendJob.type, reSendJob.params))\n')], RS_NOTREG),

    ('the held job is re-sent on every heartbeat', 'central_server.lua',
     [('    t.reSendJobId = nil\n    local job = state.jobs[jid]\n', '    local job = state.jobs[jid]\n')], RS_ONCE),

    ('the held job is sent even when no longer this turtle\'s', 'central_server.lua',
     [("    if job and job.assignedTo == id\n       and (job.status == JOB_STATUS.ASSIGNED or job.status == JOB_STATUS.IN_PROGRESS) then\n        -- A DELIVERY'S RE-SENT JOB", "    if job then\n        -- A DELIVERY'S RE-SENT JOB")], RS_GONE),

    ('an ERROR heartbeat takes the held job', 'central_server.lua',
     [('if not t or not t.reSendJobId or status == proto.STATUS.ERROR then return end', 'if not t or not t.reSendJobId then return end')], RS_ERROR),

    ('any report starting "recovering" starts a recovery', 'central_server.lua',
     [('p.detail:find("^recovering:") then\n        registry.beginRecovery', 'p.detail:find("^recovering") then\n        registry.beginRecovery')], R3_LOADER),

    ('every role has its job requeued on recovering', 'central_server.lua',
     [('    if t.role == proto.ROLE.MINER and job and job.assignedTo == id\n', '    if job and job.assignedTo == id\n')], R3_KEEP),

    ('no role has its job requeued on recovering', 'central_server.lua',
     [('    if t.role == proto.ROLE.MINER and job and job.assignedTo == id\n', '    if false and job and job.assignedTo == id\n')], R3_REQ),

    ('a recovering turtle gets only the swap grace', 'central_server.lua',
     [('    t.commsGapGraceSec = CFG.BOOT_RECOVERY_GRACE_SEC\nend\n', 'end\n')], R3_REQ),

    ('docked releases nothing', 'central_server.lua',
     [('        registry.endRecovery(msg.from)\n        -- Home and docked: it measured', '        -- Home and docked: it measured')], R3_DOCK),

    ('recovering holds nobody', 'central_server.lua',
     [('    registry.holdUntilDocked(id)\n    t.commsGapGraceSec = CFG.BOOT_RECOVERY_GRACE_SEC\n', '    t.commsGapGraceSec = CFG.BOOT_RECOVERY_GRACE_SEC\n')], R3_HOLD),

    # -- Release 3: every role says recovering, recovers first, says docked ---
    ('a field reboot is never announced', 'turtle_base.lua',
     [('            pcall(base.sendProgress, string.format("recovering: at %d,%d,%d", p.x, p.y, p.z))\n', '')], R3_SAY),

    ('the ledger is recovered only after flying home', 'turtle_base.lua',
     [('            local rok, rerr = pcall(base.recoverLedger)\n            if not rok then', '            local rok, rerr = true, nil\n            if not rok then')], R3_SAY),

    ('a taxi home inside the base is announced as a recovery', 'turtle_base.lua',
     [('        if insideBuilding and not atDock then\n', '        if insideBuilding and not atDock then\n            pcall(base.sendProgress, "recovering: inside")\n')], R3_INSIDE),

    ('reaching the dock from inside is never announced', 'turtle_base.lua',
     [('    pcall(base.sendProgress, "docked")   -- ends a recovery hold, any role (release 3)\n    if not _self.canDig then base.fuel.dockRefuel() end\n', '    if not _self.canDig then base.fuel.dockRefuel() end\n')], R3_DOCKED),

    # -- An update comes before the next job (2026-10-08) ---------------------
    ('a turtle with a queued update is dispatched anyway', 'central_server.lua',
     [('        local updatingOk = not t.pendingUpdate\n            and not', '        local updatingOk = true\n            and not')], UP_FIRST),

    ('a rebooting turtle is dispatched', 'central_server.lua',
     [('            and not (t.updateSentAt and now - t.updateSentAt < CFG.UPDATE_REBOOT_MS)\n', '\n')], UP_FIRST),

    ('the delivery time is not kept', 'central_server.lua',
     [('            t.updateSentAt  = os.epoch("utc")\n', '')], UP_FIRST),

    ('a turtle that never came back is benched for good', 'central_server.lua',
     [('            and not (t.updateSentAt and now - t.updateSentAt < CFG.UPDATE_REBOOT_MS)\n', '            and not t.updateSentAt\n')], UP_FIRST),

    ('a failed update is offered again at once', 'central_server.lua',
     [('        if ft then ft.updateOffered = true end\n', '')], UP_LOOP),

    # -- Leftover coal goes back after a refuel (2026-10-08) ------------------
    ('dock leftovers stay aboard', 'turtle_base.lua',
     [('    fuel.returnLeftover(fuel.dropFor(source), "the dock chest")\n', '')], CL_DOCK),

    ('ender-chest leftovers stay aboard', 'turtle_base.lua',
     [('    fuel.returnLeftover(fuel.dropFor(suckFn), "the fuel ender chest")\n', '')], CL_EC),

    ('the dock forgets which side gave coal', 'turtle_base.lua',
     [('        if fuel.drawFrom(suckFn) then source = source or suckFn end\n', '        fuel.drawFrom(suckFn)\n')], CL_DOCK),

    # -- A refuel takes only what the tank burns (5de182e) --------------------
    ('a refuel takes a full stack at a time again', 'turtle_base.lua',
     [('            local want = per and math.min(64, math.ceil((fuel.max() - fuel.level()) / per)) or 1\n',
       '            local want = 64\n')], CL_KEPT),

    ('the reserve slot is not stocked', 'turtle_base.lua',
     [('        if suckFn(64) then gave = true end\n', '')], CL_RES),

    # -- An unpinned deploy is pinned to master's commit (W3, 2026-10-28) ----
    ('an unpinned deploy is never pinned', 'central_server.lua',
     [('    if proto.isCommitRef(staged) then return staged end\n', '    do return staged end\n')], UP_PIN),

    ('the resolved commit is not staged', 'central_server.lua',
     [('    server.stageFanOut(sha)\n    logInfo("UPDATE_ALL named no commit', '    logInfo("UPDATE_ALL named no commit')], UP_PIN),

    # -- A zone's ore record: history and the sectors in flight (W3) ---------
    ('a zone built again forgets what the store held', 'central_server.lua',
     [('        prior           = priorFrom(pz),\n    }\n', '    }\n')], ZO_REBUILT),

    ('a rescan of a finished sector counts it twice', 'central_server.lua',
     [('        found[name] = math.max((p.found or {})[name] or 0, pm + ((r.found or {})[name] or 0))\n',
       '        found[name] = ((p.found or {})[name] or 0) + ((r.found or {})[name] or 0)\n')], ZO_RESCAN),

    ('a zone stored before per-sector ore loses its totals', 'central_server.lua',
     [('    if legacy then prior.legacy = { found = copyOre(legacy.found), mined = copyOre(legacy.mined) } end\n', '')],
     ZO_LEGACY),

    ('the sectors in flight are never written', 'central_server.lua',
     [('    if not dirty then return false end\n', '    do return false end\n')], ZO_RESTART),

    ('the sectors in flight are written with nothing new', 'central_server.lua',
     [('    if not dirty then return false end\n', '')], ZO_THROTTLE),

    ('a restart does not put the sectors in flight back', 'central_server.lua',
     [('    local back = overlaySectorProgress()\n', '    local back = 0\n')], ZO_RESTART),

    ('a finished sector in the progress file is counted again', 'central_server.lua',
     [('                    if sKey and not done[sKey] and type(map) == "table" then\n',
       '                    if sKey and type(map) == "table" then\n')], ZO_STALE),

    ('leftovers go back to the wrong side', 'turtle_base.lua',
     [('    if suckFn == turtle.suckDown then return turtle.dropDown end\n', '    if suckFn == turtle.suckDown then return turtle.dropUp end\n')], CL_DOCK),

    ("a miner's coal reserve is returned too", 'turtle_base.lua',
     [('        if s ~= _self.fuelReserveSlot and i and fuel.ITEMS[i.name] then\n', '        if i and fuel.ITEMS[i.name] then\n')], CL_RES),

    # -- A stuck turtle says so; the server flags it (2026-10-08) -------------
    ('a stuck turtle stays silent', 'turtle_base.lua',
     [('        if tries % 6 == 1 and _self.posFixed and _self.facingWhy == "atc" then\n', '        if false and _self.posFixed and _self.facingWhy == "atc" then\n'), ('        elseif tries % 6 == 1 then\n', '        elseif false then\n')], ST_TURTLE),

    ('a stuck turtle reports every 10 s', 'turtle_base.lua',
     [('        if tries % 6 == 1 and _self.posFixed and _self.facingWhy == "atc" then\n', '        if true and _self.posFixed and _self.facingWhy == "atc" then\n'), ('        elseif tries % 6 == 1 then\n', '        elseif true then\n')], ST_TURTLE),

    ("a stuck turtle's log lines stay aboard", 'turtle_base.lua',
     [('            pcall(flushLogQueue)\n            _self.saidStuckNoFix = true', '            _self.saidStuckNoFix = true')], ST_TURTLE),

    ('the server ignores a stuck report', 'central_server.lua',
     [('        registry.flagStuck(msg.from, p.detail)\n', '')], ST_SERVER),

    ('the server logs a stuck turtle every minute', 'central_server.lua',
     [('    if t.needsHands ~= detail then\n', '    if true then\n')], ST_SERVER),

    # -- Boxed in by rock after a reboot: dig one block out (2026-10-08) ------
    ('digging out never borrows the stowed pickaxe', 'turtle_base.lua',
     [('    if not _digToolWrapper then return digAndStep() end\n', '    if true then return digAndStep() end\n')], BX_STOWED),

    ('a boxed-in miner never digs out', 'turtle_base.lua',
     [('        moved = base.digOutForFacing(x1, y1, z1)\n', '')], BX_ROCK),

    ('a turtle that may not dig digs out anyway', 'turtle_base.lua',
     [('    if not _self.canDig then return false end\n    local pos = { x = math.floor(x)', '    local pos = { x = math.floor(x)')], BX_NODIG),

    ('digging out ignores the depot', 'turtle_base.lua',
     [('    if base.nearDepot(pos) then return false end\n    if _geofence and _geofence.isActive() then\n        for _, d in ipairs', '    if _geofence and _geofence.isActive() then\n        for _, d in ipairs')], BX_DEPOT),

    ('digging out ignores the fence', 'turtle_base.lua',
     [('            if not _geofence.contains(pos.x + d[1], pos.z + d[2]) then return false end\n', '')], BX_FENCE),

    ('digging out digs a turtle', 'turtle_base.lua',
     [('                if digGuarded("forward") and jMove("forward") then\n                    logWarn("Boxed in', '                if turtle.dig() and jMove("forward") then\n                    logWarn("Boxed in')], BX_TURTLE),

    # -- Recall-all cancels; a cancel is final (2026-10-08) ------------------
    ('recall-all cancels nothing', 'central_server.lua',
     [('        if state.jobs[id].status ~= JOB_STATUS.CANCELLED then server.cancelJob(id) end\n', '')], RC_ALL),

    ('recall-all cancels only jobs already out, not queued ones', 'central_server.lua',
     [('        if job.status ~= JOB_STATUS.COMPLETE and job.status ~= JOB_STATUS.FAILED\n', '        if job.status ~= JOB_STATUS.COMPLETE and job.status ~= JOB_STATUS.FAILED and job.status ~= JOB_STATUS.PENDING\n')], RC_ALL),

    ('a cancelled job is retried again', 'central_server.lua',
     [('    if job.cancelledByOperator then\n        -- A CANCEL IS FINAL', '    if false then\n        -- A CANCEL IS FINAL')], RC_FINAL),

    ("an operator's cancel counts against the sector", 'central_server.lua',
     [('       and not job.cancelledByOperator then\n', '       then\n')], RC_FINAL),

    # -- Restock picks where the ore is, not where it was (2026-10-06) --------
    ('restock counts mined-out sectors', 'central_server.lua',
     [('                if not doneSet[sKey] and (fails[sKey] or 0) < 3 then\n                    count = count + (oreMap[oreName] or 0)\n', '                if (fails[sKey] or 0) < 3 then\n                    count = count + (oreMap[oreName] or 0)\n')], R_STOCK),

    ('restock counts sectors that failed three times', 'central_server.lua',
     [('                if not doneSet[sKey] and (fails[sKey] or 0) < 3 then\n                    count = count + (oreMap[oreName] or 0)\n', '                if not doneSet[sKey] then\n                    count = count + (oreMap[oreName] or 0)\n')], R_STOCK),

    ('restock ranks unsurveyed zones', 'central_server.lua',
     [('        if pz.surveyed then\n            local doneSet = {}\n', '        if true then\n            local doneSet = {}\n')], R_STOCK),

    # -- An older turtle catches up (2026-10-06) ------------------------------
    ('an older turtle is never queued', 'central_server.lua',
     [('        t.pendingUpdate = t.pendingUpdate or state.deployRef or true\n', '')], U_OLD),

    ('an older turtle is queued on every heartbeat', 'central_server.lua',
     [('    if version and not t.updateOffered and proto.versionOlder(version, proto.VERSION) then\n', '    if version and proto.versionOlder(version, proto.VERSION) then\n')], U_OLD),

    ('any different version is queued, newer included', 'central_server.lua',
     [('    if version and not t.updateOffered and proto.versionOlder(version, proto.VERSION) then\n', '    if version and not t.updateOffered and version ~= proto.VERSION then\n')], U_SAME),

    ("the deploy's commit is not kept", 'central_server.lua',
     [('    local g = fs.open(CFG.DEPLOY_REF_FILE, "w")\n', '    local g = nil\n')], U_REF),

    ('versions compare as text', 'protocol.lua',
     [('    for n in a:gmatch("[^.]+") do pa[#pa + 1] = tonumber(n) or 0 end\n    for n in b:gmatch("[^.]+") do pb[#pb + 1] = tonumber(n) or 0 end\n', '    for n in a:gmatch("[^.]+") do pa[#pa + 1] = n end\n    for n in b:gmatch("[^.]+") do pb[#pb + 1] = n end\n')], U_CMP),

    # -- Never move on a guessed facing; go home after a stranded reboot ------
    ('the wait ignores the facing', 'turtle_base.lua',
     [('function base.hasPositionFix() return _self.posFixed == true and _self.facingKnown == true end\n', 'function base.hasPositionFix() return _self.posFixed == true end\n')], K_FACE),

    ('a stranded miner never goes home', 'ore_turtle.lua',
     # Same ambiguity as above, same cause: 1.9.161's hold-expiry path added a
     # second identical sequence. Anchored on the rebooted-outside-base comment.
     [('    -- for a second reboot must not hold it mid-air waiting for permission.\n    base.setAutonomousReturn(true)\n    local docked, dockErr = base.returnToDockFromSky()\n',
       '    -- for a second reboot must not hold it mid-air waiting for permission.\n    base.setAutonomousReturn(true)\n    local docked, dockErr = nil, nil\n')], K_DOCKED),

    ('a stranded miner flies home over a standing loader', 'ore_turtle.lua',
     # RE-ANCHORED 2026-12-02. 1.9.174 replaced the isInsideBuilding guard this leaned on with isHomeOnFloor, so the
     # old anchor matched nothing and the mutant reported MALFORMED -- which is explicitly not a pass. W3 spotted it
     # and re-anchored the same way on their branch, on the hasPlaced line above the "ON THE FLOOR" comment, so the
     # two agree at merge. The mutant still does the same thing: drop the standing-loader guard.
     [('    if loader_state.hasPlaced() then return end\n    -- ON THE FLOOR, not merely',
       '    -- ON THE FLOOR, not merely')], K_HOME),

    ('a facing lost mid-detection is assumed again', 'turtle_base.lua',
     [('        logWarn("GPS lost during facing detection. Facing UNKNOWN; not moving on a guess.")\n        _self.facingKnown = false\n        return false\n', '        _self.facingKnown = true\n        return true\n')], K_FACE),

    ('a boxed-in turtle claims a facing again (both guards gone)', 'turtle_base.lua',
     [('    if not moved then\n        _measureTurns = nil\n        if claimed then base.atc.releaseAround(claimed) end\n        base.atc.stalled("boxed in on all four sides")\n        logWarn("Cannot detect facing — boxed in on all four sides. Facing UNKNOWN.")\n        _self.facingKnown = false\n        return false\n    end\n', ''), ('    else\n        _self.facingKnown = false\n        return false\n    end\n', '    end\n')], K_BOX),

    # -- Never fly on a guessed position (2026-10-05) ------------------------
    ('a fix is never recorded', 'turtle_base.lua',
     [('        _self.posFixed = true\n', '')], G_WAIT),

    ('a turtle with no fix goes ahead anyway', 'turtle_base.lua',
     [('    while not ((_self.posFixed or gpsSync()) and (positionOnly or _self.facingKnown or detectFacing())) do\n',
       '    while false do\n')], G_WAIT),

    ('boot recovery flies without a fix', 'ore_turtle.lua',
     [('    base.waitForPositionFix(string.format("boot recovery of the loader at %d,%d,%d", s.x, s.y, s.z))\n', '')], G_BOOT),

    # -- A lost turtle's dock can be released (2026-10-05) --------------------
    ("a lost turtle's dock is never released", 'central_server.lua',
     [('            W.releaseDock(pool, tid)\n            released = true\n', '            released = true\n')], L_REL),

    ('REMOVE_TURTLE refuses an unregistered turtle again', 'central_server.lua',
     [('                if not server.releaseLostTurtle(tid) then\n                    logWarn(', '                if true then\n                    logWarn(')], L_CMD),

    # -- A deploy names its commit (2026-10-03) -------------------------------
    ('the fan-out drops the commit', 'central_server.lua',
     [('                sendTo(tr.id, proto.MSG.UPDATE_ALL, { ref = ref })\n', '                sendTo(tr.id, proto.MSG.UPDATE_ALL, {})\n')], C_SEND),

    ('a busy turtle forgets the commit', 'central_server.lua',
     [('                tr.pendingUpdate = ref or true\n', '                tr.pendingUpdate = true\n')], C_SEND),

    ("the server's own updater is not pinned", 'central_server.lua',
     [('    if f then f.write(ref or "master"); f.close() end\n    proto.stageUpdateRef(ref)\n', '    if f then f.write(ref or "master"); f.close() end\n')], C_SEND),

    ('the reboot loses the commit', 'central_server.lua',
     [('    state.fanOutRef = proto.isCommitRef(body) and body or nil\n', '    state.fanOutRef = nil\n')], C_SEND),

    ('any string is a commit', 'protocol.lua',
     [('    return type(ref) == "string" and #ref == 40 and ref:match("^%x+$") ~= nil\n', '    return type(ref) == "string"\n')], C_BAD),

    ('a stale pin survives a deploy with no ref', 'protocol.lua',
     [('    if fs.exists(proto.UPDATE_REF_FILE) then fs.delete(proto.UPDATE_REF_FILE) end\n    return false\n', '    return false\n')], C_STALE),

    ('the updater ignores the pin', 'updater.lua',
     [('    REPO = "https://raw.githubusercontent.com/JinxOG/CC-amazon-network/" .. REF .. "/"\n', '    REPO = REPO\n')], C_SRC),

    ('a turtle runs the updater unpinned', 'turtle_base.lua',
     [('            proto.stageUpdateRef(msg.payload and msg.payload.ref)\n', '')], C_SRC),

    # -- A head-on meeting in a one-block shaft (job_0058) -------------------
    ('a vertical meeting waits out its 120 s again', 'turtle_base.lua',
     [('            if (dir == "down" or dir == "up") and not bypassAttempted\n', '            if false and not bypassAttempted\n')], V_STEP),

    ('the climber yields as soon as the descender', 'turtle_base.lua',
     [('                    and turtleWaits >= (dir == "down" and 6 or 20)\n', '                    and turtleWaits >= 6\n')], V_ORDER),

    ('a turtle steps sideways at the depot', 'turtle_base.lua',
     [('                    and not base.nearDepot(_self.pos) and not inBase then\n', '                    and not inBase then\n')], V_DEPOT),

    # Two guards stop the side-step digging a turtle -- the turtle check before
    # it and digGuarded inside it -- so removing either alone is an EQUIVALENT
    # mutant. Removing both is the failure that matters.
    ('the side-step digs a neighbouring turtle', 'turtle_base.lua',
     [('        if not fenceBlocksStep("forward") and not isTurtleBlock("forward") then\n            if turtle.detect() and _self.canDig then\n                base.makeRoomBeforeDig()\n                digGuarded("forward")\n', '        if not fenceBlocksStep("forward") then\n            if turtle.detect() and _self.canDig then\n                base.makeRoomBeforeDig()\n                turtle.dig()\n')], V_BOXED),

    ('a side-step reports failure', 'turtle_base.lua',
     [('                        dir, _self.pos.x, _self.pos.y, _self.pos.z))\n                    return true\n', '                        dir, _self.pos.x, _self.pos.y, _self.pos.z))\n')], V_STEP),

    # -- Only hardware is protected at boot (2026-10-03) ----------------------
    ('anything is hardware', 'equipment.lua',
     [('    if type(name) ~= "string" then return false end\n', '    if true then return true end\n')], P_MINED),

    ('the ender chest is not hardware', 'equipment.lua',
     [('    return name == "enderstorage:ender_chest" or name:find("entangled", 1, true) ~= nil\n', '    return false\n')], P_HW),

    ('the boot record trusts the slot again', 'ore_turtle.lua',
     [('        if item and not equipment.isHardwareItem(item.name) then\n', '        if false then\n')], P_INIT),

    # -- A deploy tells the fleet after the server restarts (1.9.126) -------
    ('the deploy fans out before the server restarts', 'central_server.lua',
     [('            server.stageFanOut(p.ref)\n', '            fanOutUpdateAll()\n')], F_SRC),

    ('stageFanOut sends at once', 'central_server.lua',
     [('    if f then f.write(ref or "master"); f.close() end\n', '    if f then f.write(ref or "master"); f.close() end\n    fanOutUpdateAll()\n')], F_STAGE),

    ('the staged fan-out is sent with no delay', 'central_server.lua',
     [('    state.fanOutDueAt = (nowMs or os.epoch("utc")) + CFG.FANOUT_DELAY_SEC * 1000\n', '    state.fanOutDueAt = (nowMs or os.epoch("utc"))\n')], F_SEND),

    ('the staged fan-out repeats', 'central_server.lua',
     [('    state.fanOutDueAt = nil\n    pcall(fs.delete, CFG.FANOUT_FILE)\n    fanOutUpdateAll(state.fanOutRef)\n', '    pcall(fs.delete, CFG.FANOUT_FILE)\n    fanOutUpdateAll(state.fanOutRef)\n')], F_SEND),

    ('the marker survives the fan-out', 'central_server.lua',
     [('    state.fanOutDueAt = nil\n    pcall(fs.delete, CFG.FANOUT_FILE)\n', '    state.fanOutDueAt = nil\n')], F_SEND),

    ('every boot fans out', 'central_server.lua',
     [('    if not fs.exists(CFG.FANOUT_FILE) then return end\n    local f = fs.open(CFG.FANOUT_FILE, "r")\n', '    local f = fs.open(CFG.FANOUT_FILE, "r")\n')], F_NONE),

    ('a failed server update keeps the staged fan-out', 'central_server.lua',
     [('    if not fs.exists(CFG.FANOUT_FILE) then return end\n    pcall(fs.delete, CFG.FANOUT_FILE)\n    logError(', '    if not fs.exists(CFG.FANOUT_FILE) then return end\n    logError(')], F_DROP),

    ('a failed server update never drops the fan-out', 'central_server.lua',
     [('                                server.dropFanOut()\n', '')], F_SRC),

    ("a turtle's update failure is not logged", 'central_server.lua',
     [('    if type(p.updateFailed) == "string" then\n', '    if false then\n')], F_REG),

    ('REGISTER does not carry the update failure', 'turtle_base.lua',
     [('            updateFailed = base.readUpdateFailed(),\n', '')], F_TSRC),

    ('the updater discards the HTTP reason again', 'updater.lua',
     [('        noteFailure(src, httpErr or "no response")\n', '')], F_TSRC),

    # -- Home after a reboot means RETURNING until DOCKED (2026-10-03) -------
    ('a rebooted miner is never flagged as homebound', 'central_server.lua',
     [('    t.homeAfterReboot = true\nend\n', 'end\n')], R_STAY),

    ("a homebound miner's IDLE heartbeat is believed", 'central_server.lua',
     [('    if t.homeAfterReboot and status == proto.STATUS.IDLE then status = nil end\n', '')], R_STAY),

    ('a DOCKED report leaves the miner RETURNING', 'central_server.lua',
     [('    if t.status == proto.STATUS.RETURNING then t.status = proto.STATUS.IDLE end\nend\n', 'end\n')], R_DOCK),

    ('a DOCKED report never clears the flag', 'central_server.lua',
     [('    t.homeAfterReboot  = nil\n    t.commsGapGraceSec = nil\n', '    t.commsGapGraceSec = nil\n')], R_DOCK),

    ('a DOCKED heartbeat never clears the flag', 'central_server.lua',
     [('                    t.homeAfterReboot = nil   -- home: its IDLE means idle again\n', '')], R_HBDOCK),

    # -- A turtle that needs hands (ruled 2026-10-01, 1.9.124) ---------------
    ('a hardware refusal gets the ten-minute bench again', 'central_server.lua',
     [('        if recoverable == false and registry.isHardwareFault(reason) then\n', '        if false then\n')], H_BENCH),

    ('an outstanding loader is not a hardware fault', 'central_server.lua',
     [('    return r:find("^slot_%d+_must_") ~= nil or r:find("^loader_outstanding") ~= nil\n', '    return r:find("^slot_%d+_must_") ~= nil\n')], H_LOADER),

    ('a passing check does not lift the bench', 'central_server.lua',
     [('            t.needsHands, t.dispatchBlockedUntil, t.dispatchBlockReason = nil, nil, nil\n', '')], H_LIFT),

    ('needs hands is shouted on every report', 'central_server.lua',
     [('    if t.needsHands ~= reason then\n', '    if true then\n')], H_ONCE),

    ("the heartbeat ignores the turtle's check", 'central_server.lua',
     [('            if p.commsGap ~= nil then t.commsGap = p.commsGap end\n            registry.applyHardware(msg.from, p.hardware)\n', '            if p.commsGap ~= nil then t.commsGap = p.commsGap end\n')], H_HB),

    ("REGISTER ignores the turtle's check", 'central_server.lua',
     [('p.awaitingSector, p.privateChannel)\n    registry.applyHardware(msg.from, p.hardware)\n', 'p.awaitingSector, p.privateChannel)\n')], H_REG),

    ('a working turtle reports its hardware', 'turtle_base.lua',
     [('    if not _self.hardwareCheck or _self.busy or _self.status ~= proto.STATUS.IDLE then\n', '    if not _self.hardwareCheck then\n')], H_IDLE),

    ("the miner's check skips the strict slot check", 'ore_turtle.lua',
     [('        local ok, why = preflightSlots()\n        if not ok then return why end\n', '')], H_MINER),

    ('a handed-back loader is never noticed', 'ore_turtle.lua',
     [('            lastClear = os.clock()\n            clearStaleLoaderRecord()\n', '            lastClear = os.clock()\n')], H_MINER),

    # -- Room before every dig on the way somewhere (1.9.125) ----------------
    ('a move digs without asking for room', 'turtle_base.lua',
     [('                base.makeRoomBeforeDig()\n                digFn()\n', '                digFn()\n')], D_BEFORE),

    ('room is made after the dig, when the drop is already on the floor', 'turtle_base.lua',
     [('                base.makeRoomBeforeDig()\n                digFn()\n', '                digFn()\n                base.makeRoomBeforeDig()\n')], D_BEFORE),

    ('a failing room hook takes the move down with it', 'turtle_base.lua',
     [('    local ok, err = pcall(_self.digRoomFn)\n', '    local ok, err = true, _self.digRoomFn()\n')], D_FAIL),

    ('making room recurses into making room', 'turtle_base.lua',
     [('    if not _self.digRoomFn or _self.makingRoom then return end\n', '    if not _self.digRoomFn then return end\n')], D_RECURSE),

    ('a full-pack dig is logged every time', 'turtle_base.lua',
     [('    if now - (_self.fullDigLogAt or -math.huge) >= 60 then\n', '    if true then\n')], D_ONCE),

    ('every dig is logged as a spill', 'turtle_base.lua',
     [('        if turtle.getItemCount(s) == 0 then return end\n', '')], D_ROOMY),

    ('a dump mid-move reports DUMPING and clears the comms gap', 'ore_turtle.lua',
     [('    if not quiet then reportPhase(proto.PHASE.DUMPING) end\n', '    reportPhase(proto.PHASE.DUMPING)\n')], D_MINER),

    ("the dig hook's threshold is ignored", 'ore_turtle.lua',
     [('    if free >= (minFree or REFUEL_FREE_SLOTS) then return end\n', '    if free >= REFUEL_FREE_SLOTS then return end\n')], D_MINER),

    ('the miner banks in the depot, digging the floor', 'ore_turtle.lua',
     [('        if base.isInsideBuilding(base.getPos()) then return end\n', '')], D_MINER),

    ('a dump that frees nothing is retried before every block', 'ore_turtle.lua',
     [('        if os.clock() < standDownUntil then return end\n', '')], D_MINER),

    ('the stand-down is never set', 'ore_turtle.lua',
     [('            standDownUntil = os.clock() + 60\n', '')], D_MINER),
    ("the placed loader's label is not recorded", "mine_flow.lua",
     [('loader_state.record(tx, p.y, tz, anchorChunk, chunkRadius, heldLabel)', 'loader_state.record(tx, p.y, tz, anchorChunk, chunkRadius, nil)')], B_REC),

    ("any item wearing the label counts as the loader", "mine_flow.lua",
     [('if d and d.name == equipment.ITEMS.LOADER_TURTLE and d.displayName == label then', 'if d and d.displayName == label then')], B_ITEM),

    ("any carried loader counts, whatever its label", "mine_flow.lua",
     [('if d and d.name == equipment.ITEMS.LOADER_TURTLE and d.displayName == label then', 'if d and d.name == equipment.ITEMS.LOADER_TURTLE then')], B_DIFF),

    ("the miner ignores the recorded label", "ore_turtle.lua",
     [('    local byLabel = mine_flow.carriedLoaderSlotByLabel(s.label)', '    local byLabel = nil')], B_ORDER),

    ("the position correction rebuilds the record from scratch", "loader_state.lua",
     # Anchored inside correctPosition: loader_state.setOrder (1.9.161) added a
     # second "local updated = {}" with the same copy loop, making this anchor
     # ambiguous and the mutant MALFORMED on every full run.
     [('function loader_state.correctPosition(x, y, z)\n    local rec = load()\n    if not rec then return false, "no_loader_recorded" end\n    local updated = {}\n    for k, v in pairs(rec) do updated[k] = v end\n', 'function loader_state.correctPosition(x, y, z)\n    local rec = load()\n    if not rec then return false, "no_loader_recorded" end\n    local updated = { sector = rec.sector, radius = rec.radius }\n')], C_KEEP),

    ("the beacon correction re-records instead of correcting", "ore_turtle.lua",
     [('loader_state.correctPosition(beaconPos.x, beaconPos.y, beaconPos.z)', 'loader_state.record(beaconPos.x, beaconPos.y, beaconPos.z, rec.sector, rec.radius)')], C_CALL),

    ("the job runner decides where it is without waiting for a fix", "ore_turtle.lua",
     [('    base.waitForPositionFix("deciding whether this job rebooted mid-flight")\n', '')], J_FIX),

    # RETARGETED 2026-11-24: the loader no longer merely refuses on a full pack,
    # it makes room first (spec owner's ruling), so the `if freeSlots == 0` that
    # these two mutated is gone. The refusal survives as the fallback.
    ("the loader-dig room guard is removed", "mine_flow.lua",
     [('    if not roomed then\n        return false, "no_room_for_loader"\n    end',
       '    if false then\n        return false, "no_room_for_loader"\n    end')], L_ROOM),

    ("the loader never tries to make room, it just fails", "mine_flow.lua",
     [('    local roomed, roomDetail = mine_flow.makeRoomForEquipment()',
       '    local roomed, roomDetail = false, nil')], Q_LOADER),

    # ---- equipment is never dug up with nowhere to put it (2026-11-24) -----
    # Two scanners were lost in 2 of 2 shakeout runs because this path dug with
    # no free slot, unlike retrieveLoader. A dig with no room returns TRUE and
    # the item lands on the ground behind the turtle, where it despawns.
    ("making room claims success without freeing anything", "mine_flow.lua",
     [('    if mine_flow.freeSlots() > 0 then return true end',
       '    if true then return true end')], Q_MAKE),

    ("making room drops a junk block even when a slot is already free", "mine_flow.lua",
     [('    if mine_flow.freeSlots() > 0 then return true end',
       '    if false then return true end')], Q_IDLE),

    ("making room is willing to throw out hardware", "mine_flow.lua",
     [('        if it and not equipment.isHardwareItem(it.name) then',
       '        if it then')], Q_HARD),

    ("the suck-back reports success without checking the item came back", "mine_flow.lua",
     [('    return (it ~= nil and it.name == itemName)', '    return true')], Q_SUCK),

    ("the scan-time scanner pickup digs directly again", "ore_turtle.lua",
     [('    if reclaimScanner() then\n        scannerClear()',
       '    if mine_flow.digGuarded("down") then\n        scannerClear()')], Q_SCAN),

    # MOVED to mine_flow 2026-11-24: this mutant SURVIVED while the check lived
    # in ore_turtle, because ore_turtle self-executes and only source-reading
    # tests could reach it. Nothing went red at all, which is the whole argument
    # for putting testable logic in mine_flow.
    # The scanner's ledger registration, which is what gives it a recovery that
    # refuses on a full pack instead of a NEEDS HANDS that can never clear.
    # Removes the whole statement. Mutating only its first line left Lua that
    # does not compile, which the harness reports as MALFORMED rather than
    # scoring -- a mutant has to be valid code or it tests nothing.
    ("the scanner is no longer a ledger kind", "ore_turtle.lua",
     [('base.ledger.registerKind("geo_scanner",\n    { blockName = SCANNER_NAME, homeSlot = S_SCANNER })', '')], Q_KIND),
    ("placing the scanner writes no ledger record", "ore_turtle.lua",
     [('        base.ledger.record("geo_scanner", {', '        local _norecord = ({')], Q_KIND),
    ("clearing the scanner leaves a ledger ghost behind", "ore_turtle.lua",
     [('    pcall(base.ledger.clear, "geo_scanner")\n', '')], Q_KIND),

    # ---- turtles never dig a ComputerCraft block (ruling, 2026-11-24) ------
    # A cloned delivery homed through the base ATC computer in w3-duplicate-id-a
    # and the ATC went silent from that moment.
    # A raw dig bypasses the turtle guard AND the computer guard at once. W3's
    # equivalent pin on turtle_base failed on exactly the line that had one.
    ("a mining dig goes back to a raw turtle.digDown", "ore_turtle.lua",
     [('            mine_flow.digGuarded("down")\n', '            turtle.digDown()\n')], C_RAW),

    ("the computer guard is removed", "mine_flow.lua",
     [('    return name:sub(1, 14) == "computercraft:" and name:find("turtle") == nil',
       '    return false')], C_COMP),
    ("the computer guard swallows the geo scanner too", "mine_flow.lua",
     [('    return name:sub(1, 14) == "computercraft:" and name:find("turtle") == nil',
       '    return name:find(":") ~= nil')], C_SCAN),
    ("the adjacent dig walks into a computer instead of refusing", "ore_turtle.lua",
     [('    if why == "would_dig_turtle" or why == "would_dig_computer" then',
       '    if why == "would_dig_turtle" then')], C_ADJ),

    # ---- no phase announcement with the modem stowed (2026-11-24) ----------
    ("the retrieval announces its phase with no modem again", "mine_flow.lua",
     [('    if equipment.sideOf("modem") then\n        report("RETRIEVING"',
       '    if true then\n        report("RETRIEVING"')], M_QUIET),
    ("the retrieval never announces its phase at all", "mine_flow.lua",
     [('    if equipment.sideOf("modem") then\n        report("RETRIEVING"',
       '    if false then\n        report("RETRIEVING"')], M_LOUD),

    # ---- the loader's position cache (2026-11-24) --------------------------
    # A gps.locate is ~130 radio wake-ups, not one message: 12 hosts all reply
    # on 65534 and all listen there. 39 loaders locating every 5 s measured
    # 3,132 deliveries/s while the server had 2.4-3.5% of CC's one thread.
    ("the loader locates on every beacon again", "loader_turtle.lua",
     [('    if _fix and _beaconsOnFix < FIX_EVERY then', '    if false then')], B_CACHE),
    # Anchored on the comment line above the fallback so the match is unique:
    # there are two `return _fix` in position(), one per branch.
    ("a failed locate wipes the last known fix", "loader_turtle.lua",
     [('    -- which is exactly what this did before caching existed.\n    return _fix',
       '    -- which is exactly what this did before caching existed.\n    return nil')], B_CACHE),
    ("the beacon interval is slowed instead of the locate", "loader_turtle.lua",
     [('local BEACON_INTERVAL = 5', 'local BEACON_INTERVAL = 60')], B_CACHE),

    # ---- the world floor is the sector's bottom, not a failure -------------
    ("deepslate counts as the bottom of the world", "mine_flow.lua",
     [('    return blockName == "minecraft:bedrock"',
       '    return blockName == "minecraft:bedrock" or blockName == "minecraft:deepslate"')], F_FLOOR),
    ("nothing is ever the bottom of the world", "mine_flow.lua",
     [('    return blockName == "minecraft:bedrock"', '    return false')], F_FLOOR),
    ("hitting the floor abandons the sector again", "ore_turtle.lua",
     [('            if scanFail == "world_floor" then', '            if false then')], F_STRUCT),

    ("the arrival check is stubbed out, so a dropped item reads as aboard", "mine_flow.lua",
     [('    if equipment.findSlot(itemName) then return true, "aboard" end',
       '    if true then return true, "aboard" end')], Q_ARRIVE),

    # ---- the ore index's covered band (1.9.167) ----------------------------
    # A resumed sector censuses only the levels it did NOT already finish, so the
    # band it reports must be their union and not the nominal column. Reporting
    # the column published a slice's counts against the whole of it: every count
    # short, and nothing saying so.
    ("the covered band counts levels that never ran", "mine_flow.lua",
     [('        if ran[i] then', '        if true then')], O_SUFFIX),
    ("the covered band's ceiling takes the last level instead of the highest", "mine_flow.lua",
     [('            if not hi or top > hi then hi = top end', '            hi = top')], O_HOLE),
    # NOTE: the matching `lo` guard is deliberately NOT mutated here. Over
    # strictly descending levels the minimum is always the last to contribute, so
    # a bare `lo = bottom` is an EQUIVALENT mutant that no test can kill;
    # iterating the other way makes that guard load-bearing and this one
    # unreachable instead. The proof is written at the function.
    ("a sector that censused nothing reports a zero-width band instead of none", "mine_flow.lua",
     [('    if n == 0 then return nil end\n    return lo, hi, n',
       '    return lo, hi, n')], O_NONE),

    # ---- the per-level band rule it is built on ----------------------------
    ("a scan level keeps its whole reach, so the levels overlap", "mine_flow.lua",
     [('        top = math.min(top, (levels[i - 1] - radius) - 1)',
       '        top = math.min(top, levels[i - 1] - radius)')], O_TILE),
    ("the band rule stops checking that the levels descend", "mine_flow.lua",
     [('           or levels[k] >= levels[k - 1] then', '           or false then')], O_TILES_NOT),

    # ---- the packed coordinates (Tier 2) -----------------------------------
    ("packed coordinates lose their y", "mine_flow.lua",
     [('string.char(dx, dz, dy)', 'string.char(dx, dz, 0)')], O_PACK),
    # WIDENED, not removed. Deleting the guard makes string.char raise, and the
    # harness rightly refuses to score an erroring test as a kill -- an error is
    # red for any reason at all, which is how 24 broken tests once had their
    # mutants counted as caught. Widening the bound instead lets a block outside
    # the sector pack silently, which IS the fault (wrapping rather than
    # dropping), and the drop test then fails on an assertion.
    ("a block outside the sector's 32 blocks is packed anyway, not dropped", "mine_flow.lua",
     [('            if dx >= 0 and dx <= 31 and dz >= 0 and dz <= 31',
       '            if dx >= 0 and dx <= 255 and dz >= 0 and dz <= 255')], O_DROP),
    ("the packer ignores its cap", "mine_flow.lua",
     [('        if kept >= cap then', '        if false then')], O_CAP),

    # ---- the resume intent, which is what keeps the FROZEN roles unchanged --
    # delivery_turtle and support_turtle never call setResumeIntent and may not
    # be edited, so this default is the only thing holding their old behaviour.
    ("a role that never opted in may resume anyway", "turtle_base.lua",
     [('if type(_mayResumeHere) ~= "function" then return false end',
       'if type(_mayResumeHere) ~= "function" then return true end')], V_FROZEN),
    ("anything truthy counts as consent to resume", "turtle_base.lua",
     [('    return ok and v == true', '    return ok and v')], V_TRUTHY),
    ("a resume predicate that raises is not contained", "turtle_base.lua",
     [('    local ok, v = pcall(_mayResumeHere)', '    local ok, v = true, _mayResumeHere()')], V_RAISE),

    ("the pre-departure recall check is removed", "ore_turtle.lua",
     [("        if base.isRecalled() then\n            base.sendProgress(\"recalled before departing for the sector\")\n", "        if false then\n            base.sendProgress(\"recalled before departing for the sector\")\n")], R_FLIGHT),

    ("the loader-placement recall check is removed", "ore_turtle.lua",
     [("        if base.isRecalled() then\n            base.sendProgress(\"recalled on arrival — not placing the loader\")\n", "        if false then\n            base.sendProgress(\"recalled on arrival — not placing the loader\")\n")], R_FLIGHT),

    # -- The warehouse digest (1.9.115) --------------------------------------
    ("anyone may send a digest", "central_server.lua",
     [('    if msg.from ~= "warehouse" then\n', "    if false then\n")], D_SENDER),

    ("the reading time becomes arrival time", "central_server.lua",
     [("    state.oreStockTs   = readAt or now\n", "    state.oreStockTs   = now\n")], D_FEED),

    ("an older reading overwrites a newer one", "central_server.lua",
     [("    if readAt and readAt < (state.oreStockTs or 0) then\n", "    if false then\n")], D_NEWEST),

    ("the cap is not enforced", "central_server.lua",
     [("        if n < DIGEST_MAX_NAMES and type(entry) == \"table\" and entry.name then",
       '        if type(entry) == "table" and entry.name then')], D_CAP),

    ("trimming is silent", "central_server.lua",
     [("    if seen > DIGEST_MAX_NAMES then\n", "    if false then\n")], D_CAP),

    ("a keepalive is treated as malformed", "central_server.lua",
     [("    if p.keepalive == true and p.ores == nil then\n        return\n    end\n", "")], D_ALIVE),

    ("the watchlist is never sent", "central_server.lua",
     [("    if state.watchlistSentAt == nil or state.watchlistDirty == true then\n",
       "    if false then\n")], D_WATCH),

    # -- Storage poll held off while mining (1.9.114) ------------------------
    ("the guard is deleted from refreshStorage", "central_server.lua",
     [("        if mineJobLive() then\n            local now = os.epoch",
       "        if false then\n            local now = os.epoch")], G_WIRED),

    ("the guard is deleted from refreshCraftable", "central_server.lua",
     [("        if mineJobLive() then return end   -- see refreshStorage below\n", "")], G_WIRED),

    ("an assigned job no longer counts as live", "central_server.lua",
     [('           and (job.status == "ASSIGNED" or job.status == "IN_PROGRESS") then',
       '           and job.status == "IN_PROGRESS" then')], G_LIVE),

    ("every job type holds the poll off", "central_server.lua",
     [("local function mineJobLive()\n    for _, job in pairs(state.jobs) do\n        if job.type == proto.JOB.MINE\n",\
       "local function mineJobLive()\n    for _, job in pairs(state.jobs) do\n        if true\n")], G_LIVE),

    # -- A refusal is not the sector's fault (1.9.113) -----------------------
    ("a refusal counts against the sector again", "central_server.lua",
     [('        neverDeparted = r:find("no_gps_fix", 1, true) ~= nil\n                     or r:find("refusing to depart", 1, true) ~= nil\n',
       "        neverDeparted = false\n")], R_REFUSE),

    ("every failure is treated as a refusal", "central_server.lua",
     [("    if zone and zone.persistentKey and job.assignedTo and not neverDeparted\n       and not job.cancelledByOperator then\n",
       "    if false then\n")], R_REAL),

    ("the refusal is not logged", "central_server.lua",
     [('            logInfo(string.format(\n                "Sector (%d,%d) not counted against %s: the turtle never departed (%s)",',
       '            (function() end)(string.format(\n                "Sector (%d,%d) not counted against %s: the turtle never departed (%s)",')],
     R_REFUSE),

    ("clearing a sector matches every sector", "central_server.lua",
     [("                local match = (x == nil and z == nil)\n                           or (sx and tonumber(sx) == x and tonumber(sz) == z)",
       "                local match = true")], R_CLEAR),

    ("clearing does not actually clear", "central_server.lua",
     [("                    pz.sectorFailCount[sKey] = nil\n", "")], R_CLEAR),

    ("clearing is not persisted", "central_server.lua",
     [("            if hit > 0 then savePersistentZones(zk) end\n", "")], R_CLEAR),

    # -- Per-turtle channel, step 3 ----------------------------------------
    ("the shared channel is opened again alongside the own one", "turtle_base.lua",
     [("local CHANNELS = { proto.CH_BROADCAST, proto.CH_LOCAL }",
       "local CHANNELS = { proto.CH_BROADCAST, proto.CH_PRIVATE, proto.CH_LOCAL }")], S3_DROP),

    ("a turtle with no own channel loses the shared one too", "turtle_base.lua",
     [("    if OWN_CHANNEL == nil then\n        CHANNELS[#CHANNELS + 1] = proto.CH_PRIVATE\n    end\n",
       "")], S3_KEEP),

    ("the rollback net never opens anything", "turtle_base.lua",
     [("    CHANNELS[#CHANNELS + 1] = proto.CH_PRIVATE\n    local ok = pcall(function()",
       "    local ok = pcall(function()")], S3_NET),

    ("the rollback net fires on every retry", "turtle_base.lua",
     [("    if _sharedReopened or OWN_CHANNEL == nil then return false end\n",
       "    if OWN_CHANNEL == nil then return false end\n")], S3_NET),

    ("the rollback net is never armed", "turtle_base.lua",
     [("        if attempt >= 2 then base.reopenSharedChannel() end\n", "")], S3_ARM),

    # -- Per-turtle channel, step 1 ----------------------------------------
    ("the turtle never adds its own channel", "turtle_base.lua",
     [("        CHANNELS[#CHANNELS + 1] = OWN_CHANNEL\n", "")], C_OWN),

    ("the base is wrong", "protocol.lua",
     [("proto.CH_PRIVATE_BASE = 1000", "proto.CH_PRIVATE_BASE = 100")], C_OWN),

    ("the upper bound is not enforced", "protocol.lua",
     [("    if ch > proto.CH_MAX then return nil end\n", "")], C_RANGE),

    ("fractional or negative ids are accepted", "protocol.lua",
     [("    if not id or id < 0 or id ~= math.floor(id) then return nil end",
       "    if not id then return nil end")], C_RANGE),

    ("REGISTER stops reporting the channel", "turtle_base.lua",
     [("            privateChannel = OWN_CHANNEL,\n", "")], C_REPORT),

    ("the server drops the reported channel", "central_server.lua",
     [("        privateChannel = reportedChannel,\n", "")], C_RECORD),

    ("the handler does not pass the channel on", "central_server.lua",
     [("p.midJob, p.awaitingSector, p.privateChannel)",
       "p.midJob, p.awaitingSector)")],
     C_HANDLER),

    ("/state stops publishing the channel", "central_server.lua",
     [("                privateChannel = t.privateChannel,\n", "")], C_PUBLISH),

    # -- Step 1: rollback and validation ------------------------------------
    ("a rollback keeps the old channel", "central_server.lua",
     [("        privateChannel = reportedChannel,",
       "        privateChannel = reportedChannel or (prev and prev.privateChannel),")],
     C_ROLLBACK),

    ("the lower bound is not checked", "central_server.lua",
     [("           and n >= proto.CH_PRIVATE_BASE and n <= proto.CH_MAX",
       "           and n <= proto.CH_MAX")], C_VALID),

    ("the upper bound is not checked", "central_server.lua",
     [("           and n >= proto.CH_PRIVATE_BASE and n <= proto.CH_MAX",
       "           and n >= proto.CH_PRIVATE_BASE")], C_VALID),

    ("fractional channels are accepted", "central_server.lua",
     [("        if n and n == math.floor(n)", "        if n")], C_VALID),

    ("an invalid channel is ignored silently", "central_server.lua",
     [("            logWarn(string.format(\n                \"%s reported private channel",
       "            (function() end)(string.format(\n                \"%s reported private channel")],
     C_VALID),

    ("an invalid channel is recorded anyway", "central_server.lua",
     [("        privateChannel = reportedChannel,",
       "        privateChannel = tonumber(privateChannel),")], C_VALID),

    # -- Per-turtle channel, step 2 ----------------------------------------
    ("step 2 is reverted: everything still goes on the shared channel",
     "central_server.lua",
     [("    proto.send(state.modem, ch, msg)", "    proto.send(state.modem, proto.CH_PRIVATE, msg)")],
     S2_ONCE),

    ("the server sends on BOTH channels", "central_server.lua",
     [("    proto.send(state.modem, ch, msg)",
       "    proto.send(state.modem, ch, msg)\n    if ch ~= proto.CH_PRIVATE then proto.send(state.modem, proto.CH_PRIVATE, msg) end")],
     S2_ONCE),

    ("a node with no channel gets nothing", "central_server.lua",
     [("    local ch = state.registry[turtleId].privateChannel or proto.CH_PRIVATE",
       "    local ch = state.registry[turtleId].privateChannel")], S2_FALL),

    # Deploy manifests.
    ("updater drops logship from COMMON", "updater.lua",
     [('    "logship.lua",\n', "")], MANIFEST),

    ("updater drops waypoints from COMMON", "updater.lua",
     [('    "waypoints.lua",\n', "")], MANIFEST),

    ("updater drops turtle_base from MINER", "updater.lua",
     [('    MINER     = {\n        "turtle_base.lua",\n', "    MINER     = {\n")], MANIFEST),

    ("install drops logship from the delivery profile", "install.lua",
     [('        { src = FILES.logship,         name = "logship.lua"     },\n', "")], INSTALL),

    ("install drops turtle_base from the support profile", "install.lua",
     [('        { src = FILES.turtle_base,    name = "turtle_base.lua" },\n'
       '        { src = FILES.support_turtle, name = "startup.lua"     },',
       '        { src = FILES.support_turtle, name = "startup.lua"     },')], INSTALL),

    ("a busy second copy requeues the running job again", "central_server.lua",
     [('        if reason == "busy" and job.assignedTo == turtleId and job.status == JOB_STATUS.IN_PROGRESS then\n',
       '        if false then\n')], BZ_KEEP),

    ("any busy from the assigned turtle is ignored, accepted or not", "central_server.lua",
     [('        if reason == "busy" and job.assignedTo == turtleId and job.status == JOB_STATUS.IN_PROGRESS then\n',
       '        if reason == "busy" and job.assignedTo == turtleId then\n')], BZ_REFUSE),

    ("a fresh dispatch leaves the held re-send standing", "central_server.lua",
     [('    turtle.reSendJobId = nil\n    jobQueue._hist(jobId, "assigned"', '    jobQueue._hist(jobId, "assigned"')], RS_REQ),

    ("a fresh dispatch after a retry leaves the held re-send standing", "central_server.lua",
     [('    turtle.reSendJobId = nil\n    jobQueue._hist(jobId, "assigned"', '    jobQueue._hist(jobId, "assigned"')], RS_RETRY),

    ("an in-flight recall is kept out of the log again", "central_server.lua",
     [('    if type(p.detail) == "string" and p.detail:find("^recalled in flight") then\n        logInfo(',
       '    if false then\n        logInfo(')], RF_LOG),

    ("a nil /state section is serialised and warned about again", "central_server.lua",
     [("    if val == nil then return fallback end\n    local ok, r = pcall(textutils.serialiseJSON, val)\n",
       "    local ok, r = pcall(textutils.serialiseJSON, val)\n")], BJ_NIL),

    # GPS 3 release A: the fuel journal, checked at boot (never trusted for facing).
    ('the journal is read after facing detection has rewritten it', "turtle_base.lua",
     [('    local claim, why = journalClaim()    -- before detectFacing moves or burns fuel\n    if gpsSync() then\n        logInfo(string.format("GPS fix: %d,%d,%d", _self.pos.x, _self.pos.y, _self.pos.z))\n        detectFacing()\n        checkJournal(claim, why)\n',
       '    if gpsSync() then\n        logInfo(string.format("GPS fix: %d,%d,%d", _self.pos.x, _self.pos.y, _self.pos.z))\n        detectFacing()\n        checkJournal(journalClaim())\n')], GJ_LOUD),
    ("the journal's facing replaces the measured one", "turtle_base.lua",
     [('        detectFacing()\n        checkJournal(claim, why)\n',
       '        detectFacing()\n        if claim and claim.facing then _self.facing = claim.facing end\n        checkJournal(claim, why)\n')], GJ_PUT),
    ('the boot check is never run', "turtle_base.lua",
     [('        checkJournal(claim, why)\n',
       '')], GJ_AGREE),
    ('a missing journal is reported as agreeing', "turtle_base.lua",
     [('    if not claim then\n        logInfo("Journal: nothing to check (" .. tostring(why) .. ")")\n        return\n    end\n',
       '    if not claim then\n        logInfo("Journal: agrees")\n        return\n    end\n')], GJ_NONE),
    ('a big disagreement is only a warning', "turtle_base.lua",
     [('    elseif off > 1 then\n        logWarn(string.format("JOURNAL DISAGREES WITH GPS by %d (%s)", off, where))\n',
       '    elseif off > 1 then\n        logWarn("Journal: " .. off .. " blocks from GPS (" .. where .. ")")\n')], GJ_LOUD),
    ('1 block is logged loudly', "turtle_base.lua",
     [('    if off == 1 then\n        logWarn("Journal: 1 block from GPS',
       '    if off == -1 then\n        logWarn("Journal: 1 block from GPS')], GJ_ONE),
    ('the facing is never compared', "turtle_base.lua",
     [('    local facingOk = claim.facing == nil or not _self.facingKnown or claim.facing == booted\n',
       '    local facingOk = true\n')], GJ_PUT),
    ('a move with fuel one lower is taken as not having happened', "turtle_base.lua",
     [('    if now == j.fuel - 1 and facing then\n',
       '    if now == j.fuel + 1 and facing then\n')], GJ_LANDED),
    ('equal fuel is not taken as the move not happening', "turtle_base.lua",
     [('    if now >= j.fuel then return { x = j.x',
       '    if now > j.fuel then return { x = j.x')], GJ_BEFORE),
    ('any fuel drop counts as the move landing', "turtle_base.lua",
     [('    if now == j.fuel - 1 and facing then\n',
       '    if now < j.fuel and facing then\n')], GJ_TWO),
    ('unlimited fuel is compared as a number', "turtle_base.lua",
     [('    if type(now) ~= "number" or type(j.fuel) ~= "number" then\n        return nil, "fuel cannot settle the last move"\n    end\n',
       '')], GJ_UNLIM),
    ("a pending turn keeps the journal's facing", "turtle_base.lua",
     [('    if JOURNAL_TURNS[j.pending] then return { x = j.x, y = j.y, z = j.z, facing = nil } end\n',
       '    if JOURNAL_TURNS[j.pending] then return { x = j.x, y = j.y, z = j.z, facing = facing } end\n')], GJ_TURN),
    ('a journal written without a fix is checked', "turtle_base.lua",
     [('    if not j.posFixed then return nil, "it was written without a GPS fix" end\n',
       '')], GJ_NOFIX),
    ('the check runs without a GPS fix', "turtle_base.lua",
     [('    else\n        logWarn("No GPS fix. Tracking from (0,0,0). Facing assumed north.")\n',
       '    else\n        checkJournal(claim, why)\n        logWarn("No GPS fix. Tracking from (0,0,0). Facing assumed north.")\n')], GJ_NOGPS),
    ('a record missing a field is accepted', "turtle_base.lua",
     [('        if type(rec[k]) ~= "number" then return nil end\n',
       '')], GJ_FIELD),
    ('the temp file is preferred over the journal', "turtle_base.lua",
     [('        if fs.exists(JOURNAL_FILE) then return readJournalFile(JOURNAL_FILE) end\n        if fs.exists(JOURNAL_TMP)  then return readJournalFile(JOURNAL_TMP)  end\n',
       '        if fs.exists(JOURNAL_TMP)  then return readJournalFile(JOURNAL_TMP)  end\n        if fs.exists(JOURNAL_FILE) then return readJournalFile(JOURNAL_FILE) end\n')], GJ_PART),
    ('a complete temp file is never read', "turtle_base.lua",
     [('        if fs.exists(JOURNAL_TMP)  then return readJournalFile(JOURNAL_TMP)  end\n',
       '')], GJ_TMP),
    ('a journal fault stops the move', "turtle_base.lua",
     [('    if not ok and not _journalFaulted then\n',
       '    if not ok then error(err, 0) end\n    if not ok and not _journalFaulted then\n')], GJ_FAULT),
    ('the intent is written after the move', "turtle_base.lua",
     [('    writeJournal(dir)\n    local ok, err = turtle[dir]()\n',
       '    local ok, err = turtle[dir]()\n    writeJournal(dir)\n')], GJ_INTENT),
    ('a successful move is never settled', "turtle_base.lua",
     [('        proto.send(_self.modem, proto.CH_LOCAL, sig)\n    end\n    writeJournal(nil)\nend\n',
       '        proto.send(_self.modem, proto.CH_LOCAL, sig)\n    end\nend\n')], GJ_SETTLE),
    ('a tracked turn is never settled', "turtle_base.lua",
     [('    jTurn("turnLeft")\n    _self.facing = (_self.facing - 1) % 4\n    writeJournal(nil)\n',
       '    jTurn("turnLeft")\n    _self.facing = (_self.facing - 1) % 4\n')], GJ_TURNW),
    ('a failed move leaves its intent pending', "turtle_base.lua",
     [('    if not ok then writeJournal(nil) end\n',
       '')], GJ_BLOCK),
    ('facing detection does not clear the facing first', "turtle_base.lua",
     [('    -- must say so if the power goes mid-way (GPS 3).\n    _self.facingKnown = false\n',
       '    -- must say so if the power goes mid-way (GPS 3).\n')], GJ_DETECT),
    ('a raw move comes back in the vertical bypass', "turtle_base.lua",
     [('        local moveLayer = function() return jMove(isUp and "up" or "down") end\n',
       '        local moveLayer = isUp and turtle.up or turtle.down\n')], GJ_PIN),

    # The guards that stop a broken parse from being reported as a pass. A
    # manifest test whose scanner finds nothing agrees with every manifest.
    ("the require scanner matches nothing", "tests/test_deploy_manifest.lua",
     [("    for name in src:gmatch('require%s*%(%s*\"([%w_]+)\"') do out[#out + 1] = name end",
       "    if src then return out, guarded end")], MANIFEST),

    ("the role parse finds nothing", "tests/test_deploy_manifest.lua",
     [("    for name, body in rolesBlock:gmatch(", '    for name, body in (""):gmatch(')], MANIFEST),

    ("the building check loses its ceiling again, so sky over the base counts as inside", "turtle_base.lua",
     [('    return pos.y == CFG.FLOOR_Y and base.isInsideBuilding(pos)',
       '    return base.isInsideBuilding(pos)')], SKY_TAXI),

    ("boot homing goes back to the half-space check", "turtle_base.lua",
     [('        local insideBuilding = base.isHomeOnFloor(p)',
       '        local insideBuilding = base.isInsideBuilding(p)')], SKY_SAID),

    ("'at my dock' goes back to comparing x and z only", "turtle_base.lua",
     [('        local atDock = (p.y == CFG.FLOOR_Y and p.x == _self.dock.x and p.z == _self.dock.z)',
       '        local atDock = (p.x == _self.dock.x and p.z == _self.dock.z)')], SKY_DOCK),

    ("the recall's route choice goes back to the half-space check", "turtle_base.lua",
     [('                local insideBuilding = base.isHomeOnFloor(_self.pos)',
       '                local insideBuilding = base.isInsideBuilding(_self.pos)')], SKY_RECALL),

    ("the end of boot calls itself home whatever happened", "turtle_base.lua",
     [('''    local home = _self.dock ~= nil
        and p.y == CFG.FLOOR_Y and p.x == _self.dock.x and p.z == _self.dock.z''',
       '    local home = true')], SKY_READY),

    ("'am I home' stops checking the height", "turtle_base.lua",
     [('        and p.y == CFG.FLOOR_Y and p.x == _self.dock.x and p.z == _self.dock.z',
       '        and p.x == _self.dock.x and p.z == _self.dock.z')], SKY_ABOVE),

    ("a turtle off its dock is called IDLE instead of RETURNING", "turtle_base.lua",
     [('        base.setStatus(proto.STATUS.RETURNING)',
       '        base.setStatus(proto.STATUS.IDLE)')], SKY_READY),

    # -- W3, 2026-11-24 .. 12-02: the duplicate path, the pair faults, the warehouse fix, the fleet rescue --
    ('a rescue counts silence from before the server could hear', 'central_server.lua',
     [('            local heardFrom = math.max(t.lastSeen or 0, state.startedAt or 0, (state.heardFromAt or {})[id] or 0)\n', '            local heardFrom = math.max(t.lastSeen or 0, (state.heardFromAt or {})[id] or 0)\n')], "silence is counted from the server's own start"),
    ('a silent turtle on a job inside the base box is ignored', 'central_server.lua',
     [(' or registry.rescueHasJob(id))\n', ')\n')], 'a silent turtle on a job is rescued even when its remembered place is inside the base'),
    ('every rescue goes at once', 'central_server.lua',
     [('        if active >= registry.RESCUE_MAX then break end\n', '        if false then break end\n')], 'at most three rescues at once; the rest wait their turn'),
    ('a queued rescue is kept when its turtle is heard', 'central_server.lua',
     [('                logInfo(string.format("%s heard again -- its rescue in line is dropped", id))\n                registry.rescueDrop(r)\n', '                logInfo(string.format("%s heard again -- its rescue in line is dropped", id))\n')], 'a queued rescue is dropped when its turtle is heard'),
    ('the rescuer is told only once', 'central_server.lua',
     [('        if x.rescuer == id and x.done and now - (x.doneSentAt or 0) >= 10000 then\n', '        if false then\n')], 'a stranded turtle heard again: its rescuer is told, again until it is done'),
    ('a failed rescue asks nobody for hands', 'central_server.lua',
     [('                        if t then t.needsHands = detail end\n', '')], 'a rescue that never hears its turtle raises NEEDS HANDS naming the place'),
    ("a miner is rescued by its stale height's way", 'central_server.lua',
     [('    local sky = t.role == proto.ROLE.MINER\n', '    local sky = p.y >= 150\n')], 'a miner remembered climbing is rescued by the sky at its band'),
    ('a turtle remembered from before the restart is forgotten', 'central_server.lua',
     [('            known[id] = { id = id, role = k.role, lastSeen = k.t, position = { x = k.x, y = k.y, z = k.z } }\n', '')], 'a turtle the server knows only from before its restart is rescued'),
    ('a turtle moving in recovery says nothing', 'turtle_base.lua',
     [('                    pcall(base.sendProgress, string.format("recovery_move: at %d,%d,%d", _self.pos.x, _self.pos.y, _self.pos.z))\n', '')], 'a turtle moving before the control loop runs tells the server every 20 s'),
    ("a rescuer takes anyone's RESCUE_DONE", 'turtle_base.lua',
     [('    if msg.type == proto.MSG.RESCUE_DONE and msg.from == "server" then _self.rescueDone = true end\n', '    if msg.type == proto.MSG.RESCUE_DONE then _self.rescueDone = true end\n')], "a rescuer notes the server's RESCUE_DONE, and only the server's"),
    ('a parked duplicate is told PARK once only', 'central_server.lua',
     [('        if nowP - (state.parkResent[id] or 0) >= 30000 then\n', '        if false then\n')], 'a parked duplicate that is heard again is told PARK again'),
    ('a nap before the control loop misses PARK', 'turtle_base.lua',
     [('                if msg.type == proto.MSG.PARK and not _self.parked then\n                    _self.parked = true\n', '                if false then\n                    _self.parked = true\n')], 'a nap before the control loop takes a PARK that comes during it, and gives every event back'),
    ('the warehouse waits on the head of the line', 'warehouse.lua',
     [('            if takeIdx then\n                local arrived', '            if false then\n                local arrived')], 'a queued delivery that has arrived is served before one still travelling'),
    ("a queued delivery's ping is not answered with its place", 'warehouse.lua',
     [('                sendToServer(proto.MSG.WAREHOUSE_QUEUED, msg.from, {\n                    jobId = queue[existingIdx].jobId', '                (function() end)(proto.MSG.WAREHOUSE_QUEUED, msg.from, {\n                    jobId = queue[existingIdx].jobId')], 'a queued delivery that pings on arrival is told it is in line'),
    ('an abort about another job is taken', 'turtle_base.lua',
     [('        if about ~= nil and about ~= _self.jobId and about ~= _self.pairJobId then\n', '        if false then\n')], 'a JOB_ABORT about another job is not taken, from anyone'),
    ("an old partner's abort is taken", 'turtle_base.lua',
     [('        elseif fromTurtle and _self.partnerId and msg.from ~= _self.partnerId then\n', '        elseif false then\n')], 'a JOB_ABORT from a turtle that is not its partner is not taken'),
    ("a cancelled job's turtle is not told again", 'central_server.lua',
     [('        jobQueue.recallCancelled(p.jobId, msg.from)\n        -- ACK only known turtles', '        -- ACK only known turtles')], 'a heartbeat naming a cancelled job gets the cancel again'),
    ('a silent support is dropped without a word', 'turtle_base.lua',
     [('            atc.callSupportHome(partner, nil)\n', '')], 'a delivery that takes its silent support for gone calls it home, repeatedly'),
    ("a turtle in a hole's column pauses for the server", 'turtle_base.lua',
     [('          and not W.inHoleColumn(_self.pos) do', '          do')], "a turtle in the dispatch hole's column does not pause for the server"),
    ('a turtle digs a computer in its way', 'turtle_base.lua',
     [('        elseif isComputerBlock(dir) then\n', '        elseif false then\n')], 'a turtle never digs a computer in its way'),
    ('a released duplicate is not unparked', 'central_server.lua',
     [('        sendTo(id, proto.MSG.UNPARK, {})\n', '')], 'releasing a duplicate_id hold unparks the turtle and lifts the ATC ban'),
    ("a stranded turtle's job is timed out under its rescue", 'central_server.lua',
     [('            elseif jobId and registry.rescueHolds(id) then\n', '            elseif false then\n')], 'a silent turtle keeps its job while its rescue is out'),
    ("a stranded turtle's job is requeued as absent under its rescue", 'central_server.lua',
     [('                if nowSec - job.absentSince > 300 and not registry.rescueHolds(job.assignedTo) then\n', '                if nowSec - job.absentSince > 300 then\n')], 'a silent turtle keeps its job while its rescue waits in line'),
    ("a failed rescue keeps its turtle's job", 'central_server.lua',
     [('                        registry.releaseHeldJobs(tid, "rescue_failed")\n', '')], "a failed rescue sends its turtle's job back to the queue"),
    ('a fleet with no support says nothing', 'central_server.lua',
     [('                if not any then\n                    for _, q in ipairs(state.rescueList) do\n', '                if false then\n                    for _, q in ipairs(state.rescueList) do\n')], 'a fleet with no support raises NEEDS HANDS at once, and the job waits'),
    ("a player's release leaves a stranded turtle's job held", 'central_server.lua',
     [('    if id then registry.rescueRelease(id) end', '')], "a player's release sends a stranded turtle's held job back"),
    ('a turtle given up on is rescued again at once', 'central_server.lua',
     [('           and not (state.rescueGivenUp and state.rescueGivenUp[id]) then\n', '           then\n')], 'a turtle a player released is not rescued again until it is heard'),
    ('a turtle given up on stays given up when heard', 'central_server.lua',
     [('    if id and state.rescueGivenUp then state.rescueGivenUp[id] = nil end', '')], 'a turtle a player released is not rescued again until it is heard'),
    ('a delivery woken alone sets off for home alone', 'turtle_base.lua',
     [('            elseif _self.role == proto.ROLE.DELIVERY and not base.inLoadedBase(p) then\n', '            elseif false then\n')], 'a delivery woken alone outside the base holds still and says it is alone'),
    ('a delivery on loaded ground waits for a partner too', 'turtle_base.lua',
     [('            elseif _self.role == proto.ROLE.DELIVERY and not base.inLoadedBase(p) then\n', '            elseif _self.role == proto.ROLE.DELIVERY then\n')], 'a delivery rebooted inside the loaded base goes home alone as before'),
    ('a delivery told its partner does not take it', 'turtle_base.lua',
     [('    base.setPartnerId(pr.partnerId, pr.jobId)\n', '')], 'a delivery woken alone goes home once the server names it a partner, with that partner'),
    ('the rescuer is not told its new partner', 'central_server.lua',
     [('        sendTo(r.rescuer, proto.MSG.RESCUE_PAIR, { partnerId = id, jobId = r.jobId })\n', '')], 'a delivery woken alone is paired with its rescuer, and both are told'),
    ('the delivery is not told its new partner', 'central_server.lua',
     [('        sendTo(id, proto.MSG.RESCUE_PAIR, { partnerId = r.rescuer, jobId = r.jobId })\n', '')], 'a delivery woken alone is paired with its rescuer, and both are told'),
    ('a delivery alone with no rescue waits for the next tick', 'central_server.lua',
     [('        registry.strandCheck(now)       -- sent now if a support is free\n', '')], 'a delivery woken alone with no rescue out gets one at once'),
    ("a delivery's rescue ends on its first word", 'central_server.lua',
     [('        if not home and registry.rescueEscorts(id) then return end   -- a delivery: only docked\n', '')], "a delivery's rescue is not done on its first word, only once it is docked"),
    ("docking does not end a delivery's rescue", 'central_server.lua',
     [("        pcall(registry.rescueHeard, msg.from, true)    -- a delivery's rescue ends docked, not on its first word\n", '')], "a delivery's rescue is not done on its first word, only once it is docked"),
    ('a delivery alive but not home raises NEEDS HANDS', 'central_server.lua',
     [('                    if not r.heard[tid] and not alive then\n', '                    if not r.heard[tid] then\n')], 'a rescue that ends with its delivery alive raises no NEEDS HANDS'),
    ("a delivery whose support's half ended keeps its job alone", 'central_server.lua',
     [('            if job.delivered then jobQueue.complete(jid) else jobQueue.reassign(jid, id, "support_half_ended") end\n', '')], "a delivery's job is not sent again alone: with its support's half ended it goes back to be re-paired"),
    ("a delivery's word that it is alone goes unheard", 'central_server.lua',
     [('        pcall(registry.rescueAlone, msg.from, ax and { x = tonumber(ax), y = tonumber(ay), z = tonumber(az) } or nil)\n', '')], 'a delivery woken alone is paired with its rescuer, and both are told'),
    ('a delivery woken alone ignores its own support', 'central_server.lua',
     [('    if own then\n        local ot = state.registry[own]\n', '    if false then\n        local ot = state.registry[own]\n')], 'a delivery woken alone is paired with its own support once that is heard, and the rescuer is sent home'),
    ('a delivery does not wait for its own support to be heard', 'central_server.lua',
     [('            if k and k.x then return end        -- not heard yet: woken or rescued like any other, or its half ends\n', '')], 'a delivery woken alone is paired with its own support once that is heard, and the rescuer is sent home'),
    ("the rescuer is not released to its delivery's own support", 'central_server.lua',
     [("            registry.rescueHeard(id, true)      -- the rescue's part is over: its rescuer, if one is out, goes home\n", '')], 'a delivery woken alone is paired with its own support once that is heard, and the rescuer is sent home'),
    ('a docked support is taken for out there', 'central_server.lua',
     [('        elseif op and op.x and not registry.inBaseBox(op) then\n', '        elseif op and op.x then\n')], 'a delivery woken alone whose own support is docked is paired with a rescuer'),
    ('a support is not told the delivery it was with', 'central_server.lua',
     [('        escort   = registry.escortFor(msg.from, p),\n', '')], 'a support that registers out of the base is told the delivery it was with'),
    ('a support is told to wait for a docked delivery', 'central_server.lua',
     [('            if not (t and registry.atDock(t)) then return did, jid end\n', '            return did, jid\n')], 'a support waiting for a delivery that is home is told to go home too'),
    ('a waiting support is never sent home', 'central_server.lua',
     [('        if not registry.ownDelivery(msg.from) then sendTo(msg.from, proto.MSG.RESCUE_DONE, {}) end\n', '')], 'a support waiting for a delivery that is home is told to go home too'),
    ('a support does not know how to wait when it boots', 'support_turtle.lua',
     [('base.bootEscort = function(e)\n', 'base.bootEscortLater = function(e)\n')], 'a support knows how to wait for its delivery before base.init takes it home'),
    ('a support leaves a delivery that is delivering', 'support_turtle.lua',
     [('[proto.MSG.ASCENDING] = true,\n                  [proto.MSG.DESCENDED]', '\n                  [proto.MSG.DESCENDED]')], 'a support booted out stays with a delivery that did not reboot'),
    ('PAIR_ALIVE sends a waiting support home', 'support_turtle.lua',
     [('        elseif word == proto.MSG.PAIR_ALIVE then\n            heardAt = now\n', '')], 'a support booted out goes home when its delivery gave up on it'),
    ("a waiting support does not hear the server's word", 'support_turtle.lua',
     [('        elseif base.rescueDone() then\n            print("[SUPPORT] The server says', '        elseif false then\n            print("[SUPPORT] The server says')], 'a support booted out goes home when the server says its delivery needs none'),
]

# Deliberately NOT in the list above, recorded so nobody adds it back and reads
# the result as a gap: adding a SECOND ready() check just before self._send,
# while leaving the original in place, is an EQUIVALENT mutant. It changes no
# behaviour, so every test staying green is the correct outcome, not a hole.
READY_GUARD_EQUIVALENT = True

# Deliberately NOT a mutant: removing waitForPositionFix's early return is
# EQUIVALENT -- the loop condition short-circuits on posFixed and facingKnown
# without touching GPS, so only a log line differs.
WAIT_EARLY_RETURN_EQUIVALENT = True


def compiles(path):
    r = subprocess.run(["luac", "-p", path], capture_output=True, text=True)
    return r.returncode == 0, (r.stdout + r.stderr).strip()


def run_suite():
    r = subprocess.run(["lua", "tests/run.lua"], capture_output=True, text=True)
    return r.stdout + r.stderr


# EACH TEST'S OWN OUTCOME (2026-11-02, W3). tests/run.lua prints "PASS  <name>", or "FAIL  <name>" with the reason on
# the next line -- "      ERROR <msg>" when the test blew up rather than failed an assert_eq. Returns
# {name: ("pass" | "assert" | "error", detail)}.
def parse_results(output):
    res, lines = {}, output.splitlines()
    for i, line in enumerate(lines):
        if line.startswith("PASS  "):
            res[line[6:]] = ("pass", "")
        elif line.startswith("FAIL  "):
            detail = lines[i + 1].strip() if i + 1 < len(lines) and lines[i + 1].startswith("      ") else ""
            kind = "error" if detail.startswith("ERROR ") else "assert"
            res[line[6:]] = (kind, detail[6:] if kind == "error" else detail)
    return res


# THE VERDICT FOR ONE MUTANT (the spec owner's ruling, 2026-11-02, W3's card "The mutation harness counts an erroring
# test as a kill"). KILLED only if the intended test PASSED on unmutated code and then FAILED BY ASSERTION. A test that
# errors is red without having caught anything: until 4bc847d all 24 source-reading tests raised "bad argument #1 to
# read" before any assertion, and four mutants were scored KILLED by one of them. Returns (verdict, reason).
def verdict(baseline, after, target):
    if target not in baseline:
        return "UNCHECKED", "no test named %r ran on unmutated code" % target
    if baseline[target][0] != "pass":
        return "UNCHECKED", "the intended test was already red before the mutation (%s: %s)" % baseline[target]
    if target not in after:
        return "UNCHECKED", "the intended test did not run under the mutant"
    kind, detail = after[target]
    if kind == "pass":
        return "SURVIVED", "the intended test stayed green"
    if kind == "error":
        return "UNCHECKED", "the intended test errored instead of failing an assertion: %s" % detail
    return "KILLED", detail


# A RUN THAT IS KILLED LEAVES A MUTANT BEHIND, unless it leaves this too.
#
# Each mutation is reverted in a `finally`, and a killed process never reaches
# one. Twice in two days (2026-09-28, 2026-10-01) a run was stopped mid-mutation
# -- interrupted once, killed with its session once -- and left a source file
# mutated in the working tree: on 09-28 turtle_base.lua with a REBOOT handler
# rewritten, one commit away from shipping to the whole fleet.
#
# So the original is written here BEFORE a mutant touches the file, and removed
# after the restore. If it is still here when a run starts, the last run was
# killed mid-mutant, and the file it names is restored first.
INFLIGHT = ".mutate_inflight.json"


def heal_inflight():
    import json, os
    if not os.path.exists(INFLIGHT):
        return False
    with io.open(INFLIGHT, encoding="utf-8") as f:
        rec = json.load(f)
    write_file(rec["path"], rec["raw"])
    os.remove(INFLIGHT)
    print("RECOVERED  a previous run was killed mid-mutant (%s); %s restored "
          "from its pre-mutation copy" % (rec.get("label", "?"), rec["path"]))
    return True


def write_file(path, text):
    """Writes a source file, retrying a refused write. On this machine OneDrive briefly locks a file it is syncing,
    and an unretried write raised 'OSError: [Errno 22] Invalid argument' twice (2026-10-22 central_server.lua,
    2026-10-28 mine_flow.lua) -- both times in the RESTORE, leaving a mutant in the working tree. The inflight marker
    heals it on the next run, but a run that dies there has checked nothing after it."""
    import time
    for attempt in range(20):
        try:
            with io.open(path, "w", encoding="utf-8", newline="") as f:
                f.write(text)
            return
        except OSError:
            if attempt == 19:
                raise
            time.sleep(0.5)


def main():
    heal_inflight()

    # OPTIONAL SELECTION: label substrings on the command line run only the
    # mutants whose label contains one. With none, every mutant runs. The full
    # set has outgrown a single command's time limit, which is what kept
    # pushing it into the background where it could be killed.
    only = sys.argv[1:]
    selected = [m for m in MUTANTS if not only or any(o in m[0] for o in only)]
    if only:
        print("selected %d of %d mutants" % (len(selected), len(MUTANTS)))
        # A selection that matches nothing has checked nothing, and must not
        # print the line that means "every mutant was killed".
        if not selected:
            print("NO MUTANT MATCHED %r -- nothing was checked" % only)
            return 1

    # THE BASELINE. Without it every verdict below is unsound.
    #
    # On 2026-09-10 an assertion in test_stall_witness.lua was already FAILING
    # -- it anchored on a function's definition rather than its call site -- and
    # this harness reported every mutant pointed at it as KILLED, because a test
    # that is red before the mutation is red after it too. Thirteen mutants were
    # certified by a test that could not pass. A red suite makes "the intended
    # test went red" mean nothing at all.
    #
    # PER TEST since 2026-11-02: each mutant's intended test must itself pass on
    # unmutated code (verdict() above), so one red test elsewhere no longer stops
    # the run -- it is listed, and any mutant aimed at it is UNCHECKED.
    baseline = parse_results(run_suite())
    red = sorted(n for n, (k, _) in baseline.items() if k != "pass")
    if red:
        print("BASELINE: %d test(s) red on unmutated code; a mutant aimed at one is UNCHECKED:" % len(red))
        for n in red:
            print("  %s (%s)" % (n, baseline[n][0]))

    problems, killed = [], 0
    for label, path, steps, target in selected:
        # The RAW bytes, restored verbatim in the finally below. Reading in text
        # mode turns CRLF into LF, and writing that back left every mutated
        # file with rewritten line endings -- a phantom change git would then
        # refuse to switch branches over. Mutate an LF copy; restore the raw.
        raw = io.open(path, encoding="utf-8", newline="").read()
        original = raw.replace(chr(13) + chr(10), chr(10))
        mutated, bad = original, None
        for old, new in steps:
            n = mutated.count(old)
            if n != 1:
                bad = f"anchor matched {n} times"
                break
            mutated = mutated.replace(old, new)
        if bad:
            problems.append(f"MALFORMED  {label}: {bad} in {path}")
            continue

        import json, os
        with io.open(INFLIGHT, "w", encoding="utf-8") as f:
            json.dump({"path": path, "raw": raw, "label": label}, f)
        write_file(path, mutated)
        try:
            ok, err = compiles(path)
            if not ok:
                problems.append(f"MALFORMED  {label}: mutant does not compile -- {err}")
                continue
            after = parse_results(run_suite())
            v, why = verdict(baseline, after, target)
            red = sorted(n for n, (k, _) in after.items() if k != "pass")
            if v == "KILLED":
                killed += 1
                print(f"KILLED     {label}  ({len(red)} red)")
            elif v == "SURVIVED":
                problems.append(f"SURVIVED   {label}: '{target}' stayed green; red were {red}")
            else:
                problems.append(f"UNCHECKED  {label}: {why}")
        finally:
            write_file(path, raw)
            if os.path.exists(INFLIGHT):
                os.remove(INFLIGHT)

    print()
    if problems:
        print("\n".join(problems))
        print()
        print("%d of %d mutants killed by an assertion in their intended test" % (killed, len(selected)))
        return 1
    print(f"{len(selected)} mutants, every one killed by an assertion in its intended test")
    return 0


if __name__ == "__main__":
    sys.exit(main())

# Deliberately NOT a mutant: 'the boot guard is armed before boot' (guard always
# on) makes every test that moves without a GPS fix wait forever, and this
# harness has no per-mutant timeout. The hang is itself the failure; the test
# 'the guard is off until boot arms it' pins the behaviour.
BOOT_GUARD_ALWAYS_ON_HANGS = True
