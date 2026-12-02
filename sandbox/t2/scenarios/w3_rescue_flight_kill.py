"""W3, the fleet rescue on the real game: W1's flight-kill staging (sandbox/t2/scenarios/w1_flight_kill_ticket.py) with a
rescue EXPECTED (the Head Engineer: "a T2 arm, the crash-d staging with a rescue expected").

W1's scenario stages one miner flying ALONE on a sky lane far east, with nothing else holding its chunk, and kills the
Minecraft process with NO SAVE (Control.server_crash). On code without the rescue that miner is stranded for good
(w1-flight-kill-crash-d). This runs W1's steps unchanged -- its staging checks and its recording -- and then expects the
fleet rescue to bring it back:

  CHECKS: the server logged a STRANDED line; it sent a rescue to a support; the rescuer came home to a dock; and EITHER
  it heard the turtle again, told the rescuer it is done and no rescue failed, OR the turtle is gone from the SAVED world
  (its docked siblings found there, as the control), the rescue ended in NEEDS HANDS and its job went back to the queue.

Pin a commit with the rescue (w3-rescue) and master. --tickrate 20 (live speed). Start freeze_watch.py beside it.
"""
import datetime
import importlib.util
import os
import re
import subprocess
import sys

NAME = "w3_rescue_flight_kill"
SCAN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scan_world_for_computer.py")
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
    # TWO REAL OUTCOMES (2026-12-02). An unsaved kill deletes some flying turtles from the world: w1-wake-b's node_183 and
    # replay-k's 269/449/461/487 are in no saved chunk, replay-k's four late ones are. Which one this is, the SAVED WORLD
    # says -- never the rescue's own result, or a rescue that fails on a turtle that is there would pass.
    def ended():
        return since("%s heard again -- rescuer" % staged) or [l for l in since("NEEDS HANDS: %s" % staged) if "rescue_failed" in l]
    ctx.wait_until(ended, 1800)
    heard = since("%s heard again -- rescuer" % staged)
    if heard:
        ctx.note("OUTCOME: the turtle survived the kill and was rescued")
        ctx.expect(True, "%s was heard again and its rescuer told (%s)" % (staged, heard[0][-120:]))
        failed = since("rescue_failed")
        ctx.expect(not failed, "no rescue failed (%d: %s)" % (len(failed), failed[0][-120:] if failed else ""))
    else:
        ctx.control.command("save-all flush")
        ctx.wait_real(20)
        others = [n.replace("node_", "") for n, x in (ctx.state().get("turtles") or {}).items()
                  if n != staged and (x.get("role") or "").upper() == "MINER" and _at_dock(x)][:4]
        ids = [staged.replace("node_", "")] + others
        out = subprocess.run([sys.executable, "-X", "utf8", SCAN, ctx.control.world, ",".join(ids)],
                             capture_output=True, text=True, timeout=1200).stdout
        at = dict(re.findall(r"^ComputerId (\d+)\s+(.*)$", out, re.M))
        for k in ids:
            ctx.note("saved world: computer %s %s" % (k, at.get(k)))
        # THE CONTROL: docked miners that are there must be found, or an absence means nothing.
        found = [k for k in others if (at.get(k) or "").startswith("in ")]
        ctx.expect(len(others) > 0 and len(found) == len(others), "the scan finds the docked miners that are there (%d of %d)" % (len(found), len(others)))
        gone = (at.get(ids[0]) or "").startswith("NOT PRESENT")
        ctx.note("OUTCOME: the kill DELETED the turtle from the world" if gone else "OUTCOME: the turtle is in the world and was never heard")
        ctx.expect(gone, "%s was never heard, and is gone from the saved world (%s)" % (staged, at.get(ids[0])))
        hands = [l for l in since("NEEDS HANDS: %s" % staged) if "rescue_failed" in l]
        ctx.expect(bool(hands), "its rescue ended in NEEDS HANDS (%s)" % (hands[0][-120:] if hands else "nothing"))
        back = [l for l in since("back to queue (from %s" % staged)]
        ctx.expect(bool(back), "and its job went back to the queue (%s)" % (back[0][-120:] if back else "nothing"))
    if rescuer:
        home = ctx.wait_until(lambda: _at_dock((ctx.state().get("turtles") or {}).get(rescuer) or {}), 1800)
        x = (ctx.state().get("turtles") or {}).get(rescuer) or {}
        ctx.expect(bool(home), "the rescuer %s came home to its dock (%s,%s,%s)" % (rescuer, x.get("x"), x.get("y"), x.get("z")))
