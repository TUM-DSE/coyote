#!/usr/bin/env python3
"""Restore the CPM5 PCIe bring-up order of a reference cpm_data.cdo.

Vivado 2025.1 regenerates the V80 CIPS/CPM5 block with a CPM_DATA_POST section
that runs the same register writes as Coyote's shipped (2024.2) static layer, but
in a different order -- the PCIe write-protect removal moves before the clock
restore, the PCIE0 divider-override clear moves after it -- and it drops the
PCIE1 divider-override clear. Cards booted with such a PDI do not come up on PCIe.

This tool checks that a generated cpm_data.cdo differs from a reference only in
that way and, with --write, replaces its CPM_DATA_POST section by the
reference's. Every other section must be identical, and the generated section
may only lack the divider-override clears; anything else means the CPM
configuration differs from the reference and the tool refuses.

usage: cpm_cdo_order.py --reference REF.cdo GENERATED.cdo [--write]
exit status: 0 unchanged or restored, 1 not applicable, 2 usage error
"""
import argparse
import collections
import re
import sys

POST = "CPM_DATA_POST"
# Writes the regenerated section may lack: CPM5 PCIE0/PCIE1 div_override clears.
MAY_BE_MISSING = {"write 0xfce002a0 0", "write 0xfce802a0 0"}


def parse(text):
    """Return [(name, [lines])] for the top-level marker 0x64/0x65 sections."""
    sections, current, body = [], None, []
    for line in text.splitlines():
        start = re.match(r'marker 0x64 "(\w+)"$', line)
        end = re.match(r'marker 0x65 "(\w+)"$', line)
        if start and current is None:
            current, body = start.group(1), [line]
        elif end and current == end.group(1):
            sections.append((current, body + [line]))
            current = None
        elif current is not None:
            body.append(line)
        else:
            sections.append((None, [line]))
    if current is not None:
        raise ValueError(f"unterminated section {current}")
    return sections


def commands(body):
    return collections.Counter(l for l in body[1:-1] if not l.startswith("marker"))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--reference", required=True)
    ap.add_argument("--write", action="store_true")
    ap.add_argument("generated")
    args = ap.parse_args()

    ref = parse(open(args.reference).read())
    gen = parse(open(args.generated).read())
    if [n for n, _ in ref] != [n for n, _ in gen]:
        print("not applicable: section lists differ", file=sys.stderr)
        return 1
    for (name, rb), (_, gb) in zip(ref, gen):
        if name != POST and rb != gb:
            print(f"not applicable: section {name} differs from the reference", file=sys.stderr)
            return 1
    rpost = next(b for n, b in ref if n == POST)
    gpost = next(b for n, b in gen if n == POST)
    if rpost == gpost:
        print("unchanged: CPM_DATA_POST already matches the reference")
        return 0
    rc, gc = commands(rpost), commands(gpost)
    extra = gc - rc
    missing = rc - gc
    if extra or not set(missing) <= MAY_BE_MISSING:
        print(f"not applicable: CPM_DATA_POST adds {sorted(extra)} and lacks {sorted(missing)}",
              file=sys.stderr)
        return 1
    print(f"CPM_DATA_POST reordered; lacks {sorted(missing) or 'nothing'}"
          + ("; restoring the reference order" if args.write else ""))
    if args.write:
        out = []
        for (name, rb), (_, gb) in zip(ref, gen):
            out += rb if name == POST else gb
        open(args.generated, "w").write("\n".join(out) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
