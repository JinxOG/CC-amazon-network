"""freeze_watch's trigger: when it must dump, and -- mostly -- when it must stay quiet.

The watcher exists because of w1-flight-restart-a, where every computer in the world stopped at once and we have no
evidence of where, since nothing was watching. It has fired in anger zero times, so the only thing that can tell us it
works is tests over its decision, and the only thing that can tell us it will not cry wolf is tests over the healthy
cases. A watcher that dumps on every boot gets switched off, and then it is worth nothing at all.

Also guarded here: the floor exists so the FLEET signal cannot fire during start-up, and the boot signal exists
because the fleet's silence cannot speak for a server that never got far enough to have a fleet -- the case the
original watcher structurally could not see.
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "t2"))
import freeze_watch                                             # noqa: E402


def feed(trig, samples):
    """Returns the list of verdicts, one per sample. A sample is (fleet_lines, console_size, java_alive)."""
    return [trig.sample(*s) for s in samples]


class FleetSignal(unittest.TestCase):
    def test_fleet_silence_with_java_alive_dumps(self):
        t = freeze_watch.Trigger(floor=20, fleet_quiet=3, boot_quiet=99)
        out = feed(t, [(50, 100, True)] * 5)
        self.assertEqual(out, [None, None, None, "fleet", None],
                         "three unchanged samples past the floor, then the dump; and it re-arms rather than "
                         "dumping every poll after")

    def test_a_dead_server_is_never_dumped(self):
        # A scenario that kills the server on purpose produces the same signature as a freeze -- lines stop, pushes
        # stop -- and a dead process has nothing worth dumping. w1_flight_kill_ticket does exactly this.
        t = freeze_watch.Trigger(floor=20, fleet_quiet=3, boot_quiet=99)
        self.assertEqual(feed(t, [(50, 100, False)] * 8), [None] * 8)

    def test_a_working_fleet_is_never_dumped(self):
        t = freeze_watch.Trigger(floor=20, fleet_quiet=3, boot_quiet=99)
        self.assertEqual(feed(t, [(50 + i, 100 + i, True) for i in range(8)]), [None] * 8)

    def test_the_floor_keeps_the_fleet_signal_out_of_start_up(self):
        # Before the floor the fleet has not started, so "unchanged" means nothing: pushes are legitimately 0 while a
        # server boots, which is why the counter is not the signal either.
        t = freeze_watch.Trigger(floor=20, fleet_quiet=3, boot_quiet=99)
        self.assertEqual(feed(t, [(0, 100 + i, True) for i in range(8)]), [None] * 8)


class BootSignal(unittest.TestCase):
    def test_a_hung_startup_dumps(self):
        # THE CASE THE ORIGINAL WATCHER COULD NOT SEE: no fleet lines at all, so forever below the floor, while java
        # sits alive and console.log stops growing.
        t = freeze_watch.Trigger(floor=20, fleet_quiet=3, boot_quiet=4)
        out = feed(t, [(0, 4096, True)] * 6)
        self.assertEqual(out, [None, None, None, None, "boot", None])

    def test_a_healthy_startup_is_never_dumped(self):
        t = freeze_watch.Trigger(floor=20, fleet_quiet=3, boot_quiet=4)
        self.assertEqual(feed(t, [(0, 1000 * i, True) for i in range(1, 9)]), [None] * 8)

    def test_a_startup_that_has_not_begun_writing_is_not_a_hang_once_it_moves(self):
        # console_size returns -1 until the file exists. Four samples of -1 WOULD be a hang by the rule, which is
        # correct -- java alive and nothing written at all is exactly as bad -- but it must not fire if it then moves.
        t = freeze_watch.Trigger(floor=20, fleet_quiet=3, boot_quiet=4)
        self.assertEqual(feed(t, [(0, -1, True), (0, -1, True), (0, 10, True), (0, 20, True), (0, 30, True)]),
                         [None] * 5)

    def test_the_boot_signal_stops_once_the_fleet_is_talking(self):
        # After start-up a server legitimately stops writing to console.log for long stretches, so the boot signal
        # must go quiet and leave the judgement to the fleet signal. Here the fleet is past the floor and still
        # growing, so nothing fires even though console.log is frozen.
        t = freeze_watch.Trigger(floor=20, fleet_quiet=99, boot_quiet=2)
        self.assertEqual(feed(t, [(20 + i, 4096, True) for i in range(8)]), [None] * 8)

    def test_a_dead_server_during_startup_is_never_dumped(self):
        t = freeze_watch.Trigger(floor=20, fleet_quiet=3, boot_quiet=2)
        self.assertEqual(feed(t, [(0, 4096, False)] * 8), [None] * 8)


class Liveness(unittest.TestCase):
    def test_alive_rejects_a_missing_pid(self):
        # The whole watcher hangs off this. An earlier ad-hoc version used `kill -0`, which in this Git Bash calls a
        # live java process DEAD, so it was silently disarmed and would never have dumped anything.
        self.assertFalse(freeze_watch.alive(None))
        self.assertFalse(freeze_watch.alive(0))

    def test_alive_accepts_this_process(self):
        self.assertTrue(freeze_watch.alive(os.getpid()),
                        "if tasklist cannot see our own pid, every dump decision is worthless")


if __name__ == "__main__":
    unittest.main()
