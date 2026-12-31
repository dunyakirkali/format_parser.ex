"""Run from repository root with python3 experiments/tga/evaluate.py."""
import os
import random
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

FIELDS = "width_px height_px image_type pixel_depth x_origin y_origin id_length alpha_bits top_origin right_origin".split()


def corpus(seed):
    rng = random.Random(seed)
    for i in range(100):
        kind = (2, 3, 10, 11)[i % 4]
        depth = 8 if kind in (3, 11) else rng.choice([24, 32])
        w, h = rng.randint(1, 128), rng.randint(1, 128)
        x, y = rng.randrange(512), rng.randrange(512)
        ident = bytes(range(rng.randrange(16)))
        alpha = 8 if depth == 32 else 0
        top, right = rng.randrange(2), rng.randrange(2)
        desc = alpha + top * 32 + right * 16
        header = struct.pack("<BBB5xHHHHBB", len(ident), 0, kind, x, y, w, h, depth, desc)
        pixel = bytes([i]) * (depth // 8)
        row = bytes([127 + w]) + pixel if kind >= 10 else pixel * w
        yield header + ident + row * h, [w, h, kind, depth, x, y, len(ident), alpha, top, right]


def score(expected, results):
    assert len(expected) == len(results) == 100
    hits = [0] * len(FIELDS)
    returned = valid = 0
    times = []
    for truth, (ok, us, values) in zip(expected, results):
        assert len(values) == len(FIELDS)
        valid += ok
        times.append(us)
        for j, (a, b) in enumerate(zip(truth, values)):
            if ok and b is not None:
                returned += 1
                hits[j] += a == b
    coverage = sum(n == 100 for n in hits)
    accuracy = sum(hits) / max(returned, 1)
    p95 = sorted(times)[94]
    print(dict(zip(FIELDS, hits)), "recognized", valid, "coverage", coverage,
          "accuracy", accuracy, "p95_us", p95)
    return coverage >= 9 and min(hits[:2]) == 100 and accuracy >= .99 and valid >= 99 and p95 < 2000000


def main():
    cases = list(corpus(int(os.environ.get("TGA_SEED", "42"))))
    truth = [values for _, values in cases]
    if "--self-test" in sys.argv:
        for missing in (0, 1, 2):
            rows = [(True, 1, v[:10-missing] + [None]*missing) for v in truth]
            assert score(truth, rows) == (missing <= 1)
        assert not score(truth, [(True, 1, v[:-1]+[9]) for v in truth])
        assert not score(truth, [(True, 2000000, v) for v in truth])
        return
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for i, (data, _) in enumerate(cases):
            (root / str(i)).write_bytes(data)
            (root / str(100+i)).write_bytes(data[:i % 18])
        subprocess.run(["mix", "run", str(Path(__file__).with_name("probe.exs")), tmp],
                       check=True, timeout=300)
        rows = (root / "results").read_text().splitlines()
        assert len(rows) == 200
        results = []
        for i, line in enumerate(rows):
            status, us, *fields = line.split(",")
            if status == "crash" or (i >= 100 and status == "ok"):
                raise SystemExit(f"unsafe result at case {i}")
            if i < 100:
                results.append((status == "ok", int(us),
                                [None if x == "-" else int(x) for x in fields]))
        if not score(truth, results):
            raise SystemExit(1)


if __name__ == "__main__":
    main()
