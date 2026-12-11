#!/usr/bin/env python3
import os
import subprocess
import sys
import json

ASSET_DIR = os.path.join(
    os.path.dirname(__file__),
    "..",
    "Audara",
    "Assets.xcassets",
    "AudaraLogo.imageset",
)
DEFAULT_BASE_POINTS = 96


def run(cmd):
    subprocess.run(cmd, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def gen_variant(src, prefix, base_points: int):
    outputs = {}
    sizes = [("1x", base_points), ("2x", base_points * 2), ("3x", base_points * 3)]
    for scale, px in sizes:
        name = f"{prefix}_{px}.png" if scale == "1x" else f"{prefix}_{px}@{scale}.png"
        dest = os.path.join(ASSET_DIR, name)
        os.makedirs(ASSET_DIR, exist_ok=True)
        run(["sips", "-s", "format", "png", "-z", str(px), str(px), src, "--out", dest])
        outputs[scale] = name
    return outputs


def write_contents(light, dark):
    contents = {
        "images": [
            {"idiom": "universal", "scale": "1x", "appearances": [{"appearance": "luminosity", "value": "light"}], "filename": light["1x"]},
            {"idiom": "universal", "scale": "2x", "appearances": [{"appearance": "luminosity", "value": "light"}], "filename": light["2x"]},
            {"idiom": "universal", "scale": "3x", "appearances": [{"appearance": "luminosity", "value": "light"}], "filename": light["3x"]},
            {"idiom": "universal", "scale": "1x", "appearances": [{"appearance": "luminosity", "value": "dark"}], "filename": dark["1x"]},
            {"idiom": "universal", "scale": "2x", "appearances": [{"appearance": "luminosity", "value": "dark"}], "filename": dark["2x"]},
            {"idiom": "universal", "scale": "3x", "appearances": [{"appearance": "luminosity", "value": "dark"}], "filename": dark["3x"]},
        ],
        "info": {"author": "xcode", "version": 1},
    }
    with open(os.path.join(ASSET_DIR, "Contents.json"), "w", encoding="utf-8") as f:
        json.dump(contents, f, indent=2)
        f.write("\n")


def main():
    if len(sys.argv) < 3 or len(sys.argv) > 4:
        print("Usage: scripts/generate_logo_assets.py <light_png> <dark_png> [base_points]")
        sys.exit(1)
    light_src, dark_src = sys.argv[1], sys.argv[2]
    base_points = DEFAULT_BASE_POINTS
    if len(sys.argv) == 4:
        try:
            base_points = int(sys.argv[3])
        except ValueError:
            print("Invalid base_points; must be an integer (e.g., 96 or 128).")
            sys.exit(1)
    if not os.path.isfile(light_src) or not os.path.isfile(dark_src):
        print("Source files not found.")
        sys.exit(1)
    light = gen_variant(light_src, f"logo_light_{base_points}", base_points)
    dark = gen_variant(dark_src, f"logo_dark_{base_points}", base_points)
    write_contents(light, dark)
    print(f"Updated AudaraLogo.imageset with new light/dark assets at 1x/2x/3x (base {base_points}pt).")


if __name__ == "__main__":
    main()
