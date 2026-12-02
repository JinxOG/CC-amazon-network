"""Turtles a run lost, counted from the SAVED WORLD after its server has stopped (the head engineer's ruling, 2026-12-02: what an
unsaved crash does to a turtle between two chunks is the game's doing; up to DELETED_MAX of 160 deleted is accepted).

Only the saved region files tell a deleted turtle from one asleep in an unloaded chunk: no live reading does. A turtle's block entity
carries its ComputerId (= the number in node_N), so an id in no saved chunk is a turtle that is no longer in the world.

  deleted     in no saved chunk. At a crash (below) it is counted, and up to DELETED_MAX passes; at any other time it is a FAILURE.
  copied      in the saved world more than once: counted apart (the fleet cuts copies off, the stand-in player removes them).
  asleep      in the saved world, silenced by a crash and never heard again: OK if the job it held was finished by another.
  a crash     an unsaved kill of the game server: restart_burst5, or world_restart with kind "crash". (server_crash is the dispatch
              COMPUTER off: nothing is deleted by it.) From its start line to the moment its begin line was written (the last
              restart done).
  silenced by a crash: last heard inside a crash, or no more than HEARD_MS before it, not counting time nobody could be heard.
  THE CONTROL the turtles heard in the last LIVING_MS of the run must be found by the same scan. None found (or none to look for):
              the scan proves nothing, TRUNCATED. Some found and one missing: that one was deleted at no crash, a FAILURE.
"""
import glob
import os
import struct

import scan_world_for_computer as region

MIN = 60000
DELETED_MAX = 9
HEARD_MS = 3 * MIN          # /state comes once a minute and a turtle in the sky logs little: the last word before a crash can be old
LIVING_MS = 10 * MIN
DEAF_FAULTS = ("radio_loss", "server_crash", "bridge_down", "bridge_slow", "chunk_unload")     # nobody (or not it) can be heard


def scan_world(world, ids):
    """{"found": {id: [[chunk x, z], ...]}, "chunks": read, "unread": present but not readable} for the ids in the saved world."""
    found, chunks, unread = {}, 0, 0
    for p in sorted(glob.glob(os.path.join(world, "region", "*.mca"))):
        with open(p, "rb") as f:
            head = f.read(4096)
        listed = sum(1 for i in range(0, len(head) - 3, 4) if any(head[i:i + 3]) and head[i + 3]) if len(head) == 4096 else 0
        got = 0
        for cx, cz, raw in region.chunks_of(p):
            got += 1
            at = raw.find(region.CID)
            while at >= 0:
                v = struct.unpack(">i", raw[at + len(region.CID):at + len(region.CID) + 4])[0]
                if v in ids:
                    found.setdefault(v, []).append([cx, cz])
                at = raw.find(region.CID, at + 1)
        chunks += got
        unread += listed - got
    return {"found": found, "chunks": chunks, "unread": unread}


def number(tid):
    s = str(tid).rpartition("_")[2]
    return int(s) if s.isdigit() else None


def heard_at(tl, until=None):
    """When a turtle was last heard (its own log lines, and /state while the server calls it online), up to `until`."""
    ts = [s["seen"] for s in tl["samples"] if s.get("seen") is not None] + list(tl.get("heard") or [])
    ts = [t for t in ts if until is None or t <= until]
    return max(ts) if ts else None


def crash_that_silenced(tl, crashes, deaf, until=None):
    """The crash {"id", "begin", "done"} a turtle fell silent at, or None. deaf: windows in which nobody could be heard."""
    last = heard_at(tl, until)
    if last is None:
        return None
    unheard = sorted([(w["begin"], w["end"]) for w in deaf if w.get("targets") is None or tl.get("id") in w["targets"]] +
                     [tuple(g) for g in tl.get("gaps") or []])
    for c in crashes:
        if last > c["done"]:
            continue
        silent, at = 0, last
        for a, b in unheard:
            if b <= at or a >= c["begin"]:
                continue
            silent += max(0, a - at)
            at = max(at, min(b, c["begin"]))
        silent += max(0, c["begin"] - at)
        return c if silent <= HEARD_MS else None      # the first crash after its last word, or none
    return None


def held_job(events, tid, t):
    """The job a turtle held at t, by the server's lines: events [(t, kind, job, node)], kind given/back/done/failed."""
    job = None
    for at, kind, j, node in events:
        if at > t:
            break
        if kind == "given":
            if node == tid:
                job = j
            elif j == job:
                job = None
        elif j == job:
            job = None
    return job


def job_after(events, tid, job, t):
    """(whether another turtle finished it, words) for a job its holder dropped at t."""
    holder, last = tid, None
    for at, kind, j, node in events:
        if j != job or at <= t:
            continue
        if kind == "given":
            holder = node
        last = kind
        if kind == "done":
            return True, "finished"
        if kind == "failed":
            return False, "failed"
    if last == "given" and holder != tid:
        return False, "given to %s, not finished by the end" % holder
    return False, "with nobody at the end" if last else "never taken from it"


def judge(tls, gone, crashes, deaf, events, end, scan):
    """The losses of a run. tls: the judged turtles' timelines; gone: the ids found gone or stuck to the end; scan: scan_world's
    result, or None (no saved world). Returns the report's "losses"."""
    out = {"verdict": "TRUNCATED", "why": None, "deleted": [], "deleted_elsewhere": [], "copied": [], "asleep": [], "control": 0,
           "control_found": 0, "chunks": 0, "unread": 0, "crashes": [c["id"] for c in crashes]}
    if scan is None:
        out["why"] = "no saved world in the run folder"
        return out
    found = scan["found"]
    out["chunks"], out["unread"] = scan["chunks"], scan["unread"]
    living = [t for t in tls if (heard_at(tls[t]) or -1) >= end - LIVING_MS]
    out["control"] = len(living)
    out["control_found"] = sum(1 for t in living if number(t) in found)
    if not out["control_found"]:
        out["why"] = "the control failed: none of the %d turtle(s) heard in the last %d min was found" % (len(living), LIVING_MS // MIN)
        return out
    for tid in sorted(tls, key=lambda t: (number(t) or 0, t)):
        n = number(tid)
        places = found.get(n) or []
        if len(places) > 1:
            out["copied"].append({"id": tid, "chunks": places})
        c = crash_that_silenced(tls[tid], crashes, deaf)
        last = heard_at(tls[tid])
        if places and not (c and tid in gone):
            continue
        # up to the crash's end: the restarted server names who held what ("Restored job"). A log that lost those lines still says
        # whom it took the job from.
        job = held_job(events, tid, c["done"] if c else (last if last is not None else end)) or next(
            (j for at, kind, j, node in events if kind == "back" and node == tid and at > (c["begin"] if c else (last or 0))), None)
        ok, how = job_after(events, tid, job, c["begin"] if c else (last or 0)) if job else (True, "held no job")
        rec = {"id": tid, "crash": c and c["id"], "cut": c and c["begin"], "heard": last, "role": tls[tid].get("role"), "job": job,
               "job_ok": ok, "job_how": how}
        out["asleep" if places else "deleted" if c else "deleted_elsewhere"].append(rec)
    out["verdict"] = "FAIL" if out["deleted_elsewhere"] or len(out["deleted"]) > DELETED_MAX else "PASS"
    return out
