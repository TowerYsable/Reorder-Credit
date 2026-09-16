#!/usr/bin/env python3
"""Summarize the T2NA rc_gate compiler logs (Python 3, stdlib only)."""
import json
import os
import re
import sys


def load(path):
    with open(path) as f:
        return json.load(f)


def main():
    out = sys.argv[1]
    src = sys.argv[2] if len(sys.argv) > 2 else None
    manifest = load(os.path.join(out, "manifest.json"))
    metrics = load(os.path.join(out, "pipe", "logs", "metrics.json"))
    resources = load(os.path.join(out, "pipe", "logs", "resources.json"))

    contexts = "unknown"
    envlog = os.path.join(out, "environment.log")
    try:
        for line in open(envlog):
            m = re.match(r"context_count=(\d+)", line.strip())
            if m:
                contexts = m.group(1)
    except Exception:
        pass
    if contexts == "unknown" and src:
        try:
            text = open(src).read()
            m = re.search(r"#define\s+CONTEXT_COUNT\s+(\d+)", text)
            if m:
                contexts = m.group(1)
        except Exception:
            pass

    mau = metrics.get("mau", {})
    stages = resources.get("resources", {}).get("mau", {}).get("mau_stages", [])
    print("Reorder-Credit rc_gate T2NA compiler resource summary")
    print("====================================================")
    progs = manifest.get("programs", [{}])
    print("program: {0}".format(progs[0].get("program_name", "rc_gate.p4")))
    print("target: {0}".format(manifest.get("target")))
    print("architecture: {0}".format(manifest.get("architecture")))
    print("architecture config: {0}".format(manifest.get("architectureConfig", {}).get("name")))
    print("compiler: {0}".format(manifest.get("compiler_version")))
    print("build date: {0}".format(manifest.get("build_date")))
    print("compilation succeeded: {0}".format(manifest.get("compilation_succeeded")))
    print("compilation seconds: {0}".format(manifest.get("compilation_time")))
    print("configured context index space: {0}".format(contexts))
    print("")
    print("Aggregate MAU resources")
    print("-----------------------")
    print("ingress stages used: {0} (hardware model stages: {1})".format(
        len(stages), resources.get("resources", {}).get("mau", {}).get("nStages")))
    print("SRAM blocks: {0}".format(mau.get("srams")))
    print("TCAM blocks: {0}".format(mau.get("tcams")))
    print("map RAM blocks: {0}".format(mau.get("map_rams")))
    print("logical table units: {0}".format(mau.get("logical_tables")))
    print("exact crossbar bytes: {0}".format(mau.get("exact_crossbar_bytes")))
    print("ternary crossbar bytes: {0}".format(mau.get("ternary_crossbar_bytes")))
    print("action bus bytes: {0}".format(mau.get("action_bus_bytes")))
    print("")
    print("Per-stage usage (used / compiler-model physical)")
    print("stage  SRAM        mapRAM     TCAM       gateways   VLIW       stats      logical tables")
    for s in stages:
        n = s.get("stage_number")
        r = s.get("rams", {}); mp = s.get("map_rams", {}); tc = s.get("tcams", {})
        gw = s.get("gateways", {}); vw = s.get("vliw", {}); st = s.get("statistic_alus", {})
        lt = s.get("logical_tables", {})
        print("{0:5d}  {1:3d}/{2:<3d}     {3:3d}/{4:<3d}    {5:3d}/{6:<3d}    {7:2d}/{8:<2d}      {9:2d}/{10:<2d}     {11:2d}/{12:<2d}     {13:2d}/{14:<2d}".format(
            n, len(r.get("srams", [])), r.get("nColumns", 0) * r.get("nRows", 0),
            len(mp.get("maprams", [])), mp.get("nUnits", 0) * mp.get("nRows", 0),
            len(tc.get("tcams", [])), tc.get("nColumns", 0) * tc.get("nRows", 0),
            len(gw.get("gateways", [])), gw.get("nUnits", 0) * gw.get("nRows", 0),
            len(vw.get("instructions", [])), vw.get("size", 0),
            len(st.get("stats", [])), st.get("nAlus", 0),
            len(lt.get("ids", [])), lt.get("size", 0)))
    print("")
    print("Parser/deparser and PHV")
    print("-----------------------")
    print("ingress parser TCAM rows: {0}".format(metrics.get("parser", {}).get("ingress", {}).get("tcam_rows")))
    print("egress parser TCAM rows: {0}".format(metrics.get("parser", {}).get("egress", {}).get("tcam_rows")))
    print("ingress FDE entries: {0}".format(metrics.get("deparser", {}).get("ingress", {}).get("fde_entries")))
    print("ingress POV bits: {0}".format(metrics.get("deparser", {}).get("ingress", {}).get("pov_bits")))
    for group in ("normal", "mocha", "dark"):
        rows = metrics.get("phv", {}).get(group, [])
        print("PHV {0}: {1} containers, {2} occupied bits".format(
            group,
            sum(x.get("containers_occupied", 0) for x in rows),
            sum(x.get("bits_occupied", 0) for x in rows)))
    print("")
    print("Latency estimate from compiler model (cycles)")
    for row in mau.get("latency", []):
        print("{0}: {1}".format(row.get("gress"), row.get("cycles")))
    print("")
    print("Scope notes")
    print("-----------")
    print("These are Tofino2/T2NA compiler placement results for the extracted PSN gate.")
    print("System-level leaf prototype measurements (FIFO use, control loop, queues, and")
    print("hardware FCT) are reported in the paper Implementation/Evaluation sections.")


if __name__ == "__main__":
    main()
