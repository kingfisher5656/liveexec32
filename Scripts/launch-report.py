#!/usr/bin/env python3
"""Extract one CSV row per LC32LAUNCH session, without guest paths or identifiers."""

import argparse
import csv
import re
import sys


# Subtract only related milestones. The cache reader can finish on either
# side of any JIT initialization milestone.
INTERVALS = {
    "main_jit": ("main-jit-start", "main-jit-ready"),
    "worker_setup": ("main-jit-ready", "pools-ready"),
    "workqueues": ("main-jit-ready", "workqueues-ready"),
    "spares": ("workqueues-ready", "spares-ready"),
    "pthreads": ("spares-ready", "pthreads-ready"),
    "images_and_stack": ("runtime-ready", "guest-ready"),
    "guest_init": ("guest-ready", "uiapplication-main"),
    "app_to_render": ("uiapplication-main", "render"),
}
CATEGORIES = ("main-run", "worker-run", "main-compile", "worker-compile",
              "main-replay", "worker-replay", "file-metadata", "file-read",
              "file-write", "mmap", "bridge", "gl", "metal", "present")
LOAD = ("open", "verify", "index", "load", "wait")
FIELDS = ["run", "mode", "restored", "parallel", "render_event", "profile_end",
          "runtime_ready_ms", "guest_ready_ms", "render_ms"]
FIELDS += [name + "_ms" for name in INTERVALS]
FIELDS += ["snapshot_" + name + "_ms" for name in LOAD]
FIELDS += [kind.replace("-", "_") + "_" + field for kind in CATEGORIES
           for field in ("calls", "units", "total_ms", "before_app_ms")]


def summarize(lines):
    times = {}
    row = {"mode": "off"}
    for line in lines:
        stamp = re.match(r"([a-z-]+) t=([0-9]+[.][0-9]+) ms", line)
        if stamp:
            name, value = stamp.groups()
            if name in ("first-gl-present", "first-metal-drawable-request"):
                row["render_event"] = name
                name = "render"
            times[name] = float(value)
            if name in ("runtime-ready", "guest-ready", "render"):
                row[name.replace("-", "_") + "_ms"] = value
        mode = re.match(r"translations=(shared|disk) restored=(\d+)", line)
        if mode:
            row["mode"], row["restored"] = mode.groups()
        if line.startswith("snapshot parallel="):
            parts = dict(re.findall(r"(\w+)=([0-9]+(?:[.][0-9]+)?)", line))
            row["parallel"] = parts.get("parallel")
            for key in LOAD:
                row["snapshot_" + key + "_ms"] = parts.get(key)
        end = re.match(r"profile end=(first-gl-present|first-metal-drawable-request|timeout)", line)
        if end:
            row["profile_end"] = end[1]
        sample = re.match(r"work=([a-z-]+) calls=(\d+) units=(\d+) total=([0-9.]+) ms beforeApp=([0-9.]+) ms", line)
        if sample and sample[1] in CATEGORIES:
            prefix = sample[1].replace("-", "_")
            for field, value in zip(("calls", "units", "total_ms", "before_app_ms"), sample.groups()[1:]):
                if field != "before_app_ms" or "uiapplication-main" in times:
                    row[prefix + "_" + field] = value
    for field, (start, end) in INTERVALS.items():
        if start in times and end in times and times[end] >= times[start]:
            row[field + "_ms"] = round(times[end] - times[start], 2)
    if "runtime-ready" not in times and row["mode"] == "off":
        row["mode"] = ""
    return row


def sessions(stream):
    lines = []
    for raw in stream:
        _, marker, line = raw.partition("LC32LAUNCH ")
        if not marker:
            continue
        if line.startswith("settings t="):
            if lines:
                yield summarize(lines)
            lines = [line]
        elif lines:
            lines.append(line)
    if lines:
        yield summarize(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", nargs="+", type=argparse.FileType("r", errors="replace"),
                        help="LiveExec32 logs in comparison order, or - for stdin")
    args = parser.parse_args()
    writer = csv.DictWriter(sys.stdout, fieldnames=FIELDS)
    writer.writeheader()
    count = 0
    for stream in args.logs:
        for row in sessions(stream):
            count += 1
            writer.writerow(dict(row, run=count))
    if not count:
        parser.error("no launch start found, check LC32_LAUNCH_LOG")


if __name__ == "__main__":
    main()
