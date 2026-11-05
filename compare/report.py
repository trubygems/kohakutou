#!/usr/bin/env python3
"""Merges each tool's sizes, build time and check results into results/summary.tsv."""
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
rows = []
CLIENT_ONLY = {"cosmo": "none", "kompo": "fails", "rubypacker": "fails"}
for f in sorted(os.listdir(os.path.join(here, "results"))):
    if not f.endswith(".json") or f == "summary.json":
        continue
    r = json.load(open(os.path.join(here, "results", f)))
    d = os.path.join(here, "out", r["name"])
    try:
        for line in open(os.path.join(d, "sizes")):
            a, kb, n, gz = line.split()
            r[a + "_mb"], r[a + "_files"], r[a + "_gz_mb"] = round(int(kb) / 1024, 1), int(n), round(int(gz) / 1048576, 1)
    except OSError:
        pass
    try:
        r["build_s"] = int(open(os.path.join(d, "build_s")).read())
    except OSError:
        pass
    # These tools' checks ran against truby's broker, as they have no working one. Sizes are theirs,
    # apart from cosmo, which can't build a broker at all, so the broker's timings and memory aren't.
    if r["name"] in CLIENT_ONLY:
        r["broker"] = CLIENT_ONLY[r["name"]]
        for c in ("first_start_ms", "restart_ms", "broker_rss_mb"):
            r[c] = ""
        if r["broker"] == "none":
            for c in ("broker_mb", "broker_gz_mb", "broker_files"):
                r[c] = ""
    else:
        r["broker"] = "ok"
    rows.append(r)
cols = "name passed failed broker broker_mb broker_gz_mb broker_files client_mb client_gz_mb client_files build_s first_start_ms restart_ms client_cold_ms client_ms broker_rss_mb tmp_mb home_mb".split()
out = open(os.path.join(here, "results", "summary.tsv"), "w")
for fh in (out, sys.stdout):
    print("\t".join(cols), file=fh)
    for r in rows:
        print("\t".join(str(r.get(c, "")) for c in cols), file=fh)
