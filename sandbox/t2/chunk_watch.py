"""Record, every few seconds during a T2 run, whether each fleet turtle outside the base stands in a loaded chunk.

    PYTHONIOENCODING=utf-8 python sandbox/t2/chunk_watch.py <run-id> [--poll 10]

Start it in the background beside every T2 run, the 24 h included, next to freeze_watch.py. It stops on its own when
the run writes report.md. Output: <run>/chunk_watch.jsonl, one JSON line per turtle per reading.

WHY IT EXISTS. replay-k's four late miners (node_415/427/245/243) came back 21-27 min after an unsaved kill, and
whether their chunks were loaded in between was not recorded: this watcher then lived in W3's scratchpad and covered
only deliveries and supports. The fleet rescue rests on "a loaded chunk wakes a turtle", so every role is watched now
(the Head Engineer, 2026-12-02).

EACH READING: utc, id, role, pos, chunk, status, online (the server's own flag) and loaded.
  * loaded is the answer of `execute if loaded x y z` -- ONE SIGNAL, NOT PROOF OF TICKING: in the 11-05 tick probe it
    said "Test failed" for every base spot that was plainly running. Read it beside `online`.
  * A turtle with no position (the server reports 0,0,0 or nothing) is recorded with loaded "unknown: no position" and
    never tested: the old scratch watcher tested chunk 0,0 for them and wrote "false", which read as a fact about a
    turtle it knew nothing about (payload-g..replay-k files are full of node_96/102/103/109 at 0,0,0).
  * Turtles inside the base box are skipped: it is loaded with no turtle there (chunkprobe-a).
  * An rcon error is recorded as loaded "error: ..." and the connection is retried on the next reading.
  * LIMIT: only turtles in the server's registry are read. After a server restart a turtle that has not registered
    again -- exactly a stranded one -- is not in /state, so it is missing here until it registers (the server knows it
    from positions.dat; /state does not show that list).
"""
import argparse
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run as runmod                                             # noqa: E402
from rcon import Rcon                                            # noqa: E402

BOX = (112, 207, -2848, -2769)  # blocks x1, x2, z1, z2: loaded with no turtle there (chunkprobe-a)
ROLES = ("MINER", "DELIVERY", "SUPPORT", "LOADER", "BUILDER")


def inside(x, z):
    return BOX[0] <= x <= BOX[1] and BOX[2] <= z <= BOX[3]


def readings(st):
    """(id, turtle) for each fleet turtle /state reports, whatever shape the list has."""
    tl = st.get("turtles") or {}
    return tl.items() if isinstance(tl, dict) else [(t.get("id"), t) for t in tl]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("run_id")
    ap.add_argument("--poll", type=float, default=10.0, help="seconds between readings")
    a = ap.parse_args()
    run = runmod.run_dir(a.run_id)
    out = os.path.join(run, "chunk_watch.jsonl")
    rc, n = None, 0
    print("chunk_watch: writing %s every %.0f s" % (out, a.poll), flush=True)
    with open(out, "a", encoding="utf-8") as fo:
        while not os.path.exists(os.path.join(run, "report.md")):
            time.sleep(a.poll)
            try:
                st = json.loads(runmod.bridge_get("/state", timeout=10))
            except Exception:  # noqa: BLE001 -- the bridge restarts in some faults; try again next reading
                continue
            now = int(time.time() * 1000)
            for tid, t in readings(st):
                role = str(t.get("role") or "")
                if role not in ROLES:
                    continue
                x, y, z = t.get("x"), t.get("y"), t.get("z")
                known = x is not None and y is not None and z is not None and not (x == 0 and y == 0 and z == 0)
                if known and inside(x, z):
                    continue
                if not known:
                    loaded = "unknown: no position"
                else:
                    try:
                        if rc is None:
                            host, port, pw = open(os.path.join(run, "rcon.txt")).read().split()
                            rc = Rcon(host, int(port), pw, timeout=30)
                        loaded = "passed" in rc.command("execute if loaded %d %d %d" % (x, y, z)).lower()
                    except Exception as e:  # noqa: BLE001
                        rc, loaded = None, "error: %s" % e
                fo.write(json.dumps({"utc": now, "id": tid, "role": role, "pos": [x, y, z] if known else None,
                                     "chunk": [x // 16, z // 16] if known else None, "status": t.get("status"),
                                     "online": t.get("online"), "loaded": loaded}) + "\n")
                n += 1
            fo.flush()
    print("chunk_watch: report.md present, run finished; %d reading(s)" % n, flush=True)


if __name__ == "__main__":
    main()
