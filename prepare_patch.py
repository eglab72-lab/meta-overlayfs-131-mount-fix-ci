#!/usr/bin/env python3
"""Validate a single-file unified diff and recalculate every hunk count."""
from pathlib import Path
import re
import sys

if len(sys.argv) != 3:
    raise SystemExit("usage: prepare_patch.py INPUT.patch OUTPUT.patch")

src, dst = map(Path, sys.argv[1:])
raw = src.read_bytes()
if b'*** Begin Patch' in raw or b'*** End Patch' in raw:
    raise SystemExit("ERROR: editor-only patch markers are not valid Unified Diff")
try:
    lines = raw.decode("utf-8").splitlines(keepends=True)
except UnicodeDecodeError as exc:
    raise SystemExit(f"ERROR: patch is not UTF-8: {exc}")

if len(lines) < 3 or not lines[0].startswith("--- a/src/mount.rs") or not lines[1].startswith("+++ b/src/mount.rs"):
    raise SystemExit("ERROR: patch must target exactly a/src/mount.rs -> b/src/mount.rs")
if sum(line.startswith("--- ") for line in lines) != 1 or sum(line.startswith("+++ ") for line in lines) != 1:
    raise SystemExit("ERROR: expected exactly one file in the patch")

header_re = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*?)(\r?\n)?$")
out = []
i = 0
hunks = 0
cumulative_delta = 0
while i < len(lines):
    line = lines[i]
    m = header_re.match(line)
    if not m:
        out.append(line)
        i += 1
        continue
    old_start, _, _declared_new_start, _, suffix, newline = m.groups()
    # Recalculate the destination line from the cumulative size changes in
    # all earlier hunks. The v8 patch's new-side offsets drifted by up to 5 lines.
    new_start = str(int(old_start) + cumulative_delta)
    i += 1
    body = []
    old_count = new_count = 0
    while i < len(lines) and not lines[i].startswith("@@ "):
        item = lines[i]
        if item.startswith("--- ") or item.startswith("+++ "):
            raise SystemExit("ERROR: unexpected file header inside a hunk")
        if item.startswith(" "):
            old_count += 1
            new_count += 1
        elif item.startswith("-"):
            old_count += 1
        elif item.startswith("+"):
            new_count += 1
        elif item.startswith("\\"):
            pass
        else:
            raise SystemExit(f"ERROR: malformed unified-diff hunk line: {item!r}")
        body.append(item)
        i += 1
    if old_count == 0 and new_count == 0:
        raise SystemExit("ERROR: empty hunk")
    nl = newline or "\n"
    out.append(f"@@ -{old_start},{old_count} +{new_start},{new_count} @@{suffix}{nl}")
    out.extend(body)
    cumulative_delta += new_count - old_count
    hunks += 1

if hunks != 15:
    raise SystemExit(f"ERROR: expected 15 hunks, found {hunks}")
dst.write_text("".join(out), encoding="utf-8", newline="")
print(f"Validated {hunks} Unified Diff hunks; recalculated line counts and destination offsets.")
