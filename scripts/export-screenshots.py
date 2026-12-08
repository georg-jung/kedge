#!/usr/bin/env python3
"""Copies the screenshots out of a UI test result bundle as <name>.png.

    scripts/export-screenshots.py build/screenshots.xcresult build/screenshots

ScreenshotTests attaches each screenshot as "<screen>-<appearance>".
xcresulttool exports attachments under generated names and lists them in
manifest.json; this names them after the attachment again. Images and text
only (a screen that couldn't be reached comes with the accessibility tree):
on a failure the bundle also holds screen recordings, which are large.
"""
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


KEEP = {".png", ".jpg", ".jpeg", ".heic", ".txt"}


def main() -> int:
    bundle, out = Path(sys.argv[1]), Path(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as raw:
        subprocess.run(["xcrun", "xcresulttool", "export", "attachments",
                        "--path", str(bundle), "--output-path", raw], check=True)
        manifest = json.loads((Path(raw) / "manifest.json").read_text())
        count = 0
        for test in manifest:
            for attachment in test.get("attachments", []):
                exported = attachment["exportedFileName"]
                extension = Path(exported).suffix.lower()
                if extension not in KEEP:
                    continue
                # "<attachment name>_<n>_<UUID>.<ext>"; keep the name.
                name = attachment.get("suggestedHumanReadableName") or exported
                name = re.sub(r"_\d+_[0-9A-Fa-f-]{36}(?=\.\w+$)", "", name)
                # XCTest's own failure attachments repeat what ours have.
                if extension == ".txt" and not name.startswith("failed-"):
                    continue
                name = re.sub(r"[^\w.-]", "_", name)
                if Path(name).suffix.lower() != extension:
                    name += extension
                target = out / name
                if target.exists():
                    target = out / exported
                shutil.copyfile(Path(raw) / exported, target)
                count += 1
    print(f"{count} files in {out}")
    return 0 if count else 1


if __name__ == "__main__":
    sys.exit(main())
