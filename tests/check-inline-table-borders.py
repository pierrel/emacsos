#!/usr/bin/env python3
"""Check rail connectivity in a white-background synthetic-table QMP P6 capture.

Pass the three rail x coordinates and a y interval inside the visible table.
Each scanline must contain a pixel below 247 in some RGB channel within x±3
of every rail. Antialiasing is allowed; a white scanline disconnects the rail.
"""
import argparse
import json
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("capture", type=Path)
parser.add_argument("--rails", required=True, help="comma-separated x coordinates")
parser.add_argument("--top", required=True, type=int)
parser.add_argument("--bottom", required=True, type=int, help="exclusive y coordinate")
args = parser.parse_args()
with args.capture.open("rb") as stream:
    data = stream.read(16 * 1024 * 1024 + 1)
if len(data) > 16 * 1024 * 1024:
    parser.error("capture exceeds the supported 16 MiB size")
offset, tokens = 0, []
while len(tokens) < 4:
    while offset < len(data) and data[offset] in b" \t\r\n":
        offset += 1
    if data[offset:offset + 1] == b"#":
        offset = data.index(b"\n", offset) + 1
        continue
    end = offset
    while end < len(data) and data[end] not in b" \t\r\n":
        end += 1
    tokens.append(data[offset:end])
    offset = end
if tokens[0] != b"P6" or tokens[3] != b"255":
    parser.error("capture must be an 8-bit RGB P6 image")
width, height = map(int, tokens[1:3])
offset += 2 if data[offset:offset + 2] == b"\r\n" else 1
pixels = data[offset:]
rails = [int(x) for x in args.rails.split(",")]
if (len(pixels) != width * height * 3 or not rails
        or not 0 <= args.top < args.bottom <= height
        or any(not 3 <= x < width - 3 for x in rails)):
    parser.error("pixel dimensions or rail coordinates are invalid")
gaps = {}
for x in rails:
    missing = []
    for y in range(args.top, args.bottom):
        ink = any(min(pixels[3 * (y * width + xx):3 * (y * width + xx) + 3]) < 247
                  for xx in range(x - 3, x + 4))
        if not ink:
            missing.append(y)
    gaps[x] = missing
print(json.dumps({"capture": str(args.capture), "background": "white",
                  "rail_gaps": gaps}, sort_keys=True))
raise SystemExit(1 if any(gaps.values()) else 0)
