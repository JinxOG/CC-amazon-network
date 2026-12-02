import glob, json, os, struct, sys, zlib
from multiprocessing import Pool
BASE = "G:/TurtleOS-Sandbox/testserver/runs/"
RUNS = ["shakeout-24h-b"] + ["shakeout-payload-" + c for c in "bcdeghij"] + ["shakeout-replay-k"]
CID = b"\x03\x00\x0aComputerId"

def fleet(run):
    burst = None
    for l in open(BASE + run + "/shakeout/faults.jsonl", encoding="utf8"):
        r = json.loads(l)
        if r.get("fault") == "restart_burst5" and r.get("phase") == "start":
            burst = r["wall_ms"]
    roles, last, t0, end = {}, {}, None, 0
    for l in open(BASE + run + "/shakeout/state.jsonl", encoding="utf8"):
        s = json.loads(l)
        if "header" in s:
            t0 = s["header"]["t0_epoch_ms"]; continue
        if not s.get("turtles"): continue
        t = (s.get("updatedAt") or 0) - t0
        end = max(end, t)
        for n, e in s["turtles"].items():
            if e.get("role") in ("MINER", "DELIVERY", "SUPPORT"):
                if t <= burst:
                    roles[int(n.split("_")[1])] = e["role"]
                    on = (e.get("x"), e.get("z")) == (e.get("dockX"), e.get("dockZ"))
                    last[int(n.split("_")[1])] = (e.get("x"), e.get("y"), e.get("z"), on)
    return roles, last, burst, end

def scan(run):
    roles, last, burst, end = fleet(run)
    found, chunks = {}, 0
    for p in glob.glob(BASE + run + "/world/region/*.mca"):
        d = open(p, "rb").read()
        if len(d) < 4096: continue
        rx, rz = map(int, os.path.basename(p).split(".")[1:3])
        for i in range(1024):
            off, sec = struct.unpack(">I", b"\0" + d[i*4:i*4+3])[0], d[i*4+3]
            if not off or not sec: continue
            o = off * 4096
            n = struct.unpack(">I", d[o:o+4])[0]
            try:
                raw = zlib.decompress(d[o+5:o+4+n]) if d[o+4] == 2 else d[o+5:o+4+n]
            except zlib.error:
                continue
            chunks += 1
            at = raw.find(CID)
            while at >= 0:
                v = struct.unpack(">i", raw[at+len(CID):at+len(CID)+4])[0]
                if v in roles:
                    found.setdefault(v, []).append((rx*32 + i % 32, rz*32 + i//32))
                at = raw.find(CID, at + 1)
    gone = [(i, roles[i], last[i]) for i in sorted(roles) if i not in found]
    cop = [(i, roles[i], found[i]) for i in sorted(found) if len(found[i]) > 1]
    out = sum(1 for i in roles if not last[i][3])
    return run, len(roles), out, round(burst/60000), round(end/60000), chunks, gone, cop

if __name__ == "__main__":
    with Pool(4) as p:
        for r in p.imap_unordered(scan, RUNS):
            print(json.dumps(r), flush=True)
