#!/usr/bin/env python3
"""
Generate Apple Watch AppIcon variants from a single source image based on the
existing Contents.json in the AppIcon.appiconset. It updates missing filenames
for watch-marketing and writes correctly sized PNGs using macOS `sips`.

Usage:
  scripts/generate_watch_icons.py <source_png>

Notes:
  - Requires macOS `sips` in PATH.
  - Leaves any entries without a filename untouched (does not remove slots).
  - Calculates pixel size as round(points * scale).
"""
import json
import math
import os
import subprocess
import sys


APPICON_DIR = os.path.join(
    os.path.dirname(__file__),
    "..",
    "AudaraWatchApp Watch App",
    "Assets.xcassets",
    "AppIcon.appiconset",
)
CONTENTS_JSON = os.path.join(APPICON_DIR, "Contents.json")


def parse_scale(scale_str: str) -> int:
    # "2x" -> 2
    try:
        return int(scale_str.replace("x", "").strip())
    except Exception:
        return 1


def parse_points(size_str: str) -> float:
    # "27.5x27.5" -> 27.5
    try:
        return float(size_str.split("x")[0])
    except Exception:
        return 0.0


def ensure_png(source: str, dest: str, px: int) -> None:
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    # Use sips to scale to exact square size.
    # -z height width
    cmd = [
        "sips",
        "-s",
        "format",
        "png",
        "-z",
        str(px),
        str(px),
        source,
        "--out",
        dest,
    ]
    subprocess.run(cmd, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def main():
    if len(sys.argv) < 2:
        print("Usage: scripts/generate_watch_icons.py <source_png>")
        sys.exit(1)

    source_png = sys.argv[1]
    if not os.path.isfile(source_png):
        print(f"Source image not found: {source_png}")
        sys.exit(1)

    if not os.path.isfile(CONTENTS_JSON):
        print(f"Contents.json not found at {CONTENTS_JSON}")
        sys.exit(1)

    with open(CONTENTS_JSON, "r", encoding="utf-8") as f:
        data = json.load(f)

    images = data.get("images", [])

    # Ensure watch-marketing has a filename to generate.
    for img in images:
        if img.get("idiom") == "watch-marketing" and not img.get("filename"):
            img["filename"] = "AppIcon-1024x1024-1x.png"

    generated = 0
    for img in images:
        filename = img.get("filename")
        size_str = img.get("size")
        scale_str = img.get("scale")
        if not filename or not size_str or not scale_str:
            continue

        scale = parse_scale(scale_str)
        points = parse_points(size_str)
        if points <= 0 or scale <= 0:
            continue

        px = int(round(points * scale))
        dest = os.path.join(APPICON_DIR, filename)

        try:
            ensure_png(source_png, dest, px)
            generated += 1
        except subprocess.CalledProcessError as e:
            # Surface a readable error but keep going to attempt other sizes.
            sys.stderr.write(
                f"Failed generating {filename} at {px}px: {e}\n{e.stderr.decode('utf-8', 'ignore')}\n"
            )

    # Persist any modifications (e.g., added watch-marketing filename)
    with open(CONTENTS_JSON, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")

    print(f"Generated/updated {generated} watch app icon images in {APPICON_DIR}")


if __name__ == "__main__":
    main()

