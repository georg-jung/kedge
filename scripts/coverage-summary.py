#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Print a Markdown line-coverage table for the engine and KedgeKit.

    python3 -I scripts/coverage-summary.py \\
        --cobertura build/coverage/engine.cobertura.xml \\
        --llvm-cov-json "$(cd apple/KedgeKit && swift test --show-codecov-path)"

--cobertura: the engine tests' Cobertura XML (coverage.settings.xml already
limits it to Kedge.Engine and KeePassLib); one row per assembly.
--llvm-cov-json: `swift test --enable-code-coverage` output; one row per
module under Sources/ (tests and dependencies are left out).

Informational, no thresholds.
"""
import argparse
import json
import xml.etree.ElementTree as ET


def from_cobertura(path):
    for pkg in ET.parse(path).getroot().iter("package"):
        # A line is listed per class and per method: count each (file, line) once.
        hits = {}
        for cls in pkg.iter("class"):
            name = cls.get("filename", "").replace("\\", "/")
            if "/obj/" in name:  # generated sources
                continue
            for line in cls.iter("line"):
                key = (name, line.get("number"))
                hits[key] = max(hits.get(key, 0), int(line.get("hits", "0")))
        yield pkg.get("name", "?"), sum(1 for h in hits.values() if h), len(hits)


def from_llvm_cov(path):
    with open(path, "rb") as f:
        doc = json.load(f)
    modules = {}
    for export in doc.get("data", []):
        for f in export.get("files", []):
            parts = f["filename"].split("/Sources/", 1)
            if len(parts) != 2 or "/.build/" in parts[0]:
                continue
            module = parts[1].split("/", 1)[0]
            lines = f["summary"]["lines"]
            covered, count = modules.get(module, (0, 0))
            modules[module] = (covered + lines["covered"], count + lines["count"])
    for module, (covered, count) in sorted(modules.items()):
        yield module, covered, count


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cobertura", action="append", default=[])
    ap.add_argument("--llvm-cov-json", action="append", default=[])
    ap.add_argument("--title", default="Coverage")
    args = ap.parse_args()

    print("### %s\n" % args.title)
    print("| Component | Lines covered | Coverage |")
    print("|---|---:|---:|")
    for reader, files in ((from_cobertura, args.cobertura), (from_llvm_cov, args.llvm_cov_json)):
        for path in files:
            for name, covered, total in reader(path):
                pct = "%.1f%%" % (100.0 * covered / total) if total else "n/a"
                print("| %s | %d / %d | %s |" % (name, covered, total, pct))


if __name__ == "__main__":
    main()
