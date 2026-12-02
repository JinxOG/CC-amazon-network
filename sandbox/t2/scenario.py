"""T2 scenario runner and run report (spec 6.9).

    python sandbox/t2/scenario.py <scenario.py> [--run-id ID] [--pin SHA] [--install SHA] [--tickrate N] [--keep-running]

A scenario is a Python file in sandbox/t2/scenarios/ defining NAME and steps(ctx). The runner starts a fresh run from the
2026-10-18 world copy, optionally pins the fleet to a commit (the real update path), runs the steps, writes
<run>/report.md and report.json, and stops the run. ctx offers the same verb names as the simulator where Minecraft allows
(ctx.control: see control.py; every state-changing call is listed under INTERVENTIONS), plus:

    ctx.dispatch(TYPE, params)          POST /command to the local bridge
    ctx.tickrate(n)                     game ticks per real second (20 = real time)
    ctx.wait_game(seconds)              until that much GAME time has passed
    ctx.wait_real(seconds)              sample tick time for that many REAL seconds
    ctx.wait_until(cond, game_seconds)  poll cond() every few seconds of real time; returns its value or None
    ctx.expect(ok, message)             a CHECK: PASS or FAIL
    ctx.note(text)                      a line in the report
    ctx.state()                         the bridge's /state as a dict
    ctx.log_lines(substr)               bridge log lines containing substr

The report has the simulator report's sections (code, world, speed, CHECKS, INTERVENTIONS, jobs, ore, tool output) and
NOT STAGED in place of NOT MODELLED.
"""
import datetime
import glob
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(__file__))
import control as ctl  # noqa: E402
import run as runmod  # noqa: E402

REPO = runmod.REPO

NOT_STAGED = [
    "Citadel and Alex's Mobs are left out at speed (the tick-rate mod conflicts with Citadel; Alex's Mobs needs it); at 1x they are present only if a run puts them back (phase 0 report).",
    "Five client-only jars are left out (server/mods-left-out/LEFT_OUT.json). The pack's 8 server-only mods are installed (hash-checked against the pack, docs/superpowers/specs/2026-10-20-t2-server-only-mods.md); five older ones the pack no longer has are not part of the live set.",
    "Needs the control mod (installed on this server): radio loss and latency, chunk unload, turtle move and save/restore, peripheral stall and fail, pause and step. Not available: running Lua on a computer from outside (M7, no clean way exists). Chunk unload releases tickets at Forge level for every mod, but only in the overworld.",
    "At a tick rate above 20 the game clock runs faster than the fleet's real-clock (os.epoch) deadlines: this run shows mechanics, not timeout behaviour.",
    "Exact replay: two runs of the same scenario differ in timing; a timing claim needs at least two runs.",
]

# `command` is NOT in this set: a raw console command is a read or a change depending on its text, so it is split by verb (see world_changing_command).
READ_ONLY = {"computers", "read_disk", "list_disk", "block_data", "get_fuel", "get_slot", "role_of", "gps_hosts", "free_spot",
             "rcon", "harvest_radio", "tick_rate"}

# Console verbs that change the world, a player, a computer or the server. A run that used one of these did not run unaided, so the report must say so
# (the old rule listed `command` as a read, and a run that used fill, setblock and forceload still reported "nobody reached into the run").
CHANGING_VERBS = {"fill", "setblock", "clone", "summon", "kill", "give", "tp", "teleport", "setworldspawn", "spawnpoint", "weather", "difficulty",
                  "effect", "enchant", "attribute", "item", "loot", "place", "ride", "replaceitem", "xp", "experience", "clear", "tag", "team",
                  "scoreboard", "bossbar", "gamemode", "defaultgamemode", "op", "deop", "ban", "ban-ip", "pardon", "kick", "whitelist", "stop",
                  "save-off", "save-on", "setidletimeout", "spreadplayers", "fillbiome", "damage", "jfr", "perf", "reload", "function", "schedule",
                  "tickrate", "forge", "t2"}
# Verbs whose first argument decides: a query word is a read, anything else a change.
READ_SUBCOMMANDS = {
    "data": {"get"},
    "time": {"query"},
    "forceload": {"query"},
    "gamerule": None,                    # `gamerule name` reads, `gamerule name value` sets: decided by the argument count
    "computercraft": {"dump", "view", "track", "tp"},
    "execute": None,                     # decided by the command after `run`
    "worldborder": {"get"},
    "list": None, "seed": None, "help": None, "say": None, "tell": None, "tellraw": None, "msg": None, "me": None, "title": None, "locate": None,
    "scoreboard": None,
}


def world_changing_command(text):
    """True when a console command changes something. `fill`, `setblock`, `clone`, `summon`, `kill`, `give`, `tp`, `data modify|merge|remove`, `time set|add`,
    `forceload add|remove`, `gamerule name value`, `computercraft shutdown|turn-on|queue` and `execute ... run <a changing command>` do; `data get`, `time query`,
    `forceload query`, `computercraft dump`, `list`, `say` and the like do not. An unknown verb counts as a change (better a noisy INTERVENTIONS than a quiet wrong one)."""
    words = (text or "").strip().lstrip("/").split()
    if not words:
        return False
    verb = words[0].lower()
    if verb == "execute":
        if " run " in " " + " ".join(words) + " ":
            tail = " ".join(words).split(" run ", 1)[1]
            return world_changing_command(tail)
        return False                     # `execute if ...` with no `run` is only a test
    if verb == "gamerule":
        return len(words) >= 3
    if verb in ("list", "seed", "help", "say", "tell", "tellraw", "msg", "me", "title", "locate"):
        return False
    if verb in READ_SUBCOMMANDS and READ_SUBCOMMANDS[verb] is not None:
        sub = words[1].lower() if len(words) > 1 else ""
        return sub not in READ_SUBCOMMANDS[verb]
    if verb == "scoreboard":
        return not (len(words) > 2 and words[1].lower() in ("objectives", "players") and words[2].lower() in ("list", "get"))
    if verb == "tickrate":
        return len(words) > 1            # `tickrate` alone reports the rate
    if verb == "forge":
        return len(words) > 1 and words[1].lower() in ("generate", "setdimension", "mods_change")   # tps, track, entity list, dimensions, mods are reads
    if verb == "t2":
        low = [w.lower() for w in words]
        return len(words) > 1 and not (low[-1] in ("status", "list") or low[1:3] == ["chunk", "tickets"])
    return verb in CHANGING_VERBS or verb not in KNOWN_READS


KNOWN_READS = {"forge", "list", "seed", "help", "say", "tell", "tellraw", "msg", "me", "title", "locate", "data", "time", "forceload", "computercraft",
               "execute", "worldborder", "gamerule", "scoreboard", "tickrate", "t2", "debug", "datapack", "publish", "trigger", "recipe", "advancement",
               "playsound", "particle", "stopsound", "w", "teammsg", "tm"}


class Interventions:
    """Wraps a Control: every method that is not a read is recorded with its arguments and the game time."""

    def __init__(self, ctx, control):
        self._ctx, self._c = ctx, control

    def _stamp(self):
        """The game clock for an intervention record, or None when the server cannot answer.

        A VERB TAKEN WHILE THE SERVER IS DOWN CANNOT BE STAMPED, and restart_after_crash is the one whose whole purpose
        is to be called then. Until this existed, `wrapper` built the record by calling game_seconds() first, so that
        call went to a dead server, retried 8 times at 3 s and raised `no game time from the server` -- and because the
        stamp is evaluated while building the dict, the record was never even appended. The restart therefore never ran.

        Three slots of w1_flight_kill_ticket (w1-flight-kill-crash, -crash-b, -crash-c) failed to restart, and each left
        the same signature: ONE "Starting minecraft server"/"Done" pair in logs/latest.log, no java process, and a
        pids.json still naming the killed pid. Being precise about which of them points HERE, because the first two do
        not: their tracebacks are in write_report, which called ctx.game_seconds() unconditionally and so crashed on the
        same dead clock, replacing the scenario's own error and writing no report at all. The restart had already failed
        in both, silently. c8af07e fixed that masking, and crash-c is the first run where the real error surfaced and
        could be attributed to this stamp.

        It survived because prove_verbs.py exercises server_crash/restart_after_crash on a RAW Control: the pair is
        genuinely proven, and was still unusable from any scenario, which all get this wrapper. A proof that bypasses
        the only path callers take proves the verb and not its reachability.

        Losing the TIMESTAMP of an intervention costs a reader one column. Losing the RECORD of it means the report
        claims the fleet was left alone when it was not, so the record is what must survive."""
        try:
            return self._ctx.game_seconds()
        except Exception:                                        # noqa: BLE001 - a dead server is the expected case here
            return None

    def __getattr__(self, name):
        attr = getattr(self._c, name)
        if not callable(attr) or name in READ_ONLY or name.startswith("_"):
            return attr
        if name == "command":
            def command_wrapper(text, *args, **kwargs):
                if world_changing_command(text):
                    self._ctx.interventions.append({"verb": "command", "args": [repr(text)] + [repr(a) for a in args],
                                                    "kwargs": {k: repr(v) for k, v in kwargs.items()}, "game_seconds": self._stamp()})
                return attr(text, *args, **kwargs)
            return command_wrapper

        def wrapper(*args, **kwargs):
            self._ctx.interventions.append({"verb": name, "args": [repr(a) for a in args], "kwargs": {k: repr(v) for k, v in kwargs.items()},
                                            "game_seconds": self._stamp()})
            return attr(*args, **kwargs)
        return wrapper


class Ctx:
    def __init__(self, run_id):
        self.run_id = run_id
        self.run = runmod.run_dir(run_id)
        self.interventions = []
        self.checks = []
        self.notes = []
        self.samples = []      # (real seconds, game ticks, mean tick ms, tickrate)
        self.build = []        # (tickrate, pushBuildMs, rsBuildMs) from /state
        self.rate = 20
        self.t0_real = time.time()
        self.g0 = None
        self.control = Interventions(self, ctl.Control(run_id))
        self._raw = self.control._c

    # -- time and speed -----------------------------------------------------------------------------------------
    def gametime(self):
        # RCON can answer oddly (or time out) while the server is catching up after a long tick: try again before giving up
        last = None
        for attempt in range(8):
            try:
                last = self._raw.command("time query gametime")
                m = re.search(r"(\d+)", last)
                if m:
                    return int(m.group(1))
            except (OSError, RuntimeError):
                self._raw._rcon = None
            time.sleep(3)
        raise RuntimeError("no game time from the server; last reply %r" % (last,))

    def game_seconds(self):
        return round((self.gametime() - self.g0) / 20, 1) if self.g0 is not None else 0

    def tickrate(self, n):
        self.rate = n
        self._raw.command("tickrate %d" % n)
        self.notes.append("game time %.0f s: tick rate set to %d (%.1fx)" % (self.game_seconds(), n, n / 20))

    def sample(self):
        self._raw.run_due(self.game_seconds() * 1000)
        tps = self._raw.command("forge tps")
        m = re.search(r"Overall: Mean tick time: ([\d.]+) ms", tps)
        self.samples.append((time.time(), self.gametime(), float(m.group(1)) if m else None, self.rate))
        try:   # the server computer's own timings, published in /state (compared with the simulator's timings table)
            st = json.loads(runmod.bridge_get("/state", 5))
            self.build.append((self.rate, st.get("pushBuildMs"), st.get("rsBuildMs")))
        except Exception:  # noqa: BLE001
            pass

    def wait_until(self, cond, game_seconds, poll=10):
        start = self.gametime()
        while (self.gametime() - start) / 20 < game_seconds:
            v = cond()
            if v:
                return v
            self.sample()
            time.sleep(poll)
        return cond() or None

    def wait_real(self, seconds, poll=10):
        """Sample the tick time every `poll` real seconds for `seconds` real seconds (for speed steps)."""
        end = time.time() + seconds
        while time.time() < end:
            self.sample()
            time.sleep(poll)

    def wait_game(self, seconds, poll=10):
        self.wait_until(lambda: False, seconds, poll)

    # -- the bridge ---------------------------------------------------------------------------------------------
    POST_GAP_S = 0.003   # central_server drops a command whose (bridge ms stamp, type) it has already seen (isDuplicate)

    def dispatch(self, type_, params=None):
        """POST /command. The bridge stamps each command with Date.now() and central_server ignores a second command of the same
        type with the same stamp as a duplicate: 126 HOLD_TURTLEs posted back to back lost 29 that way (shakeout-fleet-d,
        2026-11-12). So a post starts at least POST_GAP_S after the previous one returned, and no two share a millisecond."""
        self.notes.append("game time %.0f s: POST /command %s %s" % (self.game_seconds(), type_, json.dumps(params or {})))
        last = getattr(self, "_last_post", None)
        if last is not None:
            wait = last + self.POST_GAP_S - time.monotonic()
            if wait > 0:
                time.sleep(wait)
        try:
            return runmod.bridge_post("/command", {"type": type_, "params": params or {}})
        finally:
            self._last_post = time.monotonic()

    def state(self):
        return json.loads(runmod.bridge_get("/state"))

    def log_lines(self, substr=""):
        out = []
        for f in sorted(glob.glob(os.path.join(self.run, "bridge", "logs", "*.txt"))):
            with open(f, encoding="utf8", errors="replace") as h:
                out += [l.rstrip("\n") for l in h if substr in l]
        return out

    def expect(self, ok, message):
        self.checks.append({"ok": bool(ok), "message": message})

    def note(self, text):
        self.notes.append(text)

    def wait_registered(self, count=14, seconds=300):
        return self.wait_until(lambda: len(self.state()["turtles"]) >= count, seconds, poll=5)


def load_scenario(path):
    spec = importlib.util.spec_from_file_location("t2_scenario", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def settle_after_pin(ctx, quiet_game_seconds=120, limit_game_seconds=900):
    """After a pin the server updates, then sends UPDATE_ALL and the turtles update and reboot one after another for a few minutes. A job ordered in that
    window meets rebooting miners (stale re-sends, 'busy' rejections, a recreated zone): ts-10x-1.9.154 lost its ore sector that way (2026-10-28). Wait until
    no node has registered for `quiet_game_seconds` of game time (cap `limit_game_seconds`), and say in the notes how long it took."""
    start = ctx.gametime()
    last_count = len(ctx.log_lines("Registered node_")) + len(ctx.log_lines("Re-registered node_"))
    last_change = start
    while (ctx.gametime() - start) / 20 < limit_game_seconds:
        time.sleep(3)
        n = len(ctx.log_lines("Registered node_")) + len(ctx.log_lines("Re-registered node_"))
        now = ctx.gametime()
        if n != last_count:
            last_count, last_change = n, now
        elif (now - last_change) / 20 >= quiet_game_seconds:
            break
    ctx.note("settled after the pin: no node registered for %d game seconds (waited %d game seconds in all)" % ((ctx.gametime() - last_change) / 20, (ctx.gametime() - start) / 20))


def verify_pinned_bytes(ctx, sha):
    """The pin waits for proto.VERSION, which two commits can share (f25c84c and ff54ed0 are both 1.9.153), so it cannot show the commit's code arrived.
    Compare the files themselves: the server computer's startup.lua against the commit's central_server.lua, and the registered miners' startup.lua
    against ore_turtle.lua. (The world copy also holds computers with fleet roles that are not part of the running fleet; they are not compared:
    for the server, any computer with the SERVER role matching is enough, for miners only the ones registered with the server count.)
    The result goes into the report either way, as a note and a check."""
    crlf, lf = bytes([13, 10]), bytes([10])

    def commit_file(name):
        return subprocess.run(["git", "-C", REPO, "show", "%s:%s" % (sha, name)], capture_output=True, check=True).stdout.replace(crlf, lf)

    # Since 171af0b (W3's disk card) the updater writes every .lua file stripped of comments and indentation, so the commit's file
    # arrives in one of two forms: as committed, or as the commit's own updater strips it. Either is that commit's code.
    updater = commit_file("updater.lua")

    def forms(name):
        raw = commit_file(name)
        if b"__UPDATER_MINIFY_ONLY" not in updater:
            return (raw,)
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "updater.lua"), "wb") as f:
                f.write(updater)
            with open(os.path.join(d, "strip.lua"), "w", encoding="utf-8", newline="\n") as f:
                f.write('_G.__UPDATER_MINIFY_ONLY = true\nlocal m = dofile(arg[1])\nio.write(m(io.read("*a")))\n')
            out = subprocess.run(["lua", os.path.join(d, "strip.lua"), os.path.join(d, "updater.lua")], input=raw,
                                 capture_output=True, check=True).stdout
        return (raw, out.replace(crlf, lf))

    results = []
    try:
        want_server, want_miner = forms("central_server.lua"), forms("ore_turtle.lua")
        servers = [i for i in sorted(ctx._raw.computers()) if (ctx._raw.role_of(i) or "").strip().upper() == "SERVER"]
        same_servers = [i for i in servers if ctx._raw.read_disk(i, "startup.lua").replace(crlf, lf) in want_server]
        results.append(("SERVER", same_servers[0] if same_servers else (servers[0] if servers else None), bool(same_servers)))
        for node, t in sorted(ctx.state().get("turtles", {}).items()):
            if (t.get("role") or "").upper() == "MINER":
                cid = int(node.replace("node_", ""))
                ok = ctx._raw.read_disk(cid, "startup.lua").replace(crlf, lf) in want_miner
                results.append(("MINER", cid, ok))
    except (subprocess.CalledProcessError, OSError, ValueError) as e:
        ctx.note("pinned code check could not run: %s" % e)
        return
    for role, cid, ok in results:
        ctx.note("pinned code check: %s #%s startup.lua %s commit %s" % (role, cid, "IS byte-identical to" if ok else "DIFFERS from", sha[:7]))
    ctx.expect(bool(results) and all(r[2] for r in results), "the pinned commit's code is what is on the server and the registered miners (%s)" % ", ".join(
        "%s #%s %s" % (r, c, "same" if ok else "DIFFERENT") for r, c, ok in results))


def host_snapshot(label, ctx):
    """One line in the report's notes about what else the PC is doing: CPU load, and the CPU seconds so far of every interpreter / game / bridge process
    (a simulator or a mutation run sharing the machine made a 1x run inconclusive on 2026-10-27, and nothing in the report said so)."""
    ps = ("$l=(Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average; "
          "$p=Get-Process | Where-Object { $_.ProcessName -match '^(lua52|luajit|java|node|python)' } | "
          "Group-Object ProcessName | ForEach-Object { $_.Name + ' x' + $_.Count + ' cpu=' + [int](($_.Group | Measure-Object CPU -Sum).Sum) + 's' }; "
          "'load=' + $l + '%; ' + ($p -join '; ')")
    try:
        out = subprocess.run(["powershell", "-NoProfile", "-Command", ps], capture_output=True, text=True, timeout=60).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        out = "(could not read)"
    ctx.note("host %s: %s" % (label, out))


def keep_whole(text, limit=80000):
    """A tool's output is kept whole. Only when it is over `limit` characters are the middle lines dropped (the head, where a verdict's sections
    start, and the tail, where the verdict ends, are both kept, with a marker); the old rule kept just the last 6000 characters and cut the
    start of gate_check mid-sentence."""
    if len(text) <= limit:
        return text
    half = limit // 2
    return text[:half] + chr(10) + "[... %d characters left out of the middle ...]" % (len(text) - limit) + chr(10) + text[-half:]


def tools_output(since_iso):
    out = {}
    env = dict(os.environ, BRIDGE_URL="http://127.0.0.1:3000", PYTHONIOENCODING="utf-8")
    for tool in ("gate_check", "ack_loss"):
        try:
            p = subprocess.run([sys.executable, os.path.join(REPO, "tools", tool + ".py"), since_iso], capture_output=True,
                               text=True, encoding="utf-8", errors="replace", env=env, timeout=300)
            out[tool] = {"exit": p.returncode, "output": keep_whole(p.stdout + p.stderr)}
        except Exception as e:  # noqa: BLE001
            out[tool] = {"exit": None, "output": "could not run: %s" % e}
    return out


def job_summary(ctx):
    lines = ctx.log_lines()
    keys = ("Dispatched job", "Zone job_", "done by", "Job complete", "permanently failed", "Mine zone", "survey complete", "mine complete")
    jobs = [l for l in lines if any(k in l for k in keys)]
    done = [l for l in lines if "done by" in l and "Sector" in l or "Survey (" in l and "done by" in l]
    ore = 0
    for l in lines:
        m = re.search(r"Sector \(.*?\) done by \S+ . (\d+) ore mined", l)
        if m:
            ore += int(m.group(1))
    problems = [l for l in lines if re.search(r"\b(ERROR|FATAL)\b|unreachable|NEEDS HANDS|stuck", l)]
    return {"job_lines": jobs, "sector_done_lines": len(done), "ore_from_sector_lines": ore, "problem_lines": problems[:40], "problem_count": len(problems)}


def t2_summary(ctx):
    """What the control mod recorded (files under <run>/t2control, status from the mod); None when it did not log anything."""
    status = ctx._raw.t2_status()
    if not status["radio"].get("written") and not status["events"].get("written") and not status["interventions"].get("written"):
        return None
    radio = ctx._raw.t2_lines("radio")
    events = ctx._raw.t2_lines("events")
    by_channel = {}
    for l in radio:
        key = "channel 1 (to server)" if l["channel"] == 1 else "channel 2 (broadcast)" if l["channel"] == 2 else             "channel 3-5" if l["channel"] in (3, 4, 5) else "private 1000+id" if 1000 <= l["channel"] < 66000 and l["channel"] != 65534 else "other %d" % l["channel"]
        by_channel[key] = by_channel.get(key, 0) + 1
    by_event = {}
    for e in events:
        by_event[e["event"]] = by_event.get(e["event"], 0) + 1
    outcomes = {}
    for l in radio:
        outcomes[l["outcome"]] = outcomes.get(l["outcome"], 0) + 1
    return {"status": status, "radio_lines": len(radio), "radio_by_channel": by_channel, "radio_outcomes": outcomes,
            "event_lines": len(events), "events_by_name": dict(sorted(by_event.items(), key=lambda kv: -kv[1])[:12]),
            "interventions": ctx._raw.t2_lines("interventions")}


def forge_version(run):
    base = os.path.join(run, "libraries", "net", "minecraftforge", "forge")
    try:
        return ", ".join(sorted(os.listdir(base)))
    except OSError:
        return "unknown"


def intervention_line(i):
    """One INTERVENTIONS row. `game ? s` is a reading in its own right, not a gap: the clock could not be read because the
    server was DOWN when this verb was taken, which is true of every verb whose job is to bring it back."""
    return "game %s s: %s(%s)" % ("?" if i["game_seconds"] is None else "%.0f" % i["game_seconds"], i["verb"],
                                  ", ".join(i["args"] + ["%s=%s" % kv for kv in i["kwargs"].items()]))


def final_game_seconds(ctx):
    """(game seconds since the start, a note or None). NEVER RAISES (W1, 2026-12-01): a server that does not answer at the end
    -- a scenario that kills it on purpose, or one that never came back -- made write_report raise, and the run wrote no
    report and lost its notes. Then the last tick sample stands in, and the note says so."""
    try:
        return ctx.game_seconds(), None
    except Exception as ex:  # noqa: BLE001
        s = getattr(ctx, "samples", None) or []
        g0 = getattr(ctx, "g0", None)
        if s and g0 is not None:
            secs = round((s[-1][1] - g0) / 20, 1)
            return secs, ("TRUNCATED: the server did not answer at the end (%s); game time is the last tick sample's, %.0f s"
                          % (ex, secs))
        return 0, "TRUNCATED: the server did not answer at the end (%s) and no tick sample was taken: game time unknown" % ex


def emergency_report(ctx, error, why):
    """report_emergency.json: what the run knew when write_report itself failed -- its checks, notes and interventions -- so
    a scenario that kills the server on purpose never ends with nothing on disk. Never raises."""
    try:
        with open(os.path.join(ctx.run, "report_emergency.json"), "w", encoding="utf8") as f:
            json.dump({"why": "write_report failed: %s: %s" % (type(why).__name__, why), "error": error,
                       "checks": getattr(ctx, "checks", None), "notes": getattr(ctx, "notes", None),
                       "interventions": getattr(ctx, "interventions", None)}, f, indent=1, default=repr)
        print("REPORT FAILED (%s: %s): checks and notes saved in report_emergency.json" % (type(why).__name__, why))
    except Exception as ex:  # noqa: BLE001
        print("REPORT FAILED and so did the emergency copy: %s / %s" % (why, ex))


def write_report(ctx, scenario, pin, error, since_iso, tools, started_wall):
    summary = job_summary(ctx)
    seconds = time.time() - ctx.t0_real
    game_total, gnote = final_game_seconds(ctx)
    if gnote:
        ctx.notes.append(gnote)
    mean_speed = round(game_total / seconds, 2) if seconds else None
    src = open(os.path.join(ctx.run, "bridge", "BRIDGE_SOURCE.txt")).read().strip().replace("\n", "; ")
    rep = {"scenario": scenario.NAME, "run": ctx.run, "started": started_wall, "pinned_commit": pin, "forge": forge_version(ctx.run), "control_mod": getattr(ctx, "t2", None), "bridge_source": src,
           "world": "worlds/unpacked/2026-10-18_1700 (copied)", "game_seconds": game_total, "real_seconds": round(seconds),
           "mean_speed_x": round(mean_speed / 1, 2) if mean_speed else None, "samples": len(ctx.samples),
           "checks": ctx.checks, "interventions": ctx.interventions, "notes": ctx.notes, "jobs": summary,
           "tools": tools, "error": error, "not_staged": NOT_STAGED,
           "speed_steps": []}
    # speed per tick-rate step, from the samples
    by_rate = {}
    for (t, g, ms, r) in ctx.samples:
        by_rate.setdefault(r, []).append((t, g, ms))
    for r, rows in sorted(by_rate.items()):
        if len(rows) >= 2:
            dt, dg = rows[-1][0] - rows[0][0], rows[-1][1] - rows[0][1]
            mss = [x[2] for x in rows if x[2] is not None]
            rep["speed_steps"].append({"tickrate": r, "speed_x": round(dg / dt / 20, 2) if dt > 0 else None,
                                       "mean_tick_ms": round(sum(mss) / len(mss), 2) if mss else None,
                                       "max_tick_ms": max(mss) if mss else None, "samples": len(rows)})
    def median(xs):
        xs = sorted(x for x in xs if isinstance(x, (int, float)) and x >= 0)
        return xs[len(xs) // 2] if xs else None
    rep["server_build_ms"] = {str(r): {"pushBuildMs_median": median([b[1] for b in ctx.build if b[0] == r]),
                                       "rsBuildMs_median": median([b[2] for b in ctx.build if b[0] == r]),
                                       "samples": sum(1 for b in ctx.build if b[0] == r)} for r in sorted({b[0] for b in ctx.build})}
    with open(os.path.join(ctx.run, "report.json"), "w") as f:
        json.dump(rep, f, indent=1)
    o = ["# T2 run report: %s" % scenario.NAME, "",
         "- Run folder: %s" % ctx.run, "- Started: %s" % started_wall,
         "- Fleet code: %s" % (("pinned to " + pin) if pin else ("copied from " + str(getattr(ctx, "install", None))) if getattr(ctx, "install", None) else "as installed on the computers of the world copy"),
         "- Forge: %s; mods in the server folder: %d" % (forge_version(ctx.run), len(os.listdir(os.path.join(ctx.run, "mods")))),
         "- Bridge: real server.js (%s)" % src, "- World: %s" % rep["world"],
         "- Game time %.0f s (%.2f h) in %d s of real time: **mean speed %sx**" % (game_total, game_total / 3600, seconds, mean_speed),
         "- Samples of tick time: %d" % len(ctx.samples), ""]
    if error:
        o += ["**The scenario stopped with an error:** `%s`" % error, ""]
    o += ["## Speed per tick-rate step", "", "| tick rate | speed | mean tick ms | max tick ms | samples |", "|---|---|---|---|---|"]
    for s in rep["speed_steps"]:
        o.append("| %s | %sx | %s | %s | %s |" % (s["tickrate"], s["speed_x"], s["mean_tick_ms"], s["max_tick_ms"], s["samples"]))
    if rep["server_build_ms"]:
        o += ["", "## Server computer timings (from /state; compare the simulator's timings table)", "", "| tick rate | pushBuildMs median | rsBuildMs median | samples |", "|---|---|---|---|"]
        o += ["| %s | %s | %s | %s |" % (r, v["pushBuildMs_median"], v["rsBuildMs_median"], v["samples"]) for r, v in rep["server_build_ms"].items()]
    o += ["", "## CHECKS", ""]
    o += ["- %s %s" % ("PASS" if c["ok"] else "FAIL", c["message"]) for c in ctx.checks] or ["(none)"]
    o += ["", "## INTERVENTIONS", ""]
    if ctx.interventions:
        o += ["Verbs that changed the world or a computer during the run. A report with interventions is not evidence the fleet works unaided "
              "unless the intervention is the test.", ""]
        o += ["- " + intervention_line(i) for i in ctx.interventions]
    else:
        o.append("None. Nobody reached into the run.")
    o += ["", "## Jobs and ore", "", "- Sector lines logged as done: %d" % summary["sector_done_lines"],
          "- Ore reported by the sector lines: %d" % summary["ore_from_sector_lines"], "- Problem lines: %d" % summary["problem_count"], ""]
    o += ["```"] + [l[:200] for l in summary["job_lines"][:60]] + ["```"]
    if summary["problem_lines"]:
        o += ["", "Problem lines (first 40):", "```"] + [l[:200] for l in summary["problem_lines"]] + ["```"]
    o += ["", "## Notes", ""] + ["- " + n for n in ctx.notes[-80:]]
    t2 = getattr(ctx, "t2", None)
    if t2 and "error" not in t2:
        o += ["", "## Control mod logs (<run>/t2control/)", "",
              "- radio.jsonl: %d lines (written %d, dropped %d); outcomes %s" % (t2["radio_lines"], t2["status"]["radio"]["written"], t2["status"]["radio"]["dropped"], t2["radio_outcomes"]),
              "- radio lines by channel: %s" % t2["radio_by_channel"],
              "- events.jsonl: %d lines (written %d, dropped %d); most frequent events %s" % (t2["event_lines"], t2["status"]["events"]["written"], t2["status"]["events"]["dropped"], t2["events_by_name"]),
              "- The event log shows what was QUEUED to each computer; whether the program consumed it, or a filtered yield ate it, is not visible there.",
              "- interventions.jsonl: %d line(s)" % len(t2["interventions"])]
    elif t2:
        o += ["", "## Control mod logs", "", "could not be read: %s" % t2["error"]]
    for tool, r in tools.items():
        o += ["", "## %s" % tool, "", "exit code %s" % r["exit"], "", "```", r["output"].strip(), "```"]
    o += ["", "## NOT STAGED", "", "Things this run could not exercise. A pass here says nothing about them:", ""]
    o += ["- " + n for n in NOT_STAGED]
    with open(os.path.join(ctx.run, "report.md"), "w", encoding="utf8") as f:
        f.write("\n".join(o) + "\n")
    return rep


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        sys.exit(2)
    opt = lambda k, d=None: args[args.index(k) + 1] if k in args else d  # noqa: E731
    scenario = load_scenario(args[0])
    run_id = opt("--run-id") or "%s-%s" % (scenario.NAME, time.strftime("%m%d-%H%M%S"))
    pin = opt("--pin")
    t2logs = "--t2logs" in args
    tick = int(opt("--tickrate", 0)) or None
    started = time.strftime("%Y-%m-%d %H:%M:%S")
    since_iso = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    install = opt("--install")
    runmod.start(run_id, install=install)
    ctx = Ctx(run_id)
    ctx.install = install
    ctx.pin = pin
    ctx.t2logs = t2logs        # the shakeout scheduler turns the mod's logs on again after each restart it makes
    error = None
    try:
        ctx.wait_registered()
        ctx.g0 = ctx.gametime()
        ctx.t0_real = time.time()
        if install:
            ctx.note("fleet code copied from commit %s straight onto the computers before boot (not the update path)" % install)
        if pin:
            runmod.pin(run_id, pin)
            ctx.note("fleet pinned to %s through the real update path" % pin)
            verify_pinned_bytes(ctx, pin)
            settle_after_pin(ctx)
        host_snapshot("at start", ctx)
        if t2logs:
            ctx._raw.radio_log("on")
            ctx._raw.events_log("on")
            ctx.note("control mod: radio log and event log on")
        if tick:
            ctx.tickrate(tick)
        scenario.steps(ctx)
    except (Exception, SystemExit) as e:  # noqa: BLE001 - run.pin raises SystemExit on a timeout; the report and the stop must still happen
        error = "%s: %s" % (type(e).__name__, e)
    host_snapshot("at end", ctx)
    tools = tools_output(since_iso)
    try:
        ctx.t2 = t2_summary(ctx)
    except Exception as e:  # noqa: BLE001 - the report must still be written
        ctx.t2 = {"error": str(e)}
    try:
        write_report(ctx, scenario, pin, error, since_iso, tools, started)
    except Exception as e:  # noqa: BLE001 - W1, 2026-12-01: a report that cannot be written must not lose the notes, nor the stop
        emergency_report(ctx, error, e)
    if "--keep-running" not in args:
        runmod.stop(run_id)
    # A scenario's own work for after the game server is stopped (the shakeout report reads a day of logs: not while the
    # server still holds its memory). Its failure is printed, never raised: the run's report is already written.
    after = getattr(scenario, "after_stop", None)
    if after is not None:
        try:
            print("after_stop:", after(ctx))
        except Exception as e:  # noqa: BLE001
            print("after_stop failed: %s: %s" % (type(e).__name__, e))
    print("report:", os.path.join(ctx.run, "report.md"))
    if error:
        print("ERROR", error)
        sys.exit(1)


if __name__ == "__main__":
    main()
