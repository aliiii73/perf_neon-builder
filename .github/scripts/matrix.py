#!/usr/bin/env python3
"""Build a GitHub Actions matrix from devices/<device>/<os>.conf.

Environment:
  TARGETS  Optional whitespace/comma separated selection. Each entry is either
           "device:os" (exact config) or "device" (every OS for that device).
           When empty, every config in devices/ is selected, excluding the dedicated A9
  Perf Neon release target unless INCLUDE_A9_PERF_NEON=true.

Environment:
  INCLUDE_A9_PERF_NEON  Allow the dedicated A9 Perf Neon config in manual test
                        matrices. The generic public release leaves this unset.

Output (stdout):
  {"include": [{"device": "sweet", "os": "lineage"}, ...]}
"""

import glob
import json
import os
import sys


def all_configs(include_a9_perf=False):
    entries = []
    for path in sorted(glob.glob("devices/*/*.conf")):
        os_name = os.path.splitext(os.path.basename(path))[0]
        # Test-only configs are built by dedicated CI workflows, never by
        # the public all-device release matrix. Perf Neon for the A9 has its
        # own single-device release workflow and must not be built twice.
        device_name = os.path.basename(os.path.dirname(path))
        if os_name.endswith("-test"):
            continue
        if device_name == "a9y18qlte" and os_name == "perf-neon" and not include_a9_perf:
            continue
        entries.append(
            {
                "device": os.path.basename(os.path.dirname(path)),
                "os": os_name,
            }
        )
    return entries


def main():
    targets = os.environ.get("TARGETS", "").strip()
    include_a9_perf = os.environ.get("INCLUDE_A9_PERF_NEON", "").lower() == "true"
    available = all_configs(include_a9_perf=include_a9_perf)

    if not targets:
        selected = available
    else:
        selected = []
        seen = set()
        for token in targets.replace(",", " ").split():
            device, sep, os_name = token.partition(":")
            if sep:
                matches = [e for e in available if e["device"] == device and e["os"] == os_name]
            else:
                matches = [e for e in available if e["device"] == device]
            if not matches:
                sys.exit(f"error: '{token}' does not match any devices/<device>/<os>.conf")
            for entry in matches:
                key = (entry["device"], entry["os"])
                if key not in seen:
                    seen.add(key)
                    selected.append(entry)

    if not selected:
        sys.exit("error: no devices/<device>/<os>.conf files found")

    print(json.dumps({"include": selected}, separators=(",", ":")))


if __name__ == "__main__":
    main()
