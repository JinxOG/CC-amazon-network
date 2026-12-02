"""Shakeout Task 7: the report (sandbox/t2/shakeout/report.py). Timelines, fault windows and run folders are all built here; nothing
touches a real run.

    python -I sandbox/tests/test_shakeout_report.py
"""
import calendar
import json
import os
import random
import shutil
import struct
import sys
import tempfile
import time
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "t2"))
from shakeout import losses, report  # noqa: E402

MIN = 60000
HOUR = 60 * MIN
DOCK = (157, 67, -2806)
OFF = (190, 67, -2800)          # off the dock, inside the base box (world.BASE_AREAS)
T0 = calendar.timegm((2026, 11, 10, 0, 0, 0)) * 1000


def timeline(points, tid="node_5", end=None, dock=DOCK, heard=None):
    """points: [(t_ms, pos, phase)]; a sample every point, each a heartbeat."""
    samples = [{"t": t, "pos": list(p), "phase": ph, "on_dock": tuple(p) == dock, "seen": t, "needs_hands": None}
               for t, p, ph in points]
    return {"id": tid, "samples": samples, "end": end if end is not None else points[-1][0], "heard": heard or [],
            "heard_complete": True, "gaps": []}


def sitting(t_from, t_to, pos=OFF, every=MIN, phase="IN_PROGRESS/TRAVELLING"):
    return [(t, pos, phase) for t in range(t_from, t_to + 1, every)]


def window(fid, fault, begin, end, targets=None):
    return {"id": fid, "fault": fault, "begin": begin, "end": end, "targets": targets}


class StuckVsActiveFault(unittest.TestCase):
    def test_stuck_vs_active_fault(self):
        fault = [window("f001", "radio_loss", 0, 20 * MIN)]
        # off the dock, no progress, for 15 minutes INSIDE the window, then home
        inside = timeline(sitting(0, 15 * MIN) + [(16 * MIN, DOCK, "IDLE/")])
        self.assertEqual(report.classify(inside, fault), "ok")
        # the control: the same 15 minutes with no fault active IS stuck (the check can fail)
        self.assertEqual(report.classify(inside, []), "stuck_recovered")
        # 15 minutes still AFTER the window has closed: stuck
        after = timeline(sitting(20 * MIN, 35 * MIN) + [(36 * MIN, DOCK, "IDLE/")])
        self.assertEqual(report.classify(after, fault), "stuck_recovered")
        # one sitting through the window and 15 minutes past it: the clock starts when the window closes
        a = report.analyse(timeline(sitting(0, 35 * MIN) + [(36 * MIN, DOCK, "IDLE/")]), fault)
        self.assertEqual(len(a["episodes"]), 1)
        self.assertEqual(a["episodes"][0]["onset"], 30 * MIN)
        # a schedule entry (planned window: t_ms .. t_ms + dur_ms + quiet_ms) is taken as well as a measured window
        entries = [{"id": "f001", "t_ms": 0, "fault": "radio_loss", "args": {"dur_ms": 20 * MIN}, "quiet_ms": 0}]
        self.assertEqual(report.classify(inside, entries), "ok")
        # stuck at the end of the run (no progress ever again): decommissioned
        self.assertEqual(report.classify(timeline(sitting(20 * MIN, 50 * MIN)), fault), "decommissioned")

    def test_a_fault_aimed_at_another_turtle_excuses_nothing(self):
        other = [window("f002", "low_fuel", 0, 20 * MIN, targets={"node_9"})]
        t = timeline(sitting(0, 15 * MIN) + [(16 * MIN, DOCK, "IDLE/")])
        self.assertEqual(report.classify(t, other), "stuck_recovered")
        mine = [window("f002", "chunk_unload", 0, 20 * MIN, targets={"node_5"})]
        self.assertEqual(report.classify(t, mine), "ok")

    def test_gone_outside_a_fault_is_decommissioned(self):
        t = timeline([(0, OFF, "x")], end=40 * MIN)
        t["samples"][0]["seen"] = 0
        self.assertEqual(report.analyse(t, [])["gone"]["silent_ms"], 40 * MIN)
        self.assertEqual(report.classify(t, []), "decommissioned")
        # the same silence inside a bridge-down window (and 9 minutes after it) is not gone
        self.assertEqual(report.analyse(t, [window("f1", "bridge_down", 0, 31 * MIN)])["gone"]["silent_ms"], 9 * MIN)
        self.assertEqual(report.classify(t, [window("f1", "bridge_down", 0, 31 * MIN)]), "ok")


class TwoFaultsOneCount(unittest.TestCase):
    def test_two_faults_one_count(self):
        hits = [window("f010", "turtle_reboot", 0, 0, targets={"node_5"}),
                window("f011", "low_fuel", 4 * MIN, 4 * MIN, targets={"node_5"}),
                window("f012", "put_back_turned", 5 * MIN, 5 * MIN, targets={"node_9"})]   # someone else's
        t = timeline(sitting(0, 30 * MIN) + [(31 * MIN, DOCK, "IDLE/")])
        a = report.analyse(t, hits)
        self.assertEqual(a["verdict"], "stuck_recovered")
        self.assertEqual(len(a["episodes"]), 1, "two faults in one window are ONE finding")
        ep = a["episodes"][0]
        self.assertEqual(ep["faults"], ["f010", "f011"])
        self.assertEqual(ep["recovery_from"], 4 * MIN, "recovery is measured from the LAST fault that touched it")
        self.assertEqual(ep["recovery_ms"], 27 * MIN)
        # and the report's findings list carries it once
        found = report.findings({"node_5": t}, hits, 31 * MIN)
        self.assertEqual([f["id"] for f in found["turtles"]], ["node_5"])
        self.assertEqual(found["counts"]["stuck_recovered"], 1)


class FixRound1(unittest.TestCase):
    def test_a_fault_mid_episode_does_not_shorten_recovery(self):
        # stuck from 0 to 120 min; an unrelated fleet-wide radio_loss fires at 100: recovery is 121 min, not 21
        t = timeline(sitting(0, 120 * MIN) + [(121 * MIN, DOCK, "IDLE/")])
        a = report.analyse(t, [window("f009", "radio_loss", 100 * MIN, 105 * MIN)])
        self.assertEqual(len(a["episodes"]), 1)
        ep = a["episodes"][0]
        self.assertEqual(ep["recovery_from"], 0)
        self.assertEqual(ep["recovery_ms"], 121 * MIN)
        self.assertEqual(ep["faults"], [])
        self.assertEqual(ep["later_faults"], ["f009"])

    def test_window_end_is_start_plus_quiet_not_end_plus_quiet(self):
        e = {"id": "f001", "t_ms": 0, "fault": "server_crash", "args": {"down_ms": 5 * MIN}, "quiet_ms": 8 * MIN}
        lines = [{"wall_ms": 1000, "id": "f001", "fault": "server_crash", "phase": "start"},
                 {"wall_ms": 2000, "id": "f001", "fault": "server_crash", "phase": "begin", "detail": {}},
                 {"wall_ms": 5 * MIN + 2000, "id": "f001", "fault": "server_crash", "phase": "end"}]
        w = report.windows_from([e], lines, 60 * MIN)[0]
        self.assertEqual((w["begin"], w["end"]), (1000, 1000 + 8 * MIN))
        late = lines[:2] + [dict(lines[2], wall_ms=20 * MIN)]          # an end that came late is the end
        self.assertEqual(report.windows_from([e], late, 60 * MIN)[0]["end"], 20 * MIN)
        self.assertEqual(report.windows_from([e])[0]["end"], 8 * MIN, "planned: t_ms + max(dur, quiet_ms)")

    def test_a_self_ending_fault_closes_at_its_duration_not_at_the_run_end(self):
        # shakeout-side-a: radio_loss logs start and begin, never end (the control mod ends it by itself); its window ran to the
        # run's end, and from minute 40 of 180 nothing any turtle did was judged
        e = {"id": "s002", "t_ms": 40 * MIN, "fault": "radio_loss", "args": {"dur_ms": 4 * MIN, "rate": 0.5}, "quiet_ms": 0}
        lines = [{"wall_ms": 40 * MIN, "id": "s002", "fault": "radio_loss", "phase": "start"},
                 {"wall_ms": 40 * MIN + 500, "id": "s002", "fault": "radio_loss", "phase": "begin", "detail": {}}]
        w = report.windows_from([e], lines, 180 * MIN)[0]
        self.assertEqual((w["begin"], w["end"]), (40 * MIN, 44 * MIN))
        # a fault with an end verb that never logged its end still holds its window to the run's end (it may be still on)
        g = {"id": "s003", "t_ms": 0, "fault": "gps_down", "args": {"dur_ms": 4 * MIN, "count": 1, "pick": 0}, "quiet_ms": 0}
        gl = [dict(l, id="s003", fault="gps_down", wall_ms=l["wall_ms"] - 40 * MIN) for l in lines]
        self.assertEqual(report.windows_from([g], gl, 180 * MIN)[0]["end"], 180 * MIN)

    def test_self_ending_is_exactly_the_faults_with_a_duration_and_no_end_verb(self):
        from shakeout import schedule
        rng = schedule._Rng(1)
        want = {f for f, fa in schedule.APPLY.items() if fa.end is None and f not in ("restart_burst5",)
                and int((schedule._args(f, rng) or {}).get("dur_ms") or 0) > 0}
        self.assertEqual(set(report.SELF_ENDING), want)

    def test_a_turtle_stuck_after_a_radio_burst_is_still_judged(self):
        t = timeline(sitting(60 * MIN, 180 * MIN))
        e = {"id": "s002", "t_ms": 40 * MIN, "fault": "radio_loss", "args": {"dur_ms": 4 * MIN, "rate": 0.5}, "quiet_ms": 0}
        lines = [{"wall_ms": 40 * MIN, "id": "s002", "fault": "radio_loss", "phase": "start"},
                 {"wall_ms": 40 * MIN, "id": "s002", "fault": "radio_loss", "phase": "begin", "detail": {}}]
        a = report.analyse(t, report.windows_from([e], lines, 180 * MIN), end_ms=180 * MIN)
        self.assertEqual(a["verdict"], "decommissioned", a["reasons"])

    def test_a_hovering_loader_is_listed_not_judged(self):
        tls = {"loader_224": dict(timeline(sitting(0, 120 * MIN, pos=(552, 185, -2359)), tid="loader_224"), role="LOADER"),
               "node_5": timeline(sitting(0, 120 * MIN))}
        fd = report.findings(tls, [], 120 * MIN)
        self.assertEqual(sorted(fd["all"]), ["node_5"])
        self.assertEqual(fd["loaders"], ["loader_224"])
        self.assertEqual(fd["all"]["node_5"]["verdict"], "decommissioned", "the same stillness in a turtle is still judged")

    def test_excused_share_of_a_day_stays_under_37_percent(self):
        from shakeout import schedule
        for seed in (1, 2, 3):
            w = report.windows_from(schedule.make_schedule(seed, 24, schedule.DEFAULT_RATES))
            fleet = report._merge([(x["begin"], x["end"]) for x in w if x["targets"] is None])
            share = report._covered(0, 24 * HOUR, fleet) / float(24 * HOUR)
            self.assertLessEqual(share, 0.37, (seed, share))
            self.assertGreater(share, 0.2, (seed, share))      # the windows are there at all

    def test_needs_hands_quotes_the_raise_and_lost_line_says_unknown(self):
        hands = lambda t: {"node_8": {"x": 171, "y": 67, "z": -2810, "status": "IDLE", "phase": "DOCKED", "dockX": 171,  # noqa: E731
                                      "dockZ": -2810, "lastSeen": T0 + t - 1000, "online": True, "role": "MINER",
                                      "needsHands": "stuck_no_fix: facing unknown" if t >= 30 * MIN else None}}
        extra = [(30 * MIN, "server", "ERROR", "NEEDS HANDS: node_8 — stuck_no_fix: facing unknown at 171,67,-2810. It carries on")]
        extra += [(m * MIN, "node_8", "INFO", "[node_8][INFO] loop baseline: healthy") for m in range(35, 120, 7)]
        run = make_run(hours=2, extra_lines=extra, turtles_at=hands)
        try:
            rep = report.build_report(run)
            a = next(x for x in rep["turtles"] if x["id"] == "node_8")
            self.assertEqual(a["verdict"], "decommissioned")
            self.assertTrue(any("NEEDS HANDS: node_8" in q for q in a["quotes"]), a["quotes"])
            with open(report.write_report(run), encoding="utf8") as f:
                md = f.read()
            lost = next(l for l in md.splitlines() if l.startswith("- No turtle lost"))
            self.assertIn("1 decommissioned with findability unknown", lost)
            self.assertIn("TRUNCATED", lost)
        finally:
            shutil.rmtree(run, ignore_errors=True)
        run = make_run(hours=2, extra_lines=extra, turtles_at=hands, final={"node_8": {"present": True}})
        try:
            with open(report.write_report(run), encoding="utf8") as f:
                lost = next(l for l in f.read().splitlines() if l.startswith("- No turtle lost"))
            self.assertNotIn("TRUNCATED", lost)
        finally:
            shutil.rmtree(run, ignore_errors=True)

    def test_reason_lines_come_first_within_the_cap(self):
        # final review: three stuck episodes (two context lines each) used to fill the five quotes before the NEEDS HANDS line
        def line(t, src, level, msg):
            return {"rt": t, "src": src, "level": level, "msg": msg, "raw": "%d %s %s %s" % (t, src, level, msg)}
        ls = []
        for k in range(3):
            base = (10 + 30 * k) * MIN
            ls += [line(base - MIN, "node_8", "WARN", "episode %d warn a" % k), line(base, "node_8", "WARN", "episode %d warn b" % k)]
        ls.append(line(100 * MIN, "server", "ERROR", "NEEDS HANDS: node_8 stuck_no_fix: facing unknown"))
        ls.append(line(110 * MIN, "node_8", "INFO", "last own line before silence"))
        a = {"id": "node_8", "episodes": [{"since": (10 + 30 * k) * MIN, "until": (12 + 30 * k) * MIN} for k in range(3)],
             "needs_hands_raised": 100 * MIN, "needs_hands": "stuck_no_fix", "silences": [],
             "gone": {"silent_ms": 3 * HOUR, "since": 110 * MIN}}
        q = report._why_quotes({"node_8": ls}, a, 4 * HOUR)
        self.assertEqual(len(q), 5)
        self.assertTrue(any("NEEDS HANDS: node_8" in x for x in q), q)
        self.assertTrue(any("last own line before silence" in x for x in q), q)
        self.assertIn("NEEDS HANDS", q[0], "the reason's own line is first")

    def test_missing_faults_file_is_truncated_not_zero(self):
        e = {"id": "f001", "t_ms": 0, "fault": "radio_loss", "args": {"dur_ms": MIN}, "quiet_ms": 0}
        run = make_run(hours=1, faults_file=False, entries=[e])
        try:
            rep = report.build_report(run)
            self.assertEqual(rep["faults"]["radio_loss"]["planned"], 1)
            self.assertEqual(rep["faults"]["radio_loss"]["begin"], report.TRUNCATED)
            with open(report.write_report(run), encoding="utf8") as f:
                row = next(l for l in f.read().splitlines() if l.startswith("| radio_loss |"))
            self.assertIn("TRUNCATED", row)
            self.assertTrue(all(h["faults_fired"] == report.TRUNCATED for h in rep["hours"]))
        finally:
            shutil.rmtree(run, ignore_errors=True)

    def test_not_recovered_counts_turtles_once_and_failed_job_needs_home_and_work(self):
        def ts(t):
            return {
                # node_9: failed at 20, home from 25, a new job at 40 -> home and back to work
                "node_9": {"x": 185, "y": 67, "z": -2806, "status": "IDLE", "dockX": 185, "dockZ": -2806, "lastSeen": T0 + t,
                           "online": True} if t >= 25 * MIN else
                          {"x": 100 + t // MIN, "y": 67, "z": -2700, "status": "BUSY", "dockX": 185, "dockZ": -2806,
                           "lastSeen": T0 + t, "online": True},
                # node_10: failed at 20, wanders (never stuck), never home
                "node_10": {"x": 300 + t // MIN, "y": 70, "z": -2600, "status": "BUSY", "dockX": 199, "dockZ": -2806,
                            "lastSeen": T0 + t, "online": True},
                # node_12: failed at 20, home from 25, never given work, and no MINER job went to anyone: available, not a miss
                "node_12": {"x": 227, "y": 67, "z": -2806, "status": "IDLE", "dockX": 227, "dockZ": -2806, "lastSeen": T0 + t,
                            "online": True, "role": "MINER"} if t >= 25 * MIN else
                           {"x": 400 + t // MIN, "y": 67, "z": -2700, "status": "BUSY", "dockX": 227, "dockZ": -2806,
                            "lastSeen": T0 + t, "online": True, "role": "MINER"},
                # node_13: failed at 20, home from 25, then 3 DELIVER jobs go to node_14, home only since 50: passed over
                "node_13": {"x": 241, "y": 67, "z": -2806, "status": "IDLE", "dockX": 241, "dockZ": -2806, "lastSeen": T0 + t,
                            "online": True, "role": "DELIVERY", "blockReason": "sector_setup_failed",
                            "blockedUntil": T0 + 3 * HOUR} if t >= 25 * MIN else
                           {"x": 500 + t // MIN, "y": 67, "z": -2700, "status": "BUSY", "dockX": 241, "dockZ": -2806,
                            "lastSeen": T0 + t, "online": True, "role": "DELIVERY"},
                # node_16: failed at 20, home from 25, back out on a re-send after a reboot (payload-g's node_215): back to work
                "node_16": {"x": 269, "y": 67, "z": -2806, "status": "IDLE", "dockX": 269, "dockZ": -2806, "lastSeen": T0 + t,
                            "online": True, "role": "DELIVERY"} if t >= 25 * MIN else
                           {"x": 600 + t // MIN, "y": 67, "z": -2700, "status": "BUSY", "dockX": 269, "dockZ": -2806,
                            "lastSeen": T0 + t, "online": True, "role": "DELIVERY"},
                "node_14": {"x": 255, "y": 67, "z": -2806, "status": "IDLE", "dockX": 255, "dockZ": -2806, "lastSeen": T0 + t,
                            "online": True, "role": "DELIVERY", "dockedSinceJob": True} if t >= 50 * MIN else
                           {"x": 255, "y": 67, "z": -2700 - t // MIN, "status": "BUSY", "dockX": 255, "dockZ": -2806,
                            "lastSeen": T0 + t, "online": True, "role": "DELIVERY"},
                # node_11: stuck, silent AND needs hands at the end: one turtle, counted once
                "node_11": {"x": 900, "y": 20, "z": -2900, "status": "ERROR", "dockX": 213, "dockZ": -2806, "lastSeen": T0,
                            "online": False, "needsHands": "stuck_no_fix"},
            }
        extra = [(10 * MIN, "server", "INFO", "Dispatched job_0101 [DELIVER] -> node_9"),
                 (10 * MIN, "server", "INFO", "Dispatched job_0103 [DELIVER] -> node_10"),
                 (20 * MIN, "server", "WARN", "Job permanently failed: job_0101 (departure_failed)"),
                 (20 * MIN, "server", "WARN", "Job permanently failed: job_0103 (departure_failed)"),
                 (11 * MIN, "server", "INFO", "Dispatched job_0104 [DELIVER] -> node_12"),
                 (20 * MIN, "server", "WARN", "Job permanently failed: job_0104 (departure_failed)"),
                 (40 * MIN, "server", "INFO", "Job job_0102 accepted by node_9"),
                 (12 * MIN, "server", "INFO", "Dispatched job_0105 [DELIVER] -> node_13"),
                 (20 * MIN, "server", "WARN", "Job permanently failed: job_0105 (departure_failed)"),
                 (13 * MIN, "server", "INFO", "Dispatched job_0109 [DELIVER] -> node_16"),
                 (20 * MIN, "server", "WARN", "Job job_0109 retry 1/3: warehouse_chest_timeout"),
                 (45 * MIN, "server", "WARN", "Re-send of job_0110 to node_16 held for its first heartbeat"),
                 (56 * MIN, "server", "INFO", "Dispatched job_0106 [DELIVER] -> node_14  support job_0206 -> node_99"),
                 (61 * MIN, "server", "INFO", "Dispatched job_0107 [DELIVER] -> node_14  support job_0207 -> node_99"),
                 (66 * MIN, "server", "INFO", "Dispatched job_0108 [DELIVER] -> node_14  support job_0208 -> node_99")]
        run = make_run(hours=2, extra_lines=extra, turtles_at=ts)
        try:
            rep = report.build_report(run)
            self.assertEqual(rep["failed_job"]["node_9"]["how"], "home and back to work")
            self.assertEqual(rep["failed_job"]["node_10"]["how"], "never home")
            self.assertEqual(rep["failed_job"]["node_12"]["how"], "home and available (passed over 0 times)")
            self.assertEqual(rep["failed_job"]["node_13"]["how"], "home, but passed over 3 time(s) for turtles home less long")
            # the getIdle filter it last showed (W3, 2026-11-24), so a passed-over turtle says why
            self.assertEqual(rep["failed_job"]["node_13"]["filters"], ["blocked: sector_setup_failed", "not dockedSinceJob"])
            with open(report.write_report(run), encoding="utf8") as f:
                self.assertIn("blocked: sector_setup_failed, not dockedSinceJob", f.read())
            self.assertEqual(rep["failed_job"]["node_16"]["how"], "home and back to work")
            self.assertEqual(rep["not_recovered"], ["node_11"])
            with open(report.write_report(run), encoding="utf8") as f:
                md = f.read()
            self.assertIn("**1 turtle(s) not recovered**", md)
            self.assertIn("**0 jam(s) never cleared**", md)
            self.assertIn("**2 of 5** judged did NOT", md)
            self.assertIn("Evidence: 0 remove_item fault window(s)", md)
        finally:
            shutil.rmtree(run, ignore_errors=True)


class GrowthFailsFlatPasses(unittest.TestCase):
    def series(self, f, hours=24, every=10 * MIN, seed=7):
        rng = random.Random(seed)
        return [(t, f(t, rng)) for t in range(0, hours * HOUR, every)]

    def test_growth_fails_flat_passes(self):
        grow = self.series(lambda t, r: 200000 + 8000 * t / HOUR + r.uniform(-3000, 3000))
        flat = self.series(lambda t, r: 300000 + r.uniform(-5000, 5000))
        g = report.judge_drift(grow, 24 * HOUR, "disk_used")
        f = report.judge_drift(flat, 24 * HOUR, "disk_used")
        self.assertEqual(g["verdict"], "FAIL", g)
        self.assertEqual(f["verdict"], "PASS", f)
        self.assertEqual(g["evidence"], len(grow))
        # a run too short for a first and a last 6 hours cannot be judged: TRUNCATED, never PASS
        short = self.series(lambda t, r: 300000, hours=3)
        self.assertEqual(report.judge_drift(short, 3 * HOUR, "disk_used")["verdict"], "TRUNCATED")
        self.assertEqual(report.judge_drift([], 24 * HOUR, "disk_used")["verdict"], "TRUNCATED")

    def test_disk_growth_in_a_run_folder_fails(self):
        run = make_run(hours=24, disk=lambda t: 200000 + 8000 * t / HOUR)
        try:
            rep = report.build_report(run)
            self.assertEqual(rep["drift"]["disk_used"]["verdict"], "FAIL", rep["drift"]["disk_used"])
            self.assertEqual(rep["drift"]["lua_memory"]["verdict"], "TRUNCATED")
        finally:
            shutil.rmtree(run, ignore_errors=True)
        run = make_run(hours=24, disk=lambda t: 300000 + (t // MIN) % 7 * 900)
        try:
            self.assertEqual(report.build_report(run)["drift"]["disk_used"]["verdict"], "PASS")
        finally:
            shutil.rmtree(run, ignore_errors=True)


class BridgeGapIsTruncated(unittest.TestCase):
    def test_bridge_gap_is_truncated(self):
        run = make_run(hours=4, missing_hours={2}, jobs_in_hours={0: 3, 3: 2})
        try:
            rep = report.build_report(run)
            hours = {h["hour"]: h for h in rep["hours"]}
            self.assertEqual(hours[2]["jobs_done"], report.TRUNCATED)
            self.assertEqual(hours[2]["log_lines"], 0)
            self.assertEqual(hours[0]["jobs_done"], 3)
            self.assertEqual(hours[1]["jobs_done"], 0, "an hour WITH log lines and no jobs is a real zero")
            self.assertEqual(hours[3]["jobs_done"], 2)
            self.assertTrue(any(g["from"] <= 2 * HOUR and g["to"] >= 3 * HOUR - 2 * MIN for g in rep["log_gaps"]), rep["log_gaps"])
            path = report.write_report(run)
            with open(path, encoding="utf8") as f:
                md = f.read()
            head = [c.strip() for c in next(l for l in md.splitlines() if l.startswith("| hour |")).split("|")]
            row = [c.strip() for c in next(l for l in md.splitlines() if l.startswith("| 2 |")).split("|")]
            for col in ("jobs done", "stuck onsets", "jams begun"):
                self.assertEqual(row[head.index(col)], "TRUNCATED", (col, row))
            one = [c.strip() for c in next(l for l in md.splitlines() if l.startswith("| 1 |")).split("|")]
            self.assertEqual(one[head.index("jobs done")], "0")
            self.assertIn("TRUNCATED", row[head.index("note")])
            # node_5's heartbeats jump 65 minutes across the gap; nobody saw that hour, so it is not "gone" (and the run has one
            # turtle judged, the evidence count says so)
            self.assertEqual(rep["verdicts"], {"node_5": "ok"})
        finally:
            shutil.rmtree(run, ignore_errors=True)

    def test_report_reads_files_not_the_bridge(self):
        run = make_run(hours=2)
        try:
            import urllib.request
            real = urllib.request.urlopen
            urllib.request.urlopen = lambda *a, **k: (_ for _ in ()).throw(AssertionError("the report asked the bridge"))
            try:
                rep = report.build_report(run)
            finally:
                urllib.request.urlopen = real
            self.assertGreater(rep["evidence"]["log_lines"], 0)
        finally:
            shutil.rmtree(run, ignore_errors=True)


class JamsAndSections(unittest.TestCase):
    def test_jam_needs_three_in_the_base_and_clears_below_three(self):
        tls = {}
        for i, (a, b) in enumerate([(0, 40), (2, 45), (4, 30)]):
            tls["node_%d" % i] = timeline(sitting(0, b * MIN, pos=(190 + i, 67, -2800)) + [(b * MIN + MIN, DOCK, "IDLE/")],
                                          tid="node_%d" % i)
        tls["node_far"] = timeline(sitting(0, 60 * MIN, pos=(900, 20, -2900)), tid="node_far")    # out of the base
        out = report.findings(tls, [], 60 * MIN)
        self.assertEqual(len(out["jams"]), 1, out["jams"])
        jam = out["jams"][0]
        self.assertEqual(jam["start"], 10 * MIN)
        self.assertEqual(jam["clear"], 31 * MIN)           # node_2 recovered at 31: two left
        # three more stuck in the base until the end: the jam never drops below three, so it is UNCLEARED
        for n in (3, 4, 6):
            tls["node_%d" % n] = timeline(sitting(0, 60 * MIN, pos=(200 + n, 67, -2790)), tid="node_%d" % n)
        out = report.findings(tls, [], 60 * MIN)
        self.assertEqual(len(out["jams"]), 1, out["jams"])
        self.assertIsNone(out["jams"][0]["clear"])
        self.assertEqual(out["jams"][0]["peak"], 6)

    def test_expected_hands_and_expected_issues(self):
        hit = [window("f020", "remove_item", 0, 0, targets={"node_5"})]
        t = timeline(sitting(0, 60 * MIN, pos=DOCK, phase="IDLE/"))
        for s in t["samples"][2:]:
            s["needs_hands"] = "needs_hands: loader missing"
        self.assertEqual(report.classify(t, hit), "expected_hands")
        self.assertEqual(report.classify(t, []), "decommissioned", "NEEDS HANDS never cleared, no fault to explain it")
        run = make_run(hours=2, extra_lines=[(30 * MIN, "node_7", "WARN", "[node_7][WARN] departure_failed: blocked by a turtle")],
                       stuck_node=True)
        try:
            rep = report.build_report(run, expected=[{"card": "Departure blocked", "pattern": r"departure_failed"}])
            self.assertIn("Departure blocked", rep["expected"])
            self.assertFalse(any("departure_failed" in json.dumps(c) for c in rep["cards"]))
            rep2 = report.build_report(run, expected=[])
            self.assertTrue(any("departure_failed" in json.dumps(c) for c in rep2["cards"]))
            with open(report.write_report(run), encoding="utf8") as f:
                md = f.read()
            for section in report.SECTIONS:
                self.assertIn("## " + section, md)
        finally:
            shutil.rmtree(run, ignore_errors=True)


class ServerHealthIsRecorded(unittest.TestCase):
    def test_compact_state_keeps_the_servers_health_numbers(self):
        """2026-11-18: the 160-turtle proof run could not say how many events the RS wait kept, or why dispatch was held 63 min,
        because the snapshots dropped the server's own health fields."""
        st = {"turtles": {}, "jobs": [], "updatedAt": 5000000, "serverTime": 5000500, "pushBuildMs": 326, "pushSliceWorstMs": 4,
              "pushSlices": 170, "rsKeptEvents": 109, "rsPollMs": 65, "rsPollWorstMs": 260,
              "gps": {"ok": False, "reason": "no fix", "since": 4990000}}
        out = report.compact_state(st)
        self.assertEqual(out["server"], {"pushBuildMs": 326, "pushSliceWorstMs": 4, "pushSlices": 170, "rsKeptEvents": 109,
                                         "rsPollMs": 65, "rsPollWorstMs": 260,
                                         "gps": {"ok": False, "reason": "no fix", "since": 4990000}})
        self.assertNotIn("server", report.compact_state({"turtles": {}, "jobs": []}), "an older server has none: nothing invented")


class TimerClearedIsAFailure(unittest.TestCase):
    """The user, 2026-11-17: a jam that only a last-line timer clears is a FAILURE, not a recovery. The lines below are the
    exact wording each timer logs (turtle_base.lua, atc.lua at 9c81a76; side-e's own lines for the first three)."""

    LINES = [
        (10 * MIN, "node_212", "WARN", "[node_212][WARN] Support node_218 never staged in 600s -- not going out without it; "
                                        "told it to stand down"),
        (11 * MIN, "node_218", "WARN", "[node_218][WARN] Gave up after 120s blocked by a turtle moving down at 226,61,-2781"),
        (12 * MIN, "node_218", "WARN", "[node_218][WARN] Cannot dig and the way home is shut (no holding slot of mine in 120 s) "
                                        "-- retracing the 198 step(s) I came by"),
        (16 * MIN, "node_218", "WARN", "[node_218][WARN] Return home failed at 226,61,-2781: no holding slot of mine in 120 s; "
                                        "retracing stopped at 226,61,-2781"),     # the same wait reported again: not a second one
        (13 * MIN, "node_216", "WARN", "[node_216][WARN] Delivery node_214 still in the hole cell after 600s -- not stepping "
                                        "into it; home, the job goes back"),
        (14 * MIN, "atc", "-", "[ATC] node_34 silent 183s: booking dropped, including W1 J1 it had entered"),
        (20 * MIN, "node_34", "INFO", "[node_34][INFO] loop baseline: healthy"),     # node_34 was alive: the sweep moved traffic
        (15 * MIN, "atc", "-", "[ATC] node_99 silent 400s: booking dropped"),        # node_99 never heard again: really dead
    ]

    def test_each_timer_is_counted_and_fails_the_bar(self):
        run = make_run(hours=1, extra_lines=self.LINES)
        try:
            rep = report.build_report(run)
            kinds = sorted(c["kind"] for c in rep["timer_clears"])
            self.assertEqual(kinds, ["atc_sweep_live", "blocked_give_up", "no_holding_slot", "stage_wait_delivery",
                                     "stage_wait_support"], rep["timer_clears"])
            self.assertEqual(rep["timer_evidence"]["dead_sweeps"], 1, "a sweep of a turtle never heard again is not traffic")
            with open(report.write_report(run), encoding="utf8") as f:
                md = f.read()
            self.assertIn("**5 wait(s) cleared only by a timer**", md)
            self.assertTrue(any(c["title"].startswith("Timer-cleared") for c in rep["cards"]), [c["title"] for c in rep["cards"]])
        finally:
            shutil.rmtree(run, ignore_errors=True)

    # The partner-silence nets (turtle_base.lua SUPPORT_SILENT_S, support_turtle.lua PARTNER_SILENT_S at 7fa8982). Like the ATC
    # sweep: a partner heard again after the net fired was alive, so the clock ended a live wait (a FAILURE); one never heard
    # again was really gone, counted apart. A line that names no partner cannot be judged, so it counts (a check must be able to fail).
    PARTNER_LINES = [
        (10 * MIN, "node_221", "WARN", "[node_221][WARN] Support node_234 silent 300s at the edge of chunk 10,-172 -- taken for gone"),
        (12 * MIN, "node_234", "INFO", "[node_234][INFO] loop baseline: healthy"),     # alive after all: a live wait the clock ended
        (13 * MIN, "node_222", "WARN", "[node_222][WARN] Support node_299 silent 300s at the edge of chunk 10,-173 -- taken for gone"),
        (14 * MIN, "node_235", "-", "Partner node_209 silent 301s -- taken for gone. Returning to dock."),   # node_209 heard later
        (15 * MIN, "node_209", "INFO", "[node_209][INFO] loop baseline: healthy"),
        (16 * MIN, "node_237", "-", "Partner silent 305s -- taken for gone. Returning to dock."),            # names nobody: counts
    ]

    def test_partner_silence_counts_only_for_a_partner_alive_after_it(self):
        run = make_run(hours=1, extra_lines=self.PARTNER_LINES)
        try:
            rep = report.build_report(run)
            got = sorted((c["kind"], c["node"]) for c in rep["timer_clears"])
            self.assertEqual(got, [("partner_silent", "node_209"), ("partner_silent", "node_237"),
                                   ("support_silent", "node_234")], rep["timer_clears"])
            self.assertEqual(rep["timer_evidence"]["dead_partners"], 1, "node_299 was never heard again: really gone")
        finally:
            shutil.rmtree(run, ignore_errors=True)

    # atc_wait (turtle_base.lua at 28e2a29): a turtle the ATC would not let measure its facing for a minute. Hands do not help, so it is
    # not NEEDS HANDS; one never followed by that turtle's own "Position and facing measured" is a jam the ATC held: a FAILURE.
    ATC_WAIT_LINES = [
        (10 * MIN, "node_441", "WARN", "[node_441][WARN] atc_wait: facing unknown at 197,67,-2797 (waiting for the ATC to grant the "
                                        "cells around it: busy at N4)"),
        (11 * MIN, "node_441", "WARN", "[node_441][WARN] atc_wait: facing unknown at 197,67,-2797 (waiting for the ATC to grant the "
                                        "cells around it: busy at N4)"),     # the same wait repeating: one wait
        (12 * MIN, "node_441", "INFO", "[node_441][INFO] Position and facing measured after 14 retries: 197,67,-2797 -- boot: "
                                        "choosing a route home can go ahead"),
        (13 * MIN, "node_443", "WARN", "[node_443][WARN] atc_wait: facing unknown at 197,67,-2793 (waiting for the ATC to grant the "
                                        "cells around it: no answer from the ATC)"),     # never measured: still held at the end
    ]

    def test_an_atc_wait_never_cleared_fails_the_bar(self):
        run = make_run(hours=1, extra_lines=self.ATC_WAIT_LINES)
        try:
            rep = report.build_report(run)
            got = [(w["node"], w["cleared"] is None) for w in rep["atc_waits"]]
            self.assertEqual(got, [("node_441", False), ("node_443", True)], rep["atc_waits"])
            with open(report.write_report(run), encoding="utf8") as f:
                md = f.read()
            self.assertIn("**1 ATC wait(s) never cleared**", md)
            self.assertTrue(any(c["title"].startswith("ATC wait never cleared") for c in rep["cards"]),
                            [c["title"] for c in rep["cards"]])
        finally:
            shutil.rmtree(run, ignore_errors=True)

    # More last-line timers, found by reading the code at 28e2a29 (payload-g's own lines): the support's HOLE_READY wait, and a
    # delivery job failed by a timeout. A job's failure is logged by the turtle AND by the server's retry line, and either can be
    # lost (logs ship every 15 s), so one job's timeout within 10 min counts once whichever line arrived.
    MORE_LINES = [
        (10 * MIN, "node_225", "-", "No HOLE_READY signal after 180s — delivery partner timed out. Returning to dock."),
        (20 * MIN, "node_208", "WARN", "[node_208][WARN] Job job_0251 failed (warehouse_chest_timeout) at 184,67,-2758 -- bringing "
                                        "support node_226 home first, then reporting it"),
        (21 * MIN, "server", "WARN", "Job job_0251 retry 1/3: warehouse_chest_timeout"),     # the same failure: once
        (22 * MIN, "server", "WARN", "Job job_0250 retry 1/3: warehouse_chest_timeout"),     # its turtle line was lost: still counts
        (23 * MIN, "server", "WARN", "Job job_0260 retry 1/3: batch_phase_timeout"),
        (24 * MIN, "server", "WARN", "Job job_0261 retry 1/3: blocked"),                     # not a timer: not counted
    ]

    def test_a_warehouse_timeout_abort_is_timer_cleared(self):
        lines = [(10 * MIN, "warehouse", "-", "[WH] Abort [job_0300]: arrival timeout (>600s)"),
                 (11 * MIN, "warehouse", "-", "[WH] Abort [job_0301]: CHESTS_PLACED timeout"),
                 (12 * MIN, "warehouse", "-", "[WH] Abort [job_0302]: BATCH_DONE timeout"),
                 (13 * MIN, "warehouse", "-", "[WH] Abort [job_0303]: server abort")]       # not a timer
        run = make_run(hours=1, extra_lines=lines)
        try:
            got = sorted(c["kind"] for c in report.build_report(run)["timer_clears"])
            self.assertEqual(got, ["wh_timeout"] * 3)
        finally:
            shutil.rmtree(run, ignore_errors=True)

    def test_hole_ready_and_job_timeouts_are_timer_cleared(self):
        run = make_run(hours=1, extra_lines=self.MORE_LINES)
        try:
            rep = report.build_report(run)
            got = sorted(c["kind"] for c in rep["timer_clears"])
            self.assertEqual(got, ["hole_ready_timeout", "job_timeout", "job_timeout", "job_timeout"], rep["timer_clears"])
        finally:
            shutil.rmtree(run, ignore_errors=True)

    # A stale hold (payload-d's N4=node_441, SPEC-OWNER's ruling 2026-11-24): the ATC's minute summary still names a turtle that
    # /state shows IDLE on its own dock. A dock is in no section, so that hold is held by nobody. Two snapshots running is a FAILURE.
    @staticmethod
    def _summary(t, holds):
        return (t, "atc", "-", "[ATC] %d section(s) held, %d booking(s): %s" % (len(holds), len(holds), " ".join(holds)))

    def test_a_hold_by_a_turtle_idle_on_its_dock_is_stale(self):
        lines = [self._summary(m * MIN + 30000, ["N4=node_5", "S1=node_7"]) for m in range(9, 22)]
        run = make_run(hours=1, extra_lines=lines, stuck_node=True)     # node_5 IDLE on its dock; node_7 off its dock
        try:
            rep = report.build_report(run)
            self.assertEqual([(h["node"], h["sections"]) for h in rep["stale_holds"]], [("node_5", ["N4"])], rep["stale_holds"])
            with open(report.write_report(run), encoding="utf8") as f:
                md = f.read()
            self.assertIn("**1 stale hold(s)**", md)
        finally:
            shutil.rmtree(run, ignore_errors=True)

    def test_a_hold_seen_on_the_dock_once_is_not_stale(self):
        lines = [self._summary(m * MIN + 30000, ["N4=node_5+1"]) for m in range(9, 12)]     # spans one 5-min snapshot only
        run = make_run(hours=1, extra_lines=lines)
        try:
            self.assertEqual(report.build_report(run)["stale_holds"], [])
        finally:
            shutil.rmtree(run, ignore_errors=True)

    # The server's job timeouts on a silent turtle (W3, 2026-12-02: last lines only once the rescue holds a stranded turtle's job).
    # Judged like the ATC sweep: a turtle heard again after its job was taken was alive, so the clock took a live turtle's job.
    JOB_TIMEOUT_LINES = [
        (10 * MIN, "server", "WARN", "Absent-turtle job job_0300: node_285 not online for >5min — requeueing"),
        (12 * MIN, "node_285", "INFO", "[node_285][INFO] Registering (attempt 1)..."),     # alive: its job was taken by the clock
        (20 * MIN, "server", "WARN", "Job job_0301 back to queue (from node_215: turtle_timeout)"),
        (21 * MIN, "node_215", "INFO", "[node_215][INFO] loop baseline: healthy"),
        (30 * MIN, "server", "WARN", "Job job_0302 back to queue (from node_299: turtle_timeout)"),  # never heard again: dead
    ]

    def test_a_job_timed_out_from_a_live_turtle_is_timer_cleared(self):
        run = make_run(hours=1, extra_lines=self.JOB_TIMEOUT_LINES)
        try:
            rep = report.build_report(run)
            got = sorted((c["kind"], c["node"]) for c in rep["timer_clears"])
            self.assertEqual(got, [("absent_requeue", "node_285"), ("turtle_timeout", "node_215")], rep["timer_clears"])
            self.assertEqual(rep["timer_evidence"]["dead_partners"], 1, "node_299 was never heard again: really gone")
        finally:
            shutil.rmtree(run, ignore_errors=True)

    def test_none_is_zero_with_its_evidence(self):
        run = make_run(hours=1)
        try:
            rep = report.build_report(run)
            self.assertEqual(rep["timer_clears"], [])
            self.assertGreater(rep["timer_evidence"]["lines_scanned"], 0, "a zero must say how many lines it looked at")
            with open(report.write_report(run), encoding="utf8") as f:
                md = f.read()
            self.assertIn("**0 wait(s) cleared only by a timer**", md)
        finally:
            shutil.rmtree(run, ignore_errors=True)


CONTROL = "G:/TurtleOS-Sandbox/run/20261103-181857-w3_atc_base150-1"


class LastSeenIsTheBridgesClock(unittest.TestCase):
    """server.js stamps lastSeen with its own push time for every turtle the server lists (mergeTurtleSnapshot), so it says
    nothing about the turtle: in payload-g it read 0 s old for every turtle, frozen node_211 included. A sample counts as heard
    only while the server itself says online (its heartbeat judgment); a turtle the server has offline for over GONE_MS, with no
    line of its own, is gone."""

    def test_a_fresh_lastseen_on_an_offline_turtle_is_not_heard(self):
        def ts(t):
            return {"node_9": {"x": OFF[0], "y": OFF[1], "z": OFF[2], "status": "IDLE", "dockX": 171, "dockZ": -2806,
                               "lastSeen": T0 + t - 500, "online": False, "role": "DELIVERY"}}
        run = make_run(hours=2, turtles_at=ts)
        try:
            rep = report.build_report(run)
            v = {a["id"]: a for a in rep["turtles"]}
            self.assertIn("node_9", v, "an offline turtle silent for 2 h must not be judged ok")
            self.assertGreater(v["node_9"]["gone"]["silent_ms"] or 0, report.GONE_MS, v["node_9"]["gone"])
        finally:
            shutil.rmtree(run, ignore_errors=True)


class RestartBurstExcusesOnlyAfterItsLastRestart(unittest.TestCase):
    """A restart burst's quiet is count x one restart's quiet from its START (schedule.quiet_of): 50 min for five. Its five
    restarts finished 8 min in (T2 payload-i, f001), so 42 min were excused for nothing, and node_451, frozen in the shaft from
    the burst to the end, was judged ok. Measured: the window ends one restart's quiet after the burst's begin line, which is
    written when the last restart is done (its `time`; its wall_ms repeats the start's)."""

    def test_a_turtle_silent_after_the_burst_is_gone(self):
        def ts(t):
            return {"node_9": {"x": OFF[0], "y": OFF[1], "z": OFF[2], "status": "IDLE", "dockX": 171, "dockZ": -2806,
                               "lastSeen": T0 + t, "online": t < 15 * MIN, "role": "MINER"}}
        entries = [{"id": "f001", "fault": "restart_burst5", "t_ms": 10 * MIN, "args": {"count": 5}, "quiet_ms": 100 * MIN}]
        run = make_run(hours=2, turtles_at=ts, entries=entries)
        try:
            def at(ms):
                return time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime((T0 + ms) / 1000))
            with open(os.path.join(run, "shakeout", "faults.jsonl"), "w") as f:
                f.write(json.dumps({"wall_ms": 10 * MIN, "time": at(10 * MIN), "id": "f001", "fault": "restart_burst5",
                                    "phase": "start"}) + "\n")
                f.write(json.dumps({"wall_ms": 10 * MIN, "time": at(18 * MIN), "id": "f001", "fault": "restart_burst5",
                                    "phase": "begin", "detail": {"restarts": 5}}) + "\n")
            rep = report.build_report(run)
            w = [x for x in rep["windows"] if x["id"] == "f001"][0]
            self.assertLessEqual(abs(w["end"] - 38 * MIN), 2000, w)      # 18 min + one restart's quiet (100 / 5 = 20 min)
            self.assertNotEqual(rep["verdicts"]["node_9"], "ok", "silent from 15 min to the end, the burst done at 18")
        finally:
            shutil.rmtree(run, ignore_errors=True)


class PlayerFixExcusesOnlyTheWait(unittest.TestCase):
    """The stand-in player's fix (shakeout/player.py) is unscheduled: faults.jsonl's "player_dup_fix" start (the alarm) and end
    (the copy removed). Everyone is excused between them -- the wait for a player -- and from the end on the fleet must recover."""

    def test_the_window_is_alarm_to_removal(self):
        run = make_run(hours=1)
        try:
            def at(ms):
                return time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime((T0 + ms) / 1000))
            with open(os.path.join(run, "shakeout", "faults.jsonl"), "w") as f:
                for ms, ph in ((30 * MIN, "start"), (40 * MIN, "end")):
                    f.write(json.dumps({"wall_ms": ms, "time": at(ms), "id": "p001", "fault": "player_dup_fix", "phase": ph,
                                        "node": "node_215"}) + "\n")
            rep = report.build_report(run)
            w = [x for x in rep["windows"] if x["id"] == "p001"]
            self.assertEqual(len(w), 1, rep["windows"])
            self.assertEqual((w[0]["begin"], w[0]["end"], w[0]["targets"]), (30 * MIN, 40 * MIN, None))
        finally:
            shutil.rmtree(run, ignore_errors=True)


class DuplicateIdIsCountedApart(unittest.TestCase):
    """A hard kill can leave a moving turtle in both chunks it was crossing (payload-h's node_397). The server parks both copies and
    asks for hands with duplicate_id (W3, w3-payload-i). The world made it, not the code: counted apart from decommissioned, and
    listed. GPS jumps (taken and not taken) are evidence, not a verdict."""

    LINES = [
        (30 * MIN, "server", "ERROR", "NEEDS HANDS: node_5 — duplicate_id: node_5 heard at 238,200,-2780 and 239,200,-2780. Two "
                                      "turtles share this id: a player has to remove one. Both are told to stay where they are, "
                                      "and the ATC drops the id."),
        (31 * MIN, "node_7", "WARN", "[node_7][WARN] GPS jump not taken: believed 222,60,-2755, a fix said 199,37,-2784, a second "
                                     "said none"),
        (32 * MIN, "node_7", "WARN", "[node_7][WARN] GPS jump taken: believed 222,60,-2755, two fixes said 224,60,-2755 and "
                                     "224,60,-2755"),
    ]

    def test_duplicate_id_is_its_own_verdict_and_gps_jumps_are_counted(self):
        def ts(t):     # the server keeps the hold in /state, as it does for every NEEDS HANDS until a person clears it
            e = {"x": DOCK[0], "y": DOCK[1], "z": DOCK[2], "status": "IDLE", "dockX": DOCK[0], "dockZ": DOCK[2],
                 "lastSeen": T0 + t - 2000, "online": True, "role": "DELIVERY"}
            if t >= 30 * MIN:
                e["needsHands"] = "duplicate_id: node_5 heard at 238,200,-2780 and 239,200,-2780"
            return {"node_5": e}
        run = make_run(hours=1, extra_lines=self.LINES, turtles_at=ts)
        try:
            rep = report.build_report(run)
            self.assertEqual(rep["verdicts"]["node_5"], "duplicate_id")
            self.assertEqual(rep["counts"]["decommissioned"], 0)
            self.assertNotIn("node_5", rep["not_recovered"])
            self.assertEqual(rep["gps_jumps"], {"taken": 1, "not_taken": 1})
            with open(report.write_report(run), encoding="utf8") as f:
                md = f.read()
            self.assertIn("1 duplicate id(s)", md)
            self.assertIn("## Duplicated by a crash", md)
        finally:
            shutil.rmtree(run, ignore_errors=True)


class RescuesAreCounted(unittest.TestCase):
    """The fleet rescue (W3, w3-rescue c39648b; the user's ruling 2026-12-01): a turtle stranded by an unsaved kill is woken by
    a support sent to it. Each run reports how many were stranded, rescued and failed; a failed rescue is NEEDS HANDS
    rescue_failed (already a decommissioned verdict when it never clears)."""

    LINES = [
        (10 * MIN, "server", "WARN", "STRANDED: node_11 silent 240s at 243,200,-2813 (chunk 15,-176) -- a rescue is on its way"),
        (10 * MIN + 1000, "server", "INFO", "Rescue job_0002 -> node_52 for node_11 (by sky at y 200, towards 392,-2840)"),
        (14 * MIN, "server", "INFO", "node_11 heard again -- rescuer node_52 told it is done (job_0002)"),
        (20 * MIN, "server", "WARN", "STRANDED: node_30 silent 130s at 552,210,-2425 (chunk 34,-152) -- a rescue is in line"),
        (40 * MIN, "server", "ERROR", "NEEDS HANDS: node_30 — rescue_failed: node_30 not heard at 552,210,-2425"),
    ]

    def test_stranded_rescued_and_failed_are_counted(self):
        run = make_run(hours=1, extra_lines=self.LINES)
        try:
            rep = report.build_report(run)
            self.assertEqual(rep["rescues"], {"stranded": 2, "rescued": 1, "failed": 1})
            with open(report.write_report(run), encoding="utf8") as f:
                self.assertIn("Rescues: 2 turtle(s) stranded, 1 rescued, 1 failed", f.read())
        finally:
            shutil.rmtree(run, ignore_errors=True)


class ControlRunMustFail(unittest.TestCase):
    @unittest.skipUnless(os.path.exists(os.path.join(CONTROL, "state.json")), "the control run folder is not on this machine")
    def test_control_run_jams_and_sticks(self):
        """Task 7 step 4: W3's simulator boot rush on the code without the ATC (2026-11-03, rev 4fb6b50: 138 turtles off their
        docks, 565 'blocked over 30 s' lines). The jam and stuck checks must FAIL here, or they prove nothing elsewhere."""
        rep = report.build_report(CONTROL)
        self.assertEqual(rep["kind"], "sim")
        self.assertGreaterEqual(sum(1 for j in rep["jams"] if j["clear"] is None), 1, rep["jams"])
        self.assertGreaterEqual(rep["stuck_ever"], 100)
        self.assertGreater(rep["counts"]["decommissioned"], 0)
        self.assertEqual(rep["stuck_ever"], report.JAM_CONTROL["stuck_turtles"], "JAM_CONTROL states what this code measured")


def iso(ms):
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(ms / 1000.0)) + ".%03dZ" % (ms % 1000)


def make_run(hours, missing_hours=(), jobs_in_hours=None, disk=None, extra_lines=(), stuck_node=False, turtles_at=None,
             faults_file=True, entries=None, final=None):
    """A T2 shakeout run folder: schedule.json, shakeout/faults.jsonl, shakeout/state.jsonl (a snapshot every 5 minutes, none in a
    missing hour: the bridge was down) and bridge/logs (a server line a minute, none in a missing hour)."""
    run = tempfile.mkdtemp()
    os.makedirs(os.path.join(run, "shakeout"))
    os.makedirs(os.path.join(run, "bridge", "logs"))
    with open(os.path.join(run, "schedule.json"), "w") as f:
        json.dump({"format": "shakeout-schedule/1", "seed": 42, "hours": hours, "entries": entries or []}, f)
    if faults_file:
        open(os.path.join(run, "shakeout", "faults.jsonl"), "w").close()
    if final is not None:
        with open(os.path.join(run, "shakeout", "final.json"), "w") as f:
            json.dump(final, f)
    lines, seq = [], 0
    jobs_in_hours = jobs_in_hours or {}
    for h in range(hours):
        if h in missing_hours:
            continue
        for m in range(60):
            t = h * HOUR + m * MIN
            seq += 1
            lines.append((t, "server#%d" % seq, "INFO", "loop rollup: iters=10"))
        for j in range(jobs_in_hours.get(h, 0)):
            t = h * HOUR + (j + 1) * 7 * MIN + 1000
            jid = "job_%02d%02d" % (h, j)
            lines.append((t - 500, "server#%d" % (seq + 1), "INFO", "Job queued: %s [DELIVER] p=5" % jid))
            lines.append((t, "server#%d" % (seq + 2), "INFO", "Job complete: %s" % jid))
            seq += 2
    for t, src, lvl, msg in extra_lines:
        seq += 1
        lines.append((t, "%s#%d" % (src, seq), lvl, msg))
    random.Random(1).shuffle(lines)            # arrival order is not time order
    with open(os.path.join(run, "bridge", "logs", "2026-11-10.txt"), "w", encoding="utf8") as f:
        for t, src, lvl, msg in lines:
            f.write("%s  %-14s %-6s %s\n" % (iso(T0 + t), src, lvl, msg))
    with open(os.path.join(run, "shakeout", "state.jsonl"), "w") as f:
        f.write(json.dumps({"header": {"t0_epoch_ms": T0}}) + "\n")
        for t in range(0, hours * HOUR, 5 * MIN):
            if t // HOUR in missing_hours:
                continue
            turtles = {"node_5": {"x": DOCK[0], "y": DOCK[1], "z": DOCK[2], "status": "IDLE", "phase": None, "dockX": DOCK[0],
                                  "dockZ": DOCK[2], "lastSeen": T0 + t - 2000, "online": True, "role": "DELIVERY"}}
            if stuck_node:
                turtles["node_7"] = {"x": OFF[0], "y": OFF[1], "z": OFF[2], "status": "ERROR", "phase": None, "dockX": 171,
                                     "dockZ": -2806, "lastSeen": T0 + t - 2000, "online": True, "role": "DELIVERY"}
            if turtles_at:
                turtles.update(turtles_at(t))
            f.write(json.dumps({"wall_ms": t, "epoch_ms": T0 + t, "fresh": True, "updatedAt": T0 + t - 1000,
                                "disk_bytes": int(disk(t)) if disk else 250000, "disk_free": None, "pending": 2, "jobs": [],
                                "turtles": turtles}) + "\n")
    return run


def region(run, chunks):
    """<run>/world/region/r.0.0.mca holding one chunk per entry: the ComputerIds saved in it."""
    d = os.path.join(run, "world", "region")
    os.makedirs(d, exist_ok=True)
    head, body = bytearray(8192), b""
    for i, ids in enumerate(chunks):
        raw = b"".join(b"\x03\x00\x0aComputerId" + struct.pack(">i", v) for v in ids) + b"pad"
        z = zlib.compress(raw)
        rec = struct.pack(">I", len(z) + 1) + b"\x02" + z
        rec += b"\0" * (-len(rec) % 4096)
        head[i * 4:i * 4 + 3] = struct.pack(">I", 2 + len(body) // 4096)[1:]
        head[i * 4 + 3] = len(rec) // 4096
        body += rec
    with open(os.path.join(d, "r.0.0.mca"), "wb") as f:
        f.write(bytes(head) + body)


CRASH = 30 * MIN        # restart_burst5 starts here; its five restarts are done 8 min later


def loss_run(gone_at, ids_saved, hours=2, extra_lines=(), fault="restart_burst5", args=None, back_at=None, at=None):
    """A run whose one fault is at CRASH. gone_at: {node number: when it was last heard} (back_at: heard again from then).
    ids_saved: the chunks of the saved world, or None for no world."""
    def turtles_at(t):
        out = {}
        for n, last in gone_at.items():
            heard = t <= last or (back_at is not None and t >= back_at)
            out["node_%d" % n] = {"x": 300 + (t // MIN if heard else 0), "y": 210, "z": -2800 + n, "status": "WORKING",
                                  "phase": "TRAVELLING", "dockX": 171, "dockZ": -2806, "lastSeen": T0 + min(t, last),
                                  "online": heard, "role": "MINER"}
            if at and t > last:
                out["node_%d" % n].update(x=at[0], y=at[1], z=at[2])
        return out
    lines = list(extra_lines)
    for n, last in gone_at.items():
        lines.append((last, "node_%d" % n, "-", "[MINER] phase TRAVELLING"))
        if back_at is not None:
            lines.append((back_at, "node_%d" % n, "-", "[MINER] phase TRAVELLING"))
    run = make_run(hours, extra_lines=lines, turtles_at=turtles_at,
                   entries=[{"id": "f001", "t_ms": CRASH, "fault": fault, "args": args if args is not None else {"count": 5},
                             "quiet_ms": 25 * MIN}])
    with open(os.path.join(run, "shakeout", "faults.jsonl"), "w") as f:
        for phase, at in (("start", CRASH), ("begin", CRASH + 8 * MIN)):
            f.write(json.dumps({"wall_ms": CRASH, "time": time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime((T0 + at) / 1000)),
                                "id": "f001", "fault": fault, "phase": phase}) + "\n")
    if ids_saved is not None:
        region(run, ids_saved)
    return run


class SavedWorldLosses(unittest.TestCase):
    """The head engineer's ruling (2026-12-02): losses are counted from the saved world, after the server has stopped."""

    def rep(self, *a, **k):
        run = loss_run(*a, **k)
        self.addCleanup(shutil.rmtree, run, True)
        return report.build_report(run)

    def test_the_scan_finds_what_is_saved_and_counts_copies(self):
        run = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, run, True)
        region(run, [[5, 6], [6], [99]])
        s = losses.scan_world(os.path.join(run, "world"), {5, 6, 7})
        self.assertEqual({i: len(v) for i, v in s["found"].items()}, {5: 1, 6: 2})
        self.assertEqual((s["chunks"], s["unread"]), (3, 0))

    def test_a_turtle_deleted_by_a_crash_is_counted_not_failed(self):
        rep = self.rep({7: 29 * MIN}, [[5]])
        self.assertEqual(rep["verdicts"]["node_7"], "deleted")
        self.assertEqual(rep["not_recovered"], [])
        self.assertEqual((rep["counts"]["lost"], rep["stuck_at_end"], rep["gone_at_end"]), (0, 0, 0))
        L = rep["losses"]
        self.assertEqual(([d["id"] for d in L["deleted"]], L["deleted_elsewhere"], L["verdict"]), (["node_7"], [], "PASS"))
        self.assertEqual((L["control_found"], L["control"]), (1, 1))
        self.assertIn("1 deleted by a crash", report._render(rep))

    def test_a_turtle_deleted_at_any_other_time_fails(self):
        for last in (20 * MIN, 60 * MIN):          # long before the crash, and well after it
            rep = self.rep({7: last}, [[5]])
            self.assertEqual(rep["verdicts"]["node_7"], "lost", last)
            self.assertEqual((rep["losses"]["deleted"], rep["losses"]["verdict"]), ([], "FAIL"))
            self.assertEqual(rep["not_recovered"], ["node_7"])
            self.assertTrue(any("not in the saved world" in r for a in rep["turtles"] for r in a["reasons"]))

    def test_only_an_unsaved_restart_is_a_crash(self):
        clean = self.rep({7: 29 * MIN}, [[5]], fault="world_restart", args={"kind": "clean"})
        self.assertEqual((clean["verdicts"]["node_7"], clean["losses"]["verdict"]), ("lost", "FAIL"))
        crash = self.rep({7: 29 * MIN}, [[5]], fault="world_restart", args={"kind": "crash"})
        self.assertEqual((crash["verdicts"]["node_7"], crash["losses"]["verdict"]), ("deleted", "PASS"))
        dispatch = self.rep({7: 29 * MIN}, [[5]], fault="server_crash", args={"down_ms": 8 * MIN})
        self.assertEqual(dispatch["verdicts"]["node_7"], "lost")

    def test_nine_deleted_pass_and_ten_fail(self):
        nine = self.rep({n: 29 * MIN for n in range(10, 19)}, [[5]])
        ten = self.rep({n: 29 * MIN for n in range(10, 20)}, [[5]])
        self.assertEqual((len(nine["losses"]["deleted"]), nine["losses"]["verdict"]), (9, "PASS"))
        self.assertEqual((len(ten["losses"]["deleted"]), ten["losses"]["verdict"]), (10, "FAIL"))

    def test_a_scan_that_finds_none_of_the_living_proves_nothing(self):
        rep = self.rep({7: 29 * MIN}, [[99]])
        self.assertEqual(rep["losses"]["verdict"], report.TRUNCATED)
        self.assertEqual(rep["verdicts"]["node_7"], "decommissioned")
        self.assertEqual(rep["verdicts"]["node_5"], "ok")
        none = self.rep({7: 29 * MIN}, None)
        self.assertEqual((none["losses"]["verdict"], none["verdicts"]["node_7"]), (report.TRUNCATED, "decommissioned"))
        self.assertIn("TRUNCATED", [l for l in report._render(none).splitlines() if "saved world" in l][0])

    def test_one_of_the_living_missing_from_the_scan_fails(self):
        rep = self.rep({7: 2 * HOUR}, [[5]])
        self.assertEqual((rep["losses"]["control_found"], rep["losses"]["control"], rep["losses"]["verdict"]), (1, 2, "FAIL"))

    def test_copies_are_counted_apart(self):
        rep = self.rep({7: 2 * HOUR}, [[5, 7], [7]])
        self.assertEqual(([c["id"] for c in rep["losses"]["copied"]], rep["losses"]["verdict"]), (["node_7"], "PASS"))
        self.assertEqual(rep["verdicts"]["node_7"], "ok")

    JOB = [(10 * MIN, "server", "INFO", "Dispatched job_0301 [MINE] -> node_7 (solo)"),
           (10 * MIN + 1, "server", "INFO", "Job job_0301 accepted by node_7"),
           (50 * MIN, "server", "WARN", "Absent-turtle job job_0301: node_7 not online for >5min — requeueing"),
           (50 * MIN + 1, "server", "WARN", "Job job_0301 back to queue (from node_7: turtle_absent)"),
           (55 * MIN, "server", "INFO", "Dispatched job_0301 [MINE] -> node_9 (solo)")]
    DONE = [(80 * MIN, "server", "INFO", "Job complete: job_0301")]

    def test_asleep_is_ok_when_another_finished_its_job(self):
        rep = self.rep({7: 29 * MIN}, [[5, 7]], extra_lines=self.JOB + self.DONE)
        self.assertEqual((rep["verdicts"]["node_7"], rep["not_recovered"]), ("asleep", []))
        self.assertEqual((rep["losses"]["asleep"][0]["job"], rep["losses"]["asleep"][0]["job_ok"]), ("job_0301", True))
        self.assertEqual(rep["losses"]["verdict"], "PASS")
        idle = self.rep({7: 29 * MIN}, [[5, 7]])                 # it held no job: nothing to finish
        self.assertEqual(idle["verdicts"]["node_7"], "asleep")

    def test_its_job_is_found_though_the_dispatch_line_was_lost(self):
        # payload-j: the server's log lost the dispatch; the job shows in any of these, and not holding one was believed
        for line in ("Assigned sector (608,-1408) [SURVEY] to node_7 [job_0301]", "Re-linked node_7 to job job_0301 at 1,2,3"):
            rep = self.rep({7: 29 * MIN}, [[5, 7]], extra_lines=[(20 * MIN, "server", "INFO", line)] + self.DONE)
            self.assertEqual((rep["losses"]["asleep"][0]["job"], rep["losses"]["asleep"][0]["job_ok"]), ("job_0301", True), line)
        for line in ("Restored job job_0301 [MINE] assignedTo=node_7 — waiting for turtle to reconnect",
                     "Job job_0301 back to queue (from node_7: turtle_absent)"):
            rep = self.rep({7: 29 * MIN}, [[5, 7]], extra_lines=[(36 * MIN, "server", "INFO", line)] + self.DONE)
            self.assertEqual(rep["losses"]["asleep"][0]["job"], "job_0301", line)

    def test_asleep_with_its_job_unfinished_is_not_recovered(self):
        rep = self.rep({7: 29 * MIN}, [[5, 7]], extra_lines=self.JOB)
        self.assertEqual((rep["verdicts"]["node_7"], rep["not_recovered"]), ("decommissioned", ["node_7"]))
        self.assertEqual(rep["losses"]["asleep"][0]["job_ok"], False)
        other = self.rep({7: 29 * MIN}, [[5, 7]], extra_lines=self.JOB + [(80 * MIN, "server", "INFO", "Job complete: job_0999")])
        self.assertEqual(other["losses"]["asleep"][0]["job_ok"], False, "another job's end is not its job's")
        self.assertTrue(any("job_0301" in r for a in rep["turtles"] for r in a["reasons"]))

    def test_asleep_at_any_other_time_is_judged_as_before(self):
        rep = self.rep({7: 20 * MIN}, [[5, 7]])
        self.assertEqual((rep["verdicts"]["node_7"], rep["losses"]["asleep"]), ("decommissioned", []))

    def test_a_supports_job_is_the_delivery_it_was_with(self):
        pair = [(10 * MIN, "server", "INFO", "Dispatched job_0401 [DELIVER] -> node_8, job_0402 -> node_7"),
                (11 * MIN, "server", "INFO", "Job job_0402 accepted by node_7"),
                (70 * MIN, "server", "INFO", "Job complete: job_0401")]
        rep = self.rep({7: 29 * MIN}, [[5, 7]], extra_lines=pair)
        self.assertEqual((rep["losses"]["asleep"][0]["job"], rep["losses"]["asleep"][0]["job_ok"]), ("job_0401", True))

    def test_a_job_taken_from_a_turtle_a_crash_silenced_is_no_timer_failure(self):
        late = [(50 * MIN, "server", "WARN", "Absent-turtle job job_0301: node_7 not online for >5min — requeueing"),
                (51 * MIN, "server", "WARN", "Job job_0302 back to queue (from node_7: turtle_timeout)")]
        rep = self.rep({7: 29 * MIN}, [[5, 7]], extra_lines=late, back_at=60 * MIN)
        self.assertEqual((rep["timer_clears"], rep["timer_evidence"]["crash_silenced"]), ([], 2))
        # silenced long before the crash: still a failure
        other = self.rep({7: 15 * MIN}, [[5, 7]], extra_lines=late, back_at=60 * MIN)
        self.assertEqual([c["kind"] for c in other["timer_clears"]], ["absent_requeue", "turtle_timeout"])
        # heard after the crash and silent again before the timer: not the crash's doing
        heard = self.rep({7: 29 * MIN}, [[5, 7]], extra_lines=late + [(43 * MIN, "node_7", "-", "back")], back_at=60 * MIN)
        self.assertEqual(len(heard["timer_clears"]), 2)

    def test_a_deleted_turtle_is_in_no_jam(self):
        for saved in ([[5]], [[5, 7, 8, 9]]):                    # deleted, or asleep with no job: stood in the base to the end
            rep = self.rep({n: 29 * MIN for n in (7, 8, 9)}, saved, at=OFF)
            self.assertEqual((rep["jams"], rep["stuck_at_end"]), ([], 0))
        alive = self.rep({n: 20 * MIN for n in (7, 8, 9)}, [[5, 7, 8, 9]], at=OFF)      # the control: silent at no crash IS a jam
        self.assertEqual(len(alive["jams"]), 1)


if __name__ == "__main__":
    unittest.main()
