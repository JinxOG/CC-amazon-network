"""W3, the fleet rescue on the real game: W1's flight-kill staging (sandbox/t2/scenarios/w1_flight_kill_ticket.py) with a
rescue EXPECTED (the Head Engineer: "a T2 arm, the crash-d staging with a rescue expected").

W1's scenario stages one miner flying ALONE on a sky lane far east, with nothing else holding its chunk, and kills the
Minecraft process with NO SAVE (Control.server_crash). On code without the rescue that miner is stranded for good
(w1-flight-kill-crash-d). This runs W1's steps unchanged -- its staging checks and its recording -- and then expects the
fleet rescue to bring it back:

  CHECKS: the server logged a STRANDED line; it sent a rescue to a support; it heard a stranded turtle again and told
  the rescuer it is done; the rescuer came home to a dock; no "rescue_failed".

Pin a commit with the rescue (w3-rescue) and master. --tickrate 20 (live speed). Start freeze_watch.py beside it.
"""
import datetime
import importlib.util
import os
import re

NAME = "w3_rescue_flight_kill"
_spec = importlib.util.spec_from_file_location("w1_flight_kill_ticket",
                                               os.path.join(os.path.dirname(os.path.abspath(__file__)), "w1_flight_kill_ticket.py"))
_w1 = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_w1)


def now_iso():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")


def _at_dock(t):
    return t.get("x") is not None and t.get("x") == t.get("dockX") and t.get("z") == t.get("dockZ") and t.get("y") == 67


def steps(ctx):
    t0 = now_iso()
    _w1.steps(ctx)
    # THE STAGED TURTLE, BY NAME (w3-rescue-flight-kill-a): a stray in the world (node_178, booting v1.9.148 on its own)
    # made "any STRANDED line" and "heard again" pass for a turtle nobody staged. W1's staging check names it:
    # "... (183 at (211, 200, -2813))".
    staged = None
    for c in ctx.checks:
        m = re.search(r"\((\d+) at \((-?\d+), (-?\d+), (-?\d+)\)\)", c.get("message", ""))
        if c.get("message", "").startswith("a miner is in flight") and m:
            staged = "node_" + m.group(1)
            break
    ctx.expect(staged is not None, "the staged miner is named by W1's staging (%s)" % staged)
    if not staged:
        return

    def since(needle):
        return [l for l in ctx.log_lines(needle) if l[:19] >= t0]

    stranded = ctx.wait_until(lambda: since("STRANDED: %s " % staged), 600)
    ctx.expect(bool(stranded), "the server found %s stranded (%s)" % (staged, stranded[0][-120:] if stranded else "nothing"))
    rescue = ctx.wait_until(lambda: [l for l in since("Rescue job_") if (" for %s" % staged) in l or ("," + staged) in l], 600)
    ctx.expect(bool(rescue), "and sent a rescue for it (%s)" % (rescue[0][-120:] if rescue else "nothing"))
    rescuer = None
    if rescue:
        m = re.search(r"-> (node_\d+) for", rescue[0])
        rescuer = m.group(1) if m else None
    heard = ctx.wait_until(lambda: since("%s heard again -- rescuer" % staged), 1800)
    ctx.expect(bool(heard), "%s was heard again and its rescuer told (%s)" % (staged, heard[0][-120:] if heard else "nothing"))
    if rescuer:
        home = ctx.wait_until(lambda: _at_dock((ctx.state().get("turtles") or {}).get(rescuer) or {}), 1800)
        t = (ctx.state().get("turtles") or {}).get(rescuer) or {}
        ctx.expect(bool(home), "the rescuer %s came home to its dock (%s,%s,%s)" % (rescuer, t.get("x"), t.get("y"), t.get("z")))
    failed = since("rescue_failed")
    ctx.expect(not failed, "no rescue failed (%d: %s)" % (len(failed), failed[0][-120:] if failed else ""))
