"""Is there a block entity with ComputerId 183 anywhere in the saved world? W3's question, answered offline.

w1-wake-b's live search found 30 computers along the loaded flight corridor, six of them OFF, and no node_183. That
rules out "an off computer is invisible to the registry" but not "it is somewhere I did not load". This reads the
SAVED REGION FILES directly, so nothing has to be loaded and nothing can hide: if a chunk on disk holds a block
entity with ComputerId 183, this finds it.

No NBT library needed, and no full parse. A block entity's id is a TAG_Int named "ComputerId", which in NBT on disk is
exactly the bytes 0x03, a big-endian 2-byte name length (10), "ComputerId", then a 4-byte big-endian value. Searching
decompressed chunk data for that pattern is unambiguous.

It also prints each lane chunk's LastUpdate (a TAG_Long of the world tick when the chunk was last saved), which is
the comparison W3 asked for: a turtle moving between chunks at the moment of an unsaved kill is a case they have seen
go the other way, with the same turtle saved in two chunks.
"""
import glob
import os
import struct
import zlib

import argparse

CID = b"\x03\x00\x0aComputerId"
LAST = b"\x04\x00\x0aLastUpdate"

# NOTHING AT IMPORT TIME BUT THE CONSTANTS AND chunks_of. A scenario imports this module to reuse the one definition
# of the byte pattern and the region reader, and a module that parsed argv on import would blow up the moment it was
# imported by anything with its own arguments -- silently, if the caller wrapped the import in a try.
WORLD = None
WANT = set()
LANE_Z_CHUNK = None
LANE_X_CHUNKS = range(8, 30)


def _parse_args():
    global WORLD, WANT, LANE_Z_CHUNK, LANE_X_CHUNKS
    ap = argparse.ArgumentParser(description="Find which saved chunks hold a given ComputerCraft computer id.")
    ap.add_argument("world", help="path to a saved world folder (the one containing region/)")
    ap.add_argument("ids", help="comma-separated computer ids to look for, e.g. 183,179,181,182")
    ap.add_argument("--lane-z-chunk", type=int, default=None, help="print LastUpdate for chunks at this z-chunk")
    ap.add_argument("--lane-x-chunks", default="8:30", help="x-chunk range for --lane-z-chunk, as first:last")
    a = ap.parse_args()
    WORLD = a.world
    WANT = set(int(s) for s in a.ids.split(",") if s.strip())
    LANE_Z_CHUNK = a.lane_z_chunk
    LANE_X_CHUNKS = range(*(int(v) for v in a.lane_x_chunks.split(":")))


def chunks_of(path):
    """Yields (chunk_x, chunk_z, decompressed_bytes) for every chunk present in a .mca."""
    base = os.path.basename(path).split(".")
    rx, rz = int(base[1]), int(base[2])
    with open(path, "rb") as f:
        header = f.read(4096)
        if len(header) < 4096:                  # a truncated or empty region file: nothing to read
            return
        for i in range(1024):
            entry = header[i * 4:i * 4 + 4]
            off, sectors = struct.unpack(">I", b"\x00" + entry[:3])[0], entry[3]
            if not off or not sectors:
                continue
            f.seek(off * 4096)
            length = struct.unpack(">I", f.read(4))[0]
            comp = f.read(1)[0]
            data = f.read(length - 1)
            try:
                raw = zlib.decompress(data) if comp == 2 else data
            except zlib.error:
                continue
            yield rx * 32 + (i % 32), rz * 32 + (i // 32), raw


def main():
    found = {}
    scanned = 0
    lane_updates = {}
    for path in sorted(glob.glob(os.path.join(WORLD, "region", "*.mca"))):
        for cx, cz, raw in chunks_of(path):
            scanned += 1
            at = 0
            while True:
                at = raw.find(CID, at)
                if at < 0:
                    break
                val = struct.unpack(">i", raw[at + len(CID):at + len(CID) + 4])[0]
                if val in WANT:
                    found.setdefault(val, []).append((cx, cz, os.path.basename(path)))
                at += 1
            if LANE_Z_CHUNK is not None and cz == LANE_Z_CHUNK and cx in LANE_X_CHUNKS:
                u = raw.find(LAST)
                lane_updates[cx] = struct.unpack(">q", raw[u + len(LAST):u + len(LAST) + 8])[0] if u >= 0 else None

    print("chunks scanned across the whole saved world: %d" % scanned)
    print()
    for cid in sorted(WANT):
        where = found.get(cid)
        print("ComputerId %-4d %s" % (cid, ("in %d chunk(s): %s" % (len(where), where[:4])) if where
                                      else "NOT PRESENT IN ANY SAVED CHUNK"))
    print()
    if LANE_Z_CHUNK is None:
        return
    print("chunks at z-chunk %d, their LastUpdate (world tick when last saved):" % LANE_Z_CHUNK)
    for cx in sorted(lane_updates):
        print("   chunk %3d,%d  LastUpdate=%s" % (cx, LANE_Z_CHUNK, lane_updates[cx]))


if __name__ == "__main__":
    _parse_args()
    main()
