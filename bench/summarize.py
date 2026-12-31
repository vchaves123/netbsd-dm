#!/usr/bin/env python3
"""Summarize the JSON results of disk-profile.sh as one line per test."""
import json
import os
import sys


def side(data):
    """MB/s, IOPS, mean and 99th percentile latency in ms of one direction."""
    lat = data.get("clat_ns", {})
    p99 = lat.get("percentile", {}).get("99.000000", 0)
    return (data["bw"] / 1024, data["iops"], lat.get("mean", 0) / 1e6,
            p99 / 1e6)


directory = sys.argv[1]
for name in sorted(os.listdir(directory)):
    if not name.endswith(".json") or os.path.getsize(
            os.path.join(directory, name)) == 0:
        continue
    with open(os.path.join(directory, name)) as handle:
        job = json.load(handle)["jobs"][0]
    for direction in ("read", "write"):
        if job[direction]["bw"]:
            print("%-22s %-5s %7.1f %7.0f %8.2f %8.1f %d" %
                  ((name[:-5], direction) + side(job[direction]) +
                   (job["error"],)))
