#!/usr/bin/env python3
"""cpm_cdo_order.py restores the shipped V80 static's CPM_DATA_POST order for a
Vivado 2025.1 regenerated static and refuses CPM configurations that differ."""
import os, shutil, subprocess, sys, tempfile

here = os.path.dirname(os.path.abspath(__file__))
root = os.path.abspath(os.path.join(here, "..", ".."))
tool = os.path.join(root, "scripts", "impl", "cpm_cdo_order.py")
reference = os.path.join(root, "hw", "checkpoints", "static_v80_gen4_cpm_data.cdo")
regenerated = os.path.join(here, "regenerated_2025_1_cpm_data.cdo")


def run(path, write=True):
    args = [sys.executable, tool, "--reference", reference] + (["--write"] if write else []) + [path]
    return subprocess.run(args, capture_output=True, text=True).returncode


with tempfile.TemporaryDirectory() as tmp:
    gen = os.path.join(tmp, "cpm_data.cdo")
    shutil.copy(regenerated, gen)
    assert open(gen).read() != open(reference).read()
    assert run(gen) == 0
    assert open(gen).read() == open(reference).read(), "order not restored"
    assert run(gen) == 0, "restored file must be accepted unchanged"

    # A different CPM configuration (outside CPM_DATA_POST) is refused and left alone.
    text = open(regenerated).read().replace("mask_write 0xfcdd0400 0x3 0", "mask_write 0xfcdd0400 0x3 1", 1)
    other = os.path.join(tmp, "other.cdo")
    open(other, "w").write(text.replace('marker 0x64 "CPM_WIN"', 'marker 0x64 "CPM_WIN"\nwrite 0xfce00000 1', 1))
    before = open(other).read()
    assert run(other) == 1
    assert open(other).read() == before
print("cpm_cdo_order: PASS")
