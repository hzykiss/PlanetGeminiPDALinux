#!/usr/bin/env python3
"""Remove duplicated device-tree node blocks from a .dts/.dtsi file.

Why this exists: an insertion-only DT patch (one that adds a node without
replacing anything) is applied again on every `make prepare-gemini`, because
`patch -N --forward` only skips a patch when its exact hunk is already there.
The context of an insertion still matches after the first application, so the
node ends up in the file twice and dtc then aborts the whole build with

    ERROR (duplicate_node_names): /seninf@1a040000: Duplicate node name
    ERROR: Input tree has errors, aborting

The duplicate is byte-identical, so dropping the second copy is safe.  Blocks
are matched by (indent, node name) and only removed when the text is identical,
so two different nodes that happen to share a unit address are left alone (that
is a real conflict for a human to resolve).

Usage: dt-dedupe.py FILE...   (prints how many blocks it removed)
"""
import re
import sys

NODE = re.compile(r"^(\t*)(?:([A-Za-z0-9_]+):\s*)?([A-Za-z0-9_,.-]+)@([0-9a-fA-F]+)\s*\{")


def blocks(lines):
    """Yield (start, end, indent, key) for every node block in the file."""
    i = 0
    while i < len(lines):
        m = NODE.match(lines[i])
        if not m:
            i += 1
            continue
        indent = m.group(1)
        key = (indent, m.group(3) + "@" + m.group(4))
        depth = 0
        j = i
        while j < len(lines):
            code = lines[j].split("/*")[0]
            depth += code.count("{") - code.count("}")
            if depth == 0 and j > i:
                yield i, j, key
                break
            j += 1
        i = j + 1


def dedupe(path):
    with open(path, encoding="utf-8") as f:
        lines = f.read().split("\n")
    seen = {}
    drop = []
    for start, end, key in blocks(lines):
        text = "\n".join(lines[start:end + 1])
        if key in seen:
            if seen[key] == text:
                drop.append((start, end))
        else:
            seen[key] = text
    if not drop:
        return 0
    for start, end in reversed(drop):
        del lines[start:end + 1]
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    return len(drop)


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    total = 0
    for path in argv[1:]:
        try:
            total += dedupe(path)
        except OSError as exc:
            print("dt-dedupe: %s: %s" % (path, exc), file=sys.stderr)
            return 1
    print("dt-dedupe: removed %d duplicated node block(s)" % total)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
