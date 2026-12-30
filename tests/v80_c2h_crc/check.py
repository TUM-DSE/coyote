"""Check that every rendered V80 static generates the QDMA C2H CRC.

The V80's CPM5 QDMA checks the C2H stream CRC for Gen4x16 and Gen5x8 alike. A
static rendered with GENERATE_CRC off sends tcrc = 0, and the QDMA flags every
C2H write.
"""
import collections
import pathlib
import re
import sys

import jinja2

root = pathlib.Path(sys.argv[1])
template = (root / "hw/templates/versal/static_top_tmplt.txt").read_text()
wrapper = re.compile(r"qdma_wr_wrapper\s*#\((.*?)\)\s*inst_qdma_wr_wrapper", re.S)

for pcie_gen in (4, 5):
    for options in ({}, {"en_amc": 1}, {"en_v80_r5_provider": 1}, {"en_ddr4": 1}):
        cfg = collections.defaultdict(int, fpga_arch="versal", fdev="v80", n_reg=1,
                                      pcie_gen=pcie_gen, **options)
        rendered = jinja2.Environment().from_string(template).render(cnfg=cfg)
        match = wrapper.search(rendered)
        assert match, f"no qdma_wr_wrapper instance for pcie_gen={pcie_gen} {options}"
        values = re.findall(r"\.GENERATE_CRC\(([^)]*)\)", match.group(1))
        assert values == ["1'b1"], (
            f"V80 static with pcie_gen={pcie_gen} {options} renders GENERATE_CRC {values}, expected 1'b1")
        print(f"V80_C2H_CRC_RENDER_PASS pcie_gen={pcie_gen} options={sorted(options)}")
