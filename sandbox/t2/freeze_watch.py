"""Watch a T2 run for a ComputerCraft freeze and take a Java thread dump while it is still stuck.

    python sandbox/t2/freeze_watch.py <run-id> [--quiet-min 3] [--max-dumps 3] [--poll 30]

Start it in the background right after launching any T2 run -- the 24 h included. It costs almost nothing (one grep of
the bridge log and one liveness check per poll) and it only acts when the fleet has gone silent.

WHY IT EXISTS. In run w1-flight-restart-a every computer in the world stopped at once: the bridge kept pushing 16-18
times a minute until 06:11 and then 0 for the rest of the run, and after 06:13 the fleet log had no lines from ANY
computer -- server, warehouse or turtle -- while the game itself recovered from its lag spike and the CloudSolutions
subsystem's own cleanups kept running for another two hours.

The head engineer's measurement found the last ComputerCraft-Computer-Worker-0 line in debug.log to be an
`INSERT INTO kv_records_1` of the zone key for the order that had just been placed. ComputerCraft runs every computer
on one shared thread here (computer_threads = 1), so if that thread blocks inside a Java-side call it never returns and
the whole CC world freezes. A Lua timeout cannot interrupt a blocking Java call. That is a lead, not a conclusion, and
the only thing that settles it is seeing where the thread is waiting -- which is what this script captures.

It has happened ONCE, while replay-k and many other runs wrote zones to KV for hours without freezing. So it is
intermittent, a dedicated run to provoke it would probably show nothing, and the way to catch it is to be watching
whenever anything runs.

WHAT IT TRIGGERS ON, and why not the obvious thing. It counts FLEET LOG LINES (server#, node_N#, warehouse#) and
requires the game's pid to still be ALIVE:
  * not the push counter -- pushes are legitimately 0 while a server boots, so that would fire on every healthy start;
  * the liveness check matters because a scenario that deliberately kills the server produces the same signature as a
    freeze (lines stop, pushes stop) and a dead process has nothing worth dumping.
A line count that has climbed past a floor and then sits unchanged for --quiet-min minutes, with java alive, is the
shape the measurement above describes.

WHAT IT WRITES. <run>/jstack-stuck-N.txt, plus a one-line .meta beside it saying when it fired and at what line count.
It keeps watching after a dump (up to --max-dumps) because a second freeze is worth having too, and stops on its own
when the run writes report.md.
"""
import argparse
import os
import re
import subprocess
import sys
import time
import glob
import json

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run as runmod                                             # noqa: E402

FLEET = re.compile(r"server#|node_\d+#|warehouse#")


def find_jstack():
    """jstack from JAVA_HOME, then PATH, then the JDKs this machine is known to have.
    Deliberately NOT the Modrinth JRE the server runs on: a JRE has no jstack."""
    cands = []
    jh = os.environ.get("JAVA_HOME")
    if jh:
        cands.append(os.path.join(jh, "bin", "jstack.exe"))
        cands.append(os.path.join(jh, "bin", "jstack"))
    cands += glob.glob(r"C:\Program Files\Java\jdk*\bin\jstack.exe")
    cands += glob.glob(r"C:\Program Files\Eclipse Adoptium\jdk*\bin\jstack.exe")
    for c in cands:
        if os.path.isfile(c):
            return c
    from shutil import which
    return which("jstack")


def alive(pid):
    """tasklist rather than os.kill(pid, 0): on Windows os.kill is TerminateProcess
    for anything but the CTRL_* signals, so using it as a liveness probe can kill
    the very server we are trying to dump."""
    if not pid:
        return False
    try:
        out = subprocess.run(["tasklist", "/FI", "PID eq %d" % int(pid)],
                             capture_output=True, text=True, timeout=30).stdout
        return str(int(pid)) in out
    except Exception:                                            # noqa: BLE001
        return False


def server_pid(run):
    try:
        with open(runmod.pids_path(run)) as f:
            return json.load(f).get("server")
    except Exception:                                            # noqa: BLE001
        return None


def fleet_lines(run):
    n = 0
    for p in sorted(glob.glob(os.path.join(run, "bridge", "logs", "*.txt"))):
        try:
            with open(p, encoding="utf8", errors="replace") as f:
                for line in f:
                    if FLEET.search(line):
                        n += 1
        except OSError:
            pass
    return n


class Trigger:
    """When to dump, kept separate from the polling so it can be tested without a server.

    TWO SIGNALS, because the fleet's silence cannot speak for a server that never got far enough to have a fleet.
    Until this existed the watcher only counted fleet log lines past a floor, so a server hung DURING STARTUP -- no
    fleet lines at all, so forever below the floor -- was exactly the case it could not see, and the dump we most want
    is the one from a hang we cannot otherwise explain.

      fleet  the original: fleet lines past the floor, unchanged for `fleet_quiet` samples, java alive.
      boot   before the fleet has said anything: console.log's SIZE unchanged for `boot_quiet` samples, java alive.

    `boot_quiet` is deliberately the slacker of the two. A healthy start really does go quiet -- world generation and
    mod loading both pause -- so a short window here would cry wolf on every run, which is worse than no check. The
    fleet window stays where it was because three minutes of total fleet silence has never happened on a healthy run.
    """

    def __init__(self, floor, fleet_quiet, boot_quiet):
        self.floor, self.fleet_quiet, self.boot_quiet = floor, fleet_quiet, boot_quiet
        self.fleet_prev, self.fleet_same = -1, 0
        self.console_prev, self.console_same = -1, 0

    def sample(self, fleet, console, alive):
        """Returns "fleet", "boot" or None. Call once per poll."""
        started = fleet >= self.floor
        self.fleet_same = self.fleet_same + 1 if (alive and started and fleet == self.fleet_prev) else 0
        # Only while the fleet has NOT started: once it is talking, its silence is the better signal, and a server
        # that has finished starting legitimately stops writing to console.log for long stretches.
        self.console_same = self.console_same + 1 if (alive and not started and console == self.console_prev) else 0
        self.fleet_prev, self.console_prev = fleet, console
        if self.fleet_same >= self.fleet_quiet:
            self.fleet_same = 0                                  # re-arm for a later freeze
            return "fleet"
        if self.console_same >= self.boot_quiet:
            self.console_same = 0
            return "boot"
        return None


def console_size(run):
    try:
        return os.path.getsize(os.path.join(run, "console.log"))
    except OSError:
        return -1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("run_id")
    ap.add_argument("--quiet-min", type=float, default=3.0,
                    help="minutes of no new fleet lines, with java alive, before dumping")
    ap.add_argument("--max-dumps", type=int, default=3)
    ap.add_argument("--poll", type=float, default=30.0, help="seconds between checks")
    ap.add_argument("--floor", type=int, default=20,
                    help="the fleet counts as started once it has logged this many lines")
    ap.add_argument("--boot-quiet-min", type=float, default=6.0,
                    help="minutes of console.log not growing, with java alive and the fleet not yet talking, before "
                         "dumping a hung STARTUP; slacker than --quiet-min because a healthy start really does pause")
    a = ap.parse_args()

    run = runmod.run_dir(a.run_id)
    js = find_jstack()
    print("freeze_watch: run=%s jstack=%s fleet-quiet=%.1f min boot-quiet=%.1f min poll=%.0fs"
          % (run, js or "NOT FOUND", a.quiet_min, a.boot_quiet_min, a.poll), flush=True)
    if not js:
        print("freeze_watch: no jstack on this machine -- a freeze will be REPORTED but not dumped", flush=True)

    trig = Trigger(a.floor,
                   max(1, int(round((a.quiet_min * 60) / a.poll))),
                   max(1, int(round((a.boot_quiet_min * 60) / a.poll))))
    dumps = 0
    while True:
        if os.path.exists(os.path.join(run, "report.md")):
            print("freeze_watch: report.md present, run finished; %d dump(s) taken" % dumps, flush=True)
            return 0
        pid = server_pid(run)
        up = alive(pid)
        n = fleet_lines(run)
        why = trig.sample(n, console_size(run), up)

        if why and dumps < a.max_dumps:
            dumps += 1
            stamp = time.strftime("%Y-%m-%dT%H:%M:%S")
            out = os.path.join(run, "jstack-stuck-%d.txt" % dumps)
            msg = (("FROZEN DURING STARTUP: console.log has not grown for ~%.1f min and the fleet has logged %d "
                    "line(s), java pid %s alive, at %s" % (a.boot_quiet_min, n, pid, stamp)) if why == "boot" else
                   ("FROZEN: %d fleet lines unchanged for ~%.1f min, java pid %s alive, at %s"
                    % (n, a.quiet_min, pid, stamp)))
            print("freeze_watch: " + msg, flush=True)
            with open(out + ".meta", "w", encoding="utf8") as f:
                f.write(msg + "\n")
            if js:
                try:
                    with open(out, "w", encoding="utf8", errors="replace") as f:
                        subprocess.run([js, "-l", str(pid)], stdout=f, stderr=subprocess.STDOUT, timeout=120)
                    print("freeze_watch: wrote %s" % out, flush=True)
                    # Surface the frames that matter immediately, so a reader does
                    # not have to open a 2000-line dump to see the answer.
                    with open(out, encoding="utf8", errors="replace") as f:
                        text = f.read()
                    for m in re.finditer(r'"(ComputerCraft-Computer-Worker[^"]*)"', text):
                        start = m.start()
                        print(text[start:start + 1200], flush=True)
                except Exception as e:                           # noqa: BLE001
                    print("freeze_watch: jstack failed: %s" % e, flush=True)
        time.sleep(a.poll)


if __name__ == "__main__":
    sys.exit(main())
