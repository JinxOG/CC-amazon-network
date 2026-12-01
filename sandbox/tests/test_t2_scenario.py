"""The T2 scenario runner: the parts that broke in the 6x run (a game-time read with no number in the reply) and the log
line parsing its report depends on."""
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "t2"))
import scenario  # noqa: E402


class FakeRaw:
    def __init__(self, replies):
        self.replies = list(replies)
        self._rcon = object()

    def command(self, text):
        r = self.replies.pop(0)
        if isinstance(r, Exception):
            raise r
        return r


def ctx_with(raw):
    c = scenario.Ctx.__new__(scenario.Ctx)
    c._raw = raw
    return c


class GameTime(unittest.TestCase):
    def test_a_reply_with_no_number_is_retried(self):
        scenario.time.sleep = lambda s: None
        c = ctx_with(FakeRaw(["", "Unknown or incomplete command", "The time is 12345"]))
        self.assertEqual(c.gametime(), 12345)

    def test_a_dropped_connection_is_retried(self):
        scenario.time.sleep = lambda s: None
        c = ctx_with(FakeRaw([OSError("timed out"), "The time is 99"]))
        self.assertEqual(c.gametime(), 99)

    def test_it_gives_up_after_eight_tries_and_says_what_it_saw(self):
        scenario.time.sleep = lambda s: None
        c = ctx_with(FakeRaw(["nothing"] * 8))
        with self.assertRaises(RuntimeError) as cm:
            c.gametime()
        self.assertIn("nothing", str(cm.exception))


class ReportWithTheServerDown(unittest.TestCase):
    """W1, 2026-12-01: write_report called ctx.game_seconds() unconditionally, and a server that did not answer at the end
    (a scenario that kills it on purpose) raised there, so the run wrote NO report and its notes were lost. The end game time
    now comes from the last tick sample when the server cannot say, and the report says so."""

    def test_a_dead_server_gives_the_last_sample_and_a_note(self):
        scenario.time.sleep = lambda s: None
        c = ctx_with(FakeRaw([RuntimeError("rcon refused")] * 8))
        c.g0, c.samples, c.notes = 1000, [(0.0, 1000 + 20 * 300, None, 20)], []
        secs, note = scenario.final_game_seconds(c)
        self.assertEqual(secs, 300.0)
        self.assertIn("TRUNCATED", note)

    def test_a_failed_report_still_leaves_the_notes_on_disk(self):
        import json, shutil, tempfile
        d = tempfile.mkdtemp()
        try:
            c = scenario.Ctx.__new__(scenario.Ctx)
            c.run, c.checks, c.notes, c.interventions = d, [{"ok": True, "what": "staged"}], ["a reading"], []
            scenario.emergency_report(c, None, RuntimeError("boom"))
            saved = json.load(open(os.path.join(d, "report_emergency.json"), encoding="utf8"))
            self.assertEqual(saved["notes"], ["a reading"])
            self.assertIn("boom", saved["why"])
        finally:
            shutil.rmtree(d, ignore_errors=True)

    def test_a_live_server_is_asked(self):
        c = ctx_with(FakeRaw(["The time is 7000"]))
        c.g0, c.samples, c.notes = 1000, [], []
        self.assertEqual(scenario.final_game_seconds(c), (300.0, None))


class DispatchSpacing(unittest.TestCase):
    """central_server drops a bridge command whose (bridge ms stamp, type) it has seen: 126 HOLD_TURTLEs posted back to back
    lost 29 as 'duplicate ignored' (shakeout-fleet-d, 2026-11-12). No two posts may reach the bridge in one millisecond."""

    def test_back_to_back_posts_are_at_least_two_ms_apart(self):
        clock = [1000.0]
        sent = []
        orig = (scenario.time.monotonic, scenario.time.sleep, scenario.runmod.bridge_post)
        scenario.time.monotonic = lambda: clock[0]
        scenario.time.sleep = lambda s: clock.__setitem__(0, clock[0] + s)
        scenario.runmod.bridge_post = lambda path, obj: sent.append(clock[0]) or "{}"
        try:
            c = scenario.Ctx.__new__(scenario.Ctx)
            c.notes, c.g0 = [], None
            for _ in range(5):
                c.dispatch("HOLD_TURTLE", {"turtleId": "node_1"})
        finally:
            scenario.time.monotonic, scenario.time.sleep, scenario.runmod.bridge_post = orig
        self.assertEqual(len(sent), 5)
        self.assertTrue(all(b - a >= 0.002 for a, b in zip(sent, sent[1:])), sent)


class JobSummary(unittest.TestCase):
    def test_the_ore_in_a_real_sector_line_is_counted(self):
        class Ctx:
            def log_lines(self, substr=""):
                lines = [
                    "2026-10-21T04:37:08.712Z  server#28      INFO   Dispatched job_0206 [MINE] -> node_183 (solo)",
                    "2026-10-21T07:43:00.560Z  server#1585    INFO   Sector (1920,-2624) done by node_183 \u2014 4168 ore mined  [job_0206: 1/3 sectors]",
                    "2026-10-21T07:47:24.559Z  server#1626    INFO   Sector (1984,-2624) done by node_183 \u2014 0 ore mined  [job_0206: 2/3 sectors]",
                ]
                return [l for l in lines if substr in l]
        s = scenario.job_summary(Ctx())
        self.assertEqual(s["ore_from_sector_lines"], 4168)
        self.assertEqual(s["sector_done_lines"], 2)


class FakeControl:
    def __init__(self):
        self.sent = []

    def command(self, text):
        self.sent.append(text)
        return "ok"


def recording_ctx():
    c = scenario.Ctx.__new__(scenario.Ctx)
    c.interventions = []
    c.g0 = None
    c._c = FakeControl()
    c.control = scenario.Interventions(c, c._c)
    return c


class ConsoleCommandsAreInterventions(unittest.TestCase):
    """The report's INTERVENTIONS must list a raw console command that changes the world (W1's card): `command` used to be a read for every text, so a run that
    used fill, setblock and forceload still said nobody had reached into it. Reads must stay out."""
    CHANGES = ["fill 1 2 3 4 5 6 stone", "setblock 1 2 3 stone", "/setblock 1 2 3 air", "clone 1 2 3 4 5 6 7 8 9 replace move", "forceload add 10 10",
               "forceload remove 10 10", "data modify block 1 2 3 Fuel set value 5", "data merge block 1 2 3 {}", "data remove block 1 2 3 x",
               "summon minecraft:pig", "kill @e", "give @p stone", "time set day", "gamerule doDaylightCycle false", "tp @p 0 0 0", "teleport @p 0 0 0",
               "computercraft shutdown #5", "computercraft turn-on #5", "execute in minecraft:overworld run setblock 1 2 3 stone", "t2 radio loss 0.5 10"]
    READS = ["data get block 1 2 3 Fuel", "time query gametime", "forceload query 1 2", "computercraft dump", "execute if block 1 2 3 air", "list",
             "forge tps", "gamerule doDaylightCycle", "t2 status", "t2 chunk list", "say hello", "execute if loaded 1 70 1 run say hi"]

    def test_every_world_changing_command_is_recorded(self):
        for text in self.CHANGES:
            c = recording_ctx()
            c.control.command(text)
            self.assertEqual([i["verb"] for i in c.interventions], ["command"], text)
            self.assertIn(text, c.interventions[0]["args"][0])
            self.assertEqual(c._c.sent, [text], "the command is still sent")

    def test_a_read_only_probe_records_nothing(self):
        for text in self.READS:
            c = recording_ctx()
            c.control.command(text)
            self.assertEqual(c.interventions, [], text)
            self.assertEqual(c._c.sent, [text])

    def test_the_run_report_no_longer_says_nobody_reached_in_after_a_fill(self):
        c = recording_ctx()
        c.control.command("data get block 1 2 3 Items")
        c.control.command("fill 0 0 0 1 1 1 air")
        c.control.command("forceload add 5 5")
        self.assertEqual([i["args"][0] for i in c.interventions], ["'fill 0 0 0 1 1 1 air'", "'forceload add 5 5'"])


class DeadControl:
    """A Control whose rcon is gone, as it is between server_crash() and the restart. Its command() raises, which is what
    makes ctx.gametime() give up, and it records the verbs it is asked for so a test can see whether they RAN."""

    def __init__(self):
        self.ran = []
        self._rcon = None

    def command(self, text):
        raise OSError("rcon refused: the server is dead")

    def restart_after_crash(self):
        self.ran.append("restart_after_crash")
        return {"server": 4242}


def dead_server_ctx():
    c = scenario.Ctx.__new__(scenario.Ctx)
    c.interventions = []
    c.g0 = 1000                      # a clock that STARTED, so game_seconds() really asks the server
    c._c = DeadControl()
    c._raw = c._c
    c.control = scenario.Interventions(c, c._c)
    return c


class AVerbTakenWhileTheServerIsDown(unittest.TestCase):
    """W1, 2026-12-01. Interventions.wrapper stamped every record with ctx.game_seconds() while BUILDING the dict, so a
    verb called with the server dead sent that read to a dead server, retried 8 times at 3 s and raised -- and because
    the stamp was evaluated first, the record was never appended and THE VERB NEVER RAN.

    restart_after_crash is the verb whose entire purpose is to be called then, so it was unreachable from every scenario.
    Three slots of w1_flight_kill_ticket failed to restart (w1-flight-kill-crash, -crash-b, -crash-c), each leaving one
    Starting/Done pair in logs/latest.log, no java process and a pids.json naming the killed pid. Only crash-c's error
    points at this stamp: in the first two, write_report crashed on the same dead clock and REPLACED the scenario's own
    error, so no report was written and the restart's failure was silent. c8af07e fixed that masking and crash-c then
    named the real cause.

    It survived because prove_verbs.py exercises server_crash/restart_after_crash on a RAW Control, never on the wrapper
    that every scenario gets. The verb was genuinely proven and still unusable: a proof that bypasses the only path
    callers take says nothing about reachability. These tests go through the wrapper for that reason."""

    def setUp(self):
        self._sleep = scenario.time.sleep
        scenario.time.sleep = lambda s: None       # or gametime's 8 retries cost 24 real seconds

    def tearDown(self):
        scenario.time.sleep = self._sleep

    def test_the_verb_still_runs(self):
        c = dead_server_ctx()
        self.assertEqual(c.control.restart_after_crash(), {"server": 4242})
        self.assertEqual(c._c.ran, ["restart_after_crash"], "the restart must actually reach the Control")

    def test_and_is_still_recorded_with_an_unknown_clock(self):
        c = dead_server_ctx()
        c.control.restart_after_crash()
        self.assertEqual([i["verb"] for i in c.interventions], ["restart_after_crash"],
                         "losing the RECORD lets a report claim the fleet was left alone when it was not")
        self.assertIsNone(c.interventions[0]["game_seconds"])

    def test_the_report_says_the_clock_was_unreadable_rather_than_crashing_on_it(self):
        c = dead_server_ctx()
        c.control.restart_after_crash()
        self.assertEqual(scenario.intervention_line(c.interventions[0]), "game ? s: restart_after_crash()")

    def test_a_live_server_is_still_stamped_with_a_number(self):
        """The fix must not turn every stamp into None -- then the '?' could never fail and would say nothing."""
        c = dead_server_ctx()
        c._raw = FakeRaw(["The time is %d" % (1000 + 20 * 42)])
        c.control.restart_after_crash()
        self.assertEqual(c.interventions[0]["game_seconds"], 42.0)
        self.assertEqual(scenario.intervention_line(c.interventions[0]), "game 42 s: restart_after_crash()")


if __name__ == "__main__":
    unittest.main()
